# Test suites

Choose what to run with
`python3 tools/validation/plan.py --base origin/master --head HEAD`
([validation.md](validation.md)); the tiers and the `$test` probe inventory
are in [test_classification.md](test_classification.md).

## Focused suites

```sh
cabal test hetoimasia-foundation:foundation-tests --test-show-details=direct
cabal test hetoimasia-runtime:runtime-tests --test-show-details=direct
cabal test hetoimasia-glfw:glfw-tests --test-show-details=direct
cabal test hetoimasia-scripting-lua:lua-host-tests --test-show-details=direct
cabal test hetoimasia-scripting-lua:lua-runtime-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-lua-engine:lua-engine-tests --test-show-details=direct
cabal test hetoimasia-gpu-vulkan-model:gpu-model-tests --test-show-details=direct
cabal test hetoimasia-gpu-vulkan-diagnostics:diagnostics-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-math:math-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-terrain:terrain-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-terrain-render-2d:terrain-render-2d-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-terrain-runtime:terrain-runtime-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-terrain-runtime:terrain-runtime-full-depth-tests --test-show-details=direct   # optional probe: the store families at full depth
cabal test --project-file cabal.project.cpu hetoimasia-content:content-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-asset-image:asset-image-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-render-api:render-api-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-render-2d:render-2d-tests --test-show-details=direct
cabal test --project-file cabal.project.cpu hetoimasia-render-2d-oracle:render-2d-oracle-tests --test-show-details=direct
cabal test hetoimasia-tests --test-show-details=direct
```

`gpu-model-tests` and `diagnostics-tests` also run with
`--project-file cabal.project.cpu`, which is the command of their validation groups
(`test.vulkan`, `test.vulkan-diagnostics`). The ordinary command above checks the
suite's contract; the CPU project also proves that the suite needs no native SDK.

## Platform-only confinement probes

Both are optional, local-only feasibility probes, and both verdicts are
`inconclusive`: read the verdict before building on either. A pull-request request
block must name neither of them nor `all-hspec`.

- **Linux only**, group `test.lua-confinement-linux`:
  `cabal test hetoimasia-scripting-lua:linux-confinement-probe --test-show-details=direct`.
  A green run is evidence rather than a verdict: where the machine cannot install
  the profile, every experiment reports itself unproven.
  [Its verdict](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/lua_linux_confinement_verdict.md).
- **macOS only**, group `test.macos-confinement`:
  `cabal test hetoimasia-scripting-lua:macos-confinement-probe --test-show-details=direct`.
  The library owns its two threads with `base` alone, and `Test.MacOS.Ownership`
  (`--test-options='--match "#598"'`) judges both.
  [Its verdict](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/macos_confinement_verdict.md).

Their components are not built on the other platform.

## Which suite owns what

- **Tests belong to the package whose contract they assert.** A new example goes in
  the component spec that owns the behaviour, beside that component's own helpers. A
  domain fixture stays there too, not in `hetoimasia-test-support`.
- Run one component with `--test-options='--match <Component>'` on the suite that
  owns it. **A selector that matches no example fails the suite** rather than
  reporting a silent pass.
