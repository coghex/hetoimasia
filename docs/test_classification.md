# Test classification

Owner policy: routine validation should exercise quick, important contracts. Long
real-time waits, unusual display-server behavior, deliberate nontermination, and
platform feasibility experiments belong in optional local probes. A relevant source
change alone does not request those probes; a direct request or an explicitly invoked
coordinated `$test` run can select one. Keep fast regressions for serious failure
paths: cancellation, cleanup, ownership, and resource safety remain important even
when failures are rare.

## Three selection tiers

| Tier | Current coverage | Selection |
| --- | --- | --- |
| Always-required evidence | Foundation, runtime, headless GLFW, console; warning-clean build and console smoke | Catalog `floor`; CI may reuse compatible passing evidence |
| Required when relevant | Every other non-optional group that applies to the plan's platform | Changed component/dependency inputs, explicit request, policy change, or conservative unknown-input fallback |
| Optional probes | Display-helper quirks/deadlines, Lua nontermination, platform feasibility, full depth, manual interaction | Explicit selection only; never promoted by affected inputs or fallback |

These are selection rules, not languages. The registered tests and probes use Hspec.
Use Hspec where practical, and Python only for a boundary Hspec cannot reasonably
exercise, documenting why.

There is no single generic Cabal test executable; ownership stays with each package.
Local agents run focused examples and suites appropriate to their changes: the
mandatory CI evidence floor is not an instruction to repeat every suite locally after
every edit. **`cabal test all` ignores catalog optionality and may execute every
buildable probe.** Use named suites and selectors instead.

## Audited routine inventory

