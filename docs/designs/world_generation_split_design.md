# World generation split design

Widdershins needs big worlds, Synarchy-style: ground produced when it is
needed, held in memory within a budget, dropped when the budget is full and
rebuilt on demand (request `user-het-worldgen-20261206`). The owner has not
decided what world generation should be. The first decision is the split: what
belongs in hetoimasia, a generic engine, and what belongs in Widdershins, the
game. This document says what exists, what the goal still needs, the four ways
to split that were compared, and the split the owner chose on 2026-12-06 (D-1
to D-19), with how held chunks are paid for and how many workers generate
(D-20 and D-21, 2026-12-10). It approves no cap, budget or issue, and does not
design the generator.

Design state: `ready for issue processing`

Status legend: `[ ]` unprocessed · `[#N]` linked to issue N · `[no-issue]`
reviewed and deliberately not tracked separately · `[deferred]` blocked on a
concrete precondition

## Processing status

- [x] EPIC. Open a terrain arena over a game-supplied generator — [#841]
- [x] WGS-8. Freeze the recipe and disable its own tests — [#845]
- [x] WGS-1. Answer "has anything here been edited?" from the edit file — [#842]
- [x] WGS-2. Add the generated source kind to the pure terrain kernel — [#846]
- [x] WGS-12. Find a chunk's pockets of covered air — [#850]
- [x] WGS-3. Give a generated source its connectivity and discovery — [#852]
- [x] WGS-14. Process a chunk: join its pockets across faces and follow revealed air up and down — [#857]
- [x] WGS-15. Let hidden space that becomes known ask for the chunks above and below it — [#862]
- [x] WGS-9. Keep the read, change and resident-detail examples that matter on function ground — [#875]
- [x] WGS-19. Move the discovery harness and the first discovery examples onto function ground — [#890]
- [x] WGS-27. Remove, narrow and replace a cell over function ground — [#909]
- [x] WGS-20. Move the read examples onto function ground — [#912]
- [x] WGS-28. Move the retained-change examples onto function ground — [#934]
- [x] WGS-29. Move the resident-detail examples onto function ground — [#936]
- [x] WGS-30. Move the discovery examples about narrowed cells onto function ground — [#938]
- [x] WGS-31. Move the discovery examples about replaced cells onto function ground — [#940]
- [x] WGS-21. Move the discovery closure examples and delete the last recipe examples of the kernel's suite — [#942]
- [x] WGS-16. Pack a generated chunk into a small, stated number of bytes — [#871]
- [x] WGS-17. Charge held and waiting chunks in the residency model — [#872]
- [x] WGS-23. Pack a chunk in bounded memory — [#880]
- [x] WGS-4. Open, read and load an arena over a generator — [#873]
- [x] WGS-22. Let a camera view ask for its regions' chunks in the residency model — [#877]
- [x] WGS-18. Surface reads, views and borrowed snapshots over a function arena — [#874]
- [x] WGS-24. Store the reveal records and plan a chunk's processing — [#895]
- [x] WGS-25. Let the reveal chain ask for a chunk in the residency model — [#896]
- [x] WGS-13. Run the reveal chain when a chunk loads — [#905]
- [x] WGS-26. Knowledge reads over a function arena — [#916]
- [x] WGS-32. Let an edit ask for its cells' chunks in the residency model — [#919]
- [x] WGS-33. Answer sky levels from supplied ground in the discovery model — [#925]
- [x] WGS-5. Remove and narrow a cell of generated ground — [#927]
- [x] WGS-34. Replace cells of generated ground — [#929]
- [x] WGS-10. Delete the terrain service's examples whose subject is the recipe — [#944]
- [x] WGS-35. Put the terrain service's test fixture on a function arena, with its open, close, authority and budget examples — [#946]
- [x] WGS-36. Move the terrain service's read examples onto a function arena — [#948]
- [x] WGS-37. Move the terrain service's edit and receipt examples onto a function arena — [#950]
- [x] WGS-38. Move the backed service's examples onto a function arena — [#952]
- [x] WGS-39. Move the store's scene examples onto function ground — [#957]
- [x] WGS-42. Read the 2D draw input and a regional copy's cells over either kind of ground — [#953]
- [x] WGS-43. Let a regional copy ask for its regions' chunks in the residency model — [no-issue]: the model already admits a request's demand for a chunk with no cell; WGS-6's request asks as a read does
- [x] WGS-6. Copy and draw generated ground — [#962]
- [x] WGS-44. Move the 2D terrain render examples onto function ground — [#960]
- [ ] WGS-45. Plan regional knowledge by runs over function ground — [deferred]: a measured build of WGS-6 shows the cell-by-cell plan is too slow
- [x] WGS-40. Move the regional snapshot examples onto a function arena — [#965]
- [x] WGS-41. Delete the recipe side of the terrain service's fixtures and the last recipe examples of its suites — [#968]
- [x] WGS-7. Read and edit a host-opened generated arena from Lua — [#955]
- [x] WGS-11. Move the Lua terrain suites onto a host-opened function arena — [#973]

## Epic contract

- **Goal:** a game opens a world whose untouched ground comes from a generator
  the game supplies. The engine produces chunks from it on demand, keeps them
  inside its memory budget, drops and rebuilds them, and stores only what
  changed.
- **Done when:** an arena opens over a generator without generating its world;
  ground is generated only where a view, a read, an edit or the reveal chain
  needs it, and never on the thread that commits edits; the generator may
  place empty space anywhere, open sky is known from the start, and covered
  air becomes known through the reveal chain as chunks load, equally for
  every load order, and stays known after its chunks are dropped; resident terrain stays inside its bank
  while a view crosses more ground than the bank holds; a chunk dropped and
  rebuilt reads the same, edits included, and no untouched ground reaches the
  disk; cell, column and surface reads, edits, discovery, snapshots and the
  render input answer over generated ground with the function's stacks and the
  stored changes applied on top; a generator naming an undefined material or
  shape does not compile, and one that puts solid above its stated sky level,
  or that throws, fails that load with a typed error; no test's subject is the
  recipe, and every other terrain test stands on a function.
- **Users and operators:** Widdershins, through the native terrain service and
  through Lua on an arena its host opened.
- **Arc label:** None proposed.

## Given with the request

Owner direction relayed by the hetoimasia manager; none of it is reopened here.

- Big worlds. Chunks are produced when needed, held within a budget, offloaded
  when it is full and reloaded on demand. Writing the whole world out at
  generation does not work.
- The owner's starting idea (2026-12-06), given as a candidate and since
  chosen (D-1): Widdershins assembles a pure function describing the base
  terrain, and hetoimasia accepts it and defines the tile data from it.
- Generic engine: no game content or rules in hetoimasia; game code depends on
  engine interfaces, never the reverse.
- One uniform rule beats per-path budgets. Time figures are reported, never
  pass conditions. Tests assert outcomes, never order, timing or counts.
- Corner shapes only (mask 1 to 15, 15 the full block): #836 retires the side
  shapes.

## Current state and evidence

Verified at `eb1aac5c`; Widdershins at its pin `861e5449`. `T` is
`packages/terrain/README.md`, `R` is `packages/terrain-runtime/README.md`,
`Ts` is `packages/terrain/src/Hetoimasia/Terrain`, `Rs` is
`packages/terrain-runtime/src/Hetoimasia/Terrain/Runtime/Internal`, `S` is
`~/work/synarchy`, `W` is `~/work/widdershins`.

### Storage and loading in plain words

A world's terrain lives in three places.

1. **The recipe** says what untouched ground is. Today it is a short list:
   material layers that are the same under every column, plus at most 8,192
   patches that change one column each, 256 KiB in all (`T:419-428`,
   `T:469-472`). It has no generator, callback or random stream. Opening a
   world builds no ground from it.
2. **The edit file** holds every change the player made, as each changed
   cell's final state, never a history (`T:519-530`). Every acknowledged edit
   is on disk before the game hears it succeeded, and none of it is kept in
   memory (`R:20-23`).
3. **The chunks in memory** are a working copy of recipe plus edits for the
   ground something is looking at or working on. They are a cache: nothing is
   true only there (`R:313-314`).

Untouched ground is never stored. It is worked out again from the recipe each
time it is needed (`T:1429-1434`).

### How much of the owner's loop exists

| The owner's loop | Today |
| --- | --- |
| Produced when needed | Exists. A chunk (16 × 16 columns, 32 levels) is built when a view, a read or an edit needs it; only the levels asked for (`T:1423-1429`, `T:1439-1440`) |
| Held within a budget | Exists. In-memory chunks are charged to one bank, 256 MiB by default (`R:142`) |
| Offloaded when full | Exists. The chunk used longest ago that nothing holds is dropped; camera work gives way to explicit requests (`T:1813-1818`) |
| Reloaded on demand | Exists. A dropped chunk is rebuilt from recipe plus edit file and reads the same across repeated cycles (`R:313-320`) |
| Whole world never written out | Exists. Only edits reach the disk |

The loop is built. What is missing is around it:

1. **A recipe that can describe a varied world.** Layers are flat and shared
   by every column, so every hill, valley or cave costs patches, and 8,192 of
   them cover a few thousand columns (`T:419-422`).
2. **Discovery without reading the whole world.** Which empty spaces are
   sealed, and what the player knows at the start, are worked out once at open
   from the entire recipe (`T:621-627`, `T:823-830`; `Rs/Backed.hs:488-492`).
   That works because the recipe is short. See "Discovery" below.
3. **Generation off the commit thread.** A chunk load evaluates the recipe on
   the terrain owner thread, the one thread that commits edits
   (`Rs/Owner.hs:900`). That is fine for a list lookup and wrong for an
   expensive generator.
4. **Saves.** The edit file is a temporary file, unlinked when created and gone
   when the game exits; no other run ever reads it (`R:1527-1533`,
   `R:1034-1035`, `R:2755-2757`). The engine has no save across runs at all.
   That is a separate arc. This design has to say only what a save must
   remember about the generator.
5. **Reads that do not call the generator each time.** A cell read, an edit's
   preparation and a snapshot's consumer each look the recipe up directly
   (`Rs/Owner.hs:987-1008`, `Rs/Owner.hs:874`;
   `packages/terrain-render-2d/src/Hetoimasia/Terrain/Render2D/Cells.hs`).
   A list lookup can be repeated freely. A generator call cannot.

### Discovery and connectivity today

The engine knows, exactly, which air spaces connect and which reach the sky. It
gets that by cutting the world where the recipe changes and reasoning about the
resulting boxes instead of cells (`T:645-650`). Cost follows the number of
patches, and a recipe with many scattered patches is refused as too complex
(`T:671-678`). A sealed space stays unknown until the player digs into it,
whatever is loaded (`T:814-830`). Each space has an identity derived from the
recipe alone, never from load order (`T:682-686`), and the stored knowledge
records use it.

An opaque generator gives the engine nothing to cut. Whether a cave is sealed
can depend on ground far away that nobody has asked for, so it cannot be
worked out from loaded chunks without making knowledge depend on what happened
to be loaded, which the contract forbids (`T:810-813`).

### What Synarchy did

- **Two stages.** A long up-front pass builds a compact world foundation
  (plates, geological timeline, ocean map: `S/src/World/Generate/Types.hs:52-72`).
  Each chunk is then a pure, deterministic function of that foundation and its
  coordinate (`S/src/World/Generate/Chunk.hs:56-57`, `:90-93`).
- **Edits apart.** Player edits are a per-chunk log replayed over the
  regenerated chunk (`S/src/World/Edit/Types.hs:2-5`). The save holds
  generation parameters plus edits; loaded chunks are not in it
  (`S/docs/chunk_residency_streaming_design.md:276-278`).
- **Its stated lesson:** residency is a performance choice, never world truth
  (`S/docs/chunk_residency_streaming_design.md:130-131`). Eviction there
  broke things because fluid, stamping and jobs lived only in loaded chunks.
- **Memory was the foundation, not the chunks.** At world size 256, generation
  peaked at 6.7 to 7.5 GiB against a 4 GiB envelope, while resident chunks were
  estimated at 14 to 17 MiB (`:205-216`). Writing base chunks to disk was
  designed, then withdrawn until measurement justified it (`:100-101`).
- **A change to generator output breaks saves** and bumps the save version
  (`S/src/World/AGENTS.md:57-61`).
- Its generated ground is columns with a surface; rooms under a ceiling arrive
  later as stamped edits (`S/src/World/Edit/Types.hs:52-58`).

Hetoimasia already holds the second and third lessons more strictly than
Synarchy did: edits are final states on disk, and the cache is never the truth.

### Widdershins today

The game is Haskell on the engine's packages. It reads a chamber recipe, adds
patches in Haskell and opens one arena (`W/native/Widdershins/Terrain/Chamber.hs:61-84`,
`W/native/Widdershins/Terrain/MiningYard.hs:15-16`,
`W/native/Widdershins/Terrain/Stream.hs:93`). It has no generator. Lua opens
arenas only with a recipe table (`packages/lua-engine/README.md:1354`).

## Options

This section is the comparison as it was put to the owner, kept as the record
of what lost and why. Where it differs from the Decisions (the tag, the
checking of answers, the recipe as a second kind), the Decisions govern.

In every option the engine keeps what it has: the edit file, the memory
budget, drop and rebuild, snapshots, rendering input. The options differ in
who makes untouched ground and what the engine is told about it.

### A. Keep the recipe; the game bakes its world into it

- **Game:** runs its generator ahead of time and writes the result as layers
  and patches.
- **Engine:** unchanged, with larger limits.
- **Interface:** the game hands over the finished list. The engine guarantees
  everything it does today.
- **What it implies:** the whole world is written out before play, as recipe
  data instead of chunks. That is the thing the owner said does not work. The
  up-front connectivity pass refuses scattered detail long before a world is
  big. It cannot reach the goal; it is here as the baseline.

### B. The game hands the engine a pure terrain function (the owner's idea)

- **Game:** owns the generator completely: seed, noise, geology, biomes, any
  up-front foundation pass and its memory.
- **Engine:** calls the function for the columns something needs, checks the
  answer, caches it inside the budget, and stores edits as today.
- **The game hands over:** a tag (name, version, seed and parameters) that
  identifies the world; its list of materials; a pure function from a block of
  columns to each column's stack of materials and shapes; and the few facts
  the engine cannot work out for itself (the levels below which everything is
  one solid material and above which everything is air, and the promise Q-2
  chooses).
- **The game promises:** the same tag always gives the same answer for the
  same column, on every supported machine, and the function always finishes.
- **The engine guarantees back:** it asks only for ground something needs, in
  bounded blocks, never on the thread that commits edits; it checks every
  answer and reports a bad one as a failed load, never as air; untouched
  ground is never written to disk; every read, snapshot and drawn chunk sees
  generator plus edits identically whether or not a chunk was dropped in
  between; the arena carries the tag, so that a save, once saves exist, is
  never opened over a different one.
- **What it implies:** it works, and it is the smallest change that reaches
  the goal, because the loop above already treats untouched ground as
  "recompute from the source". One column's read already touches only that
  column's records (`Ts/Internal/Column.hs:44-50`). The costs are the three
  gaps: discovery needs a promise or declarations from the game (Q-2),
  generation must move off the commit thread, and correctness now rests on the
  game's promise of repeatability, which the engine can spot-check but not
  prove.

### C. Generation moves into the engine; the game supplies parameters

- **Engine:** ships generation machinery (seeded noise, height fields, strata,
  carvers) and a data language to combine them.
- **Game:** writes a world description in that language and supplies content.
- **Interface:** the game hands over data, as today, in a richer recipe. The
  engine guarantees repeatability itself.
- **What it implies:** the engine can inspect the description, so it can
  bound cost and own repeatability. But every new idea for Widdershins' world
  (rivers, geology, anything Synarchy's timeline did) becomes an engine
  feature that goes through the engine's full process, and the engine's
  vocabulary becomes a game design in disguise. A change to engine generation
  code would change every game's worlds, so the engine would have to keep old
  generator versions forever. Discovery is no easier: noise is as opaque to
  the box-cutting pass as a function is.

### D. The game owns chunks; the engine holds only the loaded window

- **Game:** generates, stores and streams chunks itself, and feeds the engine
  the ground near the camera as finished data.
- **Engine:** caches, edits and draws what it was given.
- **Interface:** the game pushes chunk data and takes it back. The engine
  guarantees nothing about ground it was not given.
- **What it implies:** the game rebuilds what the engine already has (budget,
  eviction, reload, an edit store). The engine cannot answer a read outside
  the window, so discovery, support checks and long reads stop at its edge.
  Either the game stores untouched chunks (the whole visited world on disk) or
  it regenerates them, which is B with the guarantees removed.

### Consequences side by side

| | A. Baked recipe | B. Game function | C. Engine generator | D. Game-owned chunks |
| --- | --- | --- | --- | --- |
| Storage of untouched ground | none, but the recipe is the whole world | none | none | game's choice; likely on disk |
| Residency (budget, drop, rebuild) | today's | today's, plus generation jobs off the commit thread | today's, same jobs | game rebuilds it; engine's is a second layer |
| Discovery and connectivity | today's, until the recipe is refused as too complex | needs Q-2: a promise or declarations from the game | needs the same answer as B | stops at the window's edge |
| Edits | today's | today's | today's | split between game and engine |
| Saves: repeatability | engine's (data) | game's promise; engine records the tag and refuses a mismatch | engine's, and a burden on every engine change | game's |
| Saves: versions | recipe is in the save | a changed generator needs a new tag; old saves need the old generator (Q-3) | engine keeps every old generator version | game's |
| Floating chunks (Widdershins 083) | untouched ground is known everywhere | untouched ground can count as grounded by rule; the engine can say "nothing here was edited" without building the chunk | as B | the engine cannot help outside the window |
| Generic engine rule | kept | kept: the engine sees a function and a tag, no content | strained: generation vocabulary is game design | kept, by giving up engine value |

The floating-chunk note for B and C: a support search today cannot tell a gap
from an unread cell (`W/tracker/083-excavation-support-and-pit-deposits.md:7`).
Over a generator the engine can always answer a cell without the chunk being
in memory, and the edit file already knows which columns have changes. If
untouched generated ground rests on the ground below it by construction, a
search can stop the moment it reaches a column nothing has edited. That rule
is Widdershins' to choose in 083; this split only determines whether the
engine can supply the answer it needs.

## The chosen split

**Option B, the owner's idea, with an explicit contract** (D-1). The engine already
owns the hard half (budget, drop, rebuild, edits on disk) and already treats
untouched ground as something to recompute. B replaces only what is
recomputed. The generator, its seed, its content and its memory stay in
Widdershins, where they can change without an engine change. C puts game
design into the engine. D throws away the terrain service. A is the status quo
and cannot reach a big world.

Function plus changes is the system (D-8). The recipe stays in the code,
frozen and unsupported, only so that existing playtests keep running.

Two things from Synarchy should be carried over deliberately, and neither
belongs in the engine: the two-stage shape (a compact foundation, then a pure
function per chunk), and the warning that the foundation, not the chunks, was
the memory problem. The engine's budget covers chunks. Widdershins' foundation
is outside it and needs its own bound.

## Scope

### In scope

- A function source in the pure kernel and the terrain service, as the
  supported kind (D-8).
- Freezing the recipe: its contracts marked frozen and unsupported, its own
  tests deleted by the suite migrations (D-8 as amended), and every other
  terrain test moved onto a function.
- Empty space anywhere in generated ground, and the reveal chain through
  loaded chunks (D-12, D-13).
- Generation as bounded work off the owner thread, and every read, edit,
  snapshot and render input over generated ground.
- The "has anything here been edited?" answer (D-7).

### Out of scope

- The generator itself, its seed, content, foundation pass and memory:
  Widdershins' (D-1). Adopting the engine change is Widdershins' own tracker.
- Saves across runs, and the tag a save will carry: a separate arc (D-3). This
  arc hands the engine no tag.
- A disk cache of generated chunks (D-4), engine generation helpers (D-5),
  generators written in Lua (D-6).
- The player-facing fog of war, cleared only by player-controlled units, and
  with it the reconciliation of D-13 with the vision's determinism
  requirement: a later design.
- Removing the recipe code or `api.terrain.open`, and any new recipe feature
  (D-8). Moving Widdershins' yard onto a function is Widdershins' own tracker.
- The support and falling rules of Widdershins 083.
- Any new or raised cap, bank or budget figure: each comes to the owner under
  the stop rules of D-17, D-18 and D-19.

## Proposals

Not decisions. They are the engineering shape of D-1; the owner is taking them
one at a time. All eight are settled.

- **P-1. One source interface.** Approved 2026-12-06 as amended: see D-8.
- **P-2. The generator states its bounds.** Approved 2026-12-06: see D-9.
- **P-3. One path to generated ground.** Approved 2026-12-06: see D-10.
- **P-4. The engine checks every answer.** Rejected as written on 2026-12-06
  (a checking pass over everything loaded, for mistakes a type can rule out);
  replaced by D-11.
- **P-5. The engine never interprets the tag.** Withdrawn 2026-12-06: the
  owner left the tag out of this arc (D-3 as amended). The saves arc decides
  what a tag is when it has a job.
- **P-6. The open-sky form.** Approved 2026-12-06 as its consequence: see
  D-12. The form itself is D-11's return type.
- **P-7. The chain's own fetches are not loads.** Approved 2026-12-06: see
  D-14.
- **P-8. A chunk's covered air is the unit of knowledge.** Approved 2026-12-06
  as revised: see D-15.

## Decisions

Signed off by the owner on 2026-12-06, in the designer's session, as the
recommendations of Q-1 to Q-7.

### D-1. The game supplies a pure terrain function; the engine calls it

Option B. Widdershins owns the generator, its seed, content, any foundation
pass and its memory. The engine calls the function for the ground something
needs and keeps the budget, drop and rebuild, and the edit file. The game
promises that the function it hands over always gives the same answer for the
same column and that it finishes. What becomes of the recipe is D-8. A, C and D lost
for the reasons under "Options".

### D-2. Untouched generated ground hides no sealed space (superseded by D-13)

Superseded on 2026-12-06: the owner wants the function free to place empty
space (an arch, a natural cave), which this decision excluded. Kept as the
record of what was first chosen.

Generated ground is solid from the bottom up to its surface and open to the
sky above; all its air is known from the start. Hidden rooms and vaults are
placed as authored features over it. Digging reveals and sealing hides exactly
as today. Declared natural caves (Q-2 b) stay possible later and are not in
this arc; working sealed space out from loaded chunks (Q-2 c) is rejected.

### D-3. A save remembers the tag and the edits

Untouched ground costs nothing in a save. A changed generator gets a new tag,
and an old save opens only with its old generator, which the game keeps for as
long as it wants old saves to load. Saves are a separate arc.

Amended by the owner on 2026-12-06: this arc carries no tag at all. Until a
stored edit file outlives its run there is nothing to mismatch, and a tag
would only be a label. The seed lives inside the game's function. The saves
arc adds the tag, and decides what it is, when it defines what a save holds.

### D-4. A dropped chunk is rebuilt, not kept on disk

A disk cache of generated chunks is added only if a measurement of the real
generator shows rebuilds are too slow.

### D-5. The engine ships no generation helpers in this arc

Widdershins writes what it needs. Generic pieces are lifted into the engine
when a second consumer wants them.

### D-6. Only the game's Haskell code supplies a generator

Lua cannot supply a function. Its supported path is to read and edit an arena
its host opened. `api.terrain.open` with a recipe table stays as frozen legacy
(D-8).

### D-7. The engine answers "has anything here been edited?"

Cheaply and whatever is loaded. Whether untouched generated ground counts as
grounded is Widdershins' rule in 083; the owner's answer there is yes. Since
D-13 it is a rule and not a guarantee: a function may make floating rock, and
the rule holds it up until something touches it.

### D-8. Function plus changes is the system; the recipe is frozen legacy

Owner, 2026-12-06, approving P-1 as amended. Supersedes the "two kinds" wording
of the first revision.

- Every reader sees the function's stack for a column with the stored changes
  applied on top. There is one source interface and every read path goes
  through it.
- A test or hand-made arena is a simple function (a flat one, or flat with
  columns the game shapes inside its own function) plus terrain added and
  removed by ordinary edits. A buried cell removed by hand opens a space that
  stays hidden until discovery reaches it (`T:971-973`).
- Layers-and-patches and `api.terrain.open` stay in the code so that existing
  playtests run. They are frozen (no new feature) and unsupported.
- Tests whose subject is the recipe are disabled now: recipe validation and
  limits, the up-front connectivity pass, Lua's recipe-table decoding. Every
  other terrain test moves onto a function for its ground, as its path gains
  function support. (Amended by the owner, 2026-12-10: none was disabled.
  The suite migrations WGS-9, WGS-10 and WGS-11 delete these examples
  instead, each listed in its pull request. The same day the owner narrowed
  "every other test moves": the suites are over-tested, so tend towards
  deleting. An example moves only when it guards behaviour nothing else
  covers over function ground. One that only holds because of the recipe's
  own form, a duplicate, a near-duplicate or a variant that exists for a
  recipe feature is deleted and listed with its reason.)
- No slice uses the recipe as its yardstick. Each proves its outcomes against
  values its tests state.

Rejected: keeping the recipe as a supported second kind; disabling every test
that touches a recipe (most terrain coverage would be gone until rewritten);
waiting until the arc's end to disable; removing `api.terrain.open`.

Consequence: nothing verifies the recipe path after WGS-8 except a playtest
that still uses it.

### D-9. The generator states its bounds and materials at open

Owner, 2026-12-06, approving P-2. With the function the game states the lowest
level where anything varies (everything below is one named solid material),
the highest (everything above is air) and its full material list, at most
4,095. Reads that walk a column or look for a surface stop at the bounds
without calling the function, and an answer outside them is refused. The
bounds limit untouched ground only: edits above and below them work. No
material is added after the open. Horizontal extent is not bounded by this.

### D-10. The function is called in one place only

Owner, 2026-12-06, approving P-3 in these words: the generation function is
only called from the one spot where terrain is generated. That spot is
generation work off the thread that commits edits, one chunk at a time (D-15;
as first approved, a block of whole columns). Loads, reads, edits, snapshots
and the render input take generated ground from what it produced, and one
that finds its chunk missing waits, as it waits today for a page that has not
arrived. How many workers run that one spot is an engineering detail of
WGS-4, not fixed here; a pure function is safe either way. The budget that
pays is D-17. This binds the engine only (D-18).

### D-11. What can be fixed at compile time is; the rest is checked while generating

Owner, 2026-12-06, replacing P-4. The engine runs no checking pass over
generated ground.

- **The return form cannot express a malformed column.** A column is a
  sequence of stretches from the bottom up, each a thickness and either air or
  a material with its shape; air above the last stretch is implied. Disorder
  and overlap cannot be written. (As first approved the form was layers, one
  optional shaped cell, then air; D-13 generalised it so a function can place
  empty space anywhere, and D-15 made the answer one chunk's 32 levels of each
  column instead of the whole column.)
- **Materials are the game's own type.** Widdershins defines its materials as
  a Haskell type and gives the engine one total mapping from it to material
  names. The engine's generator interface is written over that type, so a
  generator naming a material the game did not define does not compile, and
  the declared list is derived from the type. A shape is an engine type
  holding exactly the full block and the 14 slopes.
- **Checked while generating or loading, because they depend on computed
  values:** more than 4,095 materials, once at open; stretches that pass the
  top of the chunk asked for, or solid above the column's stated sky level
  (D-15), one comparison per column as it is packed; a function that throws,
  caught as today. Each fails that open or that load with a typed
  error and never becomes air.
- The Haskell mechanism (a class over a type parameter, a promoted kind or
  another) is WGS-2's to choose; the owner left the specifics to the engine.

Consequences: adding a material to generated ground means changing the game's
type and recompiling. Lua and mods cannot add one (D-6). Edits keep naming
materials as they do today. Rejected: arbitrary stacks with a checking pass;
arbitrary stacks with no check; materials as run-time handles issued at open.

### D-12. Anything under open sky is revealed by default

Owner, 2026-12-06, approving P-6, as amended the same day by D-13. Over a
function source, air with nothing solid above it in its column is open sky:
known to the player from the start, with no up-front pass, no flood and no
call of the chunk function. The engine learns where a column's sky starts from
the generator's sky-level function (D-15). Opening a world costs the same however large it is.
Air that has something above it is covered air, and D-13 says when it is
known. (As first approved, all untouched air was open sky, because the form
then allowed none below the surface.)

### D-13. The function may place empty space; covered air is revealed by a chain through loaded chunks

Owner, 2026-12-06. Supersedes D-2 and reverses, for function arenas, the rule
that loading grants no knowledge (`T:831-834` at `e23421ae`).

- **Any empty space.** The function may return air anywhere in a column:
  under an arch or an overhang, in a cave, around floating rock. Nothing is
  named or declared by the generator.
- **The reveal chain.** Covered air becomes known when touching air connects
  it to known air. The chain runs when a chunk loads and when an edit opens a
  connection. It reveals every connected air cell it can reach through chunks
  that have been loaded, stops at the edge of what has been loaded, and
  carries on when the next chunk loads. A cave with no opening stays hidden
  until a dig breaks into it; then the same chain runs.
- **"Loaded" is any reason** the engine brings a chunk's ground into memory:
  a view, a unit's path read, an edit's look at its neighbours. The owner
  accepts that mechanical incidentals then decide when a cave is revealed.
  (D-14 is the one exception the chain needs in order to stop.)
- **Revealed stays revealed.** What the chain learns is stored with the edits,
  one small record per connected space and never per cell, and survives the
  chunk's unloading. The result depends on which chunks have ever been
  loaded, not on the order they loaded in.
- **Rules may read it, for now.** A unit may be allowed onto a cell only
  because a camera move loaded a chunk that revealed it. That makes simulation
  results depend on what was loaded, which the vision's determinism
  requirement (`docs/vision.md:231-241`) does not allow. The owner accepts
  this for the present mechanics stage: a player-facing fog of war, cleared
  only by player-controlled units, will be designed later and settles it.

Noted 2026-12-19, as the manager relayed it: the owner confirmed that game
rules use the knowledge the simulation's ticks produce only, and that terrain
a camera loads is for display only. That is the direction the later design
named above takes. No slice of this arc changes with this note.

Rejected: no covered air in generated ground (D-2); caves named by the
generator (it rules out raw 3D functions and puts the burden on the game);
revealing only on a camera view; forgetting on unload.

### D-14. A loading chunk is compared only with chunks that already exist

Owner, 2026-12-06, approving P-7 and adding the last two points.

- A connection across the boundary between two chunks is made when the second
  of them loads. The loading chunk is compared only with neighbours that have
  been loaded before; a neighbour never loaded is not fetched.
- If such a neighbour has left memory, the engine fetches its ground again for
  the comparison only. That fetch reveals nothing in it and starts no chain,
  or one load would pull in and reveal every connected cave to its end.
- The chain keeps going through covered air in the chunks that exist,
  underground included.
- A branch of the chain ends where it reaches open air: open sky is already
  known and is never flooded.

D-15 makes the chain active vertically; "never loaded is not fetched" is the
rule for sideways neighbours.

### D-15. The reveal chain works by chunk: active vertically, passive sideways

Owner, 2026-12-06, approving P-8 as revised. **A chunk, everywhere in this
design, is the engine's box of 16 × 16 columns and 32 levels** (`T:1439-1440`,
where the contract calls it a region). It is not a full-height column as in
Synarchy: a column of the world is a stack of chunks, each loaded, dropped and
generated on its own. The owner fixed the word: chunk, never slab. The owner does not
want a whole column generated at once.

- **The unit of knowledge is a pocket:** touching covered air within one chunk,
  worked out from the function's answer for that chunk, with a stable identity.
  Storage is per pocket, never per cell; a chunk with no covered air stores
  nothing. A pocket plays the part a recipe's compiled space plays today, and
  joining and marking spaces known use the discovery model's existing
  bookkeeping (`T:853-916`, `T:1186-1200` at `e23421ae`).
- **Vertically the chain is active.** Where revealed air continues through
  the top or bottom of a chunk, the chain loads the chunk above or below and
  carries on, so a cave is followed to its full height and depth. That stays
  inside one 16 × 16 footprint and the world's stated bounds (D-9). A chunk the
  chain loads counts as loaded.
- **Sideways the chain is passive** (D-14): it joins only to chunks that
  already exist. A deeper cave that connects back only through ground nobody
  has loaded stays hidden until that connection is found.
- **The function answers for a chunk** (amending D-11): it returns each of the
  chunk's 256 columns as stretches within its 32 levels. Chunks of solid rock,
  and caves the chain never reaches, are never generated.
- **The generator states where the sky starts** (amending D-9 and D-12): a
  second, cheap function gives, for a column, the level above which
  everything is air. Air above it is open sky and known by default; air below
  it is covered air. A chunk answer with solid above its column's sky level
  fails that load with a typed error, one comparison per column.

Consequences: the first reveal of a tall cave generates every chunk it passes
through. The sky level is the generator's promise, caught only where a chunk
contradicts it. Rejected: the full-height footprint as the chunk (it needs
whole columns generated).

### D-16. Walling off a space never un-reveals or splits it

Owner, 2026-12-06, answering Q-10. Over a function source a placed block that
cuts an air space in two rebuilds nothing. Both parts of a known space stay
known. A hidden space cut in two still counts as one, so digging into one
half reveals both. Placing a block costs the same wherever it goes. Whether
the player needs an opening to see what is going on belongs to the later
fog-of-war design. Rejected: tracing the two halves exactly, whose cost
follows the size of the space.

### D-17. New chunks use the existing budgets; when they are full, old chunks go

Owner, 2026-12-06, answering Q-8. A generated chunk is charged to the staging
budget while it is generated and waiting, and to the resident budget once it
is loaded, at today's figures. There is no generation budget and no figure
rises. When the budget is exceeded, old chunks are dropped, as loading behaves
today. Stop rule kept from Q-8: if WGS-4 measures that the existing figures
cannot hold what a single request needs, it stops and brings the measured
figure to the owner; it raises nothing itself.

### D-18. A copy of chunks carries their generated ground

Owner, 2026-12-06, answering Q-9. A regional copy over a function arena holds
the generated ground of its chunks, shared with what is already loaded and
never duplicated, so its readers call no function. The reason is cost, not
correctness: a reader calling the pure function would get the right ground,
but would generate again what the engine already holds, pay for it on its own
thread, and need a cache of its own outside every budget. The most a copied
chunk may hold rises above today's 66,832 bytes (`R:449`) so that the copies'
budget counts that ground when the cache drops a chunk a copy still holds.
Stop rule: WGS-6 measures the larger maximum and what it does to the 16 MiB
budget, and brings the figures to the owner before it is filed.

Answered by the owner, 2026-12-19. The copies' budget stays 16 MiB. The most
a copied region of a function arena may hold is today's 66,832 bytes, its
chunk at most 18,008, and the bytes of the objects that hold the chunk in
the copy, which the pull request of WGS-6 reports exactly. The largest single
copy of a function arena an empty budget admits is then 158 regions, against
201 for a recipe arena, whose figures do not move. That holds for any holding
cost up to 245 bytes a region; past 245 the work stops and the figure comes
back to the owner. Rejected: raising the budget by about 3.6 MB, taken from
staging, to keep 201.

D-10 restricts the engine only. Widdershins owns its function and may call it
anywhere in its own code: a world map, a preview, an estimate over ground that
is not loaded.

### D-19. The reveal records keep today's figures

Owner, 2026-12-06, answering Q-11. The records of revealed space stay inside
the arena's existing allowance and the discovery model's existing limit; no
figure rises now. At a limit the arena reports it as it reports a full edit
file and revealing pauses; nothing known is forgotten. If measurement shows
ordinary play needs more, more is reserved then, by the owner: WGS-24
measures the bytes per revealed chunk and brings the figure.

Amended by the owner, 2026-12-12. One figure of the store's page format
rises: the longest value a page holds goes from 64 to 72 bytes. The link
record of WGS-15 can name both a parent and the next of its ring, two names of
32 bytes each and a tag, which no encoding fits into 64. Values write names
unpadded; keys are unchanged; the file is session-only, so nothing migrates.
WGS-24 measures every store figure that follows from the limit and stops for
the owner if any other stated bound would have to rise. Rejected: a second
entry for a ring's next, which moves the store's figures for one unit of
discovery work; changing the records of WGS-15.

A reveal that outruns the memory budget is not designed in this arc. The
owner expects it only from a world built with huge underground spaces. The owner's
direction for when it happens: wrap around, dropping first the chunks the
chain itself generated, farthest from the surface under the camera first,
and keeping what was revealed. Until then D-17 applies to the chunks the chain
loads as to any other.

### D-20. A held chunk is charged at its packed size; a pin never keeps one

Owner, 2026-12-10, on D-17's stop rule, which fired while WGS-4 was processed.
Worked out from the code, a chunk in the form WGS-2 built is about 16,500
bytes for solid rock and about 461,000 at worst. The largest read names 257
chunks, each reserved at the worst case: about 304 MB of the 256 MiB resident
bank and 181 MB of the 112 MiB of staging the model has. The owner chose:

- **Chunks are packed compactly** (WGS-16): at most 20,480 bytes each.
- **A held chunk is charged to the resident bank at its packed bytes.** A
  chunk being generated or waiting is charged to staging at the most a chunk
  can be.
- **A pinned snapshot keeps the detail it copied, never the chunk.**
- **No bank, cap or limit moves.** The resident bank's required minimum
  becomes at most 267,211,008 of 268,435,456 bytes, and staging's at most
  67,724,256 of 117,440,512.

D-17 stands as written, its stop rule included. Rejected: a chunk that stays
with its loaded region even when pinned (the resident bank rises by at least
3 MiB, or the hold cap goes from 256 regions to 248); keeping WGS-2's form
(resident to at least 363 MiB and staging to at least 189 MiB, or the largest
column read drops from 8,192 levels to about 5,150); a cap on what a generator
may answer for a chunk.

### D-21. Two generation workers by default

Owner, 2026-12-10, settling the count D-10 left to WGS-4. The terrain service
runs two generation workers by default; the count is configurable and at
least one. A chunk call that never returns holds its worker, so two is the
least under which other loading keeps moving. Rejected: four by default (a
view's chunks arrive faster, and four game calls may run at once); a count
tied to the machine's cores.

### D-22. A view pays for every job it creates or shares

Owner, 2026-12-10, after five review rounds of WGS-17 each found a place
where camera work could leave explicit work short. The residency model
decided once, when a job was created, whether it was camera work, by who
created it. A view that shared a job an explicit request created was charged
nothing, so when that request left, the view alone kept the job and explicit
work could be short of its reserve until the job ended. Now a job is camera
work from the camera admission that creates it or comes to share it, until it
ends, and the camera share counts it from then. Nothing but a camera
admission can raise what the camera is charged. This applies to every job,
in an arena of any source.

- What the player may see: when the camera moves over ground something else
  is already loading and the camera's share is full, that patch of the view
  appears when room frees or the load ends, where before it shared the load
  at no charge.
- WGS-17 carries the rule, and in it a view asks for no chunk. Views get
  their chunks in WGS-22, which WGS-18 depends on.
- No figure, bank or limit moves. The minimum budgets keep the camera
  region's chunk figure (D-17, D-20).
- Not covered: detail that explicit work leaves in a region a camera job is
  in is counted only when a camera admission is planned, and cannot be taken
  until the job ends. That is today's model without chunks; it is #878, and
  WGS-17 and WGS-22 leave it as it is. The owner chose (2026-12-10) to count
  it there: a region a camera job is in counts at its stored maximum in
  every state, as a held region does. #878 lands after WGS-17 and WGS-22 and
  replaces the check they keep; a held chunk a camera job asked for and
  keeps joins that count, and a region's record is reserved once.
- Rejected: the rule with the views' chunks kept in WGS-17 (one larger
  slice); narrowing WGS-17 with no new rule (the gap stays).

### D-23. A chunk's pockets are made for one piece of work; at most two analysed chunks

Owner, 2026-12-12, on a gap the draft of WGS-13 found. The reveal chain reads
a chunk through its pockets of covered air. They are a heap value far larger
than the packed chunk: by an estimate from the types, not measured, about 3 MB
at worst against 18,008 packed bytes. Working them out calls the sky-level
function, so it belongs on a generation worker (D-10). D-20 charges a held
chunk at its packed bytes, so pockets cannot be kept with every held chunk.
The owner chose:

- **Pockets are made for one piece of work at a time**, on a generation
  worker, and dropped when that work ends.
- **At most two analysed chunks exist in the service at any time**, whatever
  the number of arenas. One unit of discovery work needs at most two.
- **Their memory is reserved from the staging bank at construction:** twice
  what one takes, about 6 MB by the estimate. WGS-13 measures the figure and
  states it in its pull request.
- **No bank, cap or limit moves.** Staging's required minimum rises by the
  reservation. By D-20's figures about 32 MB of staging is free in the default
  configuration, after the 16 MiB carved for snapshot backing. If the measured
  reservation does not fit, the work stops and the figure goes to the owner.

The chains of several arenas and knowledge reads take turns at the two; work
that waits stays owed (D-19). Rejected: keeping pockets with every held chunk
(the chunk figure would rise from 18,008 bytes to about 3 MB, and the largest
read's 257 chunks would fit no bank); a compact form of the pockets in the
kernel (it reopens WGS-12, WGS-14 and WGS-24).

Amended by the owner, 2026-12-17, on the question WGS-26's draft brought. One
evaluation of a knowledge read can need four analysed chunks: the tile's own
and those across three faces of a cell at a chunk's corner. The owner chose:
the one knowledge read in hand holds at most four analysed chunks of its own,
made one at a time, beside the chain's two, so knowledge reads and the chain
never wait for each other's. 16 MiB more is reserved from staging for them at
construction, 32 MiB in all. No bank, cap or limit moves: the default
configuration keeps 16,799,600 bytes of staging above the model's minimum.
WGS-26 measured the reads' worst case (PR #921): about 15.4 MB, which fits.
That is four analysed chunks (10,393,024 bytes together, measured), the
further face openings each of the four can keep (at most about 383 KB a
chunk, #908's bound), about 3.42 MB of working memory and one packed chunk
(18,008). The 14.2 MB written here before the measurement counted the face
openings once. This replaces "knowledge reads take turns at the two" above. Rejected: the same four at 8 MiB each (it fits
default staging with 22,384 bytes above the model's minimum, which is no
headroom; 24 MiB would leave 8,410,992); sharing the chain's two by turns (the
kernel's query answered a neighbour at a time, and knowledge reads and the
chain waiting for each other).

Amended by the owner, 2026-12-19, on the question WGS-6's draft brought. What
is known of a copied region needs the pockets of its own chunk and of the
chunks across its faces. The owner chose: a regional copy's build takes the
request in hand, as a knowledge read and an edit do, and holds its four
analysed chunks for one region at a time, giving them up between regions. No
analysed chunk, count or reservation is added and no figure moves. Given up:
while one region of a copy is worked out, a dig or a knowledge read that
needs chunks waits for that region, and a copy waits its turn behind them
the same way. Rejected: four analysed chunks of a copy's own (16 MiB more
from staging, which leaves 22,384 bytes above the model's minimum); seven of
its own, a region and its six neighbours at once (about 18.2 MB, more than
staging has spare).

### D-24. One piece of reveal-chain work in hand in the whole service

Owner, 2026-12-12. WGS-13's pull request (#908) ran eight review rounds, and
each found one more place where the chain waited on something it held, slept
through its wake or kept a record nothing paid for. The owner stopped the
patches and had the chain's waiting designed again, then chose:

- **One piece of chain work is in hand in the whole service**, whatever the
  number of arenas, and the arenas take turns. A piece is the staging of one
  chunk or one batch.
- **At most three chain asks exist in the service**: the piece in hand holds
  one wanted chunk and the two a plan named. D-23's two analysed chunks are
  that piece's, so they need no turn of their own.

No figure, charge or budget moves. Given up: two arenas' chains no longer
work at the same moment. The rest of the waiting model is the design's and
is carried by WGS-13.

## Open questions

### Q-1. Who makes the untouched ground?

- **A.** The game, ahead of time, as a finished list. Cannot reach a big world.
- **B.** The game, as a function the engine calls when it needs ground.
- **C.** The engine, from parameters the game supplies.
- **D.** The game, and it also stores and streams chunks itself.

Resolved by D-1: **B.**

### Q-2. Can untouched generated ground hide sealed caves?

Today a sealed cave in the recipe stays hidden until the player digs into it.
The engine can promise that only because it reads the whole recipe at open. It
cannot do that with a function.

- **(a) No hidden spaces in untouched ground.** Generated ground is solid from
  the bottom up to its surface and open to the sky above; all its air is known
  from the start. Hidden rooms, ruins and vaults still exist, placed as
  authored features on top of the generated ground, as Synarchy stamped its
  locations. The engine can check the promise chunk by chunk. Digging still
  reveals and seals space exactly as now.
- **(b) The game declares its caves.** The generator also tells the engine
  which cave system each pocket of air belongs to and whether it reaches the
  surface. Natural hidden caves work, the generator gets much harder to write,
  and the engine has to trust the labels.
- **(c) Work it out from loaded chunks.** Rejected: what the player knows
  would depend on which chunks happened to be loaded.

Reopened by the owner and resolved by D-13: **(c)**, which this document first
rejected. Before that, resolved by D-2: **(a) now**, with (b) left possible later. It is the
difference between a world with surface terrain plus placed underground sites,
and a world with natural cave networks to break into. Overhangs and open cave
mouths are a generator question for later; (a) as worded excludes them.

### Q-3. What should a saved game remember about the generator?

The engine has no saves across runs yet. Whenever they arrive:

- **(a) The save keeps the tag and the edits.** Untouched ground costs nothing
  in the save. If the generator changes, it gets a new tag, and an old save
  opens only with the old generator, which Widdershins keeps for as long as it
  wants old saves to load.
- **(b) The save keeps every chunk the player has seen.** Old saves survive
  generator changes, the save grows with exploration, and ground first visited
  after an update is made by the new generator, so seams appear at the edge of
  what was explored.

Resolved by D-3: **(a)**, and saves themselves stay a separate arc.

### Q-4. Rebuild a dropped chunk every time, or keep generated chunks on disk?

- **(a) Rebuild.** Nothing extra on disk; returning to a place costs
  generation time again.
- **(b) Keep a disk cache of generated chunks.** Faster returns, more disk, and
  a second copy that can disagree with the generator.

Resolved by D-4: **(a)**. Synarchy designed (b), then withdrew it for want of
a measurement.

### Q-5. Should the engine offer generation helpers?

Seeded noise and random streams are generic, and the vision already asks for
owned seeded streams. The engine could ship them as an optional library that a
game's function uses.

Resolved by D-5: **not in this arc.** This is not option C: the function stays
the game's.

### Q-6. Who may write a generator?

- **(a) The game's Haskell code only.** Lua and mods keep recipe tables.
- **(b) Lua too.** A Lua function cannot be called from the terrain threads
  and cannot be trusted to repeat itself, so this needs its own design.

Resolved by D-6: **(a)**.

### Q-7. Does untouched generated ground count as grounded?

For Widdershins 083, and decided there. Recorded here because a yes asks the
engine for one new answer: "has anything in this area been edited?", cheap and
independent of what is loaded. Under Q-2 (a) the rule is sound by
construction.

Resolved by D-7: **yes**, and the engine answer is WGS-1.

### Q-8. Which bank pays for generated blocks, and does any figure rise?

It affects WGS-4. Generated chunks waiting to be used need memory that is
charged somewhere. No new or raised figure is approved.

- **(a)** Charge the existing banks (staging while a chunk is generated,
  resident once it is loaded) at today's figures.
- **(b)** A new bank or a raised figure for generation.

Resolved by D-17: **(a)**.

### Q-9. Does a regional copy carry the generated ground it covers?

It affects WGS-6. A regional snapshot today holds the edits
of its chunks and shares the recipe, and its reader looks cells up in the
recipe. Over a generator that reader would call the game's function on its own
thread.

- **(a)** The copy carries the generated stacks of its chunks, so no reader
  calls the function (D-10). The most a copied chunk may hold rises above
  today's 66,832 bytes (`R:449`).
- **(b)** Readers call the function themselves.

Resolved by D-18: **(a)**.

### Q-10. What happens to knowledge when the player walls off part of a space?

It affects WGS-3. Today a block
placed so that it may cut a space in two makes the engine rebuild that space
from the recipe's regular boxes, at a cost that can span the arena
(`T:1155-1159` at `e23421ae`). Generated ground has no such boxes.

- **(a) Revealed stays revealed, and a hidden space cut in two stays one
  space.** Walling off part of a known cave leaves both parts known. Walling
  a hidden cave in two and then digging into one half reveals both halves.
  Nothing is rebuilt.
- **(b) Work the two halves out exactly.** Accurate, and its cost follows the
  size of the space across every chunk it reaches.

Resolved by D-16: **(a)**.

### Q-11. How much may the records of revealed space grow?

It affects WGS-13. Under D-13 the edit file gains a small
record for each pocket of covered air in each chunk ever loaded, so it grows
with exploration, inside the arena's allowance (1 GiB by default) and the
discovery model's retained limit (48 MiB by default, `T:1339-1347` at
`e23421ae`). No figure is approved or raised.

Resolved by D-19: keep today's figures.

## Verification strategy

Arc-level signals; issue acceptance is written during processing.

- Each slice states the ground its test function makes and asserts the cell,
  column, surface, snapshot and knowledge answers against values the test
  states. The recipe is no yardstick (D-8).
- The reveal chain: knowledge after loading a set of chunks is the same in
  every load order, never reaches past loaded chunks, and survives eviction.
  Tests state which chunks they load; none asserts when or in what order the
  chain did its work.
- Drop and rebuild: a chunk dropped and rebuilt reads the same, edits included,
  over a generator whose calls are counted to show untouched ground was
  regenerated and never stored.
- A generator naming an undefined material or shape fails to compile, shown by
  the external-client harness. Solid above the stated sky level, and a
  function that throws, fail that load with a typed error and leave the arena
  readable.
  No test asserts a checking pass, because none exists (D-11).
- The recipe path keeps compiling and is changed by no slice. Nothing verifies
  it after WGS-8 (D-8).
- Pure parts in `hetoimasia-terrain`'s suite, service parts in
  `terrain-runtime`'s; test functions are small labelled fixtures beside their
  suite, never game content. Tests assert outcomes; generation time is
  reported, never asserted.
- No test is disabled. An example whose subject is the recipe is deleted by
  the suite migration of its package and listed in that pull request with its
  reason (D-8 as amended). Of the others, a migration moves only an example
  that guards behaviour nothing else covers over function ground, and deletes
  the rest, each listed with its reason. The validation catalog and the
  quruntul adapter stay in step with the examples that remain.
- Each slice updates the contract it changes (`T`, `R`, the Lua and render
  READMEs) and lands it with `docs-push`. No save format, migration or
  persisted compatibility is involved: the edit file is session-only.

## Delivery plan

Order: WGS-1 can land at any time, and WGS-8 as soon as #836 has merged (see
below). WGS-2, WGS-12, WGS-3, WGS-14, WGS-15, WGS-16, WGS-17, WGS-23, WGS-4,
WGS-22, WGS-18, WGS-24, WGS-25, WGS-13, WGS-26, WGS-33, WGS-5 and WGS-34 are the critical path, in order; WGS-16,
WGS-17, WGS-23, WGS-4, WGS-22 and WGS-18 need neither WGS-14 nor WGS-15 and
can run beside them, WGS-23 can run beside WGS-17, WGS-22 can run beside
WGS-4, and WGS-25 can run beside WGS-24. WGS-32 needs WGS-17 and WGS-25 only
and can run beside WGS-26 and WGS-33; WGS-5 waits for it. Each suite
migration (WGS-9, WGS-19 to WGS-21 and WGS-28 to WGS-31, WGS-10 and WGS-35
to WGS-41, WGS-11)
follows the slices that give its package function support; WGS-19, WGS-20,
WGS-28 to WGS-31 and WGS-21 follow WGS-9 in that order, and WGS-35 to WGS-39
follow WGS-10 in that order; WGS-40 waits for WGS-6, because a function arena
refuses a regional snapshot until then, and WGS-41 is last. WGS-27 needs WGS-2
only and can run beside the critical path; WGS-5 and WGS-20 wait for it. WGS-7 follows WGS-34.
WGS-6 follows WGS-42 and WGS-7 (WGS-43 needed no
issue), and WGS-11 follows WGS-6, WGS-7 and WGS-8; WGS-44 follows WGS-42; WGS-45 is filed only if a
measured build of WGS-6 shows the need. Every intermediate state is coherent: until WGS-13
no load reveals covered air, which stays unknown, until WGS-26 a knowledge
read of a function arena is refused, until WGS-5 a removal or a narrowing
of a function arena is refused with a typed error, and until WGS-34 a
replacement. Slice identifiers are stable;
WGS-8 to WGS-11 were added by D-8, WGS-12 and WGS-13 by D-13, WGS-14 by the
split of WGS-3, WGS-15 by the split of WGS-14, WGS-16, WGS-17 and WGS-18
by the splits of WGS-4, WGS-19, WGS-20 and WGS-21 by the split of WGS-9, and
WGS-22 by D-22, WGS-23 by the first review of WGS-4, WGS-24 and WGS-25 by
the split of WGS-13, and WGS-26 by the first review of WGS-13, and WGS-27 to WGS-31 by the split
of WGS-20, and WGS-32, WGS-33 and WGS-34 by the splits of WGS-5, and WGS-35 to
WGS-41 by the split of WGS-10, and WGS-42 to WGS-45 by the split of WGS-6,
and all sit in
work order, not numeric order.

Interaction with the shape retirement in flight (#837, then #838, then #836),
for the manager's ordering:

- **#837** (corner point and ray queries) touches geometry only. No
  interaction.
- **#836** (remove the side shapes) changes recipe validation, cells,
  replacements and Lua's recipe decoding, and its acceptance rests on the
  recipe's own tests. WGS-8 disables exactly those tests, so WGS-8 lands
  after #836 merges; before it, #836 would be changing code nothing checks.
  #836 is a removal approved before the freeze, not a new recipe feature.
- **WGS-2** edits the same cell and source modules as #836 and assumes corner
  shapes only. It is cleanest after #836; before it, the two conflict in text,
  not in meaning.
- **#838** (draw corner shapes) rewrites `terrain-render-2d`'s catalog and
  examples. WGS-44 (split from WGS-6) moves those examples onto function
  ground and comes after it.
- **WGS-9, WGS-10, WGS-11** rewrite fixtures #836 also rewrites (side shapes
  out of every fixture). They come after #836.
- **WGS-1** touches none of these paths and can run beside the retirement.

### WGS-8. Freeze the recipe and disable its own tests

> Filed as #845 and closed as documentation only (owner decision, 2026-12-06,
> after three review rounds of PR #847, closed unmerged): no example is
> disabled. The recipe is frozen in its contracts alone (`9b332ae6`), and its
> own examples keep running until the suite migrations (WGS-9, WGS-10, WGS-11)
> move or replace them. D-8's "disabled now" did not happen. The owner
> settled what those three slices do on 2026-12-10, amending D-8: an example
> whose subject is the recipe (recipe validation and limits, the up-front
> connectivity pass, Lua's recipe-table decoding) is deleted in the slice
> that migrates its suite and listed in that pull request; every other
> example moves onto a function, or, as the owner narrowed it the same day,
> is deleted when something else already covers it (see D-8).

- **Outcome:** the recipe is marked frozen and unsupported, and no enabled test
  has it as its subject.
- **Scope:** disable the examples whose subject is recipe validation and
  limits, the up-front connectivity pass and Lua's recipe-table decoding; mark
  "Layered source", "Source connectivity" and `api.terrain.open` frozen legacy
  in their contracts; keep the catalog, the planner and the quruntul adapter
  in step. No recipe code changes.
- **Phase:** 1
- **Depends on:** `none` in this arc; lands after #836 merges
- **Ordering:** `can land first`
- **Relevant decisions:** D-8
- **Acceptance signals:** the listed examples are reported disabled with D-8
  as the reason, not as passing; every other terrain example still runs and
  passes on its recipe fixture; the contracts say frozen and unsupported; the
  recipe modules and the Lua open are byte-for-byte unchanged.
- **Out of scope:** moving any fixture; removing code.
- **Open questions:** `None`

### WGS-1. Answer "has anything here been edited?" from the edit file

- **Outcome:** a game asks whether any cell of a set of chunks or columns has a
  stored change and gets an answer that does not depend on what is loaded.
- **Scope:** one read of the terrain service over the committed edit file,
  whatever the arena's source; bounded like a regional copy's request.
- **Phase:** 1
- **Depends on:** `none`
- **Ordering:** `can land first`
- **Relevant decisions:** D-7
- **Acceptance signals:** untouched chunks answer no, resident or evicted; a
  chunk answers yes after a removal, a narrowing and a replacement, and no
  again once every changed cell is restored to its source cell; the answer
  loads no chunk and discovers nothing.
- **Out of scope:** any support, grounding or falling rule; the generator.
- **Open questions:** `None`

### WGS-2. Add the generated source kind to the pure terrain kernel

> Filed as #846. The kernel stays pure and catches nothing: packing a chunk
> forces the function's whole answer, so a throw surfaces at the packing, and
> the typed error for a throwing function is WGS-4's (manager sign-off,
> 2026-12-06).
>
> Merged as PR #848 (`e0cc3ab3`): `Hetoimasia.Terrain.Generated`
> (`withGenerated`, `packChunk`, `holding`). A source carries a brand of its
> own, so one source's chunk cannot be read by another. Owner decision on #846
> (2026-12-06): the list form of the highest-occupied read takes a column's
> runs highest first.

- **Outcome:** the pure kernel has the function source: the game's material
  type, stated bounds, a sky-level function and a function from a chunk to its
  columns in D-11's return form, behind the one source interface.
- **Scope:** the source interface (D-8), the stated bounds (D-9), the return
  form and the material and shape types (D-11), the chunk as the unit asked for
  and the sky level (D-15), and cell, column, surface and materialize answers
  from generated chunks plus changes.
- **Phase:** 2
- **Depends on:** `none`
- **Ordering:** `critical path`
- **Relevant decisions:** D-1, D-8, D-9, D-11, D-13, D-15
- **Acceptance signals:** over a flat function, one with shaped columns and
  one with an arch, a buried pocket and floating rock, cell, column-run and
  highest-occupied answers equal the values the test states, with and without
  changes; a client outside the package whose generator names a material its
  type lacks, or a shape the engine's type lacks, does not compile (the
  external-client harness shows it); a material type of more
  than 4,095 values is refused when the source is made; stretches past the
  top of the chunk asked for, solid above a column's stated sky level and a
  function that throws are typed failures naming the column; a surface read
  starts at the sky level, stays inside the stated bounds and asks for no chunk
  it does not read; a column read over many chunks asks only for the chunks its
  range meets; no pass over a generated chunk exists beyond packing it.
- **Out of scope:** connectivity, discovery, the service, any thread; moving
  existing suites (WGS-9).
- **Open questions:** `None`

### WGS-12. Find a chunk's pockets of covered air

> Filed as #850. Open sky is by level (D-15): every cell below its column's
> sky level is covered, so a surface slope cell's empty space, and air under a
> loosely stated sky level, are pockets that touch the sky; what their records
> cost is D-19's to stop on. The design's "structural counts" are written as
> outcomes on the answer's form, not as an asserted step count (manager
> sign-off, 2026-12-06).

- **Outcome:** for one chunk of generated ground the pure kernel says which
  air is open sky, which covered air cells touch each other as pockets with
  stable identities, and where each pocket opens onto the chunk's six faces
  and onto the open sky.
- **Scope:** open sky and covered air from the sky level (D-12, D-15); pockets
  by the existing exact openings between neighbouring cells, worked by
  stretches and never by cell; a pocket's identity from the function alone;
  bounded work for a chunk.
- **Phase:** 2
- **Depends on:** WGS-2
- **Ordering:** `critical path`
- **Relevant decisions:** D-12, D-13, D-15
- **Acceptance signals:** for an arch, an overhang, a sealed cave, a cave with
  a mouth, two caves that touch only along an edge (not one pocket), floating
  rock and slope cells under a ceiling, the pockets, their sky contact and
  their face openings equal the values the test states; a pocket's identity
  is the same every time its chunk is generated; a chunk of solid rock or of
  open sky has no pocket; structural counts show the work follows the chunk's
  stretches, not its cells.
- **Out of scope:** joining across chunks; knowledge; edits.
- **Open questions:** `None`

### WGS-3. Give a generated source its connectivity and discovery

> Filed as #852, narrowed. As first written this slice did not fit one pull
> request: it asked the discovery model to run every existing operation over
> function ground and also to gain a new one, the chunk step. The split
> (manager sign-off, 2026-12-06): this slice is the existing model over
> function ground, the chunk step is WGS-14, and regional knowledge planned by
> runs moves to WGS-6, its only consumer. Two choices were signed off with it.
> A pocket with no record is known exactly when it touches open sky, as a
> recipe's space with no record is known exactly when it is exterior, so
> surface slopes and air under a loosely stated sky level cost no record. Open
> sky is never joined: a space that connects to it is marked known.

- **Outcome:** the pure discovery model runs over a function source: open sky
  known from the start, a pocket as a space, and edits joining and extending
  spaces as over a recipe.
- **Scope:** an environment over a function source, made without calling it;
  ground supplied by the caller, an operation naming the chunk it lacks; a
  pocket as a space of the model beside its existing ones (D-15); removal,
  narrowing, replacement and discovery batches over generated ground, a
  replacement never rebuilding (D-16); `queryCell` and `presentation`; the
  records a store keeps and the store's codec for a pocket's name.
- **Phase:** 2
- **Depends on:** WGS-2, WGS-12
- **Ordering:** `critical path`
- **Relevant decisions:** D-12, D-13, D-15, D-16
- **Acceptance signals:** open sky is known with no step taken; a pocket that
  touches open sky is known and costs no record; a block that cuts a known
  space leaves both parts known and one that cuts a hidden space leaves it one
  space, with no rebuild; a sealed cave stays unknown and becomes known when a
  dig joins it; a buried cell removed by hand stays unknown until a dig
  reaches it; an operation that lacks ground names the chunk and stages
  nothing; knowledge rebuilt from the records alone equals the knowledge that
  wrote them; no figure of the model moves.
- **Out of scope:** the chunk step (WGS-14); regional knowledge planned by
  runs (WGS-6); the service; any change to recipe connectivity; moving
  existing suites (WGS-9).
- **Open questions:** `None`; D-16 settles what a sealing replacement does.

### WGS-14. Process a chunk: join its pockets across faces and follow revealed air up and down

> Filed as #857, narrowed. Added by the split of WGS-3, and split again
> (manager sign-off, 2026-12-07): this slice is the chunk step, and asking on
> behalf of space that was hidden when its chunk was processed is WGS-15.
> Signed off with it:
>
> - A chunk is recorded as processed only when it has a pocket with an opening
>   on a face, or known air asked for it. A chunk of solid rock under a shaft's
>   floor stores one record; a chunk with no opening that nothing asked for
>   stores nothing and may be asked for once more. This is the reading of
>   D-15's "a chunk with no covered air stores nothing".
> - The step never joins known space: where one side of a connection is known
>   the other is marked known, and where both are known nothing is written, so
>   surface slopes that meet across chunk faces cost no record.
> - Untouched ground alone decides which pockets connect (D-16).
> - The step is an obligation in the model's existing queue, one pair of
>   pockets per structural update. Wanted chunks are records.
> - The store's encoding of the new records stays with WGS-13.

- **Outcome:** the pure discovery model processes one chunk of a function
  source: its pockets join the pockets of chunks processed before, and a
  pocket that is known when its chunk is processed asks for the chunk above or
  below that its air continues into.
- **Scope:** the step that processes one chunk, comparing each face it shares
  with a chunk processed before (D-14) and joining the pockets that connect;
  the record of a processed chunk and of a wanted one; the chunk's obligation
  in the existing queue; knowledge that depends on which chunks were processed
  and never on their order.
- **Phase:** 2
- **Depends on:** WGS-3
- **Ordering:** `critical path`
- **Relevant decisions:** D-13, D-14, D-15, D-16, D-19
- **Acceptance signals:** a cave with a mouth is unknown until the chunks
  holding the mouth and the cave are processed, then known sideways as far as
  processed chunks reach and no further; a revealed shaft asks for each chunk
  below it down to its floor and for none beside it; a deeper cave joined to a
  known one only through a chunk never processed stays unknown until that
  chunk is processed; a hidden pocket asks for no chunk; processing the same
  chunks in any order gives equal knowledge; a sealed cave stays unknown
  through any processing; knowledge rebuilt from the records alone equals the
  knowledge that wrote them; processing a chunk with no opening on a face,
  which nothing asked for, writes no record; the report states the measured
  records and work for a chunk of irregular ground.
- **Out of scope:** asking on behalf of space that becomes known later
  (WGS-15); the service and its loads, and the store's encoding (WGS-13);
  regional knowledge (WGS-6); edits (WGS-3).
- **Open questions:** `None`. The measured cost is the arc's known risk:
  today's model compresses its answers by leaning on the recipe's regularity
  (`T:1231-1240`). If a chunk of irregular ground does not fit the model's
  existing figures, the slice stops and brings the figure to the owner.

### WGS-15. Let hidden space that becomes known ask for the chunks above and below it

> Added by the split of WGS-14 (manager sign-off, 2026-12-07), which also
> signed off this direction. A hidden pocket that opens up or down into a
> chunk not yet processed keeps a flag in its link record. Every link record
> of a hidden class over function ground names the next member of its class,
> a ring through each hidden class; joining two hidden classes swaps the two roots' pointers
> in the two records a join already writes. When a class becomes known, by a
> chunk step or by a dig, its ring goes onto a list of members owed a visit,
> headed by the obligation whose step made it known; batches visit them, and
> a flagged pocket whose chunk across is still unprocessed makes that chunk
> wanted.
> Rejected: sweeping every flag after each reveal (the cost follows the whole
> arena); a list of open ends with head and tail in each root (one more record
> per join, which moves a figure); walking the revealed space chunk by chunk
> (it generates again every chunk the space crosses).
>
> Readings signed off with the draft and its amendments (manager,
> 2026-12-07). The list is headed by an obligation and not by the header: the
> header is measured at 113 bytes of its 128 and no member's name fits the
> rest, and every step that makes a class known already writes one obligation
> record. That obligation stays in the queue until its list is empty, and is
> retired when the list is empty and its own work is finished. A visit, of one
> or two updates, clears the member's flag and its next name, so a
> link record over function ground has three states: in a hidden class's
> ring; in a known class and owed; in a known class and settled, which is
> today's record. A record of a hidden class carries the extra name, the
> next member of its ring; a record of a known class carries one only while
> it is owed a visit, where it names the next owed record. A
> hidden pocket that opens up or down onto an unprocessed chunk gains a link
> record where it had none, about 160 accounted bytes. Order, for histories
> in which each edit's obligations drain before the next edit: a chunk never
> processed is wanted in every order or in none; a chunk processed earlier
> that stored nothing may be asked for once more; processing the wanted chunks
> until none is left ends the same in every order.
>
> As built (#862): the ring and the asks live in the link record
> (`RecLink`), and an obligation that holds a list is `RecOwed`, whose own
> part is today's edit or chunk work or finished. Accounted entries at the
> largest node kind: a hidden child link 160 before and 208 after, the link a
> settled hidden pocket gains 152, an owed obligation 152 (an edit's) or 160
> (a chunk's). The store refuses both forms until WGS-13 encodes them.

- **Outcome:** when hidden space becomes known after its chunks were
  processed, the model asks for every chunk above or below that the space
  continues into, so whether a chunk never processed is wanted depends on
  which chunks were processed and never on their order.
- **Scope:** the flag on a hidden pocket that opens up or down; the ring
  through each hidden class and its upkeep by joins; the lists of members owed
  a visit, each headed by an obligation, and the batches that work them; reveals by a chunk step and by an
  edit's discovery alike; replay of all three.
- **Phase:** 2
- **Depends on:** WGS-14
- **Ordering:** `critical path`
- **Relevant decisions:** D-13, D-15, D-19
- **Acceptance signals:** a hidden cave that opens down, processed before the
  chunk that makes it known, asks for the chunk below once it is known; a dig
  into a hidden cave asks for the chunks its pockets open into, above and
  below; processing the same chunks in any order ends with the same chunks
  wanted and, once each wanted chunk is processed in turn, the same knowledge;
  a join writes the records it writes today; each link record is visited at
  most once; no chunk is read to find the pockets that ask; knowledge and
  remaining work rebuilt from the records alone equal those that wrote them.
- **Out of scope:** the service (WGS-13); the store's encoding (WGS-13).
- **Open questions:** `None`. A link record of a hidden class over function
  ground grows by one name, 40 or 48 accounted bytes. #862 reports that growth
  against D-19;
  no figure moves, and if WGS-13's measurement of bytes per revealed chunk
  shows ordinary play needs more, the figure goes to the owner.

### WGS-9. Keep the read, change and resident-detail examples that matter on function ground

> Filed as #875. Processing found the kernel's suite too large for one
> reviewable pull request (about 19,800 lines in 40 modules) and split it:
> this slice takes the read side, WGS-19 to WGS-21 the discovery and
> connectivity modules. It follows the owner's rule of 2026-12-10 (D-8 as
> amended). The owner also chose (2026-12-10) to delete the growth module
> whole, its allocation comparisons included, over keeping a measurement.
> Owner decision, 2026-12-11, after the pull request's translations of
> recipe ground kept failing review: this slice moves no example. It
> deletes, and WGS-20 takes the moves.

- **Outcome:** the examples of `hetoimasia-terrain`'s read, retained-change
  and resident-detail modules whose subject is the recipe, or that only
  repeat another, are gone, with the growth module; every other example
  stays as it is, on its recipe, for WGS-19 and WGS-20.
- **Scope:** the modules of queries and removals, tagged replacements, exact
  replacement cells, the packed overlay, resident detail, residency over the
  data layer, corner cells and the one recipe example of packed storage; the
  growth module is deleted, and the recipe's definition module keeps seven
  examples.
- **Phase:** 2
- **Depends on:** WGS-2, WGS-12, WGS-3, WGS-8
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** the pull request lists every example those modules
  held with what became of it (deleted with its reason, or left in place
  with the slice that takes it) and the counts; every example left is
  unchanged; every behaviour they guarded that is not a property of the
  recipe keeps at least one example, but for two things the growth module's
  deletion drops without a cover: its allocation comparisons, and its case
  of four one-cell demands making four known cells in four segments; no
  library file changes.
- **Out of scope:** new behaviour; the discovery and connectivity modules
  (WGS-19 to WGS-21); the service's suites; changing or removing the recipe's
  code.
- **Open questions:** `None`

### WGS-19. Move the discovery harness and the first discovery examples onto function ground

> Filed as #890.

- **Outcome:** the discovery suite's shared harness builds its ground from a
  function, and the first discovery examples stand on it.
- **Scope:** the discovery harness and oracle read function ground and hold
  chunks, and the independent test model gains its reading of function
  ground; the examples of the main discovery group and of discovery by
  region are moved or deleted under the owner's rule (D-8 as amended), the
  groups "discovery over a function source" and "processing a chunk"
  counting as cover; each scene is translated once, its function ground
  stating exactly what its recipe built; an example the slice cannot move
  whole stays on the harness's recipe side for WGS-21; and the examples
  WGS-9 leaves in place for it, which assert discovery or the opening geometry over a recipe
  (the corner-cell module's), each named in WGS-9's pull request. It updates
  the suite's descriptions in the validation catalog and
  `docs/validation.md` for the examples it moves or deletes.
- **Phase:** 2
- **Depends on:** WGS-9, WGS-14
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** those modules build no recipe, but for an example
  the list leaves in place for WGS-21; the pull request lists every example
  they held with what became of it and the counts; every behaviour they
  guarded that is not a property of the recipe keeps at least one example
  over function ground; no library file changes.
- **Out of scope:** new behaviour; the other discovery modules; the
  connectivity modules.
- **Open questions:** `None`

### WGS-27. Remove, narrow and replace a cell over function ground

> Filed as #909. Added at the processing of WGS-20 (manager sign-off,
> 2026-12-12): the examples WGS-20 was to move make their retained changes
> with `removeCell`, `narrowCell` and `replaceCells`, and each took a recipe
> only. Giving them function ground lets an example move by changing its
> ground alone. WGS-5 uses the same functions.

- **Outcome:** `removeCell`, `narrowCell` and `replaceCells` answer over the
  one source interface: over a recipe as before, and over a function source
  with its held chunks.
- **Scope:** the three functions of `Hetoimasia.Terrain.Changes` through
  `Ground`; a missing chunk answers `ChunkNeeded`; the kernel's README.
- **Phase:** 2
- **Depends on:** WGS-2
- **Ordering:** `can land first`
- **Relevant decisions:** D-8
- **Acceptance signals:** over held chunks a removal, a narrowing and a
  replacement read back as the test states and are listed as the runs it
  states; outside the stated levels they need no chunk; a missing chunk is
  named; every caller over a recipe compiles and answers unchanged.
- **Out of scope:** editing a function arena in the service (WGS-5); moving
  examples (WGS-20 and the slices after it).
- **Open questions:** `None`

### WGS-20. Move the read examples onto function ground

> Split at processing (manager sign-off, 2026-12-12). It held 186 examples
> in ten modules, and nine of the modules make their changes with the three
> edit functions, which took a recipe only. WGS-27 gives those functions
> function ground. This slice keeps the read modules, and WGS-28 to WGS-31
> take the rest.

- **Outcome:** the examples of queries and removals, of the recipe's
  definition module, of the packed overlay and of corner cells that guard
  behaviour nothing else covers stand on a function source.
- **Scope:** every example WGS-9's pull request (#881) left in place for
  this slice in `Test.Terrain.Query` (25), `Test.Terrain.Source` (7),
  `Test.Terrain.Packed` (4) and `Test.Terrain.CornerAdmission` (5). An
  example moves by changing its ground only: each recipe fixture is stated
  once as function ground, exactly, and the example keeps its edits
  (WGS-27), its assertions and its expected values. The slice judges each
  assertion of every example it takes (owner, 2026-12-11): one about the
  recipe's own form is deleted with its reason. An example that another
  moved example or a function-ground group already covers is deleted and
  listed with its reason (D-8 as amended). Where function ground cannot
  state the recipe's case without impractically many chunks (a read that
  walks down through unbounded air), the example is deleted with its reason
  recorded. The recipe's definition module is deleted once its seven
  examples have moved or gone. The slice sets the form WGS-28 to WGS-31
  share: ground stated as data, and one builder. It updates the suite's
  descriptions as WGS-19 does, for its own examples.
- **Phase:** 2
- **Depends on:** WGS-9, WGS-19, WGS-27
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of WGS-28 to WGS-31 and of
  WGS-21.
- **Open questions:** `None`

### WGS-28. Move the retained-change examples onto function ground

> Filed as #934, revised after readiness round 1. The issue decides each of
> the 45 examples itself, as WGS-20's did: 38 move onto six grounds each
> stated once, and 7 are deleted because every assertion they make is
> guarded elsewhere; two of the deleted hand assertions to a moved example.
> Every recipe of these modules has air below level 0, so each ground is
> stated with nothing below it; the one random example of surface reads
> gains a fixed removal under its drawn runs, so that a read which finds no
> solid ends at the lowest supported level.
>
> Merged as PR #935 (`40c3a3757`): 38 moved, 7 deleted, none left on a
> recipe. A third assertion was carried, by a manager amendment on the pull
> request (2026-12-18): the narrowing of one cell from 15 to 14 and then
> from 14 to 2, read on every read, in the moved example of conditional
> narrowing. The issue had rested that case on the random comparison, whose
> model takes the narrowed cell from the library's own function and so could
> not catch a wrong mask.

- **Outcome:** the examples of tagged replacements and of exact replacement
  cells that guard behaviour nothing else covers stand on a function source.
- **Scope:** every example #881 left in place in `Test.Terrain.Narrowing`
  (17) and `Test.Terrain.Replacement` (28), moved or deleted by WGS-20's
  rule, in WGS-20's form. It updates the suite's descriptions as WGS-19
  does, for its own examples.
- **Phase:** 2
- **Depends on:** WGS-20
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the other modules.
- **Open questions:** `None`

### WGS-29. Move the resident-detail examples onto function ground

> Filed as #936, in the form of #934. The issue decides each of the 25
> examples itself: 19 move onto two grounds each stated once, and 6 of the
> resident-detail module are deleted because every assertion they make is
> made by an example that stays. Both recipes already have function ground's
> shape (stone down to the lowest supported level, soil over it, air above),
> so each ground is stated with stone below its lowest level. The six
> examples of residency over the data layer keep the residency model and its
> figures; the model is not told of chunks there.
>
> Merged as PR #937 (`8f7f31570`): 19 moved, 6 deleted, none left on a
> recipe.

- **Outcome:** the examples of resident detail and of residency over the
  data layer that guard behaviour nothing else covers stand on a function
  source.
- **Scope:** every example #881 left in place in `Test.Terrain.Resident`
  (19) and `Test.Terrain.ResidencyCycle` (6), moved or deleted by WGS-20's
  rule, in WGS-20's form. It updates the suite's descriptions as WGS-19
  does, for its own examples.
- **Phase:** 2
- **Depends on:** WGS-20
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the other modules.
- **Open questions:** `None`

### WGS-30. Move the discovery examples about narrowed cells onto function ground

> Filed as #938, in the form of #934 and #936. Of the module's 31 examples
> 29 build a recipe: 27 move onto seven grounds each stated once and 2 are
> deleted, and the two that build no ground are left as they are. The
> examples use the harness's function scenes and builder, not its rig: they
> start from the empty retained state and process no chunk (manager
> decision of 2026-12-18), since in these grounds nothing has empty space
> across a chunk face. Two assertions change with the ground: a void named
> by the recipe's compiled component is named as its pocket, and one
> assertion that two known cells are one class is not carried, because open
> sky is joined to nothing over a function source.
>
> Merged as PR #939 (`fcfa7f870`): 27 moved, 2 deleted, none left on a
> recipe. Every expected value predicted by reading held.

- **Outcome:** the discovery examples about narrowed cells that guard
  behaviour nothing else covers stand on a function source.
- **Scope:** `Test.Terrain.DiscoveryNarrowing` (31 examples), moved or
  deleted under the owner's rule (D-8 as amended), on WGS-19's function
  harness and its model reading of function ground. Its oracle goes on
  building its overlay with the edit functions (WGS-27). The groups
  "discovery over a function source" and "processing a chunk" count as
  cover. It updates the suite's descriptions as WGS-19 does, for its own
  examples.
- **Phase:** 2
- **Depends on:** WGS-19, WGS-20
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for this module.
- **Out of scope:** new behaviour; the replacement, closure and connectivity
  modules.
- **Open questions:** `None`

### WGS-31. Move the discovery examples about replaced cells onto function ground

> Filed as #940, in the form of #938. Of the module's 44 examples 43 build
> a recipe: 34 move onto four grounds each stated once and 9 are deleted,
> and the one that builds no ground is left as it is. The judgement this
> entry left to processing (manager sign-off, 2026-12-18): over a function
> source no replacement is put to the detour test, so an example whose
> expected outcome is `MaySeal`, or agreement with the oracle's detour
> rule, holds only over a recipe and is deleted under D-8 as amended; 9 of
> that group's 12 go. The test's code stays, frozen with the recipe, and
> after WGS-21 no example of the kernel's suite runs it, which is D-8's
> stated consequence. One group and two examples are renamed, because their
> names speak of the detour test or of a rebuilt recipe; one assertion of a
> deleted example is carried into a moved one; four assertions about the
> detour test or a closure are not carried. The examples start from the
> empty retained state and process no chunk, as in #938.
>
> Merged as PR #941 (`ab6fbe2ca`): 33 moved, 9 deleted, 1 left on its
> recipe for WGS-21. The one left, the removal that walks the three longest
> chains, builds its chains by hand with no ring, which a function source
> refuses; it is its fixture, not the library. By a manager amendment in
> review, the example about the facts a trace lists also asserts that the
> trace lists no derived run record.

- **Outcome:** the discovery examples about replaced cells that guard
  behaviour nothing else covers stand on a function source.
- **Scope:** `Test.Terrain.DiscoveryReplacement` (44 examples), moved or
  deleted under the owner's rule (D-8 as amended), as WGS-30 does for its
  module. Over a function source a replacement is never `MaySeal`, so what
  becomes of the examples of the detour test is judged at processing. It
  updates the suite's descriptions as WGS-19 does, for its own examples.
- **Phase:** 2
- **Depends on:** WGS-19, WGS-20
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for this module.
- **Out of scope:** new behaviour; the closure and connectivity modules.
- **Open questions:** `None`

### WGS-21. Move the discovery closure examples and delete the last recipe examples of the kernel's suite

> Filed as #942. The closure module, source connectivity and its bounds
> are deleted whole, because their subject is the recipe (D-8 as amended):
> over a function source no replacement seals and no closure begins. One
> closure-module example that builds no ground, about a region outside the
> supported coordinates, moves unchanged into the regions module. The
> example WGS-31 left on its recipe moves onto function ground with its
> three hidden classes each one ring, both assertions carried; if it does
> not hold with a valid fixture the work stops and it is reported. Three
> single recipe examples and three opacity clients are deleted, and the
> supported client keeps its lines that build no recipe; no new client is
> written. The recipe side of the harness, the model, the fixtures and the
> oracle goes, and the recipe driver's check that each connection is
> inspected once goes with it. The closure's entries over a function
> source stay covered by one kernel example and one of the service's
> (manager sign-off, 2026-12-18). The benchmark `terrain-measure` still
> builds recipes and is outside this slice.
>
> Merged as PR #943 (`5470e6d3d`): 236 deleted, 2 moved, one client
> trimmed; the suite's listing goes from 1,363 examples to 1,127. The
> example WGS-31 left holds on function ground with one ring for each
> class, both assertions kept and no limit moved. No example of the
> kernel's suite builds a recipe.

- **Outcome:** no example of `hetoimasia-terrain`'s suites builds a recipe.
- **Scope:** the discovery closure module, moved or deleted under the owner's
  rule (D-8 as amended); the examples WGS-19 leaves in place for it, each
  named in WGS-19's pull request, moved or deleted the same way; the
  examples of the up-front connectivity pass and
  its bounds, the recipe examples of the storage-compatibility and opacity
  modules, the two recipe-built examples of "processing a chunk" in the
  discovery chunks module ("limits / over a recipe, refuses a batch under a
  retained limit below the history before asking for the obligation it would
  read" and "over a recipe / is refused"), and the recipe side of the harness
  and the test model are deleted. It updates the suite's descriptions as
  WGS-19 does, and after it they name no recipe coverage.
- **Phase:** 2
- **Depends on:** WGS-20, WGS-28, WGS-29, WGS-30, WGS-31
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules; and no file of the
  package's test suites builds a recipe or imports the recipe's module.
- **Out of scope:** new behaviour; the service's suites; changing or removing
  the recipe's code.
- **Open questions:** `None`

### WGS-16. Pack a generated chunk into a small, stated number of bytes

> Filed as #871. Split from WGS-4 at processing (manager sign-off,
> 2026-12-10), when D-17's stop rule fired (D-20).

- **Outcome:** a packed chunk of a function source is unboxed bytes, with a
  stated charge and a stated maximum.
- **Scope:** the compact form; a chunk's charge (`packedChunkBytes`) and the
  most a chunk can be (`maxPackedChunkBytes`, at most 20,480); a chunk keeps
  nothing of the function's answer; every read, pocket and discovery answer
  unchanged.
- **Phase:** 3
- **Depends on:** WGS-2
- **Ordering:** `critical path`
- **Relevant decisions:** D-17, D-20
- **Acceptance signals:** the heap of each fixture chunk is at most its
  charge, and its charge at most the maximum; no unevaluated value is
  reachable from a packed chunk; answers equal the values the tests state;
  the report states the measured heap and charge of solid rock, a flat
  surface, an irregular chunk and the worst case, before and after.
- **Out of scope:** charging a chunk to a bank (WGS-17); the service (WGS-4).
- **Open questions:** `None`

### WGS-17. Charge held and waiting chunks in the residency model

> Filed as #872. The chunk figure is a limit (`specChunkBytes`, default
> `maxPackedChunkBytes`); zero means no arena holds chunks. An edit's chunks
> stay with WGS-5. After its third review (manager sign-off, 2026-12-10) a
> chunk has no job or lifecycle of its own: it is one more item a region
> holds, loaded by ordinary load jobs under the rules cells already follow.
> After its fifth (owner, 2026-12-10, D-22) it covers explicit requests
> only: a job is camera work from the camera admission that creates or
> shares it, a camera description that asks for a chunk is refused until
> WGS-22, and the service keeps a chunk figure of zero until WGS-4.

- **Outcome:** the pure residency model accounts a function arena's chunks:
  reserved while generated and waiting, charged at their packed bytes while
  held, dropped when the bank needs room.
- **Scope:** a demand says whether it asks for its region's chunk; a load job
  created for such a demand while the chunk is not held loads the chunk with
  its cells and reserves it with its other credits, all or nothing, at the
  most a chunk can be (staging while it is generated and waiting, resident to
  hold it); needed, failed, superseded and satisfied as cells are today; the
  charge of a held chunk at its packed bytes; a chunk is kept only by the
  interests and jobs that asked for it, so a pin keeps none (D-20), and a
  region's chunk may be dropped alone; what makes a job camera work (D-22);
  the minimum budgets `mkLimits` checks, with a chunk for every region of the
  largest query, and the edit cap unmoved; an arena with no chunks charged as
  today.
- **Phase:** 3
- **Depends on:** WGS-16
- **Ordering:** `critical path`
- **Relevant decisions:** D-17, D-20, D-22
- **Acceptance signals:** the default limits validate with no figure moved; a
  request inside its caps over an arena of chunks is never refused for size;
  a held chunk is charged its packed bytes and the credit returns when it is
  dropped; no job depends on another job's chunk; a failed job drops the
  callers it served and no others; a commit leaves a held chunk held and
  reports every caller whose chunk was being loaded; a chunk that live work
  asked for is never dropped, and a pinned region's chunk can be; camera work
  over chunks takes nothing from the explicit reserve; every ledger stays derived from the model's records
  under the randomized interleaving; a recipe arena's charges are unchanged.
- **Out of scope:** the service (WGS-4); the copies' budget (WGS-6).
- **Open questions:** `None`; D-17 carries a stop rule on the budgets.

### WGS-23. Pack a chunk in bounded memory

> Filed as #880. Split out of WGS-4 at its first review (manager decision,
> 2026-12-10). Read from the code, packing keeps about 1.07 MiB of live
> heap for a chunk of 32 runs a column, against the 18,008 bytes a job
> reserves in staging for a chunk being generated (D-20).

- **Outcome:** packing a chunk uses the memory its job's reservations pay
  for.
- **Scope:** `packChunk` writes each column's runs into one buffer of at
  most the largest packed array and keeps nothing else between columns,
  then copies it into the returned chunk, an array of exactly its length;
  the buffer is paid by the job's staging reservation and the returned
  chunk by its resident one; no answer, export, layout or figure changes.
- **Phase:** 3
- **Depends on:** WGS-16
- **Ordering:** `critical path`
- **Relevant decisions:** D-17, D-20
- **Acceptance signals:** the existing examples of packing pass unchanged;
  the README states what packing takes.
- **Out of scope:** the service's generation workers (WGS-4); memory the
  game's functions use.
- **Open questions:** `None`

### WGS-4. Open, read and load an arena over a generator

> Filed as #873. Narrowed twice at processing (manager sign-off,
> 2026-12-10): packing a chunk compactly is WGS-16, the residency model's
> charges are WGS-17, and surface reads, views and borrowed snapshots are
> WGS-18. Until their slices those three, the edits, knowledge reads and
> regional snapshots are refused over a function arena. This slice turns
> the chunk figure on in the service, which WGS-17 leaves at zero. Its
> first review (2026-12-10) found that packing a chunk uses memory no
> budget counts; that is WGS-23, which this slice depends on.

- **Outcome:** a native host opens an arena over a generator; cell and column
  reads load its chunks and answer over it, with generation off the owner
  thread.
- **Scope:** the open; generation as bounded work on workers, one chunk at a
  time, and the one path to generated ground (D-10, D-21); the loads a cell
  and a column read need, a victim region's chunk dropped and rebuilt inside
  the existing budgets (D-17, D-20); the typed failure of solid above the sky
  level or a throwing function (D-11, D-15); cancellation and close, with a
  call in flight or none; the typed refusal of what later slices add.
- **Phase:** 3
- **Depends on:** WGS-3, WGS-16, WGS-17, WGS-23
- **Ordering:** `critical path`
- **Relevant decisions:** D-1, D-4, D-10, D-11, D-15, D-17, D-20, D-21
- **Acceptance signals:** the open settles with no call of either function; a
  counting generator shows calls only for ground a read needed and none off
  the generation workers; reads over more regions than the resident bank
  holds keep the bank within its figure, and a dropped chunk reloads equal;
  solid above the sky level, and a throwing function, fail that read with a
  typed error and the arena stays readable; a generator call that does not
  return delays only work that needs its chunk; close and cancellation with
  generation in flight release every credit.
- **Out of scope:** surface reads, views and borrowed snapshots (WGS-18);
  edits, regional snapshots, the render input, Lua, saves; revealing covered
  air (WGS-13).
- **Open questions:** `None`; D-17 carries a stop rule on the budgets.

### WGS-22. Let a camera view ask for its regions' chunks in the residency model

> Filed as #877. Split out of WGS-17 by D-22.

- **Outcome:** a camera description may ask for its regions' chunks, under
  the rules WGS-17 gave explicit requests.
- **Scope:** a view's demand asks for the chunk; its job is camera work and
  is counted as WGS-17 counts camera work; a camera interest that asked
  keeps the chunk against camera admissions and not against explicit ones;
  a job that leaves nobody needing is ended and reported by the admission;
  how duplicate and clipped entries of a description ask.
- **Phase:** 3
- **Depends on:** WGS-17
- **Ordering:** `critical path`
- **Relevant decisions:** D-17, D-20, D-22
- **Acceptance signals:** camera work over chunks never takes from the
  explicit reserve, whoever makes a chunk held; a view's chunk is given up
  to an explicit request as its detail is today; no figure moves.
- **Out of scope:** the service's views (WGS-18); explicit requests' chunks
  and what makes a job camera work (WGS-17).
- **Open questions:** `None`

### WGS-18. Surface reads, views and borrowed snapshots over a function arena

> Filed as #874. Split from WGS-4 at processing (manager sign-off,
> 2026-12-10). A region of a view needs its chunk when it lies between the
> generator's stated levels, so setting a view's demand calls no function of
> the game; a borrowed snapshot works as over a recipe. Owner decision,
> 2026-12-10: a surface read states its whole demand at admission, as every
> read does, and never asks for more room partway down.

- **Outcome:** over a function arena a surface read walks down to the ground,
  views load chunks as best-effort camera work, and a borrowed snapshot pins
  loaded detail.
- **Scope:** the surface read's demand, a column read's from under the stated
  lowest level to its sky level, admitted or refused whole; its walk from the
  top down, which stops at the ground and gives back the chunks below it; a
  view's demand and its failed regions; `withSnapshot`, and a pinned region's chunk dropped alone
  and rebuilt (D-20).
- **Phase:** 3
- **Depends on:** WGS-4, WGS-22
- **Ordering:** `critical path`
- **Relevant decisions:** D-4, D-10, D-15, D-17, D-20
- **Acceptance signals:** a surface read answers from a higher region while
  a lower chunk's call is still held, and its reservations return once that
  call ends; under a bank that holds one surface read's demand a second is
  refused busy and the first settles; a counting generator shows a
  view's calls only for regions between the stated levels, none when the
  demand is set; a view crossing more ground than the resident bank holds
  keeps the bank within its figure; a view over a failing chunk reports that
  region failed and loads the rest; a pinned region's chunk is dropped alone,
  its snapshot still answers, and the chunk reloads equal.
- **Out of scope:** the open, the workers and the failures (WGS-4); edits,
  regional snapshots, the render input, Lua; revealing covered air (WGS-13).
- **Open questions:** `None`; D-17 carries a stop rule on the budgets.

### WGS-24. Store the reveal records and plan a chunk's processing

> Filed as #895.

- **Outcome:** the store of `hetoimasia-terrain-runtime` holds every record a
  function source's discovery writes, and plans the processing of a chunk and
  discovery batches over ground its caller supplies.
- **Scope:** the store component alone, pure. The encoding of the records of
  a processed and of a wanted chunk, a chunk's obligation, and the link and
  obligation forms of WGS-15, inside a value of at most 72 bytes (D-19 as
  amended); a plan that stages one chunk; discovery batches over supplied
  ground; a typed result naming a chunk whose ground a plan needs and was not
  given; records read back from the store rebuild the same knowledge and the
  same unfinished work.
- **Phase:** 3
- **Depends on:** WGS-15
- **Ordering:** `critical path`
- **Relevant decisions:** D-13, D-14, D-15, D-19
- **Acceptance signals:** chunks processed through the store, in different
  orders, end in the knowledge and the wanted chunks the model alone reaches;
  a plan that needs a chunk not supplied names it and writes nothing; a chunk
  with no covered air writes nothing; the store read back from its pages
  answers the same; the pull request reports the stored bytes per revealed
  chunk, and every store figure that follows from the value limit, measured.
- **Out of scope:** the service and its loads (WGS-13); the residency model
  (WGS-25); edits of a function arena (WGS-5).
- **Open questions:** `None`; D-19 carries the stop rule: if any stated bound
  of the store other than the value limit would have to rise, the slice stops
  and brings the measured figure to the owner.

### WGS-25. Let the reveal chain ask for a chunk in the residency model

> Filed as #896. Its open question was settled at filing, with no new figure:
> a chain's ask is best-effort work treated as a view's interest is, paid from
> the camera's share at existing charges, with nothing pending in the model.

- **Outcome:** in the residency model of `hetoimasia-terrain`, an arena's
  reveal chain can ask for one chunk and have it loaded, charged and dropped
  under the existing budgets.
- **Scope:** the model alone, pure. A demand for one chunk that belongs to
  the arena's chain and to no request or view: a wanted chunk above or below
  revealed air (D-15), or a recorded chunk a comparison needs again (D-14);
  its admission, its job, its charge at today's figures (D-17, D-20), and
  what happens to it when the budget is full.
- **Phase:** 3
- **Depends on:** WGS-17, WGS-22
- **Ordering:** `critical path`; can run beside WGS-24
- **Relevant decisions:** D-14, D-15, D-17, D-19, D-20, D-22
- **Acceptance signals:** a chain's ask loads its chunk once however many
  times it is asked; the chunk is charged as any held chunk; a full budget
  drops chunks as D-17 says and never refuses a request or a view that fits
  today; an ask for a chunk already held creates nothing.
- **Out of scope:** the service (WGS-13); the store (WGS-24).
- **Open questions:** whose share pays for a chunk the chain asks for, and
  what such a chunk may take as a victim. The slice's draft brings the call
  to the owner before it is filed.

### WGS-13. Run the reveal chain when a chunk loads

> Split on 2026-12-12: the store's records and plans went to WGS-24 and the
> chain's own asks in the residency model to WGS-25. This slice is the
> service.
>
> Filed as #905. A chunk that leaves memory before the chain staged it is
> owed nothing, and its next arrival is staged (the manager's call,
> 2026-12-12, under D-19). Pockets and their memory are D-23. Knowledge reads
> went to WGS-26 at its first review.
>
> Revised on 2026-12-12 (D-24): how the chain waits. A piece that cannot go
> on ends and gives back every ask and analysed chunk together, so nothing is
> held while waiting. The chain works in passes: the batch, the held chunks
> owed their staging and the store's wanted chunks, each tried at most once a
> pass. It keeps no record per refused piece. A new pass follows a commit of
> the arena, the release of a reader that blocked a plan, the end of a
> pause, or the arrival of a chunk the chain did not ask for. Pieces that
> wait for room wait in one line for the whole service,
> which moves when the model would admit its head's next ask. Each pass reads
> the wanted chunks again from the start; D-19 leaves a reveal that outruns
> memory undesigned.

- **Outcome:** in the terrain service, bringing a chunk's ground into memory
  for any reason runs the reveal chain, stores what it learns in the edit file
  and advances the knowledge revision.
- **Scope:** the chain as owner work at each load of a function arena (D-13):
  every chunk that arrives is staged through the store's plan (WGS-24), and
  batches run with ground from the chunks the arena holds; loading the chunk
  above or below that revealed air continues into (D-15), and the sideways
  comparison fetch that is not a load (D-14), both asked for through the
  residency model (WGS-25); status over a function arena.
- **Phase:** 3
- **Depends on:** WGS-24, WGS-25, WGS-18
- **Ordering:** `critical path`
- **Relevant decisions:** D-10, D-12, D-13, D-14, D-15, D-17, D-19, D-23, D-24
- **Acceptance signals:** a view over a cave mouth reveals the cave to its
  full height and depth and sideways through the loaded chunks and no further,
  and loading the next chunk sideways carries it on; an explicit read reveals
  as a view does; evicting every chunk loses no knowledge; loading the same
  chunks in different orders ends in equal knowledge; a counting generator
  shows the chain asked for the chunks revealed air runs through vertically,
  for sideways neighbours loaded before, and for nothing else; loading a chunk
  with no covered air writes nothing to the edit file; the knowledge revision
  advances exactly when known space grows.
- **Out of scope:** knowledge reads (WGS-26); edits (WGS-5); any fog
  presentation; the player-facing fog of war.
- **Open questions:** `None`; D-17, D-19 and D-23 carry stop rules on the
  budgets, on the size of the records and on the reservation for analysed
  chunks.

### WGS-26. Knowledge reads over a function arena

> Split out of WGS-13 on 2026-12-12, by the first review of #905.
>
> Filed as #916. The knowledge read in hand holds up to four analysed chunks
> of its own (D-23 as amended, 2026-12-17).

- **Outcome:** `knowledgeAt` answers over a function arena what the kernel's
  `queryCell` answers over the arena's records at one pinned version.
- **Scope:** the read's admission and the chunks it loads, the tile's own and
  those across the faces its answer needs; ground and sky-level answers worked
  out off the owner thread; its failures; the reveal its loads cause (D-13);
  the comparison, cell by cell, of an arena's knowledge with the kernel's
  model, which WGS-13's examples cannot make.
- **Phase:** 3
- **Depends on:** WGS-13
- **Ordering:** `critical path`
- **Relevant decisions:** D-10, D-13, D-17, D-23
- **Acceptance signals:** the knowledge of a cave revealed in either load
  order equals the kernel's model cell by cell; evicting every chunk changes
  no answer; a solid on a chunk's face and one at its corner answer as the
  kernel does; a neighbour whose generator throws fails the read with the
  typed failure.
- **Out of scope:** edits (WGS-5); regional snapshots and knowledge in a
  copied region (WGS-6).
- **Open questions:** `None`; D-23 as amended carries the stop rule on the
  reads' reservation.

### WGS-32. Let an edit ask for its cells' chunks in the residency model

> Split out of WGS-5 on 2026-12-17 (manager sign-off). In the residency model
> an edit asks for no chunk: its demand is built with the chunk flag off, so
> over generated ground the service cannot stage an edit from the chunk that
> holds the cell. A commit already leaves a held chunk held; only the asking
> is missing.
>
> Filed as #919. The limits gain one figure, a second ceiling on the cells of
> an edit that asks; no minimum, charge or default changes.
>
> Merged as PR #920 (`2b035131b`).

- **Outcome:** a removal's and a replacement's demand may ask for the chunk of
  each region it names, admitted, kept and charged as a read's chunk demand
  is.
- **Scope:** `SubmitRemoval` and `SubmitReplacement` say for each cell whether
  its chunk is asked; the jobs, interests and charges are those a chunk demand
  has today; what the two-cell limit counts; a commit leaves a held chunk
  held, as today; the kernel's README.
- **Phase:** 3
- **Depends on:** WGS-17, WGS-25
- **Ordering:** `can land first`; it touches the residency model only and can
  run beside WGS-26 and WGS-33.
- **Relevant decisions:** D-17, D-20
- **Acceptance signals:** an edit that asks for its chunk is admitted with it
  or not at all, loads it when it is not held, keeps it until the edit ends,
  and its commit leaves the chunk held and charged; under limits with no chunk
  figure the asking is invalid; an edit that asks for none behaves as today.
- **Out of scope:** the service (WGS-5).
- **Open questions:** `None`; if a minimum budget of the default limits would
  rise, the work stops and the figure goes to the owner.

### WGS-33. Answer sky levels from supplied ground in the discovery model

> Split out of WGS-5 on 2026-12-17 (manager sign-off). The kernel's edits and
> the inspections of their obligations call the game's sky-level function
> where they are evaluated. In the service that is the owner thread, where no
> function of the game may run (WGS-13). An edit has a caller's thread to ask
> on; the chain's batches have none. The analysis of a chunk already asks, on
> a worker, the levels of its own columns and of the bordering columns its
> faces need, and every column a connection of that chunk can touch is one of
> those. Keeping them with the analysed chunk needs no new kind of work in the
> service: an operation that lacks a level names a chunk, and the chain
> already loads and analyses a chunk a plan names.
>
> Filed as #925. Rechecked against the merged #916 before filing: its
> environment reads a level it was not given as one below the lowest stated
> level; this slice makes a lacking level suspend the operation instead. No
> figure moves.
>
> Merged as PR #926 (`e71b9fb5b`).

- **Outcome:** the discovery model runs over a function source without calling
  either of its functions: sky levels come from levels its caller gives and
  from the analysed chunks supplied.
- **Scope:** an analysed chunk keeps the sky level of each of its own columns
  and of each column that borders it, asked on the worker that makes it; an
  environment that answers a column's level from the given levels and the
  supplied chunks, and suspends an operation that needs a level it lacks,
  naming the chunk of the tile it was reading, as a missing chunk suspends it
  today; the environment that calls the functions stays as it is, for the
  kernel's own examples; the kernel's README.
- **Phase:** 3
- **Depends on:** WGS-14, WGS-26 (it extends the entry WGS-26 adds for given
  levels)
- **Ordering:** `critical path`
- **Relevant decisions:** D-10, D-15, D-23
- **Acceptance signals:** the three edits, a batch, a chunk's staging and the
  cell query give, over the new environment with the chunks they name
  supplied, what they give over the environment that calls the functions, and
  call neither function of a counting source; an operation that lacks a level
  names a chunk and stages nothing; what an analysed chunk keeps stays inside
  its reservation.
- **Out of scope:** the service (WGS-5); how pockets are found.
- **Open questions:** `None`

### WGS-5. Remove and narrow a cell of generated ground

> Split on 2026-12-17 (manager sign-off): the residency model's part is
> WGS-32 and the discovery model's is WGS-33. This slice is the service. An
> edit always loads the chunk of each cell it names, also in open sky. It
> works out its chunks' pockets once, in hand, before it takes the slot, in
> the hand and the reservation WGS-26 gives the knowledge read: one knowledge
> read or edit has ground in hand at a time, and no figure moves.
>
> Split again on 2026-12-18 (manager sign-off): replacement is WGS-34. A
> replacement that adds solid makes two reads go wrong, which nothing can
> test before it: a knowledge read of a built cell closed in on every side,
> and a surface read of solid placed at or above the sky level.
>
> Filed as #927, after WGS-33 merged. It adds one rule found while it was
> drafted, which a removal reaches: a surface read that a commit supersedes
> starts over with the whole demand of its first admission. It also brings the
> service's measured figure for an analysed chunk up to what WGS-33 made it.
> No reservation changes.
>
> Merged as PR #928 (`79a4fe97f`).

- **Outcome:** removal and narrowing commit over generated ground as they do
  over a recipe.
- **Scope:** removal and narrowing admitted over a function arena, each asking
  for the chunk of its cell when that lies between the stated levels
  (WGS-32); staging from the held chunk; the edit in hand: its chunk
  analysed before it takes the slot, in the hand and the reservation
  WGS-26 gives the knowledge read (D-23 as amended); its plan, and the
  chain's plans, over the environment that calls no function (WGS-33);
  discovery after an edit, the chain included; reload of edited chunks.
- **Phase:** 3
- **Depends on:** WGS-4, WGS-13, WGS-26, WGS-27, WGS-32, WGS-33
- **Ordering:** `critical path`
- **Relevant decisions:** D-1, D-13, D-23
- **Acceptance signals:** over a function arena, a removal and a narrowing
  give the answers, revisions and knowledge the test states; an edited
  chunk evicted and reloaded reads equal; no untouched ground is written to
  the edit file.
- **Out of scope:** replacement (WGS-34); moving existing suites (WGS-10).
- **Open questions:** `None`

### WGS-34. Replace cells of generated ground

> Split out of WGS-5 on 2026-12-18 (manager sign-off). Manager decision of
> the same day, a technical fork the owner delegates: a knowledge read asks
> for the chunk of every cell across its six faces that is read from its
> chunk, whatever the tile itself is. It is still at most four regions and
> four chunks, so D-23 stands and no figure moves.
>
> Filed as #929, after WGS-5 merged. Second manager decision of 2026-12-18,
> also a delegated technical fork: before its walk a surface read reads its
> column's stored changes at and above its sky level, and a solid cell there
> is its answer. With such an answer it gives up its demand and holds none,
> as WGS-5 has it for an answer below the lowest stated level. It never
> seeks more capacity.
>
> Merged as PR #930 (`bf305cc1d`). The reload of a replaced cell after its
> region left memory has no example of its own (owner decision of
> 2026-12-18, on the pull request): the rig's bank holds more far regions
> than the test's reads, and the edited regions were shown not to be pinned.

- **Outcome:** a replacement commits over generated ground as it does over a
  recipe, and every read answers what was built.
- **Scope:** the replacement admitted over a function arena, its one or two
  cells asking for their chunks, in the hand as WGS-5's edits are; receipts,
  replay and conflict as over a recipe; the knowledge read's demand by the
  rule above, with its sky levels asked where its cell, the one above or the
  one below meets the stated levels; a surface read that finds solid placed
  at or above the sky level.
- **Phase:** 3
- **Depends on:** WGS-5
- **Ordering:** `critical path`
- **Relevant decisions:** D-1, D-13, D-23
- **Acceptance signals:** over a function arena a replacement gives the
  answers, receipts, revisions and knowledge the test states; a flat arena
  shaped by hand through edits reads as built; a knowledge read of a built
  cell closed in on every side answers; a surface read of a column built
  above its sky level answers the built top; a cell restored to its
  generated value is kept as no change, as the kernel has it.
- **Out of scope:** the group replacement of the falling-groups design, which
  inherits this path when it lands; moving existing suites (WGS-10).
- **Open questions:** `None`

### WGS-10. Delete the terrain service's examples whose subject is the recipe

> Processing found the service's suites too large for one reviewable pull
> request (40,962 lines in 118 files, about 1,010 example forms in three
> suites) and split them (manager sign-off, 2026-12-18). This slice deletes
> and moves nothing, as WGS-9 does by the owner's decision of 2026-12-11.
> WGS-35 to WGS-39 take the moves by fixture, WGS-40 the regional
> snapshots after WGS-6, and WGS-41 the recipe side of the fixtures and the
> acceptance of the whole. The storage modules, the store modules that
> build their records by hand and the harness's own examples stand on no
> ground and are in no slice. One rule holds in every slice: a test
> configuration is a fixture and may be restated; no default, limit,
> charge, reservation or measured threshold of the product moves; an
> example that needs one moved stops the work and goes to the manager for
> the owner. Suite time is reported, never a pass condition.
>
> Filed as #944. It deletes two modules whole (the sealing module and the
> backed compile module), all but two examples of the store's closure
> module, and twelve single examples, five of them rows of two tables that
> generate examples, and moves nothing. Seven assertions in the deleted
> examples are not about a build or a compile;
> each is named with what covers it. Two replacement examples that hold one
> sealing case among others stay whole for WGS-37. One deleted example is
> the only one that pins the compile account's approved defaults (18 MiB
> for an arena, 102 MiB for four); no figure changes, and afterwards no
> example pins them (manager sign-off, 2026-12-18; the owner is told as
> information).
>
> Revised after readiness round 1 (2026-12-18): one rule for what is
> deleted and what is left; twelve single examples, five of them rows of
> two tables; named for later slices: two replacement examples with one
> sealing case (WGS-37), the nine examples of the backed open's ending
> paths that assert the compile account (WGS-38), the preparation
> examples' wait on it (WGS-36), the backed oracle's check of it (each
> module's slice).
>
> Revised after readiness round 2 (2026-12-18): the rule holds inside the
> emptied modules too. Two examples of the store's closure module assert
> what ordinary edits and maintenance do to the boundary counts, which
> function ground has as well and nothing else covers; they stay with the
> module and its builder for WGS-39.
>
> Merged as PR #945 (`6ce10ee3a`): 70 examples deleted, none moved, no
> library file changed. The suite's listing went from 2,560 to 2,460 with
> its multi-capability pass, and its CI run from 1,039 s to 707 s.

- **Outcome:** no example of `hetoimasia-terrain-runtime`'s suites has a
  sealing replacement, a closure's build, the compile at an open or the
  recipe's validation in every case it holds. What is left could be stated
  over a function arena, or holds such a case among others and is named
  for the slice that moves it.
- **Scope:** deleted under D-8 as amended, each listed with its reason and,
  where an assertion is not about the recipe, what covers it: the examples
  of a sealing replacement and its closure's build (the `Sealing` module,
  the store's closure examples but two, and those that sit in other
  modules, each named); the examples of the compile of a recipe's
  connectivity at an open and of its account (the backed compile module);
  the examples of the recipe's validation and limits at an open. No example
  moves. An example a table generates counts by itself. An example that
  holds such a case among others, or that checks the compile account among
  the service's other books, stays whole and is named for its slice.
- **Phase:** 3
- **Depends on:** WGS-34, WGS-8
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** every example the slice deletes is listed in the
  pull request with its reason; no other example changes what it asserts;
  what is left for a later slice is named.
- **Out of scope:** new behaviour; moving an example; changing or removing
  the recipe's code, the store's build or the compile.
- **Open questions:** `None`. After this slice no example has the store's
  closure build, the backed service's builds or the compile at an open as
  its subject. The examples that still open a recipe arena compile it, and
  some check the compile account among the service's books, until WGS-35
  to WGS-40 move them. The code stays reachable through a recipe arena:
  D-8's stated consequence.

### WGS-35. Put the terrain service's test fixture on a function arena, with its open, close, authority and budget examples

> Filed as #946 (manager sign-off, 2026-12-18). The fixture gains a
> function side beside its recipe side: one ground that states exactly what
> the recipe fixture builds, an open, the expected cell from the description
> alone, and function forms of two small configurations with the chunk
> figure. Of the ten modules' 114 examples, 93 move by their ground alone
> (two with a named change), 11 are deleted (four duplicates, one that holds
> only over a recipe arena, six rows of three tables covered by their
> largest row), 7 open no arena and do not change, and 3 stay on a recipe:
> one that takes a regional snapshot, for WGS-40, and two about a request
> waiting to be admitted again, which need a new scenario over a function
> arena and not a new ground, for WGS-41. That the 93 hold is a prediction,
> nothing having been run; an example that does not hold stays on the
> recipe side unchanged and named, for WGS-41.
>
> Revised after readiness round 1 (2026-12-18): the examples that stand on
> a bank too small for their workload may be restated, within a named
> bound (bank sizes, the regions of the workload and a count of it; at most
> 60 regions an example), until they meet their pressure over function
> ground, where a bank must hold the chunk figure for each region and a
> chunk is charged far less. The over-budget example gets limits under
> which its removal is admitted. An example whose pressure is not met stays
> on the recipe side for WGS-41, though every assertion passes.
>
> Revised after readiness round 2 (2026-12-18): pressure is the workload's
> regions, once loaded, being charged more than the resident bank holds;
> pending demand alone does not count. A configuration of an example's own
> takes the default staging bank, which holds the service's fixed
> reservations. A deletion whose cover is left on the recipe side is not
> made.
>
> Revised after readiness round 3 (2026-12-18): a deletion stands only
> when every assertion of the deleted example has a named cover. Three
> deletions were not made: two examples move as they are, and one moves
> onto a function ground of its own. Only the regions the model keeps count
> towards pressure, so the example of camera demand retried at a borrow's
> release stays on the recipe for WGS-41. Predicted then: 95 move, 8 are
> deleted, 4 stay and 7 open no arena. Approved in round 4.
>
> Merged as PR #947 (`d1a8601eb`): 91 moved, 6 deleted, 10 left on a
> recipe and 7 on no ground. No library file changed and no figure moved.
> A wait for the reveal chain's work was added in three places. Six of the
> ten left on a recipe have one cause, and are named for WGS-41. Over a
> function arena a load waits for a generation worker to make its chunk,
> and an edit that asked for a chunk waits for a worker to analyse it.
> Four examples of `Hardening`, one of them in three rows, assert an order
> or an empty account the service does not promise there: "prepares
> nothing between a removal's eligibility and its decision, however many
> requests keep arriving" (5, 20 and 60; the first two were to be deleted
> and stay with their cover), "serves an eligible staged commit while a
> producer keeps cancelling and replacing cache-hit reads", "gives a queued
> load its turn while ready requests keep arriving elsewhere" and "retires
> every in-flight account when the owner is interrupted while a load
> runs". A job whose call a worker has claimed keeps its credits until
> that worker lets go, also after the owner has ended. Open for the
> service, from the first of the four: a stream of reads can run ahead of
> an eligible removal for as long as the analysis of its chunk takes. The
> other four left on a recipe are the issue's own: one that takes a
> regional snapshot (WGS-40), and two about a request waiting to be
> admitted again and the borrow-release example (WGS-41). The suite's CI
> run went from 707 s to 524 s.

- **Outcome:** the service's shared test fixture opens a function arena over
  ground stated once, and the examples of open, close, authority and
  budgets stand on it.
- **Scope:** the fixture's function side, in the form the next slices use as
  it is; the modules `Basic`, `Lifecycle`, `Races`, `Closure`,
  `HostPublished`, `Hardening`, `Limits`, `Credits`, `Budgets` and
  `ViewChunks`, each example moved or deleted under the owner's rule (D-8
  as amended). An example that needs a regional snapshot is left in place
  for WGS-40 and named.
- **Phase:** 3
- **Depends on:** WGS-10
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of WGS-36 to WGS-41.
- **Open questions:** `None`. The module lists of WGS-35 to WGS-40 are from
  imports and names; each is settled example by example at processing.

### WGS-36. Move the terrain service's read examples onto a function arena

> Filed as #948 (manager sign-off, 2026-12-19), after WGS-35 merged and
> every moving example was read again for the worker cause WGS-35's runs
> found. Of the ten modules' 229 examples, 191 move (twelve of `Oracle`
> read below the lowest stated level so that the amounts they pin stay,
> and four more change one step), 14 are deleted (six duplicates and
> eight that hold only because of the recipe), 6 open no arena, and 18
> stay on a recipe: fourteen that take a regional snapshot, for WGS-40,
> and four rows of `WaitingFootprint` whose bound only a recipe arena's
> record meets, for WGS-41. A bound for a function arena's waiting surface
> and knowledge records is a measured threshold, left to WGS-41 with a
> figure from the owner. The fixture gains one form, of the micro
> configuration. An example may gain a wait for the reveal chain's work
> or for a load a read gave up; none was found that such a wait cannot
> cover. Four sets of examples that stand on a small bank may be restated
> for pressure as WGS-35's were. Nothing was run: an example that does not
> hold stays on the recipe side unchanged and named, for WGS-41.
>
> Revised after readiness rounds 1 and 2 (2026-12-19): an open that an
> example makes itself keeps its client, its name and its path, and only
> its ground changes. Pressure is reckoned inside one live arena, a run's
> evidence is read while that arena is open, and the suite's ordinary pass
> decides. Approved in round 3.
>
> Merged as PR #949 (`3232b399d`), after one review round: 191 moved, 14
> deleted, 18 left on a recipe and 6 on no ground, as predicted. None was
> left for WGS-41 beyond the four rows. No library file changed and no
> figure moved. One manager amendment (948-A): the suite's own account
> (`Test.TerrainRuntime.Usage`) learned the one state only a function
> arena has, a region listed with a chunk and no detail, which a
> knowledge read asks for across its tile's face and the reveal chain
> across a face an edit opened; a job that loads a chunk alone holds no
> detail reservation. A wait was added in six places. The seeded runs
> under capacity pressure met their condition by one eviction in the
> ordinary pass: on one capability most runs end their 300 steps before
> the owner has loaded much. The suite's CI run went from 745 s to 603 s.

- **Outcome:** the service's examples of reads and their charges stand on a
  function arena.
- **Scope:** `Oracle`, `Interleaving`, `Offload`, `Preparation`,
  `Revalidation`, `StagedReads`, `RecordCharge`, `ColumnCharge`,
  `ReadFootprint` and `WaitingFootprint`, moved or deleted under the
  owner's rule, on WGS-35's fixture as it is. It decides what WGS-10 left
  whole for it.
- **Phase:** 3
- **Depends on:** WGS-35
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of the other slices.
- **Open questions:** `None`

### WGS-37. Move the terrain service's edit and receipt examples onto a function arena

> Filed as #950 (manager sign-off, 2026-12-19), after WGS-36 merged. Of
> the five modules' 122 examples, 93 are predicted to move (one reads its
> two cells before its storage fault is armed), 1 is deleted as a
> duplicate, 3 open no arena, and 25 stay on a recipe. Twenty-four of
> those take or ask for a regional snapshot, most through a helper that
> reads a cell every way, for WGS-40: ten of `Narrowing`'s and five of
> `Replacements`' among them. One stays for WGS-41: "gives discovery its
> turn while removals refused for capacity are still queued, so later
> ones commit". The reveal chain's plans take the slot with discovery's
> fairness after explicit work, as over a recipe, but an obligation takes
> the chain two plans or more with a worker's analysis between, so twelve
> removals do not settle whether a second one commits. WGS-41 decides
> whether to write a function-ground example sized for the chain's plans.
> The two examples WGS-10 left whole move whole: none of their assertions
> is of a closure. Three examples that stand on a small bank may be
> restated for pressure. Nothing was run: an example that does not hold
> stays on the recipe side unchanged and named, for WGS-41.
>
> Approved in readiness round 1. Merged as PR #951 (`131622f0e`), after
> one review round: 93 moved, 1 deleted, 25 left on a recipe and 3 on no
> ground, as predicted. Every prediction held in its first run, so none
> was left for WGS-41 beyond the one named. Only the five test modules
> changed, and no figure moved. The deleted example has a third cover,
> for the arena's revision after a replay, which the readiness review
> found. A wait was added in seven places, each for the reveal chain
> alone: until the arena's discovery is idle and the model holds no job.
> The three pressure examples read longer lists of other regions under
> the same bank.

- **Outcome:** the service's examples of edits and receipts stand on a
  function arena.
- **Scope:** `Narrowing`, `Receipts`, `ReceiptFootprint`, `Edited` and
  `Replacements`, moved or deleted under the owner's rule, on WGS-35's
  fixture as it is. It decides what WGS-10 left whole for it.
- **Phase:** 3
- **Depends on:** WGS-36
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of the other slices.
- **Open questions:** `None`

### WGS-38. Move the backed service's examples onto a function arena

> Filed as #952 (manager sign-off, 2026-12-19), after WGS-37 merged. Of
> the twelve modules' 145 examples, 113 are predicted to move, none is
> deleted, 6 open no arena, and 26 stay on a recipe. Twenty-one of those
> stand on the store's recipe scenes and are WGS-39's: all of `Txn` (13),
> `Discovery` (5) and `Fairness` (2), and `Recovery`'s "does not publish
> discovery that was in flight when its arena paused". Five of `Ranges`
> assert how a recipe arena's surface read slides its windows, and stay
> for WGS-41, which decides between deleting them and writing a
> function-ground example of a surface read's walk through stored
> changes. Two of `Ranges` move onto function grounds of their own. The
> nine examples of the backed open's ending paths that WGS-10 left whole
> move with one named change: each expects the compile account empty
> after its open, because a function open compiles nothing. The two
> full-depth forms move and must build; a run of them is no condition.
> An added wait is for the reveal chain alone, as in WGS-36 and WGS-37.
> Nothing was run: an example that does not hold stays on the recipe side
> unchanged and named, for WGS-41.
>
> Merged as PR #954 (`aaa8cd592`, 2026-12-19), after three review rounds,
> the third for a base update. 107 moved, where 113 were predicted; 6 open
> no arena and 26 stay on a recipe, as predicted. Six more were left on
> their recipe for WGS-41 with one cause: three rows and one example of
> `Service` about a grant that waits, and both rows of `Held`. Over a
> function arena an edit that asks for a chunk is offered for the slot
> only while it is the request in hand with that chunk analysed on a
> generation worker, one request at a time. So a removal whose host turns
> eligible does not wait for the slot at once, and no gate or allowed wait
> shows when its analysis has ended. Three of the six passed over
> function ground and were left all the same, because their assertions
> would have held whether or not a grant waited: review round 1 found
> that for `Held`. The
> manager amended the wait for two groups: in `Pause`'s one-shot read
> fault and in the fifteen of `Sweep`'s removal ending paths the wait
> before the gate or fault is the service's quiescence, so that a
> reclamation cannot take it. No library file changed, and no figure
> moved but the compile account of the nine open paths.
>
> The pull request waited for #931, a flaky example of `FunctionEdits`
> ("keeps one request in hand: …") that failed twice in a row on its head
> in CI. Its cause was in the example's setup: it took its mark of the
> sky-level calls before the arena's reveal chain had finished with the
> chunks its first read loaded. Fixed by one `restIdle` before the mark,
> PR #956 (`e938f78a2`); no assertion changed.

- **Outcome:** the examples of the backed service stand on a function arena.
- **Scope:** the `Backed` modules but `Outcomes`, which opens no arena, and
  `Compile`, which WGS-10 deletes; their full-depth forms; moved or deleted
  under the owner's rule. It decides what WGS-10 left whole for it.
- **Phase:** 3
- **Depends on:** WGS-37
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of the other slices.
- **Open questions:** `None`

### WGS-39. Move the store's scene examples onto function ground

> WGS-38 (#952) leaves twenty-one examples of the backed service for
> this slice, because they stand on the store's scenes: all of `Txn`
> (13), `Discovery` (5) and `Fairness` (2), and one of `Recovery`. The
> scenes' function forms are designed here (manager, 2026-12-19).
>
> Filed as #957 (manager sign-off, 2026-12-19), after WGS-38 merged. The
> scenes gain a function side beside their recipe side, which WGS-40
> still uses. Of the thirteen modules' 107 examples, 70 are predicted to
> move, 3 move with a named change (the two of the closure module, with
> their closure parts cut and the builder's closure half removed, and
> one of `Protocol` named in the round-2 note below), 1 is
> deleted as a duplicate, 3 stay on a recipe, 25 build no ground and 5
> stand on function ground already. The reread after WGS-38 merged
> changed one prediction: the two examples of `Fairness` stay on their
> recipe by name, untried, for WGS-41. Each makes nine or twelve removals
> eligible together and asserts how the slot's grants fall while they all
> wait, and over a function arena they do not all wait (the cause WGS-38
> met). The third that stays is the store's example of a chunk planned
> over a recipe. The rule for an example that will not move whole now
> also covers an assertion the reveal chain or a worker's call can upset,
> and an example that passes but would pass whether or not what its name
> states took place. Nothing was run: the predictions most in need of a
> run are named in the body.
>
> Revised after readiness round 1 (2026-12-19). The body let an example
> stay on its recipe and yet removed, restated and renamed what such an
> example uses, whatever happened. It now has one rule: an example that
> stays is unchanged, so everything it uses stays as it uses it. A helper
> goes only if nothing at the final head uses it, a restated fixture
> keeps its recipe form beside the new one where an example that stays
> uses it, a group is renamed only if every example of it moved, and the
> acceptance is read from the final head. The counts were corrected: the
> first example of `FunctionRecords` builds no ground.
>
> Revised after readiness round 2 (2026-12-19). The body now states what
> a history written by hand keeps over function ground: a node added to a
> hidden class joins its ring, a node added to a known class names no
> next, and a replaced record keeps the ring it carried. One example of
> `Protocol` rewrites a root over such a fixture and moves with that
> record changed: the root keeps its new size but stays hidden with its
> ring, made by the kernel's own function for a link record. Rejected:
> leaving the record a known root, which would pass over a history the
> kernel refuses.
>
> Approved in readiness round 3. Merged as PR #958 (`c1b633da7`,
> 2026-12-19), after two review rounds: 68 moved, 2 moved with a named
> change, 1 was deleted, 6 stay on a recipe, 25 build no ground and 5
> stood on function ground already. Three more stayed than predicted,
> each by the body's own rule, and all three are WGS-41's:
>
> - `Store.Closure`'s "refuses a stored count of the order, …" was run
>   with its closure parts cut and failed. Without its closure, the
>   boundaries its held changes name are not counted in the order yet,
>   so maintenance folds them in and nothing contradicts the forged
>   count. So the group keeps its name and the builder keeps `seal` and
>   what it uses.
> - `Store.Placement`'s "follows a child to a stored root only: …" was
>   not tried: readiness round 3 found that its hand-written hidden root
>   names no next, which a function environment refuses.
> - `Backed.Recovery`'s "does not publish discovery that was in flight
>   when its arena paused" passed over function ground and was put back
>   by review round 1. Over a function arena the grant it sets its gate
>   at can end with nothing written, naming the chunk it needs; a
>   reclamation's write can then be the one the gate holds, with no
>   discovery in flight, and both last assertions still hold.
>
> The two named changes are the first example of `Store.Closure`, with
> its closure part cut, and `Protocol`'s facts example with its rewritten
> root, whose prediction held. `Discovery`'s example of every committed
> batch moved: the owner withholds internal work while an accepted
> removal with an eligible host is not done, its chunk's analysis
> included, unless three explicit grants have just run, so no plan of the
> chain commits between its three removals. Waits were added in
> `Backed.Discovery` only. No library file changed and no figure moved.

- **Outcome:** the store's examples that replay discovery scenes stand on
  function ground.
- **Scope:** the store's scenes and the modules that use them (`Bounds`,
  `Evidence`, `Placement`, `Protocol`, `Regions`, `Replay`, `Tagged`) with
  their full-depth forms, and the backed service's examples that stand on
  those scenes (`Txn`, `Discovery`, one of `Recovery`), moved or deleted
  under the owner's rule. It decides the two examples WGS-10 left in the
  store's closure module, and the builder.
- **Phase:** 3
- **Depends on:** WGS-38
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of the other slices.
- **Open questions:** `None`

### WGS-42. Read the 2D draw input and a regional copy's cells over either kind of ground

> Added by the split of WGS-6 (manager sign-off, 2026-12-19). Filed as #953
> the same day. The kernel gives one value for generated ground held as
> chunks that carries no type parameter (`HeldGround`), which a regional
> copy will hand out in WGS-6, and the draw input names a recipe or that
> value. A level whose chunk is not held reads as unknown. Decided with it,
> under D-18: the game may state the sky level of chosen columns as part of
> the draw input, worked out with its own function or taken from the
> service, so that finding a column's highest solid cell needs no chunk at
> or above that level. With none stated the reader needs every chunk from
> the highest stated level down to the cell. The engine calls nothing.
> Rejected: the strict way alone (following the ground would copy a whole
> column of empty sky regions); a reader that calls the game's sky-level
> function (game code in a pure reader, with no typed failure). The recipe
> examples do not move here.
>
> Revised after readiness round 1 (2026-12-19). The body now says which
> demands name a ready level whose chunk is missing, as they work today:
> the cell plan's visible demand names every pending span, the camera's
> names the level it finds unavailable, and only the prefetch demand is
> made from the availability alone. A stored change that fixes its own
> cell, an exact cell or a removal, answers with no chunk, by the kernel's
> rule. The body names every existing test file it edits.
>
> Revised after readiness round 2 (2026-12-19), and approved in round 3 the
> same day. The body now follows the cell plan step by step: knowledge
> decides before the ground is read, only an unknown run the plan reads is
> pending, and the visible demand is made within the plan's existing limits.
>
> Merged as PR #959 (`53eaee36a`, 2026-12-19), after three review rounds.
> The kernel gives `HeldGround` with `heldGround`, `statedSky` and
> `heldGroundLevels`; the draw input's ground is a recipe (`RecipeGround`)
> or held generated ground with the sky levels the caller states by column
> (`GeneratedGround`). Review round 1 found one defect, fixed: the map of
> the draw input alone states sky levels, so a ground that was given a
> level with `statedSky` beforehand is read with the map's level or with
> none. Review round 2 asked for cover of code the slice adds, and the
> manager granted it inside existing examples: the range and run limits of
> a window that crosses chunks, adjacent missing chunks counted as one
> run, and the round-1 defect. The suite's examples are the group "Facts
> over generated ground". The recipe examples did not move.

- **Outcome:** the 2D terrain render input, and the readers of a copied
  region's cells, read a recipe or generated ground held as chunks, and call
  neither of the game's functions.
- **Scope:** `terrain-render-2d`'s `TerrainFacts`, `columnFacts` and
  `surfaceAt` over either kind of ground; what the kernel gives a holder of
  chunks to read them by, outside the service; ground the input does not hold
  reads as unavailable, never as air. No service change.
- **Phase:** 4
- **Depends on:** WGS-34
- **Ordering:** `independent`
- **Relevant decisions:** D-8, D-10, D-18
- **Acceptance signals:** over a small function ground the test states, edited
  and not, the render input's column and surface answers equal values the
  test states; a level whose chunk is not held is unknown, drawn as nothing
  and named in the cell plan's visible demand, while the prefetch demand
  comes from the availability alone, as over a recipe; the highest solid
  cell that needs a chunk not held is unavailable and the camera's demand
  names that chunk's region; a stored change that fixes its own cell answers
  with no chunk; a counting generator shows no call from a reader;
  the package's recipe examples pass unchanged.
- **Out of scope:** the service (WGS-6); the residency model (WGS-43); moving
  the package's examples (WGS-44); GPU work.
- **Open questions:** `None`. What the highest solid cell of a column
  answers when the input lacks a chunk above it was decided with the draft
  (above).

### WGS-43. Let a regional copy ask for its regions' chunks in the residency model

> **Disposition:** No issue — the residency model needs no change (manager
> sign-off, 2026-12-19). Added by the split of WGS-6 the same day, before
> the model was read. Over a recipe a copy loads nothing; over generated
> ground each copied region between the stated levels needs its chunk,
> generated when it is not in memory (D-10). The model already admits an
> explicit request's demand for a region's chunk with no cell
> (`SubmitQuery` with `demandChunk`): it creates a job for the chunk alone
> when the chunk is neither held nor being loaded, charged by the row "a
> job that loads the chunk and no cell". A knowledge read already submits
> such demands for the chunks across its tile's faces. A query may name 257
> regions, more than a copy's 256, and a request can be admitted again with
> a new demand, as a surface read is. So WGS-6's request asks as a read
> asks, step by step, and the copy keeps the packed chunk itself. The
> copy's hold is not taught to ask: a hold lives until the game releases
> the copy, so its interest would keep the chunks from eviction for the
> copy's whole life, and D-18 wants the cache free to drop a chunk a copy
> still holds. If WGS-6's design finds a gap in the model, it stops and the
> gap comes back as a row.

- **Outcome:** the residency model lets a regional copy ask for the chunks of
  its regions, charged and released as any demand for a chunk is.
- **Scope:** the pure model in `hetoimasia-terrain`: a copied hold's demand
  for its regions' chunks alone, its charge, its failure and its release. No
  service change.
- **Phase:** 4
- **Depends on:** WGS-32
- **Ordering:** `independent`
- **Relevant decisions:** D-10, D-17, D-20, D-22
- **Acceptance signals:** a copy's demand creates a job for each chunk that
  is not held and none for one that is; a failed job reports the copy among
  its callers and no other; the copy's release ends its interest and no
  other's; every ledger stays derived from the model's records under the
  randomized interleaving; a recipe arena's charges are unchanged.
- **Out of scope:** the service (WGS-6); the copies' budget (WGS-6).
- **Open questions:** `None`; D-17 carries a stop rule on the budgets.

### WGS-6. Copy and draw generated ground

> Narrowed by a split (manager sign-off, 2026-12-19). As first written this
> slice did not fit one pull request. It is now the service's part: a
> regional snapshot of a function arena. The render input and the readers'
> types are WGS-42, the copy's demand for chunks in the residency model was
> WGS-43 and needed no issue, the render package's examples are WGS-44, and regional knowledge
> planned by runs is WGS-45, deferred: the cell-by-cell plan answers every
> cell, and a build's working memory already counts all 8,192 cells of a
> region.
>
> The owner answered its two questions on 2026-12-19. D-18's stop rule: the
> copies' budget stays 16 MiB, and the largest single copy of a function
> arena it admits is 158 regions (D-18, as answered). An earlier form of
> this note gave 84,864 bytes a region with 24 to hold the chunk; the 24 was
> an estimate, and the exact holding cost is the pull request's to report,
> with a stop at 245 bytes. D-23 is amended: a copy's build takes the request
> in hand, one region at a time. Decided with the draft (manager,
> 2026-12-19): the build holds one reader pin for all its regions, so the
> pin also waits while chunks are generated and analysed, and cancelling
> frees it. This slice now depends on WGS-7 as well: the region reply from
> Lua over a function arena moved here from WGS-7. Its draft is signed for
> these answers and is filed after #953 and WGS-7 have merged.
>
> Filed as #962 (manager sign-off, 2026-12-19), after both merged. The
> copy holds its regions' packed chunks, shared with what is loaded, and
> answers its ground as a recipe or as `HeldGround`
> (`regionSnapshotGround`, in place of `regionSnapshotSource`). The build
> asks for chunks a part of one region at a time, at most four in a
> query, and takes the request in hand for its analysed chunks, giving it
> up no later than each region's end. The reread against the merged work
> changed one thing of substance: WGS-7 added a Lua example of a region
> call declined over a function arena, which asserts the refusal this
> slice lifts, so the body deletes it and lists it; the region example
> this slice adds to that module takes its place. The render package's
> examples are #960. Nothing was run for the body.
>
> Revised after readiness round 1 and approved in round 2 (2026-12-19).
> Round 1 found two ways a build could never end under valid limits, and
> the manager signed one rule for each. Limits that can never serve a
> copy: a function arena serves copies only under a query cap of at least
> 4 regions (what is known of a corner cell reads four chunks, and a
> knowledge read of one is refused the same way) and at least 2 reader
> pins an arena; otherwise every copy through its lease is refused as
> invalid before admission, from the configuration alone. One pin always
> left: builds of a function arena's copies never hold all of their
> arena's reader pins, because what a pinned build waits for, a load's
> read or the read of the request in hand, needs a pin itself. No limit,
> default or figure moves. Rejected: asking chunk after chunk while
> analysed chunks wait in hand; loads without a pin; giving the pin up at
> each wait. The stop is 233 bytes to hold a chunk, not 245: the retained
> bank also holds the arena's receipt table (2,048 bytes) and the
> request's record (384), so 158 regions is stated for one arena open
> and nothing else charged. The owner's 16 MiB and 158 regions stand; the
> manager told the owner. Also from round 1: the examples that compare
> what is known do it on warm ground, an ended request is held to what
> it owned and its loaded chunks may stay cached, and a recipe arena's
> order of refusals is stated as the code has it.
>
> Revision 3 of #962 was approved in readiness round 4 (Gemini Class S,
> 2026-12-20 UTC). Requirement 5 now makes one exception to holding the
> pin. A build can block reclamation while it waits for room that only
> the requests behind a blocked edit can free. It lets go exactly when
> its ask for chunks is refused for room, its arena owes maintenance
> first and its pin is older than the committed store version. This
> also applies if the build is already waiting for room.
>
> The build drops its partial copy, query interest, hand, pin and reader
> credit. The request keeps its record, copied hold and reservation. It
> waits in the ordinary line of reads and can start again even if a
> pause prevents maintenance. It copies from the first region on the
> version it pins then. That version supplies every region and label.
> If room is still short, the build keeps the new pin. Only a later
> commit can make it old enough to let go again.
>
> Two amendments to #962 changed only the cost and coverage of the
> “Untouched ground” and “Edited ground” examples. Gemini Class S approved
> revision 4 (T) in readiness round 5 and revision 5 (U) in round 6
> (2026-12-20 UTC). T checked every cell's knowledge against the kernel's
> `queryCell` over a separate store built by the test. It also compared
> live `knowledgeAt` answers on every face and sampled interior columns,
> and live `cellAt` answers for every cell on edited ground.
>
> U keeps the kernel check for every cell and checks every copied cell
> against the described ground with any edits applied. It limits live
> comparisons to eight whole columns per region, including both edits'
> columns, the opposite corner, side faces and the interior. In both
> examples `knowledgeAt` must match the copy at its content and knowledge
> revisions. On edited ground `cellAt` must also match at the content
> revision. This gives up live checks on most face cells. The solver
> measured about 203 seconds for T and 18 seconds for U on one Mac,
> counting both examples across both passes. Neither time is a condition.

- **Outcome:** a regional snapshot of a function arena answers every cell
  and what is known of it, and its readers call neither of the game's
  functions.
- **Scope:** `requestRegionSnapshot` over a function arena: its admission;
  its request asks for chunks as a read does, step by step, with what the
  residency model has; the build with the analysed chunks it needs; the
  copy's charge with the chunks it holds (D-18); knowledge by the
  cell-by-cell plan; the Lua adapter's region reply over either kind of
  ground.
- **Phase:** 4
- **Depends on:** WGS-42, WGS-7
- **Ordering:** `independent`
- **Relevant decisions:** D-1, D-10, D-18, D-20, D-23
- **Acceptance signals:** a regional copy of generated ground, edited and not,
  answers every cell as `cellAt` does at its revision and what is known of
  it as `knowledgeAt` does; a counting generator shows no call from a reader
  of the copy; a copy answers the same after its chunks left memory; the
  reservation and the footprint count the chunks; the pull request reports
  the build's time, which is no condition.
- **Out of scope:** GPU work; Widdershins' own streaming; the render package
  (WGS-42, WGS-44).
- **Open questions:** `None`. The owner answered both (above). The size of a
  chunk's generated ground is WGS-16's figure and its measured report.

### WGS-44. Move the 2D terrain render examples onto function ground

> Added by the split of WGS-6 (manager sign-off, 2026-12-19). A test
> migration, leaning to delete (D-8 as amended).
>
> Filed as #960 (manager sign-off, 2026-12-19), after WGS-42 merged. Every
> ground the suite and the fixtures library build becomes a function
> source held with no chunk, with the fixture's cells as stored changes
> and no sky level stated: a flat ground, an empty world that holds
> cells, and the camera's ground. A ground whose lowest level is its
> highest is read with no chunk, so no fixture packs one. The examples
> keep their names, steps and assertions; six change in the text that
> names a ground. One is deleted, "does not grow a step's work with
> terrain patches", which holds only because of the recipe's list of
> patches; the row for retained removals covers growth of stored runs.
> The dead fixtures go, and no measured figure moves. Rejected: fixtures
> that pack chunks, which would guard nothing WGS-42's examples do not.
> Nothing was run: an example that does not hold stops the slice and
> comes to the manager.
>
> Merged as PR #963 (`271d58440`, 2026-12-19) after two review rounds.
> Every example held: 555 remain of 556, the one deletion as planned, the
> six named examples changed only where they name a ground, and no
> measured figure moved. The fixtures library lost `sceneSource` and
> gained a `deepseq` dependency for the ground's material type. One
> difference in the fixtures: stored cells let a later cell win where a
> recipe refused an overlap, and no fixture has one.

- **Outcome:** the examples of `terrain-render-2d` stand on function ground.
- **Scope:** the package's fixtures and examples that build a recipe, moved
  or deleted under the owner's rule.
- **Phase:** 4
- **Depends on:** WGS-42
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for this package; every example that
  stays stands on a function.
- **Out of scope:** new behaviour; GPU work; the service's suites.
- **Open questions:** `None`

### WGS-45. Plan regional knowledge by runs over function ground

> **Deferred:** a measured build of WGS-6 shows the cell-by-cell plan is too
> slow. Added by the split of WGS-6 (manager sign-off, 2026-12-19); it was
> moved to WGS-6 from WGS-3.

- **Outcome:** the pure kernel plans a region's knowledge over function
  ground by runs, evaluating fewer cells than the cell-by-cell plan.
- **Scope:** `planRegionKnowledgeOf` over a function environment.
- **Phase:** 4
- **Depends on:** WGS-6
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-13
- **Acceptance signals:** the assembled answer equals `queryCell` at every
  cell of grounds the test states; the plan's evaluations are reported.
- **Out of scope:** the service.
- **Open questions:** `None`

### WGS-40. Move the regional snapshot examples onto a function arena

- **Outcome:** the examples of regional snapshots stand on a function arena.
- **Scope:** `Regional` with its full-depth form, `ExactRegional`,
  `OverlayMemory`, and the regional examples WGS-35 to WGS-37 leave in
  place, moved or deleted under the owner's rule.
- **Phase:** 4
- **Depends on:** WGS-6, WGS-39
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** as WGS-19's, for these modules.
- **Out of scope:** new behaviour; the modules of the other slices.
- **Open questions:** `None`. Until WGS-6 a function arena refuses a regional
  snapshot, so this slice cannot come before it.

### WGS-41. Delete the recipe side of the terrain service's fixtures and the last recipe examples of its suites

> Left for this slice by WGS-35 (PR #947): nine examples of `Hardening`,
> named in WGS-35's note above. Six have the worker cause: a load or an
> edit of a function arena waits for a generation worker, so an order or
> an empty account asserted over a recipe is not promised. Three need a
> new scenario over a function arena, not a new ground.
>
> Left by WGS-38 (PR #954): six examples about a grant that waits, four
> of `Service` and both rows of `Held`, and five of `Ranges` about a
> recipe arena's surface windows. Left by WGS-39 (#957), untried: the two
> examples of `Fairness`. The six and the two have one cause: over a
> function arena an eligible removal takes the hand and has its chunk
> analysed before it is offered for the slot, so removals made eligible
> together do not wait together. `Fairness`'s two wait on a question
> about the service that the manager has queued: how fairness among
> eligible removals is promised over function arenas. This slice decides
> them only after that question is answered.
>
> Left by WGS-39 (PR #958) beyond `Fairness`'s two, each named in
> WGS-39's note above with its cause: `Store.Closure`'s "refuses a stored
> count of the order, …", with the builder's `seal` and what it uses;
> `Store.Placement`'s "follows a child to a stored root only: …";
> `Backed.Recovery`'s "does not publish discovery that was in flight when
> its arena paused", which could pass with no discovery write held (the
> cause WGS-38 met); and `Store.FunctionRecords`' "refuses to plan a
> chunk over a recipe as invalid, changing nothing", whose subject is the
> recipe.
>
> A correction to the reason given above for `Fairness`'s two (designer,
> 2026-12-19, from the code PR #958 cites). An eligible removal is not
> offered for the slot while its chunk is analysed, but the owner still
> counts it as waiting and withholds internal work except on its turn
> (`waitingRemoval` in `contenders`). So removals made eligible together
> do keep internal work to its one grant in four over a function arena,
> and the two examples may hold there and test what they state. They
> were left untried on a reason the code does not bear out. Whether the
> queued question still stands, or this slice simply tries the two, is
> the manager's to say.
>
> Resolved for #968 (manager, 2026-12-20 UTC). During a removal's chunk
> analysis later reads may start under the ordinary gates. A ready
> preparation keeps its turn and place for the hand. Workers take the
> oldest call or analysis first. Once the removal is next for the free
> slot and fits or waits only on readers' credits, new pins wait. Later
> reads cannot keep it waiting indefinitely. The one-in-four slot turn
> belongs to discovery and reclamation. Try both fairness examples.
>
> Keep boundary counts and their checks. Their only search consumer,
> the recipe's grid, goes when the frozen recipe code itself goes.
> Decide then whether to remove the counts. No store or format change.
> Measure the four waiting surface and knowledge records on function
> ground against today's bounds. A changed figure goes to the owner
> through the manager. The service charge stays at 384 bytes.
>
> Owner decision KO (2026-12-20) sets these bounds for the waiting
> record and answer on function ground. For a direct host, surface
> is bounded by 312 bytes and knowledge by 296 bytes. For a preparing
> host, the bounds are 344 bytes for surface and 320 bytes for knowledge.
> Report each measured size beside its bound. If it exceeds the bound,
> stop that row and take both figures to the manager for the owner.

- **Outcome:** every example of `hetoimasia-terrain-runtime`'s suites stands
  on a function arena or on no ground.
- **Scope:** the recipe side of the service's fixture and of the store's
  scenes; the recipe lines of the compiled clients; any example WGS-35 to
  WGS-40 leave on a recipe, moved or deleted the same way. It updates the
  suites' descriptions, and after it they name no recipe coverage.
- **Phase:** 4
- **Depends on:** WGS-40
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-8
- **Acceptance signals:** no example of the package opens a recipe arena or
  builds a recipe; every example present before WGS-10 was moved or
  deleted under the owner's rule and listed in a pull request with what
  became of it.
- **Out of scope:** new behaviour; changing or removing the recipe's code.
- **Open questions:** `None`

### WGS-7. Read and edit a host-opened generated arena from Lua

> Filed as #955 (2026-12-19). Two rulings of the manager and one answer of
> the owner shaped it. The region reply left this slice: a function arena
> refuses a regional copy until WGS-6, which brings it, and until then a
> script's region call there is an ordinary error. There is one attach
> rule: attach by name reaches a function arena as attach from the host's
> publication does, and the service's three recipe-only forms are removed.
> The owner chose a new Lua code, `generator_failure`, for a generator's
> failure, declared by cell, column, surface, remove, narrow and replace;
> rejected: reusing `source_failure`. Said in the body, and no rule change:
> the service asks a read's own column's sky level on its caller's thread,
> which for a script is the adapter's hand-off.
>
> Revised after readiness round 1 and approved in round 2 (2026-12-19):
> the body names the Matrix example's exact lists of codes as changed, and
> claims no log line. Merged as PR #961 (`36d0013ba`, 2026-12-19) after one
> review round with no findings. `generator_failure` is the nineteenth
> code, declared last by the six calls. The service lost
> `creatorRecipeLeaseSTM`, `attachRecipeArenaWith` and
> `attachRecipeArenaFromWith`. A region call over a function arena needed
> no code: it is the service's refusal until WGS-6 (#962).

- **Outcome:** a Lua instance attached to an arena its host opened over a
  generator reads and edits it through `api.terrain` unchanged.
- **Scope:** the Lua terrain adapter over a host-published function arena;
  `api.terrain.open` is untouched.
- **Phase:** 4
- **Depends on:** WGS-34
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-6, D-8
- **Acceptance signals:** new read and edit examples pass over a
  host-published function arena, against values the tests state.
- **Out of scope:** generators written in Lua; moving existing suites
  (WGS-11); the region reply over a function arena (WGS-6).
- **Open questions:** `None`

### WGS-11. Move the Lua terrain suites onto a host-opened function arena

> Depends on WGS-6 as well (manager, 2026-12-19): four of its modules make
> a script's region call (`Region`, and `Corners`, `Narrowing` and
> `Replacement` in places), and a regional copy of a function arena exists
> only after WGS-6.
>
> For #973 the owner approved three test configuration figures (KR,
> 2026-12-20). Use four query regions in example 051, three client
> places in 125 and the existing maximum packed chunk size in place
> of zero chunk provision. With chunks enabled, use the default
> staging bank in `Support.tightRigConfig` to fund both analysis
> reservations.

- **Outcome:** every Lua terrain example reaches its arena by attaching to
  one the host opened over a function.
- **Scope:** the `lua-engine` terrain examples that opened their arena with a
  recipe table move onto a host-opened function arena; the examples whose
  subject is the recipe table (the open's own admission, naming and decoding)
  are deleted (D-8 as amended).
- **Phase:** 4
- **Depends on:** WGS-6, WGS-7, WGS-8
- **Ordering:** `not on the critical path`
- **Relevant decisions:** D-6, D-8
- **Acceptance signals:** no Lua terrain example calls `api.terrain.open`;
  every example present before the slice is moved onto a host-opened
  function arena or deleted under the owner's rule (D-8 as amended), and
  listed in the pull request with what became of it.
- **Out of scope:** changing or removing `api.terrain.open`.
- **Open questions:** `None`