- **Every new helper thread and subprocess is an owned start**; see
  [Owned helpers](#owned-helpers). The sites that remain are the guard's known-debt
  baseline, to be removed and not extended.

| Suite | Where | Owns |
| --- | --- | --- |
| `foundation-tests` | `packages/foundation/test/` | `Logging`, `Resources`, `Failures`, `Recovery`, `Workers`, `Messaging`, `Time`, `Ownership`. Depends on no runtime, GLFW, or console code. |
| `runtime-tests` | `packages/runtime/test/` | The `Runtime` group: runner, lifecycle, logging lifetime, reporting, supervision, inbox services, opacity, resource smoke, supervised channel and snapshot waits, against real foundation services. Depends on no GLFW or console code. |
| `glfw-tests` | `packages/glfw/test/` | Every headless GLFW example, over the test seam. It initializes no GLFW and needs no display. |
| `glfw-native-tests` | `packages/glfw/native-tests/` | Every GLFW example that needs a real native session. |
| `hetoimasia-tests` | `test/` | `Console`, and in the full-product build `Run`; [below](#the-root-suite). |
| `lua-host-tests` | `packages/scripting-lua/test/` | The Lua bridge and `Protocol`; [below](#the-lua-suites). |
| `lua-runtime-tests` | `packages/scripting-lua/runtime-lua-test/` | The runtime adapter; [below](#the-lua-suites). |
| `lua-engine-tests` | `packages/lua-engine/test/` | The Lua-first engine; [below](#the-lua-suites). |
| `content-tests` | `packages/content/test/` | Anchored native roots, the logical identity policy, the bounded inventory and verified reads, over temporary trees each example owns. Components: `Roots`, `Links`, `Reading`, `Enumeration`, `Lifecycle`, `Opacity`, `Identity`, and `Inventory` (`Scan`, `Limits`, `Changes`, `Aliases`, `Reading`, `Lifecycle`, `Inventory boundary`). |
| `asset-image-tests` | `packages/asset-image/test/` | The image codecs, the bounded PNG preflight and decoder, and, in `Test.Asset.Image.DataMap`, the `DecodeData` policy, the binary-coverage plane, the exact normalized sampling rule and the `unit-normal-rgb-v1` validator. |
| `terrain-tests` | `packages/terrain/test/` | The pure terrain kernel, discovery included; [below](#the-terrain-suites). |
| `terrain-render-2d-tests` | `packages/terrain-render-2d/test/` | The pure planner and picker, the terrain material's model, and the map assets; [below](#the-terrain-suites). |
| `terrain-runtime-tests` | `packages/terrain-runtime/test/` | The terrain service, its temporary store and its storage backend; [below](#the-terrain-suites). |
| `workflow-tests` | `tools/test/` | The workflow tooling, the shared owned-thread and owned-subprocess facilities, and the guard that keeps test sources using them. |

The other suites. A command that is not written here is in
[Focused suites](#focused-suites) or is the one of the named validation group; a local
probe's command and conditions are in
[the probe inventory](test_classification.md#local-probe-inventory).

| Suite | Where | Owns | Must not | Command or group |
| --- | --- | --- | --- | --- |
| `math-tests` | `packages/math/` | vector, matrix, transform and projection contracts | need a native prerequisite | `test.math` |
| `gpu-model-tests` | `packages/gpu-vulkan/model/` | the pure retention and frame model, with scripted time | use a Vulkan device | `test.vulkan` |
| `diagnostics-tests` | `packages/gpu-vulkan/diagnostics/` | the C validation capture and its diagnostic lifetime, with injected sinks | use a Vulkan device | `test.vulkan-diagnostics` |
| `render-api-tests` | `packages/render-api/` | the texture handle and its external-client boundary | need a native prerequisite | `test.render-api` |
| `render-2d-tests` | `packages/render-2d/` | snapshot validation, the view mapping, the instance layout, opacity | need a native prerequisite | `test.render-2d` |
| `render-2d-oracle-tests` | `packages/render-2d-oracle/` | the oracle's expected pixels, indeterminate cases and refusals | need a native prerequisite | `test.render-2d-oracle` |
| `lua-domains-tests` | `samples/lua-domains/` | the two-domain sample's contract | sleep | `test.lua-domains` |
| `glfw-native-tests` on Wayland | `packages/glfw/native-tests/` | the `GLFW native/on an isolated Wayland session` examples, under `tools/display/wayland.sh` | run outside the isolated compositor | `test.glfw-wayland`; the whole suite is `test.glfw-native`, `cabal test glfw-native-tests` |
| `workflow-tests` | `tools/test/` | see above | | `cabal test workflow-tests` |
| `x11-helper-tests`, `wayland-helper-tests` | `tools/x11-test/`, `tools/wayland-test/` | the display helpers' isolation, failure and cleanup, over stub programs | open a desktop | local probes |
| `lua-hazard-probes` | `packages/scripting-lua/hazard-test/` | deliberately nonterminating Lua in a child | join the routine host suite | local probe |
| `lua-forced-exit-probe` | root package, `probe/` | the forced exit on a second signal during a stuck stop | | local probe |
| `lua-domains-profile` | `samples/lua-domains/` | the sample's profile figures | assert a threshold | local probe |
| `run-native-repeat-probe` | root package, `run-native-repeat/` | repeated full native runs, on Darwin | run without the owner's request: it holds the desktop for the whole batch | local probe |
| `terrain-storage-probe` | `packages/terrain-runtime/probe/` | [below](#the-terrain-suites) | run without its fixture | local probe |
| `allocator-parity-probe` | `packages/gpu-vulkan/native/probe/` | figures of the VMA integration | be a catalog group | [outside the catalog](test_classification.md#outside-the-catalog) |

### The root suite

`hetoimasia-tests` (composed by `Test.Engine.Spec`) is **profile-dependent**:

- In the default and CPU builds it owns only `Console`, the executable's startup and
  exit mapping, run as a child process. It depends on no GLFW package, and its second
  source directory, `test-cpu/`, adds nothing.
- In the full-product build (the Vulkan project, flag `full-product`, group
  `test.vulkan-headless`) it also owns `Run` (`test-full/`): the `hetoimasia run`
  command's grammar and exit status as pure functions, the production host's empty
  request and validation record, the composition over real temporary content with no
  graphics, the built executable's usage, help and boot refusals, and the suite's own
  binary as a child under real signals. None acquires a native session, reads consent
  or opens a window.

### The Lua suites

**`lua-host-tests`** owns the bridge's examples and `Protocol`
(`Test.Lua.Protocol.Spec`), the pure task, admission, request, subscription, epoch,
failure and stop model in the private `model` sublibrary.

- `--match Protocol` constructs no interpreter, and the group's last example reports
  that it acquired none. That report is the suite's whole construction record only
  because **every VM the suite constructs goes through `Test.Lua.Support.acquireVm`**.
- The module loader: `--match "the module loader"`, `"the loader's"`, `"stopping the
  loader"`, `"failures of the engine"`, `"placed roots"`, and `"an export table
  crossing"`.
- `Test.Lua.Boundary.ArgumentChecks` and `Test.Lua.Boundary.ArgumentLimits` own the
  argument checks and the per-binding limits, and `Test.Lua.Boundary.Loader` the
  naming of the module whose code runs.

**`lua-runtime-tests`** (composed by `Test.LuaRuntime.Spec`) owns readiness, identity,
bounded submission, settlement, host failures, stop, independent owners, and the
refused reply wait from a Lua callback, with real VMs under a real `withSupervision`.
It also owns:

| Subject | Module or selector |
| --- | --- |
| the module loader on a scheduled owner | `Test.LuaRuntime.Loading`, `--match 'module loader on a scheduled owner'` |
| the scheduler's `tickQuietBefore` | `Test.LuaRuntime.Scheduler.Requests` |
| the host's opt-in admission, the caller's instance included | `Test.LuaRuntime.Admission.*` |
| the notification of a hook's segments | `Test.LuaRuntime.Instance.Behavior`, `--match 'notification of a hook'` |
| the non-throwing lease borrow | `Test.LuaRuntime.Instance.Lease.*` |
| the elapsed wait through the whole Word64 range | `Test.LuaRuntime.Scheduled.Execution` |
| the shared bounded output | `Test.LuaRuntime.Runner.Output` |
| the adapter's dependency closure, which needs no VM | the suite |

**`lua-engine-tests`** (composed by `Test.LuaEngine.Spec`) starts no window or GPU. Most
examples run real Lua on real supervised owners, over a real content root, inventory and
read pool. Among the injected parts:

- **sessions**: the clock, the timer, the sinks and the held points;
- **requests**: the providers, their banks and the lease resources;
- **textures**: the upload backend, which is a gated fake; the PNG decoder is the real
  bounded one;
- **scenes**: the backend behind real textures and leases, and the sink;
- **modules**: gates in front of the production reader;
- **the facade**: the clock, the timer and the sinks.

Separately compiled clients cover the public boundary, and the data-map one shows that a
client cannot forge a retained texture, an account, a reservation or a version. A new
manifest or profile example belongs here.

| Component | Module or selector |
| --- | --- |
| the manifest, the fixed M1 profile, the package's dependency and import boundary | the configuration specs, pure |
| the manifest and entry boot checkpoint | `Test.LuaEngine.Boot` |
| the session coordinator | `Test.LuaEngine.Session.*`, `--match Session` |
| the M1 request adapter | `Test.LuaEngine.Request.*` |
| the owned texture pipeline | `Test.LuaEngine.Texture.*` |
| data textures and shared versioned coverage | `Test.LuaEngine.Texture.DataMaps`, `--match 'data textures and shared versioned coverage'` |
| the fixed M1 scene schema | `Test.LuaEngine.Scene.*`, `--match Scene` |
| the module coordinator | `Test.LuaEngine.Modules.*`, `--match Modules` |
| the authoring facade | `Test.LuaEngine.Facade.*`, `--match Facade` |
| the host's module loader under the fixed profile | `Test.LuaEngine.Loader`; it starts an in-process Lua owner |
| the terrain calls | `Test.LuaEngine.Terrain.*`, `--match Terrain` |

- **The terrain calls** run real Lua over the production backed terrain service, on
  arenas a native host opens over generated ground (`Test.LuaEngine.Terrain.Support`).
  The host keeps the creator lease and a script attaches by name or through the
  published arena; **no script opens an arena**. Each script is stepped one update at a
  time by the pump of `Test.LuaEngine.Facade.Support`, whose own examples are
  `Test.LuaEngine.Terrain.Pump`.
- Every example of the terrain set (named in `Test.LuaEngine.Terrain.Spec`) runs in its
  place on one capability and once more, last, on 2
  ([the pass](test_classification.md#the-multi-capability-pass)).
- `Test.LuaEngine.Terrain.Storage` and `StorageFaults` inject native faults and causal
  gates through the test-only library `hetoimasia-terrain-runtime:testing`; the fixture
  is `Test.LuaEngine.Terrain.Seam`.

### The terrain suites

**`terrain-tests`.** The knowledge model's contract (initial knowledge, paired removal
and obligation candidates, bounded resumable batches, queries, replay from retained
records, limits and allowances, stale and foreign candidates) belongs to
`Test.Terrain.Discovery`. Its driver and flood-and-knowledge oracle are
`Test.Terrain.DiscoveryHarness`, over the independent portal and flood oracle
`Test.Terrain.ConnectivityOracle`; `Test.Terrain.StatedSource` builds function ground
from data `Test.Terrain.Model` reads.

**`terrain-render-2d-tests`.** Every example reads committed files or writes temporary
directories; none starts a thread, a process or a window.

- `Test.TerrainRender2D.MapAssets` owns the canonical cutout and unit-normal maps under
  `packages/terrain-render-2d/test-data/content/textures/facemap/` and their generator
  `terrain-mapgen`, whose `--check` is read-only. A new asset or generator rule belongs
  there. The loader that consumes the maps, and the device's raster, depth and sampling
  agreement, do not.
- The cell-quad planner and coverage picker are `Test.TerrainRender2D.Cells`
  (representation and order, against the independent view-ray oracle of
  `CellFixtures`), `CellsCoverage` (raster and texel conventions), `CellsProgress`
  (pending, reveal, offload and reload, bounded resumable steps), `CellsWork`,
  `CellsClient` (the package boundary) and `CellsEvidence`. A new rule of that path
  belongs there.
- `CellsWork` holds the one work meter: no step charges more than `clStepWork`. Each
  input dimension is grown 1, 10 and 100 times. The meter must read the same at every
  size and at most 8,192, except for viewport and margin, which are held only to that
  bound; a step's allocation may exceed the smallest size's by at most 10 % plus
  16,384 bytes.
- `CellsEvidence` writes its record only when `HETOIMASIA_TRA16_EVIDENCE_DIR` names a
  directory.

**`terrain-runtime-tests`** (composed by `Test.TerrainRuntime.Spec`) drives the
production service through controlled gates (`Probe`), so no example sleeps, and every
wait is bounded.

- Examples whose guarantee depends on concurrency run a second time, last, on 2
  capabilities; those that check a settled result run once
  ([the pass](test_classification.md#the-multi-capability-pass)). The by-hand control is
  `terrain-runtime-tests --capability-control +RTS -N<K> -RTS`.
- **The temporary store** is `Test.TerrainRuntime.Store.*`, with no file, thread or
  clock. Its implementation is a private library of the package, reached by the suite
  alone; a separately compiled client covers the public store interface. Its long
  families run at bounded representatives, the pure ones in parallel, with fixtures
  built on first read ([rule, budget and full
  depth](test_classification.md#the-suites-budget-and-its-parallel-group)).
- **The storage backend** is `Test.TerrainRuntime.Storage.*`: the deterministic safety
  cases of the reserved backing files and the two I/O workers, against real files on the
  filesystem the suite runs on, through the production service and native adapter. A
  recording seam observes the native calls and holds or faults one; **nothing substitutes
  a backend**. Components: `Open`, `Io`, `Lifetime`, `Growth`, `Memory`, `Opacity`. A new
  deterministic storage case belongs here; **capacity, latency and filesystem experiments
  belong to the probe below, never to this suite**.
- Every ground is stated by a function, except for one arena opened over a recipe to
  check its two-cell ceiling. What only the frozen recipe has (a sealing replacement, a
  closure's build, the compile's bound and account, the validation of a recipe at an open)
  has no example.

**`terrain-runtime-full-depth-tests`** (`packages/terrain-runtime/full/`, optional group
`test.terrain-runtime-full-depth`) owns the complete original parameters of the families
the routine suite bounds: the `fullSpec` of `Test.TerrainRuntime.Store.Rebalance`,
`Scattered`, `Large`, `Protocol`, `History`, `Trees`, `Evidence`, `Fuzz`, `FuzzTrees`
and `Cycles`, and of `Test.TerrainRuntime.Regional` (every cell of the ten held regions
of each of seven stated grounds, compared with the live reads and the independent
expectation; the routine suite holds one region with every fixture's shape, compares
every cell with the expectation, and compares with the live reads only the shapes'
cells, the cells beside them and one plain column).

- It re-runs the unchanged examples of those modules, so base-equivalent coverage is the
  routine run plus this run.
- **A new family bounded in the routine suite adds its `fullSpec` here.**
- `--test-option=--match --test-option="TRA-20 evidence"` prints the figures
  `evidence/terrain/tra20/README.md` quotes; the routine suite prints them at its own
  depth.

**`terrain-storage-probe`** (`packages/terrain-runtime/probe/`, optional group
`test.terrain-storage-qualification`) owns the real-platform qualification of the
production backend on a capped, disposable volume, macOS/APFS on Darwin and ext4 on Linux.
A run qualifies the backend only when the minimum, a middle and the default allowance
are each reserved and proven, every page is written and read back, with the volume exhausted a rewrite
succeeds and a growth is refused, a failed release is retained and retried, the space comes
back after the last close, and an unqualified filesystem and the sparse control are refused.
**It fills a volume, so it refuses to run except against the fixture
`tools/terrain-storage/` makes.** Run it through the lab, in the candidate checkout of each
platform: `quruntul --repo . test --target terrain-storage-probe --ref HEAD`; see
[the evidence](evidence/terrain/tra21/README.md).

Neither probe has a CI worker route. Neither is ever selected by an affected path or a
routine suite command, and neither may be named in a pull-request request.

### Owned helpers

A new thread in any suite starts through `Test.Support.Owned` and a new subprocess through
`Test.Support.Subprocess` (`tools/test-support`), as
[the guard](validation.md#the-owned-start-guard) requires. The rules every suite's helpers
follow:

- **However the scope that needed a thread ends** (a return, a failed assertion, a timeout
  of the example, a cancellation), the thread has ended and been joined before the scope
  returns.
- A thread held at a gate only the example or the scope can open is let go **by the same
  release, before the kill** (`withOwnedThreadOpening`).
- **A helper that supplies what a surrounding exit needs in order to finish** (a gate
  opener, a sender, an evidence supplier, an observer) **is in a scope that encloses that
  exit.**
- A regression runs twice with one judgement, through the facility and through the
  deliberately unowned start or the helper's previous form. The second is the negative
  control and must fail. The control's own stop-and-join is independent of the facility
  and uninterruptible, so a cancellation cannot leave its thread behind.
- A cancellation that must be pending against a masked target is sent by a thread pinned
  to the target's capability (`withOwnedThreadOn`): across capabilities a throw is a
  message that is taken in later.

| Suite | Its helpers and exceptions | Regressions |
| --- | --- | --- |
| `workflow-tests` | The facilities themselves, and `Test.Support.Subprocess.Host` for the display-helper suites. The subprocess owner examples re-run this executable with `HETOIMASIA_SUBPROCESS_OWNER` set. | `--match` `the shared owned-thread facility`, `a thread pinned to a capability`, `the shared subprocess facility`, `the hosted subprocess`, `The unowned-start guard` |
| `foundation-tests`, `runtime-tests`, `asset-image-tests` | `withOwner`, `withWaiter`, `withChild`, `withObserving`, `withOpenWhenWaiting`, ... | `--match` `The owner helper`, `The runner of a production scope`, `The masked runner`, `The waiter helper`; on `runtime-tests` `The gate opener` |
| `hetoimasia-tests` | | `--match "#600"` |
| `lua-host-tests` | **Three starts are deliberately not owned**: the `detached` runner and two of the `Reentry` examples run inside an owner that may be trapped in a `safe` foreign call. They stay in the guard's baseline. | `Test.Lua.Ownership`, `--match "#598"` |
| `lua-runtime-tests` | The example bound `Test.LuaRuntime.Support.boundedAfter` ends and joins its watchdog and interrupter before it returns. | `Test.LuaRuntime.Ownership`, `--match "#598"` |
| `lua-engine-tests` | `runScenarioWith`, `runCaught`, `runHeld`, `withJanitor`, `withNested` (its helper supplies what the nested pipeline's drain waits for). The runner's seams (`RunnerSeams`) exist test-side only. | `Test.LuaEngine.Owned`, `--match "the threads the helpers start are owned (#599)"` |
| `glfw-tests` | `Test.GLFW.Support`'s `onThread`, `onBoundThread`, `withDeferredThread`, `withMainThread`, `withMainThreadKeepingContextVia` | `--match '#593'` |
| `glfw-native-tests` | `Test.GLFW.Native.Threads`, which takes the boundness (`Unbound` or `Bound`) in place of a fork primitive | `--match "owns the threads its helpers start"`, with no consent |
| `run-native-tests` | The child helper `Test.Run.Native.Child` | `Test.Run.Native.ChildSpec`, `--match 'the child helper'` |

**The graphics owner's start in `glfw-tests`.** `Test.GLFW.Owner.Fixture.Cut` cuts the
examples that hold the owner's startup or destruction at every boundary of the start: the
private host hooks `ownerBoundary` (on the starting thread: `OwnerBeforePublication`,
`OwnerPublished`, `OwnerAwaitingStartup`, `OwnerStarted`) and `ownerWorkerBoundary` (on the
worker's thread), the startup callback, and the body's entry. Each cut is a failure, a
pending cancellation, or a cancellation delivered while the run is parked.

- The rescue is the exit's own: the wait for the owner's destruction opens the fixture's
  gate on its first snapshot (`afterDestructionSnapshot`), and the body opens it on every
  way out (`heldBody`).
- **The four boundaries before the owner's run action begins have no rescue and no
  control**, because the exit has nothing to wait for: the starter withdraws an owner whose
  worker was drained without running its action. Those cells judge that the exit finished
  without a destruction snapshot, that the backend was asked for nothing, and that the
  failure holds the abandoned-start evidence of one drained worker.
- `Test.GLFW.Owner.Failure.AbandonedStart` holds what the matrix cannot say: an owner
  whose run began and ended without evidence is still waited for after an abandoned
  start, and the exit retains everything until independent evidence ends the wait; an
  owner withdrawn from an exit whose quiescence committed before or while it was
  published has its publications closed; and a worker that ends before it acknowledges
  while the start's wait returns is withdrawn too, so the owner it returns refuses every
  publication and handover, and a failure or cancellation right after that start still
  finishes the exit.
- **A stream of cancellations is not one cancellation**: under `-N2` it can outlast the
  target's retirement and reach the owner's destruction, which production rightly leaves
  unverified. `testRetirementRecordSurvivesCancellation` therefore delivers exactly one,
  after the retirement call returned.

## Vulkan suites

The Vulkan native backend and window integration packages, `packages/render-2d-vulkan`,
`packages/terrain-render-2d-vulkan`, the Lua-first engine's graphics adapter
(`packages/lua-engine-graphics`), and the triangle, sprites, image2d and scene3d samples
build only through `cabal.project.vulkan`, by `bash tools/vulkan/run.sh`.

**Headless**, group `test.vulkan-headless`, the runner's test mode, no consent and no
device: `native-tests`, `shader-tests`, `integration-tests`, `triangle-tests`,
`sprites-tests`, `image2d-tests`, `scene3d-tests`, `render-2d-vulkan-tests`,
`terrain-render-2d-vulkan-tests`, `lua-engine-graphics-tests`, and the full-product
`hetoimasia-tests`.

**Native.** Each suite's `--complete` run opens windows on macOS, although some subgroups open
none. It runs under the owner's standing approval when an issue or pull request needs it, with
`HETOIMASIA_NATIVE_SESSION=desktop` on the one command; on Linux the runner starts an
isolated X11 display. Each runs as
`bash tools/vulkan/run.sh native SUITE -- --complete`, which builds nothing and refuses an
executable whose recorded [build identity](validation.md#a-native-runs-build-identity) is
missing or stale; `-- --match '...'` selects one subgroup, and an empty selection fails.

| Suite | Group |
| --- | --- |
| `hetoimasia-gpu-vulkan-glfw:test:vulkan-native-tests` | `test.vulkan-native`, and `test.vulkan-wayland` on the isolated headless Wayland compositor; see [gpu_backend.md](gpu_backend.md#the-native-suite) |
| `hetoimasia:test:run-native-tests` | `test.vulkan-run-native` |
| `hetoimasia-lua-engine-graphics:test:lua-engine-graphics-native-tests` | `test.vulkan-lua-engine-native` |

### `vulkan-native-tests`: the terrain material

The terrain material scenarios draw the cell-quad plans of the terrain arena through the
existing fixed-quad and material ABI over the packed colour and normal atlases, into
surface-free targets with a real `D32_SFLOAT` depth image. They judge every pixel against
the render-2d oracle and against an independent hand model of the quad contract. They create
no window and **fail, never skip**, where the device chooses another depth format.

- `tra17-terrain-ci` is the bounded required selection, in the complete profile, inside the
  20-second child deadline.
- **`tra17-terrain` is the complete Q-13 qualification and is run directly, not part of
  `--complete`** (`optInScenarios` in `Test.GPU.Vulkan.Native.Private`, an explicit exclusion
  and not an Hspec filter). A direct child run has no parent deadline:

  ```sh
  HETOIMASIA_NATIVE_SESSION=desktop HETOIMASIA_VALIDATION_EVIDENCE=DIR \
    bash tools/vulkan/run.sh native hetoimasia-gpu-vulkan-glfw:test:vulkan-native-tests -- --private-roots tra17-terrain
  ```

- It reads the committed atlases under
  `packages/terrain-render-2d/test-data/content/textures/terrain-atlas/` through the bounded
  decoder. Its own upload configuration allows a 4 MiB single upload request (the packed
  normal atlas is 1,179,648 bytes); that is the harness's staging bound, **not a
  texture-admission bank**.

### `run-native-tests`

The root package's `run-native-test/`, in the full-product build only: the generic run command's
production composition with real windows, and the built
full-product `hetoimasia run` as a child, named by the runner in
`HETOIMASIA_RUN_EXECUTABLE`. See [run_command.md](run_command.md). The preparation is
`bash tools/vulkan/run.sh build hetoimasia:exe:hetoimasia hetoimasia:test:run-native-tests`.

- The child is stopped by exactly one SIGTERM with exit 130, twice: without Vulkan
  validation, and with `--vulkan-validation`. In the second case the layer and
  synchronization validation must be recorded as requested and enabled (**a layer
  missing from the prefix fails the case**), the layer must announce itself, with
  synchronization validation among its enables, to the diagnostic capture, for which the
  child runs with `HETOIMASIA_DEBUG=gpu.vulkan.diagnostics`, and the verdict must be
  clean through teardown.
- Each case signals only after the resolved root, the validation record and the session's
  start gate, and requires `failures=0 verdict=VerdictInterrupted`.
- The smoke cases capture no pixel and read no window back.

`--match 'Lua native milestone'`, part of `--complete`, is the final qualification of native
windows: a two-instance harness over a host with synchronization validation, whose diagnostic
verdict fails on any issue, and the built command with `--vulkan-validation` as an owned child.

- The restore after minimize is the regression check for #581.
- On the isolated X11 display each window is captured through
  `tools/x11-window/x11_window.py`, identity-checked and lossless, judged against
  landmarks written from the fixture, and retained with records and checksums in [the
  evidence](evidence/lua_first_native/README.md). The helper's device-free examples run
  in `test.workflow`, and its preparation (`prepare`) fails rather than skips.
- **macOS has no OS capture.** The unattended receipt (`--complete`) records the owner's visual
  confirmations as pending and never holds. The supervised run (the desktop consent with the
  narrower `--match`) holds at each checkpoint for the operator's line on standard input,
  bounded.

### The graphics adapter's suites

`lua-engine-graphics-native-tests` starts the production graphics owner with no surface.
`lua-engine-graphics-tests` is its device-free counterpart; the shared composition lives in the
package's `test-common` directory, not in either suite's spec modules.

| Subject | Native subgroup | Headless counterpart |
| --- | --- | --- |
| real windows: two instances on one protected host, a cancelled creation, a genuine native close | `window provider` (opens windows) | `window provider`: a gated fake port inside the real request admission, leases and a Lua owner |
| a published scene protected and recorded after Lua released its texture | `scene retention`; reads the host's frame events and scene state, captures no pixel | `scene retention` (injected evidence: a model of the host's ledger rules), `scene publication`, `the frame of an adopted scene` |
| presentation input | one example of `graphics facade`: a real window's suspension reset, its acknowledgement and the paused feed | `input adapter over a controlled feed`, `input through the production graphics injection` (both injected evidence), and `input calls` of `lua-engine-tests` |
| a surface-free scene target | `an offscreen scene target on a real device (LFE-27)`; opens no window | `Offscreen scene targets (LFE-27)` of `integration-tests` |
| offscreen pixels of real Lua programs | `Lua offscreen pixels`; opens no window, its record reports `windows: 0` | `Lua offscreen pixels comparator` |
| a file as colour and as data | `validated data texture pixels (TRA-15)`; opens no window | the data-texture examples |

- **No layer delivers a real key, button or scroll**: no public API can.
- **The production texture release lane cannot be composed over the stand-in host** from the
  adapter's suites, because its host is private. The lane's behaviour under a key is the
  `scene retention` group's model, which is generic in the key and injected evidence, and the
  native group.
- The offscreen scene target shows retention only in this order: with the owner held before the new adoption, the
  revision published, the one adopted before it, and the release request queued behind a barrier naming the target are observed
  **before** the owner may adopt; the texture is drawn and read back after the Lua release, and is
  freed only after that recording's own ticket completed.
- `Lua offscreen pixels` runs the shipped `samples/lua-quad/content` unchanged, and
  small Lua programs, over the production host, facade, scene publisher, hold ledger and
  release barrier, **with only the display target substituted**: a managed RGBA8 sRGB
  colour target registered as an offscreen scene target, and read back after the batch's
  own ticket completed. Every determinate pixel is judged by the render-2d oracle and
  independently by hand-stated colours. It writes lossless PNG readbacks and a
  machine-readable record per image under `HETOIMASIA_VALIDATION_EVIDENCE`. The
  real-pixel group is in the native lane because the headless lane creates no device by
  contract. See [the adapter's
  README](../packages/lua-engine-graphics/README.md#lua-offscreen-pixels-lfe-24) and
  [the evidence](evidence/lfe24-offscreen-pixels/README.md).
- `Lua offscreen pixels comparator` shows that the comparator rejects known defective synthetic
  readbacks; it judges no pixel a device made.
- `validated data texture pixels (TRA-15)` loads the same file as colour and as data
  through the real content pipeline and adapter, draws both through the renderer's
  public path into a surface-free sRGB target, and reads them back after the batch's own
  ticket completed. **An intermediate channel of 128 must read 128 through the colour route and 188 through the data route**, judged by the render-2d
  oracle and by hand-stated expectations. It qualifies format routing, **not the terrain
  material or its all-shape picking proof**. A data texture's coverage plane and checked
  profile are reached only through `retainTexture`. It retains lossless readbacks and a
  record per image: input hashes, request, target, build identity, `windows: 0` and
  every comparison.

**Work bounds, never time.** The `does work linear in …` examples bound the work of the backend's
pump and of the fake owner by what they examine, charged by site (`withBackendObserved`,
`Test.LuaEngine.Graphics.Work`).

- The example over the Lua scenario compares the thousand-texture run, the same run
  whose count, sixteen request places and 8 s bound another example checks, with one of
  250. It runs with threads free, and asserts only what no interleaving moves: the most
  one operation or pump evaluation charged at each site, the committed units for each
  texture, and the sixfold bound at the sites its own operations fix.
- The mass-release examples (250 to 2000 textures released at once with the release lane full)
  run with no concurrency in what they measure: the example advances the pump and the fake owner
  one step at a time (`withBackendUnpumped`, `pumpOnce`, `ownerOnce`, `settle`) in a named order,
  the same at every size (`Alternating` or `PumpToBlock`), and asserts the sixfold bound at every
  site under each schedule.
- Textures waiting for a full lane are released in the order of their ids, whatever the order
  they were asked in.
- The attempts a scheduler restarts are reported and never asserted.
- The stepping seams live in the private `internal` sub-library;
  `Test.LuaEngine.Graphics.Boundary` shows that the public library exposes none of them.

### Owned helpers of the Vulkan suites

The rules are [those above](#owned-helpers).

| Suite | Its helpers and exceptions | Regressions |
| --- | --- | --- |
| `diagnostics-tests`, `native-tests`, `integration-tests`, `render-2d-vulkan-tests`, `allocator-parity-probe` | `onOtherThread` and `withOtherThread` (`Test.GPU.Vulkan.Native.Threads`), `withOwnedThreads` (the diagnostics `Support`), `onOtherThread`, `withRunHelper` and `ProceedGate` (`Test.GPU.Vulkan.GLFW.StandIn`). The integration suite's example bound, `Bound.hs`, is not converted: three audited helpers. | `--match "#595"` on `native-tests`, `diagnostics-tests` and `integration-tests`, and on the last also `"owns the thread parked"` and `"negative control"` |
| `vulkan-native-tests` | The retention case's watcher has the whole case as its scope, because it supplies the evidence the host's exit waits for. The killers of the construction and publication examples are pinned to one capability with their workers and outlive the arm. The wait for the shared fixture's borrower after a reported session failure is bounded: a parked borrower is stopped and joined, and the dispatch raises. The fixture's seams (`runSharedWith`) exist test-side only. | `--match "without a native session"`: consent-free |
| `lua-engine-graphics-tests`, `lua-engine-graphics-native-tests` | `withFakeOwner`, the peers rig's `mainLoop` (its scope encloses the retirement and the windows' teardown, which may wait for a main-thread step), `withForkedScope` (whose `forkedJoin` may be made again) | `Test.LuaEngine.Graphics.Owned`, `--match "the threads the helpers start are owned (#599)"` |

**The adapter's native profile thread** (`withProfileBeyond`,
`Test.LuaEngine.Graphics.Served`) runs the complete profile on a bound OS thread.
`withOwnedBoundThread` starts it before the owner host and joins it **after** the host's
own teardown: the host and the texture backend's drain wait for windows that only the
thread's example scopes can close, and those windows retire only while the process main
thread serves the owner loop. When the loop is left abnormally, `serveProfile` (inside
the backend's scope, before its drain) kills the thread through a second owned thread
and serves the loop again until the thread has ended. **A latched supervision failure
that makes serving the loop again impossible is a known gap.** The live-window
cancellation is a separate probe, a window-opening run outside the catalog group, with
the desktop opt-in on that one command:

```sh
bash tools/vulkan/run.sh native hetoimasia-lua-engine-graphics:test:lua-engine-graphics-native-tests -- --probe-cancel-loop
```
