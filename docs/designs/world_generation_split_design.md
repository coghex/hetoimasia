# World generation split design

Widdershins needs big worlds, Synarchy-style: ground produced when it is
needed, held in memory within a budget, dropped when the budget is full and
rebuilt on demand (request `user-het-worldgen-20261206`). The owner has not
decided what world generation should be. The first decision is the split: what
belongs in hetoimasia, a generic engine, and what belongs in Widdershins, the
game. This document says what exists, what the goal still needs, four ways to
split, a recommendation and the questions only the owner can answer. It decides
nothing, approves no cap, budget or issue, and does not design the generator.

Design state: `exploring`

Status legend: `[ ]` unprocessed · `[#N]` linked to issue N · `[no-issue]`
reviewed and deliberately not tracked separately · `[deferred]` blocked on a
concrete precondition

## Processing status

- [ ] EPIC. Open a terrain arena over a game-supplied generator

The epic's title and every slice wait for Q-1 to Q-3; the title above assumes
the recommended option B.

## Epic contract

Provisional: it assumes option B and is rewritten if Q-1 chooses otherwise.

- **Goal:** a game opens a world whose untouched ground comes from a generator
  the game supplies. The engine produces chunks from it on demand, keeps them
  inside its memory budget, drops and rebuilds them, and stores only what
  changed.
- **Done when:** a world too large to write out opens without generating it;
  travelling across it keeps resident terrain at the budget; a chunk dropped
  and rebuilt reads the same, edits included; discovery, edits, snapshots and
  rendering behave over generated ground as they do over a recipe today.
- **Users and operators:** Widdershins, through the native terrain service.
- **Arc label:** None proposed.

## Given with the request

Owner direction relayed by the hetoimasia manager; none of it is reopened here.

- Big worlds. Chunks are produced when needed, held within a budget, offloaded
  when it is full and reloaded on demand. Writing the whole world out at
  generation does not work.
- The owner's starting idea (2026-12-06) is a candidate, not a decision:
  Widdershins assembles a pure function describing the base terrain, and
  hetoimasia accepts it and defines the tile data from it.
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
  between; a stored edit file is never opened over a different tag.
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

## Recommendation

**Option B, the owner's idea, with an explicit contract.** The engine already
owns the hard half (budget, drop, rebuild, edits on disk) and already treats
untouched ground as something to recompute. B replaces only what is
recomputed. The generator, its seed, its content and its memory stay in
Widdershins, where they can change without an engine change. C puts game
design into the engine. D throws away the terrain service. A is the status quo
and cannot reach a big world.

The recipe stays. It becomes the simplest kind of source, for arenas, tests and
Lua, beside the generated kind.

Two things from Synarchy should be carried over deliberately, and neither
belongs in the engine: the two-stage shape (a compact foundation, then a pure
function per chunk), and the warning that the foundation, not the chunks, was
the memory problem. The engine's budget covers chunks. Widdershins' foundation
is outside it and needs its own bound.

## Proposals

Not decisions. Each stands only if Q-1 chooses B.

- **P-1. One source interface, two kinds.** A source answers "what is this
  column's stack"; the recipe and a generator are the two kinds. Every read
  path keeps one rule.
- **P-2. The generator states its bounds.** The lowest and highest levels
  where anything varies, and its materials, up front. Reads that walk a column
  or look for a surface stay bounded without calling the function to find out.
- **P-3. Generation runs as bounded load work off the owner thread**, charged
  to the existing banks like a storage read. No separate budget for it.
- **P-4. The engine checks every answer** (known materials, valid shapes,
  ordered stacks, inside the stated bounds, the Q-2 promise) and fails that
  load with a typed error. It never substitutes air or the recipe.
- **P-5. The tag is recorded with the arena** and compared at every later open
  of stored edits. The engine never interprets it.
- **P-6. Native only.** A generator is a Haskell value the game's host passes
  at open. Lua keeps recipe tables (Q-6).

## Decisions

None yet.

## Open questions

### Q-1. Who makes the untouched ground?

- **A.** The game, ahead of time, as a finished list. Cannot reach a big world.
- **B.** The game, as a function the engine calls when it needs ground.
- **C.** The engine, from parameters the game supplies.
- **D.** The game, and it also stores and streams chunks itself.

Recommendation: **B.** Every other question below assumes it.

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

Recommendation: **(a) now**, with (b) left possible later. It is the difference
between a world with surface terrain plus placed underground sites, and a
world with natural cave networks to break into. Overhangs and open cave mouths
are a generator question for later; (a) as worded excludes them.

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

Recommendation: **(a)**, and saves themselves stay a separate arc. This arc
only records the tag so that arc is not blocked.

### Q-4. Rebuild a dropped chunk every time, or keep generated chunks on disk?

- **(a) Rebuild.** Nothing extra on disk; returning to a place costs
  generation time again.
- **(b) Keep a disk cache of generated chunks.** Faster returns, more disk, and
  a second copy that can disagree with the generator.

Recommendation: **(a)**. Add (b) only if a measurement of the real generator
shows rebuilds are too slow. Synarchy designed (b), then withdrew it for want
of that measurement.

### Q-5. Should the engine offer generation helpers?

Seeded noise and random streams are generic, and the vision already asks for
owned seeded streams. The engine could ship them as an optional library that a
game's function uses.

Recommendation: **not in this arc.** Widdershins writes what it needs. If a
second consumer wants the same pieces, lift them then. This is not option C:
the function stays the game's.

### Q-6. Who may write a generator?

- **(a) The game's Haskell code only.** Lua and mods keep recipe tables.
- **(b) Lua too.** A Lua function cannot be called from the terrain threads
  and cannot be trusted to repeat itself, so this needs its own design.

Recommendation: **(a)**.

### Q-7. Does untouched generated ground count as grounded?

For Widdershins 083, and decided there. Recorded here because a yes asks the
engine for one new answer: "has anything in this area been edited?", cheap and
independent of what is loaded. Under Q-2 (a) the rule is sound by
construction.

Recommendation: **yes**, and the engine answer is a slice of this arc.

## Verification strategy

Arc-level signals, assuming B; issue acceptance is written during processing.

- Equivalence: a recipe and a generator that describe the same ground give the
  same cell, column, surface, snapshot and knowledge answers.
- Drop and rebuild: a chunk dropped and rebuilt reads the same, edits included,
  over a generator whose calls are counted to show untouched ground was
  regenerated and never stored.
- A bad generator answer fails its load with a typed error and leaves the
  arena readable.
- A mismatched tag is refused at open.
- Pure parts in `hetoimasia-terrain`'s suite, service parts in
  `terrain-runtime`'s; test generators are small labelled fixtures, never game
  content. Generation time is reported, never asserted.

## Delivery plan

Not sliced. Slices wait for Q-1 to Q-3. Expected shape under B, as orientation
only: the source interface and bounds in the pure kernel; discovery over a
generated source under the Q-2 answer; generation as load work off the owner
thread; the tag recorded and compared; the "edited here?" answer. Writing the
generator and adopting it are Widdershins' own tracker.

Risk to carry into slicing: discovery compresses its answers by leaning on the
recipe's regularity (`T:1231-1240`). Over generated ground every column
differs, so its cost per chunk needs measuring before a figure is promised.