[validation.md](validation.md#the-registered-groups) lists every group with its suite
and tier, and [test_suites.md](test_suites.md) says what each suite owns. What
classification adds:

| Suite / group | Note |
| --- | --- |
| `lua-host-tests` / `test.scripting-lua` | Quick allocation-failure and foreign-call progress checks stay here; deliberate nontermination does not. |
| `glfw-native-tests` / `test.glfw-native` | Real session integration on isolated X11 in CI. |
| Native Wayland selection / `test.glfw-wayland` | Required when affected, on the isolated headless compositor; never a due probe of `$test`, because CI owns that signal; the lab has it as a Linux-only CI suite. |
| `hetoimasia-tests` (full build) and the other headless suites / `test.vulkan-headless` | They link the Vulkan loader but open no window, device or session and read no consent. |
| `run-native-tests` / `test.vulkan-run-native` | Desktop consent on macOS, an isolated X11 display on Linux. The supervised macOS close of the actual command is a local run, not a catalog example. |
| `workflow-tests` / `test.workflow` | Its two runner contracts with one-second test deadlines (a timeout kills descendants, a child ignoring TERM included) protect CI's execution boundary and are not the display-helper experiments that exhaust production startup deadlines. |

The native GLFW suite retains one deliberately non-exiting child: the private-session
launcher's deadline contract, that a child still running at its deadline is terminated
with its process group, reaped, and failed whatever success it printed first. It has its
own five-second deadline rather than the 120-second one of every other private child.

The native suite's physical monitor hotplug and owner-loop interaction examples remain
inactive unless their dedicated environment variables request them, and run only when the
owner asks for them. Ordinary native integration returns when the observed condition
occurs; **a timeout is failure, not the intended successful path**. Local desktop execution
takes the per-command opt-in; the owner's standing approval covers runs an issue or pull
request needs.

Only `terrain-runtime-tests` has [stated time figures](#the-suites-budget-and-its-parallel-group).
External-client compiler checks explain much of the core suites' time, protect real package
boundaries, and remain required. Splitting probes does not solve an ordinary example hanging
during protected cleanup.

## Exhaustive CPU families

A CPU family whose assertion is backed by a negative control, a mutation or an independent
oracle, or that closes a class of defects, may keep a bounded representative in its routine
suite while its exhaustive depth is an optional probe. The representative:

- is a fixed, deterministic, **strictly smaller** set of the family's parameters: a proper
  subset of its seeds, limits, progress points and histories, or a strictly smaller scalar
  with the same generator and seed for a history length or a fixture size;
- keeps every assertion of the original, and catches every control recorded for the family;
- keeps every reach assertion. A class stated absolutely, such as a tree height or a
  collapsed root, is never rescaled; a literal that only restates a fixture's scale is
  restated beside the original.

An example that encodes a reviewer's exact failing sequence stays routine at full strength,
and so do the fast failure paths above. The full depth is one probe selection, so the routine
run plus the probe run executes everything the unreduced suite did; no family leaves the
routine suite.

`terrain-runtime-tests` applies this to the temporary store's long families (tree histories,
the large and scattered stores, the facade's caller protocol from every starting work limit,
the ownership history, the re-sealed-byte fuzz, the evidence printer) and the regional
snapshots' every-cell oracle ([what the routine run compares](test_suites.md#the-terrain-suites));
`terrain-runtime-full-depth-tests` runs them at their original parameters. [The evidence](evidence/terrain/suite-budget/README.md) lists each family's
routine and full parameters and the controls each representative catches.

**One exception, by the owner's decision:** the owner's loop running the maintenance a removal
needs first, ahead of it. Its trigger is a fixed store bound (the retirement backlog or the
loose list) that only about 64 MiB of retired history reaches, so it has no routine
representative, although it encodes a reviewer's exact failing sequence. The routine suite
keeps instead the suite-wide check that the owner never chooses the same work again with
nothing changed.

### The suite's budget and its parallel group

`terrain-runtime-tests` has stated time figures; this document states none for any other
suite (a catalog deadline or a probe's run bound is not such a figure), and a project-wide
budget is the owner's.

| What | Figure |
| --- | --- |
| The whole process, launch to exit, fixture construction included, on the machine that produced the baseline figures | 240 s |
| The group's own "Finished in" line in CI | 540 s |
| A run that selects no example | 10 s |

**The figures are reported, never pass conditions**: no review, acceptance or merge waits on
them. An agent that sees one exceeded tells the owner, with the figure, the run and the phase
markers. A figure from a runner slow across every group is recorded beside that slowdown. The
figures are fixed here, not renegotiated by a change.

A large fixture is built by the first example that reads it, and **no construction work happens
while the spec tree is built**, which keeps a focused or empty selection cheap. Each build
prints one `FIXTURE built` line.

The pure store families run in parallel at the level of the test runner, each example on its
own core:

- An example may run in parallel only if it touches no file, thread, clock, runtime statistic
  or shared mutable state. A fixture it reads is immutable and built once.
- Everything that measures the process or depends on scheduling runs sequentially, on exactly
  one capability, after the group and never beside a parallel example: every heap or allocation
  measurement, every storage and service example, and the examples that compile an external
  client.
- The parallel modules are named in one place, `Test.TerrainRuntime.Parallel`, with the reason
  each qualifies.
- The suite asserts the isolation itself (`Test.TerrainRuntime.Isolation`): every parallel
  example, its setup and its cleanup on every exit is counted, and every sequential example and
  every lazily built measurement fails if a parallel example is running or more than one
  capability is active.
- It stays one executable with one "Finished in" line and the unchanged catalog command. `Main`
  sets the runner's job count to the processor count up to 16 (`--jobs N` replaces it) and the
  capability count to the job count for the group; the guard returns the runtime to one
  capability before each sequential example. The run prints the counts it used.
- Seeds stay fixed and results deterministic. Every printed line starts a line and ends whole:
  the parallel examples and the runner's formatter share one lock (`Test.TerrainRuntime.Output`),
  and the suite checks this with the formatters the runner can select.

### The multi-capability pass

On one capability threads interleave and never execute at the same instant. So the concurrent
examples of `terrain-runtime-tests`, and the terrain set of `lua-engine-tests`, run a second
time, last, on **2 capabilities**, beside nothing and after every other example, under the label
`The multi-capability pass`: the same examples, the same assertions, in the same executable. The
lab selects them by exact path, and the one-capability pass keeps its gated orders unchanged.

**In `terrain-runtime-tests`** the pass repeats an example when its guarantee depends on
concurrency (owner decision): independent progress, contention, an in-flight state, overlapping
authority or lifetimes, thread ownership, scheduling, a held gate, cancellation, faults or
cleanup races. A check of a completed value, a stable refusal, a delivered footprint or the state
after everything is at rest runs in the first pass only, even where it drives the real service and
its workers.

- The selection is made in one place, `Test.TerrainRuntime.Concurrent`, by construction: a module
  is whole in the pass or whole out of it, or it exports named fragments and each is declared
  repeated or first-pass-only there, with a reason for both parts. **Never select by a name's
  text, a position, a time or a number of examples.** `Test.TerrainRuntime.Pass` compares the
  pass's paths with the declared ones.
- **Nothing that measures the process may join it**: a live-heap, allocation or runtime-statistic
  reading is valid on one capability only, and asserts it. The pure families and the examples that
  compile an external client stay out.
- The suite fails by itself if fewer capabilities are in force than the pass claims.

**In `lua-engine-tests`** the set is named in `Test.LuaEngine.Terrain.Spec`: every module of
`Test/LuaEngine/Terrain/` and the pump their scripts are stepped with. In its place each example
runs on one capability, with the count put back after it; the pass runs every example of the set
once. The suite has no parallel group or measurement phase, so the setting reaches only the pass.

**The pass's capability count** is one setting shared by both suites
(`Test.Support.Capabilities`): `HETOIMASIA_CONCURRENT_PASS_CAPABILITIES` when set, else the count
the process started with when it is 2 or more, else 2.

- A count below 2, or not a whole number, ends the run with status 2 before any example.
- `quruntul flake --target ... --rts-capabilities K` passes `+RTS -NK`, which therefore sets the
  pass's count and nothing else; the parallel group, the sequential examples and the measurements
  keep their own. The run prints `PASS multi-capability: requested=K (+RTS -N) effective=K`.
- An explicit `-N1` cannot be told from the runtime default and selects 2.
- A count above the machine's cores is time-sliced, not simultaneous.

The by-hand control, in no routine group, shows what the pass can see and one capability cannot:
`terrain-runtime-tests --capability-control +RTS -N<K> -RTS` runs two owned threads that must each
be inside a region at the same instant on different capabilities. It completes at `-N2` and `-N4`
and fails by its own read bound at `-N1`.

## Local probe inventory

All ten catalog groups below have `optional: true`, `category: probe`, and no CI worker
assignment. **They must not be named in a PR `validation-request` block**, because a hosted plan
cannot route them, and `all-hspec`, which includes them, must not be used there either.

The commands are `cabal test SUITE --test-show-details=direct`, with
`--project-file cabal.project.cpu` for the two terrain probes.

| Stable local test ID / catalog group | Suite | Cost and question |
| --- | --- | --- |
| `probe:x11-helper` / `test.x11-helper` | `x11-helper-tests` | About 3.7 minutes, stub programs, no desktop; startup failures, deadline exhaustion, and cleanup. The helper runs on a `Test.Support.Subprocess.Host` whose scope is the display's, with a 120 s run bound each. |
| `probe:wayland-helper` / `test.wayland-helper` | `wayland-helper-tests` | Stub programs, no desktop, including a ten-second readiness deadline; isolated socket environment and cleanup. The host's scope is the session's, with the same bound. |
| `probe:lua-nontermination` / `test.lua-hazard` | `hetoimasia-scripting-lua:lua-hazard-probes` | Five-second cancellation observation of deliberately nonterminating Lua in a child that the probe terminates. |
| `probe:lua-forced-exit` / `test.lua-forced-exit` | `hetoimasia:lua-forced-exit-probe` | The `lua` subcommand's second SIGINT or SIGTERM during an orderly stop that never returns exits 130 promptly, in a child the probe kills and reaps itself. |
| `probe:lua-domains-profile` / `test.lua-domains-profile` | `hetoimasia-sample-lua-domains:lua-domains-profile` | A few seconds; bounded workloads of the two-domain sample print one record each and **assert no number**: the UI's update cadence while gameplay is idle, held and CPU-bound, gameplay's throughput with the UI idle and busy, the scheduler's counters, the RTS statistics (`-T`), and the qualification runs repeated fifty times each with how many matched the baseline's digest trace. |
| `probe:lua-confinement-linux` / `test.lua-confinement-linux` | `hetoimasia-scripting-lua:linux-confinement-probe` | Linux only; confinement, limits, isolation, and lifetime feasibility. Missing prerequisites can leave evidence unproven. |
| `probe:lua-confinement-macos` / `test.macos-confinement` | `hetoimasia-scripting-lua:macos-confinement-probe` | Darwin only; confinement and resource-limit feasibility using unsupported interfaces. |
| `probe:terrain-storage-qualification` / `test.terrain-storage-qualification` | `hetoimasia-terrain-runtime:terrain-storage-probe` | Darwin and Linux; a few seconds, but it needs a fixture first; [below](#the-storage-qualification-fixture). |
| `probe:terrain-runtime-full-depth` / `test.terrain-runtime-full-depth` | `hetoimasia-terrain-runtime:terrain-runtime-full-depth-tests` | About 20 minutes; no file, thread or clock. One example reads the runtime's allocation counters, so it runs alone on one capability. Does every [exhaustive family](#exhaustive-cpu-families) hold at its complete original parameters, and does the TRA-20 evidence printer print the figures its record quotes? |
| `probe:run-native-repeat` / `test.run-native-repeat` | `hetoimasia:run-native-repeat-probe`, with `HETOIMASIA_NATIVE_SESSION=desktop` | Darwin only, up to an hour, **windows on the desktop for the whole batch**; [below](#the-native-repeat-batch). |

Use `--project-file cabal.project.cpu` with the others too when the GLFW SDK is unavailable. The
catalog command deadlines include compilation overhead; they are not the probes' expected execution
times.

Both confinement verdicts remain inconclusive. Read
[Linux's verdict](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/lua_linux_confinement_verdict.md)
or [macOS's verdict](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/macos_confinement_verdict.md)
before selecting or interpreting the experiment. **Optionality does not turn an inconclusive result
into a supported security boundary.**

### The storage qualification fixture

The fixture is a capped, disposable volume made by `tools/terrain-storage/macos-fixture.sh` (an APFS
disk image) or `tools/terrain-storage/linux-fixture.sh` (a loop-mounted ext4 image; the one step that
needs guest root), named by the pointer file the script writes. **The probe fills that volume.** A
missing or mismatched fixture fails the run. It asks whether the real filesystem honours the native
reservation, the overhead it reports, writes and rewrites throughout the reserved range with the rest
of the volume exhausted, growth and release failures, and reclamation after the last close.

### The native repeat batch

It runs the complete `run-native-tests` profile N times (default 59), one at a time, to observe the
`glfwInit` hang (#586).

- A run counts as passed only when it ran the profile's expected number of examples.
- A run that exceeds its bound (45 seconds by default) is sampled once, stopped by pid with everything it started,
  and counts as a hang, as does a run the initialization deadline ended.
- The report gives N, the detection confidence (1 - 0.95^N, 95.15% at 59), and how many runs passed, hung and failed, and keeps every run's output and samples. The
  confidence is that of N independent runs at an assumed, unchanged failure probability of
  5% a run: **detection power, not proof** that initialization cannot hang.
- Everything a run, a sampler or a preparation started is found by process group, so a child that a
  passing run left behind is stopped and counted. A batch that cannot reclaim stops, and a cancelled
  one reports what it has.
- The probe first builds the suite and the product executable of the checkout it runs, and keeps that
  output, so a stale binary is never measured as the revision.
- The examples of the probe's own machinery run `/bin/sh` children with no native session; only the
  batch opens the desktop.

| Variable | Meaning |
| --- | --- |
| `HETOIMASIA_REPEAT_RUNS` | N, default 59 |
| `HETOIMASIA_REPEAT_BOUND_SECONDS` | One run's bound, default 45 |
| `HETOIMASIA_REPEAT_EXAMPLES` | The profile's example count, default 59; not N |
| `HETOIMASIA_REPEAT_OUTPUT` | Where each run's output, samples and the report are kept |
| `HETOIMASIA_REPEAT_UNTIL_HANG=1` | Run an unfixed revision until its first hang |
| `HETOIMASIA_REPEAT_CHECKOUT` | The checkout to build and run |

### Outside the catalog

- **Native owner-loop interaction and physical monitor hotplug**: select only when a human will perform
  the interaction and has approved the desktop session; see
  [GLFW's native suite](glfw.md#the-native-suite).
- **`lua-hazard callback-cancellation`**: an unsupported-path manual diagnostic with potentially variable
  or crashing outcomes; not a pass/fail regression.
- **The complete terrain material qualification** (TRA-17, Q-13):

  ```sh
  HETOIMASIA_NATIVE_SESSION=desktop bash tools/vulkan/run.sh native hetoimasia-gpu-vulkan-glfw:test:vulkan-native-tests -- --private-roots tra17-terrain
  ```

  The full matrix and every negative control, judged against the render-2d oracle and an independent hand
  model on a real `D32_SFLOAT` depth image. It opens no window, and is excluded from `--complete` by name
  (`optInScenarios`). Its bounded selection, `tra17-terrain-ci`, is the required scenario of
  `test.vulkan-native` and `test.vulkan-wayland`; a passing explicit run of the full command is the
  qualification record, and **moving it out of routine CI does not waive it**.
- **The allocator probe**, on request and on a quiet machine; each mode takes a few minutes after the build:

  ```sh
  bash tools/vulkan/run.sh test hetoimasia-gpu-vulkan-native:test:allocator-parity-probe
  ```

  By default it qualifies the production VMA integration on a windowless device, once per binding variant
  with `HETOIMASIA_VMA_FOREIGN_CALLS` unset or `safe`; with `-- --virtual-block-parity` it measures an owned
  allocator against VMA (both records are listed in [removed_records.md](removed_records.md)). It opens no
  window and reports figures rather than Hspec examples.
- **The [toolchain qualification](toolchain.md)**: follow its own platform and consent rules.

The two Vulkan commands are deliberately not catalog groups: only the five existing Vulkan groups may run a
Vulkan-project command.

## Coordinated local selection

Local test and flake work runs through the external [quruntul](https://github.com/coghex/quruntul) lab.
[`.quruntul/adapter.py`](../.quruntul/adapter.py) describes this repository to it, deriving every suite from
`tools/validation/catalog.json`:

- Each Hspec test component a group runs is one suite: a probe when its group is optional, `category: probe`
  and routed to no CI worker, and a CI suite otherwise.
- A group that narrows a shared executable with `--match` is its own suite. `test.glfw-wayland` becomes
  `glfw-native-tests:glfw-wayland`, run under `tools/display/wayland.sh`, Linux only; the executable's
  unnarrowed suite skips those examples, so each example is measured in exactly one profile.
- A group whose own command starts the compositor around the whole executable is a profile too:
  `test.vulkan-wayland` becomes `vulkan-native-tests:vulkan-wayland`, Linux only.
- The adapter builds each suite the way its group does, and launches native Vulkan suites through
  `tools/vulkan/run.sh native`, so the source-digest and revision provenance reach the suite.
- Builds and trials run on the pinned toolchain. When the `ghc` or `cabal` on `PATH` is not
  [the pin](toolchain.md), the adapter puts a cached directory of links to ghcup's versioned binaries first on
  that run's `PATH`, and refuses when they are not installed.

The `Quruntul adapter` examples of `workflow-tests` check that it still agrees with the catalog.

A suite counts as "changed since it last ran" when its identity differs from the one its last observation
recorded. That identity covers:

- the suite's sources: the adapter, the component's and group's declared inputs, and its selector options;
- how the suite runs, as the catalog and `.github/workflows/validation.yml` decide it: its trial deadline (the
  group's `timeout_seconds`, held between 60 and 3600 seconds), its `preparation` command (not that command's deadline), its display (a Wayland compositor from
  the workflow or the group's own command, an isolated desktop display from a `display` runner, or none) and
  whether it needs the desktop, its launch path (direct or through `tools/vulkan/run.sh native`), its platforms, and whether it is a probe or a CI suite.

Only the effective values count: a timeout edit that leaves the trial deadline where it was, a routing edit that
leaves the suite's kind, or an edit to another group or to text the adapter does not read changes nothing. A change to the resulting identity makes the probe
due again, however recently it last ran. `test.workflow` reads the catalog and the
workflow as inputs, so any edit to them changes its own suite.

- **`$test`** runs one due probe: never run, changed since it last ran, or last observed more than a week ago. It
  never runs a CI suite. `$test N` runs N in sequence. Each run leaves a report whose observations `$assess-tests`
  verifies and turns into issues on approval. When nothing is due, the skill proposes one missing probe for
  approval rather than inventing work.
- **`$flake`** measures every test, CI suites included, **once**: a new example runs in a batch of fresh-seeded
  trials and becomes `stable` or `flaky`. A stable test is not re-measured unless the owner marks it flaky after a
  real failure. `$deflake` fixes flaky tests through ordinary pull requests carrying before/after batches.

quruntul's ledger, claims, run evidence and readable `ledger.md` live under the common Git directory's
`quruntul/`. It is local evidence, **never a CI receipt**. Native desktop suites follow AGENTS.md's desktop rules;
the owner's decision lets a `$flake` batch run them, one window-opening batch at a time.

## Remaining harness improvement

An ordinary failing example should not hold a local agent for minutes. The recommended follow-up, not implemented, is
process isolation for cancellation-sensitive examples, with compilation outside the execution deadline, live example
identification, a short watchdog, bounded TERM grace, and KILL of only the owned process group. No automatic retry.
Validate deliberate hangs and escalation in a separately selected optional probe. **Do not weaken production retirement
or resource cleanup guarantees to let a test return.**

The existing in-process timeout ceilings stay. The one the Lua runtime adapter's examples use
(`Test.LuaRuntime.Support.bounded`) does not rely on a single interruption, because a protected wait takes the
exception and carries on:

- it interrupts the example again every ten seconds (at most the limit) until the example has ended, and opens the
  gates the example registered from a thread of its own;
- it fails an example that returns only after its bound expired;
- a failure the example raised itself after its gates were opened is reported with the expiry, not in its place.

A thread that cannot be interrupted at all, or an example of another suite whose bound is a single `timeout`, is still
not ended by it. The lab provides an external guardian for its selected child executions, including parent-death
cleanup; ordinary direct Cabal test commands do not use it.
