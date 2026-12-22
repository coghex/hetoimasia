# Validation catalog and test selection

Every validation group is declared once, in `tools/validation/catalog.json`.
The planner, `tools/validation/plan.py`, reads that catalog, compares two
revisions, and reports which groups a change requires and why. It needs Python 3
and Git only: no GHC, no Cabal, and no `dist-newstyle/`.

`plan.py` is the command line. The work lives in modules beside it, each
importing only the standard library, `receipts.py`, and the modules listed
before it:

| Module | Owns |
| --- | --- |
| `plan_repository.py` | `PlannerError`, repository-relative path matching, Git and working trees, and the paths two revisions differ in |
| `plan_cabal.py` | the bounded Cabal reader, the local package graph, and each component's derived inputs |
| `plan_catalog.py` | reading a catalog and checking its schema |
| `plan_request.py` | the request block and the contribution rules |
| `plan_identity.py` | [harmless prose](#harmless-prose) and the [candidate identities](#candidate-identity) |
| `plan_selection.py` | `build_plan`, which composes the others into a plan |
| `plan_render.py` | the prose rendering of a plan |

A sibling tool imports a helper from the module that owns it, never from
`plan.py`. The runner loads the same modules, in the same order, from the
candidate once it has proven it; see [Execution provenance](#execution-provenance).

```text
required work = the mandatory floor
              + affected non-optional groups
              + explicitly requested groups
```

Optional groups are never reached by affected-path selection or by conservative
fallback. An unrequested optional group is an explained omission, not a failure.

## Running the planner

```bash
python3 tools/validation/plan.py --base origin/master --head HEAD
python3 tools/validation/plan.py --base origin/master --head HEAD --json
python3 tools/validation/plan.py --catalog-check
```

| Option | Meaning |
| --- | --- |
| `--base`, `--head` | The two revisions to compare. Both are required unless `--catalog-check` is used. |
| `--candidate` | The integration revision the workers execute. Defaults to the head; CI supplies the commit GitHub resolved for the event, which on a pull request is neither endpoint. |
| `--toolchain NAME=VERSION` | A pinned toolchain version the candidate's identity covers. Repeatable. |
| `--runner-os` | The operating system the workers execute on. Defaults to `RUNNER_OS`, then this machine's. |
| `--event` | `pull_request` or `push`. A `pull_request` range, which must start at the pull request's fork point, is held to [the MEMORY.md rule](#the-memorymd-rule); a `push` range, and a plan given no event, is not. |
| `--request-file` | A file holding a pull-request body; its `validation-request` block is read from there. |
| `--catalog` | A catalog path read from the filesystem instead of the default, for fixtures; works with `--catalog-check` too. |
| `--repo-root` | The repository to plan for. Defaults to the enclosing checkout. |
| `--worker NAME=CLASS[+CLASS]:GROUP[,GROUP]` | A worker, the runner classes it declares, and the groups it owns. Repeatable. Without any, the plan describes selection only and nothing may execute against it; see [Runner classes and workers](#runner-classes-and-workers). |
| `--catalog-check` | Validate the catalog and exit; takes no revisions, request, or workers. |
| `--json` | Emit the plan as JSON rather than prose. |

`tools/validation/range.py` resolves the two revisions CI passes to `--base` and
`--head`; see [`plan`](#plan).

Every run validates the catalog first and exits non-zero, naming the group, before
producing any plan. Only [the MEMORY.md rule](#the-memorymd-rule) is decided earlier,
before the catalog or the request is read.

- The catalog is read from the **head revision** when planning, so a plan never
  depends on uncommitted contents. `--catalog-check` reads the working tree.
- Invalid revisions and unreadable package metadata are diagnostics, never a
  successful unchanged-input plan.
- A base that predates the catalog or the package graph is supported: the plan
  records `base_package_metadata` and `base_catalog` as `"absent"` and derives
  inputs from the head alone. A base catalog that exists but cannot be read is a
  diagnostic.
- Every file the planner reads is decoded as strict UTF-8; metadata that would
  have to be repaired to parse is reported.

## Catalog schema

A JSON object with fixed keys. An unknown key is an error, and every key is
required unless marked optional.

| Key | Type | Meaning |
| --- | --- | --- |
| `schema_version` | integer | Must be `1`. Versioned separately from the plan's. |
| `policy_version` | integer | The selection policy revision a person reads, recorded in every plan as `catalog_policy_version`. The plan's own `policy_version` is the digest reuse compares. |
| `policy_inputs` | array of strings | Paths whose change invalidates selection policy itself. They are an input of *every* group: a change widens non-optional coverage and marks an optional group's inputs changed, without ever selecting an optional group. |
| `non_affecting_paths` | array of strings | Declared harmless classes; see [How a changed path is classified](#how-a-changed-path-is-classified). |
| `generated_paths` | array of strings, optional | Paths a run leaves in a checkout that no execution reads as input. Only the [runner's provenance check](#execution-provenance) consults them; they classify no committed path. An entry ending in `/` is a directory prefix, an entry with `*` is matched as `non_affecting_paths` are, any other is an exact path. **A declaration never outranks an input**: a path some group consumes, or that packaging makes an input, is classified normally. Omitting the key exempts nothing. |
| `floor` | array of strings | The mandatory floor. Every entry must name a registered, non-optional group. |
| `groups` | array of objects | The registered groups, in canonical order. |

Each group declares:

| Key | Type | Meaning |
| --- | --- | --- |
| `id` | string | Stable, unique dotted lowercase identifier, e.g. `test.engine`. |
| `description` | string | What the group covers. |
| `command` | array of strings | The exact command, already split into arguments. |
| `component` | string or null | `null`, the reserved value `"all"`, or `"package:kind:name"` with `kind` one of `lib`, `exe`, `test`. It must resolve in the local package graph. |
| `inputs` | array of strings | Explicit non-Haskell inputs. An entry ending in `/` is a directory prefix; any other is an exact repository-relative path. |
| `framework` | string | `hspec` or `none`. `all-hspec` reads membership from here, never from an identifier or a command. |
| `runner` | string | `cpu` or `display`: the [runner class](#runner-classes-and-workers) a worker must declare. |
| `timeout_seconds` | integer | Positive. |
| `category` | string | `build`, `test`, `smoke`, or `probe`. |
| `optional` | boolean | An optional group runs only when explicitly requested. |
| `platforms` | array of strings, optional | The `runner_os` values whose workers build this group's components. Omitted: applicable everywhere. A plan on a platform the list does not name omits the group as [`platform-inapplicable`](#reasons-and-inputs_changed). Entries are non-empty, distinct, and match `runner_os` exactly (`Linux`, `Darwin`). A `floor` group may not declare it. |
| `preparation` | object, optional | A stage executed to completion **before** `command`, under its own budget: `{"command": [...], "timeout_seconds": N}`, both required and nothing else allowed, under the same rules as the group's own. It exists for a group whose `timeout_seconds` is a measurement that must not count compilation. The plan copies it into the group's entry (`null` when absent) and the [plan identity](#receipts) binds it. A group whose preparation did not pass never runs its command and never passes; see [Preparation and the watchdog](#preparation-and-the-watchdog). |

Observed durations and pass/fail history are deliberately absent.

The registered policy inputs are `tools/validation/` and `.github/workflows/`,
as directory prefixes, so a new script there is policy from the moment it
exists. They are also what [the policy identity](#candidate-identity) digests,
so a candidate never inherits evidence gathered under a policy it replaced.

Groups are emitted in catalog order everywhere. `changed_paths` is sorted by
path, and the request's identifier lists are sorted.

### The registered groups

[Test classification](test_classification.md) explains the three selection tiers,
the suite inventory, and which optional probes are local-only. The catalog holds
each group's exact command, inputs and timeout.

The `cabal test` groups run `cabal test SUITE --test-show-details=direct`, with
`--project-file cabal.project.cpu` before the suite where *Project* says `cpu`:

| ID | Suite | Project | Selection |
| --- | --- | --- | --- |
| `test.engine` | `hetoimasia-tests` | ordinary | floor |
| `test.foundation` | `hetoimasia-foundation:foundation-tests` | ordinary | floor |
| `test.runtime` | `hetoimasia-runtime:runtime-tests` | ordinary | floor |
| `test.glfw` | `hetoimasia-glfw:glfw-tests` | ordinary | floor |
| `test.scripting-lua` | `hetoimasia-scripting-lua:lua-host-tests` | ordinary | affected |
| `test.scripting-lua-runtime` | `hetoimasia-scripting-lua:lua-runtime-tests` | ordinary | affected |
| `test.lua-domains` | `hetoimasia-sample-lua-domains:lua-domains-tests` | ordinary | affected |
| `test.lua-engine` | `hetoimasia-lua-engine:lua-engine-tests` | `cpu` | affected |
| `test.vulkan` | `hetoimasia-gpu-vulkan-model:gpu-model-tests` | `cpu` | affected |
| `test.vulkan-diagnostics` | `hetoimasia-gpu-vulkan-diagnostics:diagnostics-tests` | `cpu` | affected |
| `test.math` | `hetoimasia-math:math-tests` | `cpu` | affected |
| `test.terrain` | `hetoimasia-terrain:terrain-tests` | `cpu` | affected |
| `test.terrain-render-2d` | `hetoimasia-terrain-render-2d:terrain-render-2d-tests` | `cpu` | affected |
| `test.terrain-runtime` | `hetoimasia-terrain-runtime:terrain-runtime-tests` | `cpu` | affected |
| `test.content` | `hetoimasia-content:content-tests` | `cpu` | affected |
| `test.asset-image` | `hetoimasia-asset-image:asset-image-tests` | `cpu` | affected |
| `test.render-api` | `hetoimasia-render-api:render-api-tests` | `cpu` | affected |
| `test.render-2d` | `hetoimasia-render-2d:render-2d-tests` | `cpu` | affected |
| `test.render-2d-oracle` | `hetoimasia-render-2d-oracle:render-2d-oracle-tests` | `cpu` | affected |
| `test.workflow` | `workflow-tests` | ordinary | affected |
| `test.glfw-native` | `glfw-native-tests` | ordinary | affected, `display` |
| `test.glfw-wayland` | `glfw-native-tests`, with `--test-option=--match --test-option=/GLFW native/on an isolated Wayland session/` | ordinary | affected, `display` |
| `test.x11-helper` | `x11-helper-tests` | ordinary | optional |
| `test.wayland-helper` | `wayland-helper-tests` | ordinary | optional |
| `test.lua-hazard` | `hetoimasia-scripting-lua:lua-hazard-probes` | ordinary | optional |
| `test.lua-confinement-linux` | `hetoimasia-scripting-lua:linux-confinement-probe` | ordinary | optional, `platforms`: `Linux` |
| `test.macos-confinement` | `hetoimasia-scripting-lua:macos-confinement-probe` | ordinary | optional, no `platforms` (component Darwin-only) |
| `test.terrain-storage-qualification` | `hetoimasia-terrain-runtime:terrain-storage-probe` | `cpu` | optional, `platforms`: `Darwin`, `Linux` |
| `test.terrain-runtime-full-depth` | `hetoimasia-terrain-runtime:terrain-runtime-full-depth-tests` | `cpu` | optional |
| `test.lua-forced-exit` | `hetoimasia:lua-forced-exit-probe` | ordinary | optional |
| `test.lua-domains-profile` | `hetoimasia-sample-lua-domains:lua-domains-profile` | ordinary | optional |
| `test.run-native-repeat` | `hetoimasia:run-native-repeat-probe` | ordinary | optional, `display`, `platforms`: `Darwin` |

The others:

| ID | Command | Selection |
| --- | --- | --- |
| `build.all` | `cabal build all` | floor |
| `smoke.console` | `cabal run exe:hetoimasia -- --smoke` | floor |
| `test.vulkan-headless` | `bash tools/vulkan/run.sh test SUITE...`, the suites the catalog lists | affected |
| `test.vulkan-native` | `bash tools/vulkan/run.sh native hetoimasia-gpu-vulkan-glfw:test:vulkan-native-tests -- --complete` | affected, `display` |
| `test.vulkan-wayland` | the same, under `bash tools/display/wayland.sh --` | affected, `display` |
| `test.vulkan-lua-engine-native` | `bash tools/vulkan/run.sh native hetoimasia-lua-engine-graphics:test:lua-engine-graphics-native-tests -- --complete` | affected, `display` |
| `test.vulkan-run-native` | `bash tools/vulkan/run.sh native hetoimasia:test:run-native-tests -- --complete` | affected, `display` |

*Affected* groups are mandatory but outside the floor: selected when their
inputs change, when requested, or by the unknown-input fallback.

What is not obvious from the catalog:

- **Every group declares `cabal.project.common`**, and every `cpu`-project group
  declares `cabal.project.cpu` too. Running a suite through the CPU project is
  what shows that its package needs no native prerequisite.
- **`test.engine` covers the root suite only** (the `Console` group's startup
  and exit integration). Request `test.foundation`, `test.runtime` and
  `test.glfw` beside it for their coverage.
- `test.glfw` initializes no GLFW and needs no display. It declares
  `tools/native/` and `tools/ci-image/`, because its linking example reads the
  native manifest those recipes provision. The manifest is part of the prefix
  and is never copied into the package.
- `test.scripting-lua` uses the `lua-hazard` executable through
  `build-tool-depends` for its quick foreign-call contracts; the deliberate
  nontermination experiment is the separate local-only `test.lua-hazard`.
- `test.terrain-runtime`'s long store families run at bounded representatives;
  their complete depth is the optional `test.terrain-runtime-full-depth`
  ([the rule and the budget](test_classification.md#the-suites-budget-and-its-parallel-group)).
- **`test.terrain-render-2d` proves geometry, order and picking on the CPU, not
  what a GPU draws.** That is TRA-17's offscreen proof: `tra17-terrain`, run
  directly, and its bounded required selection `tra17-terrain-ci`.
- No example of `test.terrain` builds a recipe (layers and patches); that path
  stays in the library, frozen and unverified. In `test.terrain-runtime` every
  ground is stated by a function, except for one arena opened over a recipe to
  check its two-cell ceiling. **What only the recipe has has no example**: a
  sealing replacement, a closure's build, the compile's bound and account, and
  the validation of a recipe at an open.
- `test.vulkan-diagnostics` drives the production capture storage through its
  package-local entry. The native cases that install it on real messengers are
  `test.vulkan-native`'s, not this group's.
- `test.content`'s permission-bit cases run only where the effective user lacks
  the override. Linux CI runs as root, so an injected denial covers them there.
- `test.asset-image`'s fixtures sit under `packages/asset-image/test/`, so a
  fixture-only change selects it.
- `test.workflow` declares `packages/gpu-vulkan/native/`,
  `packages/gpu-vulkan/glfw/`, `tools/vulkan/`, `tools/vulkan-proof/`, and
  **exactly the retained records in `docs/vulkan/` its examples read, not the
  directory**, so retaining a later record does not move the identity of the
  candidate it describes. Its Vulkan boundary examples hold those packages out
  of the ordinary projects. It also declares every test source directory and
  package description the [owned-start guard](#the-owned-start-guard) scans.

What each suite covers is in [the suites' own guide](test_suites.md) and in each
package's README.

#### The Vulkan groups

All five build through `cabal.project.vulkan` against the provisioned native
prefix. They declare `cabal.project.vulkan`, `cabal.project.common`,
`tools/native/`, `tools/ci-image/`, `tools/vulkan/` and
`tools/toolchain/binding.pin`, and the native groups `tools/display/` too. A
native group's command starts its own isolated X11 display on Linux, unless it
already runs inside one; on macOS the `desktop` opt-in is on the run's own command.

**`test.vulkan-headless`** executes the Vulkan-linked headless suites. None
acquires a display, a GLFW session or a device, and none reads desktop consent;
the Vulkan headers and loader are build and link prerequisites only, so it runs
on the `cpu` class. The shader suite regenerates the toolchain fingerprint
first. Its component's closure does not reach everything it runs, so it declares
the package and sample directories besides (the whole
`packages/gpu-vulkan/native/`, because that package's two suites share a `test/`
directory). The root package's
full-product build of `hetoimasia-tests` runs here too. It is never an optional
probe.

**`test.vulkan-native`** is [the Vulkan native suite](gpu_backend.md#the-native-suite).
Its cases that produce images (`grs8-sprites`, `grs10-scene3d`, `r2d8-image`,
`r2d12-clip`) write their PNGs and probe records beneath the group's evidence
directory.

- Its [preparation](#preparation-and-the-watchdog) (3,600 seconds) compiles the
  suite and the triangle, sprites, image2d and scene3d executables, so a sample
  that no longer builds against the host fails the group; nothing runs them. The
  samples' `app/` directories are declared inputs; their drawings are in the
  suite's own closure.
- The command builds nothing. It refuses an executable that was not prepared, or
  whose recorded [build identity](#a-native-runs-build-identity) is missing or
  no longer describes it.
- `--complete` makes the receipt speak for the whole profile: no `HSPEC_*`
  variable, `.hspec` file or selector can narrow it, and the run fails unless its
  shared session was acquired and every private scenario ran and passed.
- **Its 30 seconds are the budget for the whole native execution** (D-21): on
  Linux the isolated X11 display the command starts, the shared session and its
  roots, every example and child, retirement, the diagnostic verdict after the
  last teardown callback, and the display's own teardown.
- A missing loader, device, layer or display fails the group, and an empty
  selection fails the suite.
- It declares no `platforms`. VK-5's failed initialization has no Cocoa
  equivalent and reports itself pending on macOS rather than passing.
- On macOS it runs under the owner's standing approval; see
  [A local run and its receipt](#a-local-run-and-its-receipt).

**`test.vulkan-wayland`** runs the same `--complete` profile on native Wayland,
with the same preparation, component, inputs, class and thirty-second budget.
`tools/display/wayland.sh` starts the compositor inside the measured execution
and supplies the consent `isolated-wayland:<socket>`, which
`tools/vulkan/run.sh native` uses rather than starting an X11 display and under
which every session requests Wayland by name. `--complete` then also requires
`wayland-connection-loss`, which ends a compositor of its own while rendering
and is pending under any other consent, and `vk16-composed`, which hides a
presenting window and shows it again. Under Mesa's legacy FIFO on Weston 13 that
case needs the owner's presentation hold and the replacement on resume
([pacing, suspension and fairness](gpu_backend.md#pacing-suspension-and-fairness)).
It declares no `platforms`, as `test.glfw-wayland` does not, but the compositor
exists only on Linux.

**`test.vulkan-lua-engine-native`** is the Lua-first engine's graphics adapter on
a real device. `run.sh native` runs one component, so the adapter's suite has a
group of its own, with a preparation of 3,600 seconds and an execution budget of
60. It follows the native-suite rules: GLFW's session on the process main thread with
    Hspec on another, the ambient Vulkan environment cleared, the diagnostic verdict
    after the last teardown, no start without consent. The consent, environment and
    loader checks are reimplemented in the package, because the repository forbids
    importing another component's spec helpers. The session starts without a surface;
    the `window provider` subgroup then opens real visible windows, so `--complete`
    opens windows. `--complete` runs the whole profile with **no configuration
    reading**. The group's inputs name the adapter, the CPU Lua-engine closure it
    implements a port of (`packages/lua-engine/`, `packages/scripting-lua/`,
    `packages/content/`), the renderer, the window integration and the native backend,
    so a change to any of them selects it. The run writes
    `lua-engine-graphics-native.md` into the evidence directory: revision, the source
    digest `run.sh build` recorded for the executable the run starts (its roots include
    the adapter and its CPU closure), command, platform and driver manifest, validation
    outcome and native accounting. The CPU Lua-engine, content and codec packages stay
    free of Vulkan and GLFW dependencies.

**`test.vulkan-run-native`** is the [`hetoimasia run GAME_ROOT`](run_command.md)
command on a real device: the root package's `run-native-tests`, which exists
only with the manual flag `full-product`, set by `cabal.project.vulkan` alone.

- The preparation (3,600 seconds) builds the suite and the full-product
  executable it launches; the execution (30 seconds) builds nothing. The suite
  follows the native-suite rules and fails on an empty selection.
- `run.sh native` names that executable in `HETOIMASIA_RUN_EXECUTABLE` and
  refuses to run if it was not built, or if the build identities of it and the
  suite are missing, stale or not the same pair. A `hetoimasia` of another
  profile on `PATH` can never be launched.
- **The production `run` command neither reads nor requires
  `HETOIMASIA_NATIVE_SESSION`**: consent gates native test suites, never the
  user's command.
- It writes `run-native.md` into the evidence directory. The `Lua native
  milestone` subgroup captures and closes the real command's window through
  `tools/x11-window/x11_window.py` on the isolated X11 display
  ([evidence](evidence/lua_first_native/README.md)); the supervised macOS close
  of the actual command is a local run the owner confirms.
- The source digest names the root package's real inputs one by one (`app/`, `app-cpu/`,
  `app-full/`, `console/`, `run/`, `test/`, `test-cpu/`, `test-full/`,
  `run-native-test/`, `samples/lua-quad/`, `tools/x11-window/` and `hetoimasia.cabal`)
  and **never the root directory itself**, which would hash `dist-vulkan` and every
  other generated output.

Every validation-enabled instance these groups create enables the Khronos
layer's **synchronization validation** through its own create info
(`VkValidationFeaturesEXT`), and nothing else decides it: the native suite
clears the layer's settings variables and points its settings file at an empty
one before any Vulkan call. The native recipe qualifies the layer for that
mechanism, so `vulkan-layers` in the toolchain map reads
`VK_LAYER_KHRONOS_validation <version> <digest> +synchronization`, and changing
the feature invalidates evidence exactly as changing the layer does.

#### The GLFW native groups

**`test.glfw-native`** is [the native GLFW suite](glfw.md#the-native-suite). It
enters no session without per-run consent: in CI the
[display helper](#the-display-worker) supplies it for the isolated display it
starts; on the owner's desktop the explicit opt-in on the run's own command does,
under the owner's standing approval. It declares `tools/display/`,
`tools/native/` and `tools/ci-image/`.

**`test.glfw-wayland`** is the same suite's `on an isolated Wayland session`
tree, with the same inputs and class, so any change that selects
`test.glfw-native` selects it too. Under the isolated Wayland consent no case is
skipped; a case that cannot run fails. It runs under `tools/display/wayland.sh`
rather than `x11.sh`.

#### Local-only probes

| Probe | Question |
| --- | --- |
| `test.x11-helper`, `test.wayland-helper` | the display helpers' startup failures, deadlines and cleanup |
| `test.lua-hazard` | cancellation of deliberately nonterminating Lua |
| `test.lua-forced-exit` | a second SIGINT or SIGTERM during a stop that never returns exits 130 |
| `test.lua-domains-profile` | the two-domain sample's figures, with no threshold |
| `test.lua-confinement-linux`, `test.macos-confinement` | confinement feasibility |
| `test.terrain-storage-qualification` | the storage backend on a real, capped volume; it needs a fixture |
| `test.terrain-runtime-full-depth` | the store families at their complete parameters |
| `test.run-native-repeat` | the `glfwInit` hang, over repeated full native runs; it opens windows |

These have no CI worker. Changed inputs, policy
changes and unknown-input fallback never select them, and **they must not appear
in a pull request's request block**. An explicit local command or a coordinated
`$test` selection runs them; editing a helper does not authorize execution. The
two display-helper suites use stub programs and need no desktop consent.

Both confinement probes' verdicts remain `inconclusive`, and neither is a
production sandbox's regression suite. `test.lua-confinement-linux` reports
`platform-inapplicable` off Linux, where its components are not built, and
`optional-unrequested` on Linux unless requested. Changed inputs stay visible on
either platform. Read the [classification policy](test_classification.md) before
adding a group, and [the probe inventory](test_classification.md#local-probe-inventory)
for commands and limitations.

### The owned-start guard

`test.workflow` runs the guard against unowned thread and process starts in test
sources, `tools/validation/owned_starts.py`, through `tools/test/OwnedStarts.hs`.
A test that starts a thread or a subprocess must own it: acquire it under mask,
register its stop-and-join in the same step, and stop and join it on every exit.

| Start | Facility in `tools/test-support` |
| --- | --- |
| a thread | `Test.Support.Owned`: `withOwnedThread`, `withOwnedBoundThread` for an OS-bound one, each with an `Opening` variant for a thread held at a gate only the scope can open; `withOwnedThreadOn` and `withOwnedThreadOpeningOn` for one pinned to a capability |
| a subprocess | `Test.Support.Subprocess`: `runToCompletion` and `runCaptured` for a command run to completion, `withScopedChild` for a child lent to a body. The child and its process group are ended and reaped on every exit |
| a child whose group must outlive the call that ran it | `Test.Support.Subprocess.Host`: `withHost` and `hostedCaptured`; every hosted child is ended and reaped, latest first, when the host's scope ends ([its state table](../tools/test-support/README.md)) |

The guard fails a test source that calls `forkIO`, `forkOS`, `forkOn`,
`forkIOWithUnmask`, `forkFinally`, `createProcess`, `createProcess_`,
`withCreateProcess`, `spawnProcess`, `spawnCommand`, `callProcess`,
`callCommand`, `readProcess`, `readProcessWithExitCode`, `readCreateProcess` or
`readCreateProcessWithExitCode` any other way. The failure names the file, the
count against the baseline, and the facility to use.

- **Scope is derived.** It scans the source directories of every `test-suite` in
  the package descriptions `cabal.project` and `cabal.project.vulkan` list, read
  by the planner's own Cabal reader so platform-specific directories count
  whichever platform runs it, and of every other component built for tests
  (named for tests, or listed in `tools/validation/owned_starts.json`). Helper
  executables the suites launch as children are excluded by name, with the
  reason, in the same file. Comments, literals, imports and the module header
  are not sites; qualified calls are.
- **A per-file count ratchet.** `tools/validation/owned_starts_baseline.json`
  records how many unowned starts each file has. The count must equal the
  baseline: above it is a new unowned start, below it is a stale entry, so the
  baseline can only shrink. It is a known-debt list classified mechanically, not
  a list of proven leaks: verify a site before converting it. **Being a count, it
  does not identify a site**, so a new unowned start that replaces another in the
  same file is a review responsibility.
- **Deliberately deferred.** Three starts of the Lua host suite
  (`Test.Lua.Support.detached` and two in `Test.Lua.Reentry`) run inside an owner
  that may be trapped in a `safe` foreign call. Joining them would hang the
  example whose bound exists to fail. Each start records the reason.
- **The base comparison.** `owned_starts.py ratchet --base REV` fails a baseline
  that adds an entry or raises a count relative to the review base; a base
  without a baseline is the explicit bootstrap, and one that cannot be resolved
  fails. The planning job runs it, because it holds the history; the test job's
  shallow checkout cannot, so the example there is pending.
- **What the scanner reads.** Text. It reads layout, semicolons after imports,
  nested block comments, string and character literals, qualified and aliased
  calls, backticks, sections and CPP lines. It rejects with an error a module
  body in explicit braces, a multi-line string, a source of a kind it does not
  read (`.lhs`, `.hsc`, ...), a package that enables Template Haskell or
  quasi-quotes, and a file that enables them and names a start primitive.
- **Exemptions are by binding and exact.** `owned_starts.json` exempts an
  already-owned helper by file and top-level binding, with its number of starts
  and its reason. A new raw start elsewhere in the file is counted as any other,
  and a helper that gains or loses a start fails until the entry is reviewed.
  Exempt are the shared facilities themselves, audited helpers, and the suites'
  negative controls: a deliberately unowned start (`startUnowned`), or the previous
  form of a converted helper, which the control that ran it stops and joins
  independently. **A converted helper is never exempt.** One
  audited helper of the integration suite's example bound, `terminateProcess`, is
  not joined by design: it writes one line, waited for a second at most, and its
  caller then ends the whole process. The probe library `macos-probe` may not depend
  on the test-support facility, so it owns its two starts with `base` alone: each
  thread is stopped and joined before the descriptor or scope it serves ends.
- **Selection.** Every scanned source directory and package description is an
  input of `test.workflow`, beside `tools/validation/`. An example fails when a
  scanned directory is not, so a suite added later cannot be scanned without
  selecting the group that scans it.

### The macOS confinement probe

`test.macos-confinement` is a local feasibility proof of a confined helper: its
denied accesses before and after its mod source loads, two-instance isolation,
the memory limit and execution bound, and the three lifetime endings. Its verdict
is
[inconclusive](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/macos_confinement_verdict.md).

```bash
cabal test hetoimasia-scripting-lua:macos-confinement-probe --test-show-details=direct
```

It is **optional and Darwin-only**, two separate facts:

- *Optional* means it is never selected automatically. It can still be selected:
  `all-hspec` selects every Hspec group *including optional ones*, and a
  `validation-request` block naming it selects it wherever the plan is taken. So
  a pull request's request block must name neither `test.macos-confinement` nor
  `all-hspec`; the request belongs in
  [a local request file](#the-macos-confinement-probes-receipt).
- *Darwin-only* means the sublibrary, the helper executable and the suite carry
  `buildable: False` elsewhere. It declares no `platforms`, so a Linux worker
  asked to run it fails to build the component and reports a failure rather than
  a vacuous pass. No remote macOS CI exists.

The default Linux plan omits it as `optional-unrequested` and still reports
`inputs_changed: true` when its sources move. Its receipt is local evidence only.

## How a group's inputs are derived

A group's inputs are the union of:

- its declared `inputs`, unioned with the inputs the same group declared in the
  base revision's catalog;
- the catalog's `policy_inputs`, from both revisions;
- the Cabal closure of its `component`: each component's `hs-source-dirs` (as
  directory prefixes), `main-is`, `c-sources`, `cxx-sources` and `include-dirs`,
  the owning package's `.cabal` file, and `cabal.project`, followed transitively
  across local `build-depends` and `build-tool-depends`. `"all"` starts from
  every component of every package the root project lists.

The package graph is `cabal.project`'s packages together with those
`cabal.project.vulkan` lists. A package both files list is one package and must
be the same directory in each. `"all"` means `cabal build all` through the root
project, so it consumes none of the Vulkan-only packages.

The closure is derived from **both** revisions and unioned, so a source that was
removed or relocated, or an input a group has stopped declaring, still counts for
the group that used to own it.

`cabal.project.common` carries the index pin, the warning policy, and the Lua
binding's build settings (which interpreter is linked, and whether Lua's garbage
collection may run under unsafe calls). The planner does not derive it from
`cabal.project`, so **every group must declare it**: with a single declaring
consumer the others would be left unselected.

Cabal's `extra-doc-files` and `extra-source-files` are deliberately *not* read as
code inputs. A document a group genuinely consumes belongs in that group's
`inputs`.

Supported Cabal syntax is bounded to what this repository uses. **Anything else,
such as another conditional or brace-delimited syntax, is rejected with a
diagnostic**, never silently omitted:

| Construct | How it is read |
| --- | --- |
| Layout-style stanzas, `common`/`import`, multiline fields | Read. A line indented beyond the field it follows continues that field, so wrapped prose beginning with `if` or `else` is not a conditional. |
| `build-depends: package:library` | Followed to that one library, a sublibrary or the main one. The braced `package:{a,b}` form is rejected. |
| `if os(...)` and the `else` directly after it, inside a stanza | Accepted when they declare only `extra-libraries`, `frameworks` and `buildable`. `buildable` is invisible to derivation: a component this platform does not build still has its sources, package description and declared inputs counted. |
| `if flag(name)`, with an optional `else` | Accepted for a flag the same package description declares earlier as `manual: True` (the GLFW package's `vulkan-interop`, turned on only by `cabal.project.vulkan`). Read as if both branches applied, so inputs never depend on a project's configuration. An undeclared or automatic flag is rejected. |
| `cabal.project` | Read for its `packages:` field; a glob entry is rejected. |

The files `cabal.project` imports, and the CPU-only `cabal.project.cpu`, are not
component inputs: a change to one reaches only the groups that declare it, and is
an unknown input when none does.

## How a changed path is classified

Renames and deletions count both endpoints as changed. Each changed path is then:

- **consumed**: it matches at least one group's inputs, and those groups become
  affected. A consumed input outranks a non-affecting class, so a test-consumed
  Markdown file still invalidates its consumers.
- **non-affecting**: it matches a `non_affecting_paths` pattern. A pattern
  containing `/` is anchored at the repository root and its `*` does not cross a
  separator; a pattern without `/` matches any file with that basename. The
  classes include Markdown, `.editorconfig`, `.gitignore`, license files, and the
  pull-request template (as Markdown).
- **unknown**: neither. The planner selects every non-optional group with reason
  `unknown-input` and reports the path. Unknown inputs, shared dependencies, and
  harness changes never select an optional group.

## Reasons and `inputs_changed`

Every group appears in the plan with `selected`, `inputs_changed`, and exactly
one reason. The first matching rule wins:

1. a group whose `platforms` do not name this plan's `runner_os`:
   `platform-inapplicable`;
2. an optional group that was requested: `requested`;
3. any other optional group: `optional-unrequested`;
4. a non-optional group in the floor: `floor`;
5. a non-optional group with a matched changed input: `affected`;
6. a non-optional group that was requested: `requested`;
7. a non-optional group under unknown-input fallback, which also sets
   `inputs_changed` although no input of the group matched: `unknown-input`;
8. otherwise: `unaffected`.

Platform applicability is asked first, and **a request cannot override it**: an
explicit request and `all-hspec` both leave the group omitted on a platform that
does not build it, because no worker there has a command it could run.
`unaffected` and `optional-unrequested` say this platform did not *need* to run
the group; `platform-inapplicable` says it *cannot*. Applicability does not
change optionality or the floor.

`inputs_changed` is independent of selection. It describes which groups this
change touches relative to its base, and is **not** what decides whether earlier
evidence applies; [candidate identity](#candidate-identity) does.

- Floor membership or a request alone leaves it `false`; a changed relevant input
  makes it `true`.
- Unknown-input fallback marks every non-optional group's inputs changed, so
  uncertainty can never reach a consumer as equivalence.
- An optional group still reports `true` when its inputs or its catalog
  definition changed, though it stays unselected.
- A `platform-inapplicable` group reports what it reports on the platform that
  builds it. Input derivation, the fallback, and the identity digests never read
  `platforms`.

The identity digests do legitimately differ between platforms: a Linux plan folds
the [image digest and native manifest](#the-linux-ci-image) into its toolchain,
and `runner_os` is part of `plan_identity` and of every receipt's compatibility.

## Candidate identity

Selection asks what a contribution touches, from a two-endpoint diff. Reuse asks
whether this candidate's content is what an earlier execution already proved,
which a diff cannot answer. So every plan carries two digests of the **candidate
tree itself**:

| Field | What it covers |
| --- | --- |
| `policy_version` | Every path matching the catalog's `policy_inputs` **unioned with `tools/validation/` and `.github/workflows/`**, plus the catalog's schema and declared revision. |
| `input_identity` | Every included path's name, file mode, Git object type, and object id, plus the pinned toolchain and `policy_version`. |

Those two roots are required, not merely declared: a candidate that dropped them
from its own catalog could otherwise rewrite the policy scripts and leave both
digests unmoved. Declaring more widens the policy; declaring less cannot narrow
it. The same union decides [harmless prose](#harmless-prose).

The candidate is the tree the workers execute, not the pull request's head: CI
passes the commit GitHub resolved for the event, so an upstream change merged
into it reaches the identity. Locally, `--candidate` defaults to the head.

Commit metadata is deliberately absent: two commits with identical trees are the
same candidate. The tree is read NUL-safe.

### Harmless prose

A path is excluded from `input_identity` only when it is prose no execution
reads:

- Markdown that **no** group declares as an input, and
- the `non_affecting_paths` classes the catalog already declares.

A declared input outranks both. `cabal.project` and every `.cabal` file are
refused as prose however a catalog classifies them.

The group inputs this rule consults come from the **candidate tree alone**,
unlike selection, which unions both revisions: a fingerprint that depended on the
base would differ between two runs over the same tree.

So editing, renaming, or deleting harmless prose leaves `input_identity`
unchanged, while a source, package description, project file, fixture, consumed
document, file mode, catalog, or workflow change moves it.

## Requesting groups from a pull request

A pull-request body may request extra groups in one fenced block whose info
string is the bare word `validation-request`, one catalog ID per line:

````markdown
```validation-request
test.workflow
all-hspec
```
````

- `all-hspec` selects every group whose `framework` is `hspec`, **including
  optional ones**.
- A request only ever adds coverage; it never removes the floor or an affected
  group.
- An unknown ID, a malformed or unterminated block, an info string that carries
  anything else, more than one block, or an `all-hspec` request matching no Hspec
  group is an error exit with a diagnostic.
- Fence nesting is honoured, so an example inside an outer fenced block is not a
  live request.

The planner reads the text from `--request-file`; the [`plan` job](#plan) writes
that file from the live body.

## Plan JSON

`--json` emits the plan as a stable object:

| Key | Meaning |
| --- | --- |
| `schema_version` | The plan format's revision. |
| `policy_version` | The policy identity digest. |
| `catalog_policy_version` | The catalog's declared policy revision, as an integer. |
| `input_identity` | The candidate's input identity digest. |
| `toolchain`, `runner_os` | The pinned platform the identity covers and a reusable receipt must match. |
| `catalog` | The resolved `source` and group count, plus the classification the runner must reproduce: `override` (the `--catalog` path, or `null`) and `candidate_digest`, a digest of the candidate's catalog document, binding its contents and not only its path. |
| `base`, `head`, `candidate` | Each revision's name with its resolved `commit` and `tree`. |
| `base_package_metadata` | `present` or `absent`. |
| `base_catalog` | `present`, `absent`, or `not-applicable` when `--catalog` overrode it. |
| `request` | The request `source`, its literal `ids`, its `all_hspec` flag, and the `resolved` identifier set. |
| `changed_paths` | Each path with its Git `status`, its `classification`, and its `consumers`. |
| `unknown_inputs` | The unclassified paths, sorted. |
| `groups` | Every catalog group with `selected`, `inputs_changed`, `reason`, and its declared metadata, including `runner` and `platforms` (the declared list, or `null` for everywhere). |
| `selected` | The selected identifiers, in catalog order. |
| `workers` | The validated worker assignment (each worker's `name`, sorted `runner_classes`, and `groups` in catalog order, workers sorted by name), or `null` for a plan resolved without `--worker`, which no tool will execute, reuse, or aggregate against. |

## Runner classes and workers

A group declares the runner class it needs, and a worker declares the classes it
provides. Nothing is inferred from a worker's name.

| Class | What a worker declaring it provides |
| --- | --- |
| `cpu` | An ordinary headless worker: builds, Hspec suites, and the console smoke. |
| `display` | A windowing session: on Linux, an isolated X11 display or headless Wayland compositor established for each group, by the worker around it or by the group's own command inside its execution. |

Each worker is declared once, to the planner, with `--worker`. CI's declarations
are in the workflow's `Resolve the plan` step; [Workers](#workers) lists them, and
[A local run and its receipt](#a-local-run-and-its-receipt) has the macOS one.

Before producing a plan, the planner refuses, naming every problem:

- a worker declared twice or with an invalid name;
- an unknown runner class, or a group the catalog does not register;
- a group assigned to two workers;
- a group whose runner class its worker does not declare;
- **a selected group no worker owns**.

The validated assignment is part of the [plan identity](#receipts), so the same
selection routed differently is a different plan. A plan resolved without any
`--worker` explains selection only: `run.py`, `reuse.py`, `aggregate.py`, and
`ci_image.py` all refuse it.

Every later consumer reads the assignment from the plan:

- `run.py` takes the worker's name and the runner classes it provides, and
  refuses, before executing anything, a group whose class the execution does not
  declare, a declaration that differs from the classes the plan recorded for that
  worker, and a group assigned to another worker.
- `reuse.py` reports each worker's `run-<name>`, `groups-<name>`, and
  `assigned-<name>` outputs, and refuses an earlier receipt recorded by another
  worker or for another runner class.
- `aggregate.py` takes each worker's job result and its groups from the plan. A
  worker owing selected work that reported no result, or did not succeed, fails
  the verdict whatever the others did.

`reuse.py` and `aggregate.py` accept a worker's group list beside its name only as
a restatement: an undeclared name, or a list that is not exactly the plan's
assignment, exits `2`.

## The MEMORY.md rule

`MEMORY.md` holds orientation and owner decisions, not a changelog.
Implementation pull requests do not edit it: status belongs in the pull request
body and the owning subsystem document, and an owner-requested change to it is a
standalone Markdown-only change. Given `--event pull_request`, the planner
refuses a range that does both of these:

- adds, modifies, deletes, or renames the root `MEMORY.md`, a rename counting
  from either endpoint;
- changes at least one path that does not end in `.md`.

The diagnostic names the rule, every non-Markdown path that triggered it, and the
fix. It exits `2`, which fails the [`plan` job](#plan) and so `build-test`.

The rule does not refuse a pull request that changes `MEMORY.md` and only `.md`
files, a push (that change has already landed), a `MEMORY.md` anywhere but the
root, or a pull request whose branch merely merged in master commits that changed
it: CI plans from the fork point, which excludes them.

**The rule has no override**: no request entry, label, or environment variable
reaches it. A plan resolved without `--event`, as a local plan usually is, applies
no contribution rule, because `--base origin/master` is not a fork point once
`master` has moved on. To check a branch locally as CI will:

```bash
python3 tools/validation/plan.py --base "$(git merge-base origin/master HEAD)" --head HEAD --event pull_request
```

## Running validation on GitHub

`.github/workflows/validation.yml` runs on every `pull_request` that is opened,
reopened, synchronized, or **edited** (the request block lives in the body), and
on every push to `master`. Its concurrency group is per pull request and
**deliberately never cancels**: a prose edit must not destroy a code run that is
still the newest useful execution. Freshness is enforced by comparing the plan
with the pull request's current state.

The default permission is `contents: read`, and no job uses a secret. `plan` adds
`actions: read` to look up an earlier run's receipt artifacts; `build-test` holds
it for the timings.

The pinned platform is declared once, as workflow-level `env`. The planner checks
the candidate's committed [image descriptor](#the-descriptor) against those values
and folds them, with the image digest and native manifest, into the candidate's
input identity; each worker verifies them inside the image.

### `plan`

The first job needs Python 3 and Git alone, so a documentation candidate never
pays for a Haskell image. It times out in five minutes, checks out full history,
and resolves the comparison range through `tools/validation/range.py`:

| Event | Base | Head |
| --- | --- | --- |
| `pull_request` | `git merge-base <base sha> <head sha>` | the pull request's head |
| `push` | the event's own `before` commit | the pushed commit |

**The merge base of a push's endpoints is not a conservative stand-in for
`before`.** When a push replaces history, the common ancestor can be older than
the work being dropped, and a diff from there does not contain the removal at
all. So a `before` that is absent or unresolvable fails the job with a diagnostic
rather than being guessed.

The pull-request body reaches the planner through a file written from the event
payload's environment variable, **never through shell interpolation**: it is
contributor-authored text. The event reaches `--event` the same way. A push
carries no body and no request.

The job then runs [the reuse lookup](#reusing-an-earlier-execution) and uploads
`plan.json` and `applicability.json` as one artifact. Its outputs are the selected
groups, the groups that still have to execute, the candidate's input identity, and, for
each worker, whether it still has work and every group assigned to it. The worker
declarations are passed to the planner once, in `Resolve the plan`; no other step of the
workflow restates them. A planner error fails the job; a reuse lookup that fails does
not, it publishes a document that reuses nothing.

### Workers

Four workers run in parallel, each with a 45-minute timeout (90 for `vulkan`),
each inside the [Linux CI image](#the-linux-ci-image) the plan names by exact
digest, and each **skipped entirely** when it has nothing to execute:

| Job | Runner class | Groups |
| --- | --- | --- |
| `haskell-engine` | `cpu` | `build.all`, `smoke.console`, and every other non-optional `cpu` group not named below |
| `haskell-workflow` | `cpu` | `test.workflow` |
| `glfw-native` | `display` | `test.glfw-native`, `test.glfw-wayland` |
| `vulkan` | `cpu`, `display` | `test.vulkan-headless`, `test.vulkan-native`, `test.vulkan-wayland`, `test.vulkan-lua-engine-native`, `test.vulkan-run-native` |

- A worker continues past a failing group, uploads its receipts whatever
  happened, then fails if any group failed. A group an earlier execution covers is
  announced as reused, not as unselected.
- Each receipt is also uploaded on its own as
  `receipt-<group-id>-<input-identity>`, on pull-request runs and `master` pushes
  alike. That is the evidence a later candidate looks up.
- Every job executes one integration candidate, the commit GitHub resolved for
  the event, and asserts that it checked that exact commit out.
- Before executing anything, a worker verifies that its environment is the
  planned image and links a native consumer against its GLFW; see
  [Planning and verifying against the image](#planning-and-verifying-against-the-image).
  It installs nothing.
- Every container job runs with Docker's `--init`. Without an init process as
  PID 1, a process group the runner killed would leave zombies that still answer a
  liveness probe.
- Each container job records its workspace as a Git `safe.directory` before its
  first Git read, because it runs as root over a checkout the runner's user owns.

Two caches are restored, both keyed on inputs a Markdown edit cannot change; see
[Cache layers](#cache-layers). A cache miss costs time and can never change a
result.

| Cache | Path | Key |
| --- | --- | --- |
| the Cabal package store | `/opt/hetoimasia/cabal/store` | the environment key, `cabal.project`, `cabal.project.common`, and every `.cabal` file |
| the build tree | `dist-newstyle` | those, plus every Haskell source, with fallbacks inside the same environment |

### The display worker

`glfw-native` starts a display around each group it runs. Its steps are the CPU
workers', with caches keyed separately as `dist-newstyle-native-…`, except that
each group runs through a display helper:

```bash
bash tools/display/x11.sh --summary "$GITHUB_STEP_SUMMARY" -- \
  python3 -I tools/validation/run.py test.glfw-native --plan plan.json --receipts receipts \
  --worker glfw-native --runner-class display --toolchain ...
```

`test.glfw-wayland` runs under `tools/display/wayland.sh` with the same arguments.
**The routing is on the group's identity**: a group added to this worker runs
under the X11 helper unless it is named there too.

`tools/display/x11.sh` establishes an isolated X11 display for one command and
stops it afterwards:

1. It starts `Xvfb` with `-displayfd`, so the server itself reports the free
   display number once it accepts connections, within thirty seconds.
2. It queries the server with `xdpyinfo`.
3. It starts `openbox` and waits at most ten seconds for it to announce itself on
   the root window.
4. It removes `WAYLAND_DISPLAY`, sets `XDG_SESSION_TYPE=x11`, exports `DISPLAY`,
   and records the display, server vendor and window manager in the job summary.
5. Only then does it run the command, with
   `HETOIMASIA_NATIVE_SESSION=isolated-x11:<display>`, which that command and its
   children inherit and nothing else does. The suite refuses any session that is
   not X11 on exactly that display, so no dummy platform, XWayland session or
   backend fallback can stand in.

Server startup has three failures, told apart by what the helper observed: the
server **exited** before reporting a display, its report was **unusable** (closed,
or named no display number), or the thirty-second **bound** expired. The rules
that keep them apart:

- Two processes observe, one the report and one the exit, because a report channel
  that something inherited can stay open after the server has gone.
- The exit is observed by waiting: reaping the server *is* the observation. The
  shell's job table is never asked, and a status above 128 is not read as "still
  alive". A wait that a signal cut short reports no exit.
  The exit is reported once and that status is never collected again; after the reap
  the process id may name someone else, so presence never decides that the wait
  finished.
- The two observations are never ordered against each other. They are collected
  until a display is named or the bound expires, then chosen by a fixed
  precedence: a named display, then an exit, then an unusable report, then the
  bound. A server that names a display and exits at once is therefore followed,
  and an unusable report is settled only at the bound.
- The first two quote the server log's tail.

Stopping belongs to the process that started the server and is asked for by
signal: the handler stops what it started, waits for it, and ends, so a stopped
server, or a report channel the helper closed itself, is never reported as an
outcome. Cleanup stops only what the job table still lists as running, **never a
remembered process id**, which may by then name someone else's process. (Waiting
for the unreaped server by its id is exact: an id cannot be reused before it is
reaped.) A catchable signal (`TERM`, `INT`, `HUP`) leaves neither a
running server nor a scratch directory behind, and exits `143`, `130`, or `129`.

A missing server or window manager, each startup failure, a server that does not
answer, and a window manager that exits or never takes the display each end the
helper with status `1` before the command starts, so no real desktop is ever
authorized by a failed isolation. The group then writes no receipt and the job
fails, and `build-test` reports both the missing receipt and the worker that
failed. Nothing retries it, skips it, or makes it optional.

A documentation-only push *following* a code change still selects the display
groups against the merge base, and the job is skipped through receipt reuse.

### The Vulkan worker

`vulkan` runs the groups that build through `cabal.project.vulkan`, so that
closure is built once, in `dist-vulkan`, by one job. It declares both runner
classes and passes both to every execution.

**No display helper wraps `run.py`.** `tools/vulkan/run.sh native` starts
`tools/display/x11.sh` itself when it runs on Linux with no consent of its own, so
the display's startup and teardown are inside the measured execution, and a
display that cannot be established is that execution failing, with a receipt. A
command already inside an isolated display, or carrying the desktop opt-in, uses
that session. `test.vulkan-wayland`'s command starts `tools/display/wayland.sh`
itself for the same reason.

The X11 helper keeps its server and window-manager logs in the group's evidence
directory (`--retain`), and the suite writes each private scenario's output and
record there; the worker uploads them with its receipts. Its caches are keyed on
`cabal.project.vulkan`: `cabal-store-vulkan-…`, falling back to the ordinary
store, and `dist-vulkan-…`. A job summary shows each native group's preparation
and execution times against their budgets.

#### The isolated headless Wayland session

`tools/display/wayland.sh` is the second display helper, used the same way:

```bash
bash tools/display/wayland.sh --summary "$GITHUB_STEP_SUMMARY" -- <command>
```

It starts the image's pinned Weston for that one command and stops it afterwards.
The native suite accepts the `isolated-wayland:<socket>` consent, on Linux, only
when `WAYLAND_DISPLAY` names exactly that socket and `DISPLAY` is unset. The
connection-loss children never end this compositor: each starts and ends one of
its own, in a private runtime directory. The backend-selection case that asks for
Wayland in an X11-only environment runs its child under `tools/display/x11.sh`
from inside this helper's run.

The isolation does not depend on how the machine is configured:

- a private `XDG_RUNTIME_DIR`, created for the run, holds the only socket, which
  the helper names;
- `WAYLAND_DISPLAY`, `WAYLAND_SOCKET`, and `DISPLAY` are removed before the
  compositor starts, and `XDG_SESSION_TYPE=wayland`; `DISPLAY` and
  `WAYLAND_SOCKET` stay removed for the command too;
- the headless backend is named explicitly and `--no-config` passed, so no
  `weston.ini` or ambient variable can select another backend or XWayland;
- readiness is established by **connecting**, because a socket file appears before
  the compositor serves it: the helper tries `wayland-info` on its socket until it
  succeeds, within ten seconds shared by the attempts and the waits.

Only then does the command run, with `WAYLAND_DISPLAY` naming that socket and
`HETOIMASIA_NATIVE_SESSION=isolated-wayland:<socket>`. A missing `weston` or
`wayland-info`, a compositor that exits, and one that never serves the socket each
end the helper with status `1` before the command starts; a usage error exits `2`;
otherwise the command's own status is returned.

The compositor is stopped and reaped and the runtime directory removed on every exit
path the helper can handle, including a failed start and a catchable signal, which ends
it with `128+N`. Cleanup stops and waits for every job the shell still lists as running,
a readiness client in mid-attempt included, taken from the job table and not from a
recorded process id, and signals nothing it did not start. Cleanup and the signal traps
are installed **before** the private directories are created, so the setup window is
covered too.

The `ci-image` workflow's dispatch-only [`route: wayland-probe`](#the-builder)
exercises the helper against a real compositor.

### Receipts

`tools/validation/run.py` executes one group and writes `<group-id>.json` into its
receipts directory. The resolved plan is its only authority:

```bash
python3 -I tools/validation/run.py <group-id> --plan plan.json --receipts <dir> \
  --worker <worker> --runner-class <class>
```

**`-I` is required**: the runner refuses to start without it.

| Option | Meaning |
| --- | --- |
| `--plan` | The resolved plan. Required: the group's command, its timeout, and the plan identity its receipt must name all come from here. |
| `--receipts` | The directory the receipt is written to. |
| `--repo-root` | The checkout to execute in. Defaults to the working directory. |
| `--worker` | The executing worker's name. Required; the plan must assign the group to it. |
| `--runner-class` | A runner class the executing worker provides. Required and repeatable; the set must equal the classes the plan recorded for that worker and include the group's class. |
| `--toolchain NAME=VERSION` | A toolchain version to record. Repeatable; the runner always records its own Python version. |

There is **no option that sets the executed revision**: the runner reads it from
the checkout and refuses to run unless that is the plan's candidate. A fixture
catalog reaches the runner through the plan. A group the plan explained away is
refused and leaves no receipt.

The receipt (schema 4, as are plans) records:

- the group, the exact command, `outcome`, exit status, start and end timestamps,
  the measured duration and the declared timeout;
- `expiry` (how a deadline expired and what cleanup followed), `executed` (whether
  the command ran at all), `preparation` (its own record), and `evidence` (the
  files left in the evidence directory);
- the plan identity, the candidate's input and policy identities, the pull
  request's head commit, and separately the commit and tree that actually
  executed: **a receipt must not imply that the head itself ran**;
- the runner's OS and architecture, the worker, the runner class required, the
  toolchain versions, and `source_run_url`.

`outcome` is `passed`, `failed`, or `timeout`. The runner exits `0` when the group
passed, `1` when it failed or timed out (the receipt is still written), and `2`
for a diagnostic that prevented any execution.

The identity fields are **copied from the plan**, never recomputed. `toolchain` is
exactly the declaration the caller passes; the runner's own interpreter is
recorded beside it as `runner_python`. `source_run_url` names this run and
attempt; an execution no later run can attribute is not reusable evidence.

A plan is rejected outright when it could not honestly have produced a verdict: an
unreadable or non-object document, another schema version, a missing or mistyped
field, a group registered twice, a non-positive timeout, no groups at all, a
`selected` list naming an unregistered group or naming one twice, or a `selected`
list that disagrees with the groups' own `selected` flags.

**Plan identity** is a SHA-256 over everything that decides what must run and how:
the plan and policy revisions, the digest of the catalog that classified the
candidate, the candidate's input identity, the toolchain and `runner_os`, the
commits and trees of the base, the head and the candidate, the normalized request,
the worker assignment, and every group's selection, reason, runner class, command,
timeout, and preparation. It omits the catalog and request *paths* and the changed-path
listing. The catalog digest is in it because a worker holding a rewritten override
catalog *and* a matching copy of the plan would otherwise satisfy itself.

#### Execution provenance

The tree that executed has to *be* the candidate. Before anything runs, the
runner checks three things against `plan.candidate` and refuses with exit `2`,
leaving no receipt, when any does not hold:

| Check | Why it is a refusal |
| --- | --- |
| `HEAD` is the candidate commit | Two commits can share a tree, and a receipt records the commit it read. |
| `HEAD`'s tree is the candidate's tree | The digests the receipt carries are of that tree. |
| No uncommitted change to a relevant input | A working tree the candidate does not contain is not that candidate. |

The comparison is against the **candidate**, not the head: a plan with another
`--candidate` runs from a checkout of that candidate, and its receipt keeps
`head_commit` and `executed_commit` distinct.

**The candidate's own code is checked before any of it runs.** `plan_identity.py`
and `receipts.py` live under `tools/validation/`, inside the mutable checkout: an
edited classifier could excuse its own edit. The same is true of the standard
library and the interpreter: a `json.py`, or a `sitecustomize` hook, on
`sys.path` would run first. So:

1. The runner refuses to start unless its interpreter was isolated with `-I`,
   which ignores the environment, skips user site directories, and prepends
   neither the script's directory nor the working directory.
2. It reads the plan's candidate and proves the checkout with its own code, the
   standard library, and Git plumbing, and refuses **any** difference under
   `tools/validation/` or `.github/workflows/`, with no classification at all.
   Those two roots are restated in the runner, because the catalog and the
   planner live under them.
3. Only then does it import `receipts` and the planner's modules, each by path, in
   the planner's dependency order.

The floor this cannot reach past is `run.py` itself: a checkout that has edited
the runner is not running the runner. The hosted workers check the candidate out
fresh and confirm its commit first.

**What counts as relevant.** The classification is the one that produced the plan,
never the working tree's: the candidate commit's package graph, and the catalog
the plan was resolved with (the fixture when `--catalog` supplied one). The runner
digests the catalog it reads and refuses one that no longer matches the plan's
`catalog.candidate_digest`. Tracked and added paths are held to the same rule: a
path is relevant unless it is [harmless prose](#harmless-prose), and **a file no
group declares is relevant too**. A `cabal.project.local`, for example, is refused.
Staged and unstaged changes, additions, deletions, renames, and mode changes all
count, and the diagnostic names the paths.

The single exemption is what the candidate's catalog declares in
`generated_paths`. A declaration never outranks an input: declaring `plan.json`
exempts the one at the repository root, not a `tools/validation/plan.json`, and
`*.pyc` does not exempt a `__pycache__` there.

**No ignore rule is consulted at all**: not `.gitignore`, `.git/info/exclude`, or a
machine's global excludes. Any of them could hide a new source. `generated_paths` is
catalog data under a mandatory policy root, so widening it moves the policy's
identity and is reviewed like any other change; the validation artifacts
`.gitignore` also lists get no exemption from being there. The validation
tools set `sys.dont_write_bytecode`, because a `__pycache__` beside them is
exactly what the runner would refuse.

**The checkout's index, attributes, and configuration are not trusted either.**
`--assume-unchanged`, `core.fileMode=false`, a `clean` filter, or
`core.symlinks=false` can each empty an ordinary `git diff`. So Git is asked only
for the recorded trees, and modes and object ids are compared directly:

- **the index** against the candidate, path by path; an unmerged entry is a
  difference;
- **the working tree** against the candidate, by reading each tracked path's raw
  bytes and `lstat` and computing its Git object id here. A symlink hashes its
  target, a regular file its contents, and a directory or device holds no blob, so
  a type change is a change. The executable bit compared is the **owner's**, as in
  Git's own model;
- **every addition**, found by walking the filesystem under the root the command
  will run in, not by asking Git, which `core.worktree` or `GIT_WORK_TREE` can
  point elsewhere. A **directory** the candidate's paths do not put in the tree is
  an addition too, named *and* descended into, so what lives inside a generated
  directory is still classified on its own terms. A directory carrying its own
  `.git`, and a **symlink** standing where a directory would be, cannot be walked:
  both are plain differences, and no `generated_paths` entry exempts them.

Git runs in an environment stripped of the variables that redirect it (`GIT_DIR`,
`GIT_INDEX_FILE`, `GIT_WORK_TREE` and their kin) and with
`GIT_NO_REPLACE_OBJECTS` set, because a `refs/replace` entry could substitute the
candidate's tree or a package description. That is applied to the runner's **own
environment**, so the candidate's classifier and the group's command inherit it.

A **submodule** gets all three questions too, recursively, once its path is
confirmed to be a real directory. Paths found there are named from the
superproject. A submodule this checkout cannot read is a difference. So is a
checkout whose filesystem cannot carry an executable bit.

Validating uncommitted work is not supported: commit it, or plan and run from the
commit you have.

#### Preparation and the watchdog

A stage (the preparation, then the command) is measured from its start until the
command **and every descendant it started in its session** have gone, or until its
deadline, whichever comes first. A teardown that never finishes therefore expires
the deadline like a stalled setup does.

A group with a preparation runs it first, under its own budget, and records it as
`preparation`. A preparation that fails or expires ends the group there: the
command never starts, `executed` is `false`, the group's outcome is the
preparation's, and `duration_seconds` is `0`. A receipt that claims an execution
after a preparation that did not pass, or no execution without one, is malformed.
The group's `timeout_seconds` bounds the command alone.

Both stages run with `HETOIMASIA_VALIDATION_EVIDENCE` naming
`<receipts>/evidence/<group-id>/`, which the runner empties and creates afresh.
Whatever a stage leaves there is listed in the receipt's `evidence`, by paths
relative to the receipts directory, and uploaded,
so a group that failed or expired keeps it.

**The boundary is the session**, which the runner creates for the stage and whose
identifier is the command's own process id. A descendant that moves into another
process group is still in it. Membership is read from the kernel, from `/proc` on
Linux and from `ps` with `getsid` on macOS, and asked again on every poll.

- Zombies are not members.
- A session that cannot be read is not an empty one: the stage is treated as still
  running, so it expires instead of passing, and expiry's kill falls back to the
  command's own process group and every remembered one.
- An individual process is signalled only after confirming that it is still in the
  stage's session.
- A descendant that starts a session of its own with `setsid` leaves the stage. It
  neither holds a measurement open nor is signalled; **a command that starts one
  owns ending it**.
- Nothing outside the stage's session is ever signalled, and never the runner.

**Completion.** Finding a member is reliable; finding nobody is believed only from a
pass whose bracket held. The runner brackets a pass with two throwaway child processes
and asks every process identifier created between them its session directly. A pass is
repeated, for at most two seconds, when identifiers wrapped, a marker could not be made,
or more than 4,096 were created; a session that never gives a trustworthy pass is not
known to be empty and holds the stage open. Unrelated processes created meanwhile are
only more identifiers to ask: they neither spoil a pass nor delay completion. This
relies on identifiers being allocated sequentially, as on Linux and macOS.

**What completion does not guarantee** (owner decision): it is believed from that
pass, not proved. A member that is alive at the closing marker, forks a
replacement after it, and exits before its own membership query is missed. The
stage can then be reported finished early, as `passed` or `failed` by the leader's
exit status, with a `duration_seconds` that is too short and the descendant left
running unreported.

**Expiry cleanup has its own, separate guarantee** (owner decision). At expiry the
runner sends `SIGTERM`, waits the grace period, and then stops and kills the group
the command was launched in, every member it observed in the stage's session, and
every process group any of them was observed in, repeating until a fixed point or
its cap. Groups and processes once observed are remembered and signalled again
whether or not a later pass sees them. **The expiry residual:** a descendant that
keeps handing off into fresh process groups faster than observation finds them may
survive. Cleanup does not borrow completion's weaker check:

- It believes an empty session only from a pass during which nothing at all was
  created on the machine, discounting the processes the observer itself starts. A
  pass spoiled by an unrelated creation is repeated, for at most ten seconds. A
  member found is acted on at once.
- What survives the grace period is first stopped in place, because a stopped
  process cannot fork, until a strict pass finds no member that is not stopped.
  Only then is everything killed, until a strict pass finds the session empty or
  ten seconds have passed.
- **If the cap runs out before the session is confirmed empty, cleanup returns
  `killed: true`**, the outcome stays `timeout`, and the runner returns within its
  bound. `killed: true` therefore means that something was killed, or that the
  runner could not confirm nothing needed to be.
- `SIGTERM` is never repeated to a process: it goes individually, once, to each
  process found at expiry and to each created in the grace period. The processes
  told are tracked by identifier. When the session could not be read at the first
  signal, it is asked again for one second of elapsed time, and failing that only
  the launched process is told; the rest are told when first observed.
- Every other signal also goes to each remembered group and process. A group whose
  first process is still alive is signalled only if that process is in the
  session. A remembered process is asked its session immediately before every
  `SIGSTOP` and `SIGKILL`, so an identifier that has gone, or been reused **outside
  the stage**, is not reached.
- **No observation outlasts the deadline of whoever asked.** The `ps` fallback is killed
  when its caller's time runs out and none is started once it has. The platform's own
  process table is not read once the deadline has passed, and the deadline is checked
  before every listed process and every bracket identifier is asked. The first
  termination's second, the cleanup passes' caps and the stage's deadline each bound the
  observations made inside them. A pass that runs out of time is *unknown*, neither a
  partial answer nor an empty session. Only one query already in flight, and the short
  poll sleep between passes, can run past a deadline.

**What a command's cleanup must do.** Every process created in the grace period is
told to stop once, including the children a cleanup starts. A cleanup therefore
ignores `SIGTERM`, `SIGINT` and `SIGHUP` for its whole duration, **before it does
anything else** (`trap '' TERM INT HUP` in the shell helpers); an ignored
disposition is inherited across `fork` and `exec`. Evidence is then retained,
scratch files are removed, and the exit status is the one the signal that started
the cleanup, or the command, gave it (143, 130, 129, or the command's own). A
cleanup that hangs is still frozen and killed after the grace period.
`tools/display/x11.sh`, `tools/display/wayland.sh` and `tools/vulkan/run.sh` do
this.

Cleanup is recorded as `expiry`, `{"expired_at", "cleanup_seconds", "killed"}`, and
never counted in `duration_seconds`. **An expired stage's outcome is `timeout`
whatever its process reports afterwards**, an exit of `0` included.

### Reusing an earlier execution

`tools/validation/reuse.py` runs in the `plan` job and asks, for every selected
group, whether some finished run already executed it against byte-identical
inputs. It writes `applicability.json`, which the workers and the aggregate read:

```bash
python3 tools/validation/reuse.py --plan plan.json --repo <owner/name> --output applicability.json
```

| Option | Meaning |
| --- | --- |
| `--plan`, `--repo`, `--output` | The resolved plan, the repository to read evidence from, and the applicability document to write. |
| `--workflow` | The workflow whose runs may produce reusable evidence. Defaults to `.github/workflows/validation.yml`. |
| `--worker NAME[=GROUP,...]` | Restate one of the plan's workers, and optionally its groups, which must agree with the plan's assignment exactly. Repeatable. |
| `--budget-seconds` | The whole lookup's budget. Defaults to 120. |
| `--gh` | The GitHub CLI executable to read through. |
| `--summary` | A Markdown file the reuse table is appended to. |
| `--offline` | Write a document that reuses nothing, without any lookup. |

Eligibility is **not** gated on `inputs_changed`: contribution decides what is
*selected*, identity decides what may be *inherited*.

For each selected group the step lists the artifacts named
`receipt-<group-id>-<input-identity>`, expired ones included, and orders them
newest first by creation time, with the artifact id breaking ties. **Only the
newest is ever considered.** Reaching past a newer failure or expiry for an older
pass would publish a green verdict over the evidence that described these inputs.

That artifact is accepted only when all of this holds:

- it has not expired and names a usable identifier;
- its run belongs to this repository and to `--workflow`;
- its run is `completed` and concluded `success` or `failure`, not cancelled;
- the archive holds exactly `<group-id>.json`, and that document passes the same
  receipt contract a fresh receipt does;
- the receipt names that same run **and the attempt the run is currently on**;
- it records the command and the preparation command the plan selected (a changed
  preparation deadline moves the plan's identity, not this match), and an execution
  (a group its preparation stopped is never reused);
- it matches the candidate's `input_identity`, `policy_version`, `toolchain`, and
  `runner_os`, and records the runner class the group requires and the worker the
  plan assigns it;
- it records `passed` with exit status `0`.

Everything else is an obstacle, never a pass: the group executes. So does every
group the budget did not reach. A refused artifact is recorded in `rejected` with
its run, and `build-test` names that run beside the execution it forced.

Retention is GitHub's artifact default; nothing is copied or pinned. In-flight
work is never shared: a prose push while a code run is still executing plans its
own run and executes, and neither cancels the other.

**Reuse is a claim about declared inputs, not proof against nondeterminism.** It
does not state that the group is deterministic, that an undeclared input did not
move, or that re-running would agree. Where that matters, the remedy is a declared
input.

### The aggregate and `build-test`

`build-test` runs after the plan and every worker with `if: always()`, so the
required check always reaches a conclusion. It downloads the artifacts, writes
per-job queue, setup, and execution timings to the job summary, and decides the
verdict:

```bash
python3 tools/validation/aggregate.py --plan plan.json --receipts <dir>
```

| Option | Meaning |
| --- | --- |
| `--plan`, `--receipts` | The plan the verdict is about, and the collected receipts. |
| `--applicability` | The document recording earlier executions that still apply. |
| `--worker NAME=RESULT[:GROUP,...]` | One of the plan's workers and its job result, optionally restating its groups, which must agree exactly. Repeatable. |
| `--expect-head`, `--expect-base` | The pull request's current head and merge base. |
| `--expect-request-file` | A file holding the pull request's current body. |
| `--summary` | A Markdown file the verdict table is appended to. |

| Group | What satisfies it |
| --- | --- |
| Selected, with a fresh receipt | The receipt is well formed, says it passed, names this plan's identity and head, records the selected command and preparation and a passing execution with exit status `0` of **this plan's candidate** commit and tree, agrees on `input_identity`, `policy_version`, `toolchain`, and `runner_os`, and came from the worker and runner class the plan routes it to. |
| Selected, with no receipt | Only an applicability record for this plan and candidate, whose receipt passes the same contract (command, preparation and passing execution included), whose stored proof and restated commit, tree and run agree with it, and whose artifact is named `receipt-<group-id>-<input-identity>` for that group. It is held to the plan's route and the compatibility fields, not to this plan's identity and head. It is reported as `reused`, with a link to the run. |
| `unaffected`, `optional-unrequested` | Nothing is needed; reported as an omission. |
| `platform-inapplicable` | Nothing is needed, and **evidence is refused**: a receipt or an applicability record for it fails the verdict. It is never reported as having passed. |

Everything else fails, including **any worker that did not conclude `success`, or
reported no result at all, while its groups were asked to execute**. Passing
receipts do not excuse a worker's `failure`. A fresh receipt always outranks an
applicability record, so a new failure is never overruled by an older pass. A
worker skipped because every group it owns was covered is not an obstacle. A stale
or malformed applicability record satisfies nothing and is reported as an obstacle.
A group its preparation stopped is reported as never having run, with the reason.
The aggregate asks the candidate and compatibility questions as well as the runner,
because a verdict rests on the document in front of it; the diagnostic names the
field that disagreed.

**Timings cannot change the verdict.** `tools/validation/timings.py` renders a
report. When its API call fails or cannot be read, the step names the gap (a
`::warning::` and an `Unavailable:` note under **Run timings**) and concludes
successfully. That tolerance belongs to the timing step alone; the verdict step
keeps its default success condition, so it is skipped, and `build-test` fails, when
the plan job, the read of the pull request's current state, or another required step
fails.

The `--expect-*` options add freshness: `build-test` re-reads the pull request's
head, base, and body from GitHub and compares them against the plan, so an older
run, or a rerun of an older request on the same commit, fails.

The aggregate prints one line per group with its reason and outcome, and exits `0`
for a passing verdict, `1` for a failing one, and `2` for a diagnostic that
prevented a verdict.

#### Re-runs

Re-running a failed worker, or `build-test` alone, must be able to change the
verdict of the run it belongs to, and must never let an earlier attempt decide it.
Each worker uploads its receipts as one artifact, `validation-receipts-<worker>`,
with `overwrite: true`. **Without it the run keeps both attempts' artifacts**, and
the download, which takes one per name by artifact id, can read the older, failed
receipts.

- A worker the re-run did not include keeps the artifact and the job result of the
  attempt that last ran it. Another worker's later receipt cannot stand in for it.
- A re-run worker's artifact is replaced whole, never merged: a group its new
  attempt left without a receipt stays missing.
- A re-run worker that fails or is cancelled before it uploads leaves the earlier
  artifact in place, but its job result is no longer `success`, which fails the
  verdict.

## The Linux CI image

Linux workers install nothing. They run inside one published image,
`ghcr.io/coghex/hetoimasia-ci`, which carries:

- GHC 9.14.1 at `/opt/hetoimasia/ghc` and Cabal 3.18.1.0 at
  `/opt/hetoimasia/cabal-install`, both on `PATH`, installed from the upstream
  binary distributions `tools/ci-image/toolchain.pin` pins by URL and SHA-256;
- `CABAL_DIR=/opt/hetoimasia/cabal`, an explicit `store-dir` of
  `/opt/hetoimasia/cabal/store`, and a Hackage index snapshot that
  `cabal.project`'s `index-state` selects from;
- the C build prerequisites, CMake, `pkg-config`, the tools the workflow tests'
  shipped steps call (`git`, `jq`, `procps`), and the X11 and Wayland development
  libraries (`libwayland-dev` also supplies `wayland-scanner`), over an
  `ubuntu:24.04` base pinned by digest, with the resolved package list at
  `/opt/hetoimasia/packages.txt`;
- the private GLFW prefix at `/opt/hetoimasia/native/glfw`, built by
  [the native recipe](#the-native-recipe) and exported through `PKG_CONFIG_PATH`;
- [the Vulkan runtime](#the-vulkan-runtime) beside it at
  `/opt/hetoimasia/native/glfw/vulkan`: the loader and headers, Mesa's Lavapipe
  software driver, the Khronos validation layer, and the pinned glslang compiler
  behind a `glslangValidator` wrapper, each at exactly the revision
  `tools/native/vulkan.pin` names;
- `xvfb`, `openbox`, and `x11-utils` for the X11 helper, and Weston at exactly the
  revision `tools/ci-image/compositor.pin` names, with `wayland-utils`, for the
  Wayland one. Weston is installed with an `=` constraint, so an archive that no
  longer offers that revision fails the layer, and the installed revision is read
  back from `dpkg`.

Nothing in the image starts a display or a compositor. It carries no project
source, project build output, captures, or vendor Vulkan SDK, and compiles no
shader. It embeds its recipe fingerprint, native manifest hash, compositor
revision, and every Vulkan identity in `/opt/hetoimasia/image.json` and in its
labels, never its own digest.

Input hashes cannot promise a byte-identical rebuild, because the Ubuntu archive
and the Hackage index move. So an image is published once per fingerprint and then
only ever addressed by digest.

### The recipe fingerprint

Every file under `tools/ci-image/` and `tools/native/`, plus
`.github/workflows/ci-image.yml` and `tools/validation/ci_image.py`, is a recipe
input, **except** `tools/ci-image/descriptor.json`. The fingerprint covers each
input's path, mode, type, and content id from one commit's tree:

```bash
python3 tools/validation/ci_image.py fingerprint --revision HEAD
```

The builder's build context is exactly those files, extracted from the same commit
by `tools/ci-image/builder.py stage`, so an image cannot be built from anything
its fingerprint does not cover.

### The descriptor

`tools/ci-image/descriptor.json` names the image every Linux worker runs:

| Field | Meaning |
| --- | --- |
| `schema_version` | `2`. |
| `reference` | The registry repository, without a tag. |
| `digest` | The image's `sha256:` digest. Workers run exactly this. |
| `recipe_fingerprint` | The recipe fingerprint the image was built from. |
| `native_manifest` | The SHA-256 of the native manifest inside the image. |
| `platform`, `architecture` | `linux` and `amd64`. |
| `ghc`, `cabal` | The compiler versions the image runs. |
| `weston` | The installed compositor package revision, such as `13.0.0-4build3`. |
| `vulkan` | One SHA-256 over every Vulkan identity the image's native manifest records. |
| `vulkan_loader` | The loader version and the first twelve digits of its digest. |
| `vulkan_driver` | The driver name, its manifest's API version, and its binary's digest. |
| `vulkan_layers` | Each validation layer's name, API version, and binary digest, separated by `; `. |
| `glslang` | The compiler version and its digest. |

The five Vulkan fields are read off the published image, never supplied to the
builder. `vulkan` alone is enough to make a cache key and a
receipt incompatible after a change of any Vulkan input, and the other four are
there for a reader; the comparison itself covers the whole toolchain map.

The author commits the descriptor the builder returns, in the same pull request as
the recipe change. Because it is excluded from the fingerprint and the build
context, committing it changes neither.

### The builder

`.github/workflows/ci-image.yml` is the only workflow holding `packages: write`,
and only its `publish` job does. It starts by `workflow_dispatch`, or from a
same-repository pull request that changes an image input. An ordinary source change
and a descriptor-only commit never start it, and a fork's pull request cannot
publish.

| Job | What it does |
| --- | --- |
| `resolve` | Fingerprints the checked-out commit and looks up the tag `fp-<fingerprint>`. An existing image whose labels name this fingerprint, a native manifest hash, and the pinned GHC, Cabal and Weston is a **hit**; a tag the registry confirms absent is a **miss**. |
| `publish` | Runs only on a miss, serialized per fingerprint. It looks the tag up **again**, so a builder that published while this one waited is returned. On a confirmed miss it builds, validates the candidate inside itself (GHC, Cabal and Weston versions, the native prefix check and link check, the store path, the embedded fingerprint, the labels), pushes once, and reads the published metadata back. |
| `descriptor` | Writes the descriptor for the hit or the published image, as the `ci-image-descriptor` artifact and in the job summary. |
| `anonymous-pull` | Pulls the reference by digest with no credentials and no token grant, and records how long it took. |

**A registry error is never a miss**, and an existing tag whose metadata does not
describe the fingerprint is refused rather than overwritten: both fail without
publishing. The decisions live in `builder.py`; the GHCR and Docker transport is
`tools/ci-image/registry.py`.

`route: wayland-probe` is a dispatch-only route that skips all four jobs
above, holds no package grant, publishes nothing and writes no descriptor: it runs
`tools/display/wayland.sh` inside the image the checked-out descriptor names, with
the candidate tree mounted. Dispatch it when the recipe's compositor inputs change:

```bash
gh workflow run ci-image --ref <branch> --field route=wayland-probe
```

It refuses a descriptor whose fingerprint is not the candidate's, and an image that
embeds another fingerprint; then it runs the helper and checks that the runtime
directory the helper named is gone, in that same container. The job summary retains
the revision, fingerprint, image, invocation, output, and cleanup result.

A probe route must be excluded from `resolve` by name and selected by exactly one
job that also requires the dispatch event, and only `publish` may hold the package
grant. `workflow-tests` reads the workflow and holds it to that. The route lives
here because GitHub offers `workflow_dispatch` only for a workflow already on the
default branch.

The Vulkan suite's retained per-slice records stay in `docs/vulkan/` as historical
evidence of the inputs they name; see
[the compatibility record](vulkan_compatibility_record.md).

To change the image:

1. Change a recipe input on a branch of this repository and push it to a pull
   request. The validation plan fails, naming the builder, until the descriptor
   matches.
2. Wait for the `ci-image` run, then commit its descriptor:

   ```bash
   gh run download <run-id> --name ci-image-descriptor --dir tools/ci-image
   git commit tools/ci-image/descriptor.json -m "Describe the rebuilt CI image"
   git push
   ```

3. That push starts validation in the new image, before merge.

A new GHCR package is private even in a public repository, so it must be made
public once, under the package's settings. The `anonymous-pull` job, or
`docker pull ghcr.io/coghex/hetoimasia-ci@<digest>` from a session not logged in to
GHCR, verifies that. Keep published versions that active work or retained evidence
references.

### Planning and verifying against the image

A plan for `--runner-os Linux` whose candidate carries `tools/ci-image/Dockerfile`
reads the descriptor from that **candidate's** tree, without pulling anything, and
refuses it, naming the builder as the fix, when:

- it is missing, malformed, or of another schema;
- its `recipe_fingerprint` is not the candidate's recomputed fingerprint;
- its `ghc` or `cabal` disagrees with the `--toolchain` pins the workflow passes.

Otherwise `ghc`, `cabal`, `ci-image` (the digest), `native-manifest` (the hash),
`weston`, `vulkan`, `vulkan-loader`, `vulkan-driver`, `vulkan-layers`, and
`glslang` form the plan's `toolchain` map, and the descriptor is recorded as the
plan's `ci_image`. That map describes the planned worker environment, not the host
that planned it. A candidate with no recipe keeps the toolchain its caller
declares, and **a plan for any other platform may not declare `ci-image` at all**:

```bash
python3 tools/validation/plan.py --base origin/master --head HEAD \
  --runner-os Linux --toolchain ghc=9.14.1 --toolchain cabal=3.18.1.0
```

Every Linux worker runs in a `container:` bound to that exact digest. Its first
step then runs:

```bash
python3 tools/validation/ci_image.py verify-worker --plan plan.json --toolchain-file <file>
```

which checks the recipe fingerprint the image embeds, the hash of the native
manifest it carries, the prefix check, the compilers it runs, the compositor
revision `dpkg` reports against the one the image embeds, `CABAL_DIR`, and the
store Cabal resolves, then builds a map from those actual values. Neither the
compositor nor the Vulkan identities are taken from the descriptor; the latter are
computed only after the prefix check has re-hashed every file the manifest names.
That map must equal the plan's in its entirety, and it is what every receipt
records. A second step links and runs a native consumer against the image's GLFW.

### Cache layers

| Layer | Holds | Invalidated by |
| --- | --- | --- |
| The published image | Toolchain, system prerequisites, compiled GLFW, the provisioned Vulkan runtime | Any recipe input; never project source |
| The Cabal package store | Compiled external Haskell packages | The environment key, `cabal.project`, `cabal.project.common`, any `.cabal` file |
| The build tree | Incremental local-package compilation | The same, plus any Haskell source |

The **environment key** is a SHA-256 over the plan's `runner_os` and its whole
toolchain map, printed by `ci_image.py outputs`. A new image digest, native
manifest, or Vulkan identity moves every cache key and every reusable execution;
re-committing the same descriptor moves none. Every restore fallback stays inside
one environment key. Each worker writes its cache scope and whether each cache was
a hit, a partial restore, or a miss to the job summary.

Pull-request caches are scoped to that pull request; only a default-branch cache
seeds others. When a default-branch push skips the engine worker through reuse, the
`plan` job looks the store key up without downloading it, and on a miss, or a lookup
that did not answer, the `seed-dependencies` job verifies the image, runs
`cabal build all --enable-tests --only-dependencies`, and saves the store. It
executes no validation group and writes no receipt. A cache hit, a running engine
worker and a pull request never seed.

### The native recipe

`tools/native/native.py`, with the pin in `tools/native/glfw.pin`, builds the same
GLFW for a local macOS prefix and for the image. `tools/native/vulkan.py`, with the
pin in `tools/native/vulkan.pin`, provisions
[the Vulkan runtime](#the-vulkan-runtime) into the same prefix. One `--prefix` names
all of it and one manifest describes all of it, so a prefix is accepted or refused
as a whole.

It fetches the pinned upstream archive, refuses it unless its SHA-256 matches,
applies every patch in `tools/native/patches/`, and builds only a static,
position-independent `libglfw3.a`, with upstream examples, tests and documentation
disabled and `lib` as the prefix's library directory: both X11 and Wayland on Linux, Cocoa on macOS.
Which Linux backend a process selects is a session decision, not a build decision.
Fetched source, build products, and the prefix all stay outside the checkout.

Beside the prefix it writes `hetoimasia-native-manifest.json`, whose SHA-256 is the
`native-manifest` toolchain entry. It records:

- the GLFW version, source URL and checksum, the recipe fingerprint, the archive's
  checksum, and the `pkg-config` metadata with its static link requirements;
- `backends`, read from the archive's own defined symbols;
- the `vulkan` section ([below](#the-vulkan-runtime));
- the native identity: platform, architecture, C compiler, SDK, deployment target,
  effective CMake options, `patches` with each SHA-256, what `vulkan.pin` names for
  this platform with any `HETOIMASIA_VULKAN_*` override in force, and the exact
  value or absence of every variable CMake or the compiler reads (`CFLAGS`,
  `CPPFLAGS`, `LDFLAGS`, `SDKROOT`, `CPATH`, `C_INCLUDE_PATH`, `LIBRARY_PATH`, and
  the `CMAKE_*` initializers). On macOS the probed SDK is passed as
  `CMAKE_OSX_SYSROOT`, so `SDKROOT` cannot select another behind it.

| Command | What it does |
| --- | --- |
| `build [--prefix P]` | Fetch, verify, build, install, and record a fresh prefix. |
| `check [--prefix P] [--build-dir D]` | Refuse the prefix unless it is exactly what this configuration would build. |
| `prepare [--prefix P] [--build-dir D]` | Check, stamp the build directory with the manifest, and print the `PKG_CONFIG_PATH` export and the Vulkan discovery the prefix owns. |
| `link-check [--prefix P]` | Link a consumer that calls `glfwGetVersionString` with only the recorded flags, require it to define the symbol itself and depend on no shared GLFW, and run it. It needs no display. |
| `toolchain [--prefix P]` | Check, then print every toolchain-map entry the prefix contributes: `native-manifest`, `vulkan`, `vulkan-loader`, `vulkan-driver`, `vulkan-layers`, and `glslang`. |
| `identity`, `record`, `fingerprint` | Print this configuration's identity, write a manifest for an existing prefix, or print the recipe fingerprint. |

`check` **never falls back to another GLFW**. It refuses an absent prefix (naming a
system GLFW `pkg-config` can see, and not using it), a prefix whose pin, recipe
fingerprint, or native identity differs, an archive or compiled backends that are
not the recorded ones, any shared GLFW library in the prefix, a `glfw3.pc` that
resolves to another prefix, a version other than the pin, and generated link
requirements that no longer match the recorded ones. With `--build-dir`, it also
refuses a build directory stamped with another manifest.

#### Patches

`tools/native/patches/` holds patches applied to the pinned source, in the order
their names sort, between unpacking and configuring. They exist for one situation:
a defect fixed upstream after the pinned release, which this project will not take
by moving the pin to an unreleased revision. Each is a unified diff applied with
`git apply` at `-p1`, with no fuzz and no skipping: a patch that no longer applies
means the pin moved and the backport has to be reconsidered. Its header states what
it backports, from which upstream commit, and why.

Every patch is part of the recipe's identity twice: its name and content are in the
[recipe fingerprint](#the-recipe-fingerprint), and `patches` in the native identity
names it, so `check` refuses a prefix built with a different set and says which
patch differs.

| Patch | Upstream | Why |
| --- | --- | --- |
| `0001-wayland-fix-segfault-when-there-is-no-seat.patch` | `3573c5a8`, glfw/glfw#2517, after the pinned 3.4 | `_glfwInitWayland` dereferenced a NULL `wl_seat` when the compositor advertises none, so every session on headless Weston died inside `glfwInit`. Required for `test.glfw-wayland` to run at all. |

#### The Vulkan runtime

`tools/native/vulkan.pin` names every Vulkan input on each platform (the loader,
the driver, the Khronos validation layer, and the glslang compiler), and `record`
establishes a *project-managed Vulkan prefix* at `<prefix>/vulkan` from exactly
those:

| Path | What it is |
| --- | --- |
| `lib/pkgconfig/vulkan.pc` | Generated, describing the qualified loader, so `pkgconfig-depends: vulkan` resolves this prefix and never a machine-wide one. |
| `lib/libvulkan.1.dylib` | macOS only: the qualified loader, copied in and given an absolute install name. |
| `lib/libvulkan.dylib` | macOS only: the name `-lvulkan` opens. Its identity is that it is a symbolic link and which file it names; deleting it, pointing it elsewhere, or replacing it with a file is refused. |
| `include/` | macOS only: the qualified headers. On Linux the pinned development package's own `/usr/include` is referenced. |
| `share/vulkan/icd.d/<driver>_icd.json` | Generated, naming exactly one driver binary by absolute path. |
| `share/vulkan/explicit_layer.d/<layer>.json` | Generated, naming exactly one layer binary by absolute path. `VK_LAYER_PATH` names this directory, so `check` refuses any other entry in it. |
| `bin/glslangValidator` | A wrapper that runs the qualified compiler by absolute path, and answers `--hetoimasia-identity` from the recorded identity. Its mode is recorded and `check` runs that flag, because bytes alone would accept a wrapper that is not executable. |

On Linux every input is referenced where its pinned package installed it. The
development package's `libvulkan.so` has to be a symbolic link resolving to the
qualified loader, and is recorded and checked as the macOS one is.

On macOS the loader is copied because its own install name is
`@rpath/libvulkan.1.dylib`; the copy's absolute install name lets this project's
packages link with no rpath. The copy is re-signed ad hoc. The store-built binding is
the one exception, and `cabal.project.vulkan` names its loader directory under `if
os(darwin)`; see [the toolchain
record](toolchain.md#why-the-loader-is-copied-on-macos-and-where-an-rpath-is-still-needed).

The manifest's `vulkan` section records, for every input, both the manifest *and* the
binary it names, the wrapper *and* the compiler it runs, each as a path and a SHA-256,
with its source and the revisions `dpkg` reports. The headers get one digest over the
relative path and content of every file under `vulkan/` and `vk_video/`, pinned per
platform as `LINUX_HEADERS_SHA256` and `MACOS_HEADERS_SHA256`, and the source tree is
held to it before anything is provisioned. `check` re-hashes each of those files, and
independently asks this machine to qualify under the pin again.

**Nothing searches and nothing falls back.** A missing, unreadable, or substituted
input is refused with a diagnosis naming what the machine holds instead.
`HETOIMASIA_VULKAN_LOADER`, `HETOIMASIA_VULKAN_DRIVER_MANIFEST`,
`HETOIMASIA_VULKAN_LAYER_MANIFEST`, and `HETOIMASIA_VULKAN_GLSLANG` relocate one
input each **without waiving its qualification**, and an override is part of the
identity. A path that is a symlink is resolved before it is hashed. `prepare`'s
discovery never exports one of these names; it names the recorded loader as
`HETOIMASIA_VULKAN_QUALIFIED_LOADER` instead.

Changing `tools/native/vulkan.pin` changes the
[recipe fingerprint](#the-recipe-fingerprint), so an upgrade is an explicit
requalification: a new image tag, new cache keys, and no receipt reuse across it.
Cold provisioning and warm reuse resolve the same inputs and write the same bytes, so
an ordinary run records one identity and rebuilds no native library.

#### Verifying a pulled image

A route that pulls the image itself has no plan, and matching the descriptor's
recipe fingerprint against the candidate establishes nothing about *which* image
its digest points at. So it runs, inside that image and before proving anything:

```bash
python3 tools/validation/ci_image.py verify-image --descriptor tools/ci-image/descriptor.json
```

This asks the image for the fingerprint it embeds, the native manifest it carries,
and the Vulkan identities its own prefix yields, each against the descriptor's
field. `ghc`, `cabal`, and `weston` are each checked twice, against the version
the image embedded and the one it actually runs. `platform` and `architecture` are
checked against `uname -s` and `dpkg --print-architecture`. The reference and
digest are already bound by the container runtime.

#### Developer prerequisites and macOS

CMake and `pkg-config` are required. On macOS:

```bash
brew install cmake pkgconf
python3 tools/native/native.py build
eval "$(python3 tools/native/native.py prepare)"
pkg-config --modversion glfw3 && pkg-config --libs --static glfw3
python3 tools/native/native.py link-check
```

The prefix defaults to `~/.cache/hetoimasia/native/glfw`; `--prefix` or
`HETOIMASIA_NATIVE_PREFIX` chooses another. The deployment target is
`MACOSX_DEPLOYMENT_TARGET`, or the pin's `MACOS_DEPLOYMENT_TARGET` when unset;
`HETOIMASIA_GLFW_BUILD_TYPE` overrides the `Release` build type.

Run `build` again whenever `check` or `prepare` reports a different configuration:
a Command Line Tools or Xcode update, another SDK, deployment target, architecture
or build type, a changed `SDKROOT` or compiler flags, or a changed pin or recipe.
`prepare` refuses a `dist-newstyle` linked against the previous manifest; remove it
rather than reuse those products.

### A local run and its receipt

A local run records its own identity and never claims the Linux digest. Plan and
run with the same map: the compiler, and every entry the native prefix
contributes, one `--toolchain` each:

```bash
toolchain=(--toolchain "ghc=$(ghc --numeric-version)" --toolchain "cabal=$(cabal --numeric-version)")
while IFS= read -r entry; do toolchain+=(--toolchain "$entry"); done < <(python3 tools/native/native.py toolchain)
groups=build.all,test.engine,test.foundation,test.runtime,test.glfw,smoke.console
groups+=,test.scripting-lua,test.scripting-lua-runtime,test.lua-domains,test.lua-engine
groups+=,test.vulkan,test.vulkan-diagnostics,test.math,test.content,test.asset-image
groups+=,test.render-api,test.render-2d,test.render-2d-oracle
groups+=,test.terrain,test.terrain-render-2d,test.terrain-runtime,test.workflow
groups+=,test.vulkan-headless,test.vulkan-native,test.vulkan-lua-engine-native,test.vulkan-run-native
groups+=,test.glfw-native,test.glfw-wayland,test.vulkan-wayland
python3 tools/validation/plan.py --base origin/master --head HEAD --runner-os Darwin "${toolchain[@]}" \
  --worker "local=cpu+display:$groups" --json > plan.json
python3 -I tools/validation/run.py test.workflow --plan plan.json --receipts receipts \
  --worker local --runner-class cpu --runner-class display \
  "${toolchain[@]}"
```

That declaration names every non-optional group, which is every group a Darwin
plan can select without a request. The planner refuses a selected group no worker
owns, so a group added to the catalog is added here too.

**Routing a group is not running it.** The plan runs nothing; each `run.py` call
names the one group it executes, and a local run needs only the groups whose
macOS evidence is wanted.

- **`test.glfw-wayland` and `test.vulkan-wayland` cannot run on a Mac**, because
  the headless compositor exists only on Linux. They declare no `platforms`, so a
  Darwin plan selects them when affected and they must be assigned. Do not run
  them there: they stay without a local receipt, and the Linux workers' receipts
  are their evidence.
- `test.lua-confinement-linux` declares `"platforms": ["Linux"]`, so a Darwin plan
  omits it as `platform-inapplicable` and it needs no assignment. The runner
  refuses to execute an omitted group. A local Linux run must request it and
  assign it to a local `cpu` worker; the retained Linux receipt supports its
  [inconclusive verdict](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/lua_linux_confinement_verdict.md).
- Another optional group needs a request file and its own place in the
  declaration; see
  [the macOS confinement probe's receipt](#the-macos-confinement-probes-receipt).

On macOS a local worker provides the `display` class through Cocoa, with no
display helper. **This is a run on the person's desktop**: the examples show,
focus, resize, minimize, maximize, and take fullscreen windows there. The suite
refuses to enter a session without consent, which is supplied on the runner's own
command. When an issue or pull request needs the group, the owner's standing
approval covers the run, as [the native suite](glfw.md#the-native-suite)
describes: the agent runs it without asking, and only this command carries the
consent:

```bash
HETOIMASIA_NATIVE_SESSION=desktop \
  python3 -I tools/validation/run.py test.glfw-native --plan plan.json --receipts receipts \
  --worker local --runner-class cpu --runner-class display \
  "${toolchain[@]}"
```

Without the consent the group fails before initializing GLFW and writes no passing
receipt. **The opt-in belongs to this one command**; it is never a profile setting
or part of a script that runs on its own. The receipt records `Darwin` as its
runner OS, so it is local evidence only and can never satisfy a Linux plan.

#### The Vulkan groups' local evidence

On macOS the solver runs `test.vulkan-headless` and `test.vulkan-native` before
opening a pull request that affects them. Remote CI is Linux-only, so this is the
only macOS evidence there will be, and review checks it. Plan with the local worker
above and run the headless group, which needs no consent:

```bash
python3 -I tools/validation/run.py test.vulkan-headless --plan plan.json --receipts receipts \
  --worker local --runner-class cpu --runner-class display \
  "${toolchain[@]}"
```

`test.vulkan-native` opens windows and presents to one of them on the person's
desktop, under MoltenVK and Cocoa, for a few seconds. The owner's standing approval
covers it as it does the GLFW native suite, and only this command carries the
consent:

```bash
HETOIMASIA_NATIVE_SESSION=desktop \
  python3 -I tools/validation/run.py test.vulkan-native --plan plan.json --receipts receipts \
  --worker local --runner-class cpu --runner-class display \
  "${toolchain[@]}"
```

The runner builds the suite in the preparation stage, then times the native
execution alone under the thirty-second watchdog. The receipt identifies the
selected groups and their outcomes, the native time (`duration_seconds`) apart from
the build (`preparation`), the tested inputs (`input_identity`,
`executed_commit`), and the actual toolchain and native environment. It carries no
`ci-image` entry, so a Darwin receipt never satisfies a Linux plan, nor a Linux one
a Darwin plan.

- Retain the receipts, and the evidence directory's per-scenario records, with the
  pull request.
- When the native group cannot run (no desktop session is available, or the owner
  has withdrawn the standing approval), the pull request says local macOS
  verification is **pending, never passed**.
- A change to anything either group consumes invalidates the evidence and needs a
  new run before merge; a documentation-only change may reuse it.

#### A native run's build identity

`tools/vulkan/run.sh native` runs an executable that an earlier `run.sh build`
compiled, and builds nothing. So the provenance it prints (`vulkan: repository
revision …`, `vulkan: source digest …`) and exports (`HETOIMASIA_VULKAN_REVISION`,
`HETOIMASIA_VULKAN_SOURCE_DIGEST`, which the native evidence records copy) must
describe that executable and not the tree it happens to run in.

- **Recording.** `run.sh build` records, for every named target that resolves to
  exactly one executable, the identity of the tree the build started from: the
  source digest and the repository revision (` (dirty)` when tracked files differ).
  Building `hetoimasia:test:run-native-tests`, even alone, also records
  `hetoimasia:exe:hetoimasia`, which it launches. A library or a whole package
  builds and records nothing. `build` takes component names only: an option such as
  `--dry-run` is refused with status 2 before anything runs. A build that fails, is
  interrupted, or sees the tree change while it compiles records nothing; one that
  compiled but could not record exits 1 naming the component. The record lives in
  `native-identity/` inside the build directory (`dist-vulkan/`, or
  `dist-vulkan-vma-safe/` for the `safe` variant, so the variants never touch each
  other's), and is not one of the digest's inputs.
- **Binding.** The record carries the executable's content hash and path. An
  executable replaced by another build that left no record of its own (`run.sh test`
  relinking `hetoimasia`, for example), a record copied from another build or
  component, and an incomplete or malformed record are all refused as if there were
  none.
- **Presenting.** `native` prints and exports the revision and digest the
  executable's own build recorded, never the tree's now, and runs it when the
  recorded digest is the current tree's, even if `HEAD` has moved. It refuses with
  status 2, before starting the executable or the isolated display, naming the
  component and the exact command that prepares it (with
  `HETOIMASIA_VMA_FOREIGN_CALLS=safe` when that variant is active): when the record
  is missing or unusable, when its digest differs from the current tree's (any
  change under the digest's roots, which include `tools/vulkan` and `tools/native`),
  or when a caller-set `HETOIMASIA_VULKAN_REVISION` disagrees with it.
- **The launcher.** `hetoimasia:test:run-native-tests` runs only if it and the
  `hetoimasia` executable it starts each satisfy the above and carry the same
  revision and digest; otherwise the refusal names `bash tools/vulkan/run.sh build
  hetoimasia:exe:hetoimasia hetoimasia:test:run-native-tests`.

The validation groups' preparation stages build the component they run, so they
leave the records their timed execution reads.

#### The macOS confinement probe's receipt

[`test.macos-confinement`](#the-macos-confinement-probe) is reached only through a
request, and the request belongs in a local file: a pull-request body that named it
would select it on Linux too, where the component is not built. With `groups` and
`toolchain` set as [above](#a-local-run-and-its-receipt):

````bash
cat > request.txt <<'REQUEST'
```validation-request
test.macos-confinement
```
REQUEST
python3 tools/validation/plan.py --base origin/master --head HEAD --runner-os Darwin "${toolchain[@]}" \
  --request-file request.txt \
  --worker "local=cpu+display:$groups,test.macos-confinement" --json > plan.json
python3 -I tools/validation/run.py test.macos-confinement --plan plan.json --receipts receipts \
  --worker local --runner-class cpu --runner-class display \
  "${toolchain[@]}"
````

**Every selected group needs a worker**, so assigning only the probe is not enough: the
floor is always selected, and a change under `tools/validation/` selects every
non-optional group. `request.txt` is in `generated_paths` and in `.gitignore`, so it
stays out of the candidate's identity and **out of a commit**. The probe needs no
display, no consent, and no signing identity, and its receipt can never satisfy a Linux
plan.

### Building without the GLFW SDK

`hetoimasia-glfw` declares `pkgconfig-depends: glfw3`, and Cabal solves every
package `cabal.project` lists even for a focused target, so on a
machine where `pkg-config` finds no GLFW the ordinary project fails to resolve
`hetoimasia-glfw` for any of the three suites below.
`cabal.project.cpu` is the CPU-only configuration for that case. It leaves out
`packages/glfw` and imports the same `cabal.project.common`, so the compiler
settings, `index-state` pin, and local `-Werror` policy cannot drift:

```bash
env -u PKG_CONFIG_PATH PKG_CONFIG_LIBDIR=/nonexistent pkg-config --exists glfw3  # fails: no SDK
env -u PKG_CONFIG_PATH PKG_CONFIG_LIBDIR=/nonexistent \
  cabal test hetoimasia-foundation:foundation-tests --project-file cabal.project.cpu \
  --builddir dist-dev --test-show-details=direct
```

`hetoimasia-runtime:runtime-tests` and `hetoimasia-tests` run the same way.
Clearing `PKG_CONFIG_PATH` matters: `native.py prepare` exports it, and
`PKG_CONFIG_LIBDIR` alone does not hide the pinned prefix. The package suites'
external clients find the package database under the chosen build directory from
the test executable's own location, so they pass under `dist-dev` too and see the
units that build registered, not another worktree's. This is local evidence of the
suites' build independence; CI keeps running these three suites with the ordinary
project.

## The review gate

`.github/workflows/review-gate.yml` publishes `review-approved` on every
`pull_request` that is opened, reopened, synchronized, labeled, or unlabeled.
**There is deliberately no concurrency group**: queueing would let GitHub cancel a
pending invalidation, and a cancelled decision is indistinguishable from one that
never reached a verdict.

| Job | Runs | Does |
| --- | --- | --- |
| `decide-dismissal` | on `synchronize` | Read access only. Checks the candidate out with full history and decides with `review_gate.py dismissal`. |
| `dismiss-stale-approval` | on `synchronize`, with `always()` | The only write permission. Checks nothing out, and applies the decision. |
| `review-approved` | on every event, after the decision | Publishes the verdict from current state through `review_gate.py verdict`. |

`decide-dismissal` answers for the push's own `after`, and every decision is
refused unless the pull request still has that head.

**Every label read is a tri-state.** A failed read is not an absent label: each is
captured into a variable, a failure becomes `unknown`, and every decision refuses
to act on it.

The decision, in order:

1. It refuses outright when the head has moved on or a label read failed.
2. It answers from the newest canonical review of the pushed head itself, when
   there is one: an approval keeps the label and is a new origin, a denial removes
   it, whatever the push's history or starting point.
3. Otherwise the push's **starting point must be a proven approved revision**
   ([below](#proving-the-starting-point)). An unproven one strips, however the
   trees compare and whatever the replay says.
4. It compares the **trees** of the push's before and after commits: a re-pushed
   identical tree changes nothing. An unavailable starting point counts as a
   change.
5. For a push that did change the tree, it carries the approval when the replay
   verdict is `keep`.
6. It asks for removal only when neither holds and the label is attached.

When no label is attached, a replay that would have qualified is reported as
*eligibility*, and the summary claims no inheritance.

### Carrying a review through a base update

A branch that falls behind `master` has to be updated before it can merge. A
content-changing push keeps its approval in one case, proven by
`tools/validation/review_replay.py`:

```text
after is a two-parent merge whose first parent is the approved head,
its second parent is contained in the base,
replaying the approved head onto that second parent merges cleanly,
and the replay's tree is the tree that was actually pushed
=> keep
```

Git itself produces the replay tree with `git merge-tree --write-tree`, including
its rename detection, so a `keep` means the submitted tree is byte-for-byte the one
the reviewed work merges to. An edit amended onto the merge, a conflict resolved by
hand, an authored revert, or a rename Git could not carry strips the approval. Path
overlap is not consulted, no commit message is read, and a base commit that itself
reverts code is ordinary history. Containment, not equality, decides the second
parent, because the base tip moves on while a check runs.

**Every outcome is an answer, so the script always exits 0**; only a usage error fails.
An unreadable object or a failed Git read produces `strip`: failing would abort the job
before the removal and leave a stale approval standing. Its output is `key=value` lines,
which the workflow appends to `$GITHUB_OUTPUT`: `replay_decision`, `replay_reason`,
`approved_head`, `incorporated_base`, `replay_tree`, and `resulting_head`. Run it
locally:

```bash
python3 tools/validation/review_replay.py \
  --before <the approved head> --after <the merge> --base master
```

`dismiss-stale-approval` publishes those fields as the **provenance** of the review
being carried, never as a review of the new tree. `approved_head` is the
immediately preceding head; the revision a reviewer actually read is the *proven
origin*, which the summary names with the route from it and the statement that no
reviewer examined the resulting tree. A `strip` records the same fields, with
`not established` where the replay could not reach one.

### Proving the starting point

The replay and the tree comparison prove that a push changed nothing a reviewer
read. Neither proves that the *starting point* was entitled to its approval, and
**the label cannot**: a delayed dismissal for an earlier push refuses to touch a
superseded head and leaves `reviewed:approve` on a head nobody proved, which the
next push would inherit.

`tools/validation/review_provenance.py` proves it from the pull request's own
comment feed. A revision is a **proven approved revision** when it is either:

- **a head a canonical review named**: a `pr-review:v2` marker (or the drainer's
  `pr-review:v1` spelling), naming a reviewer brand this pipeline knows, in a comment by
  the repository owner's account on this pull request, whose newest marker naming that
  exact `head=` reads `verdict=APPROVE`. A later marker for the same head withdraws or
  re-establishes it; or
- **a head reached from one through an unbroken chain of recorded carries**: one
  `approval-provenance:v1` record per push, authored by `github-actions[bot]`,
  naming the `before`, the `after`, the origin, and the run and attempt that wrote
  it. The proof re-walks the links rather than trusting the origin field.

Rules of the feed:

- **Malformed evidence proves nothing for the whole feed.** Every owner comment that
  opens like a marker (`<!-- pr-review:v`), in any case, has to be exactly one
  canonical marker, and every workflow comment that opens like a carry record
  exactly one canonical record: one that is truncated, misspelled, duplicated or
  names an unknown reviewer is malformed. Openings are recognised in any case, but
  the marker itself is matched exactly as published. Skipping a malformed withdrawal would leave the
  approval it withdrew authoritative. Prose that merely mentions a marker's name
  opens nothing.
- **An incomplete feed is `unproven` too**: any comment without a usable `id` (a
  positive integer), `created_at` (exactly `YYYY-MM-DDTHH:MM:SSZ`, and a real instant
  that parses and prints back unchanged), `user.login` (non-blank), or `body`; and a
  feed that is missing, unreadable, or not a list of comments.
- **A record is only as good as the job that wrote it.** For every record it would
  follow, the proof fetches the jobs of the named run attempt and requires that a
  `review-gate` run's `dismiss-stale-approval` concluded `success` at exactly the
  recorded head. A failed, cancelled or unfinished job, a listing that could not be
  fetched, and a run for another head or workflow leave the record unusable.
- **A `CHANGES_REQUESTED` verdict is a terminal denial.** No recorded carry into
  that revision is followed until that exact revision is approved again.
- Nothing else counts: not a green `review-approved`, an observed label, a
  successful dismissal that found no label, or **a success that wrote no carry
  record**. A `before` whose own decision was superseded, failed, cancelled, or never
  ran is unproven.
- A label from before provenance existed ends at the next push, unless that push's
  starting point or its own head has its own canonical marker.

A record is written by `dismiss-stale-approval` alone, only after the decision
concluded with the head still current and the label confirmed attached there. A
record that fails to post fails the job.

The script exits 0 for every answer, and `unproven` is one, on which the caller
removes the label; only a usage error fails. Its `key=value` lines are `provenance`,
`provenance_reason`, `origin`, `chain` (every revision from the origin to the
starting point, comma-separated), and `head_verdict` (`approved`,
`denied`, or `none`). A head approved directly is its own origin with an empty
chain. Run it as the job does, `--list-runs` naming the run attempts the records
depend on:

```bash
gh api --paginate --slurp "repos/<owner>/<repo>/issues/<number>/comments?per_page=100" > comments.json
mkdir -p runs
python3 tools/validation/review_provenance.py --list-runs --comments comments.json |
  while read -r run attempt; do
    gh api "repos/<owner>/<repo>/actions/runs/$run/attempts/$attempt/jobs?per_page=100" > "runs/$run-$attempt.json"
  done
python3 tools/validation/review_provenance.py \
  --before <the starting point> --after <the pushed head> \
  --comments comments.json --runs runs --owner <the repository owner>
```

**The mutation job.** `dismiss-stale-approval` **checks nothing out and runs no
repository code**, not even `review_gate.py`: a helper from the pull request's own
head would run beside a token that can mutate pull requests. Its steps are the
workflow's own shell, `gh` and `jq`. `workflow-tests` extracts that step's `run`
body and executes it against a stubbed `gh`.

- It re-reads the head **immediately before mutating**.
- It reads the whole comment feed once more immediately before acting on **either**
  verdict, with the same rules: every comment has to carry the usable fields above, every
  marker-like opening has to be canonical, and the marker grammar is the same token
  for token. The newest marker naming the event head decides in both directions, and
  the published provenance is normalized **even when the action does not change**: an
  approval is recorded as a new origin, with no carry, although the decision was
  already keeping; a denial is reported although a removal was already planned, and
  turns a keep into a removal.
- A feed that fails the rules never reverses a planned removal, and turns a planned
  keep into a removal. A read that fails outright refuses.
- It confirms a removal by reading the labels back; a read that failed is not a
  confirmation.
- Because it runs on `always()`, a decision that did not conclude fails this job
  rather than leaving it skipped. A label event still skips it.
- Its summary states the starting point's verdict and reason, the proven origin and
  the route from it, or for a strip the link that could not be proven or the denial.

`review_gate.py verdict` answers from current state, never from the event payload:

| Exit | Meaning |
| --- | --- |
| 0 | The label is attached at the current head; approval is published. |
| 1 | The label is absent; approval is withheld. |
| 3 | The head has been superseded. |
| 4 | A push's invalidation did not succeed. |
| 5 | The current label could not be read; nothing is published. |

**Review inheritance decides review, and nothing else.** `review-approved` never
reads `build-test`, and `build-test` never reads the label. A clean-merge update
keeps its approval *while* the affected groups execute on the integrated head, and
the drainer waits for `build-test` before merging.

### The drainer handshake

The installed Kanban drainer, not this repository, decides when a candidate merges.
The contract is three signals and nothing else:

| What the drainer reads | What it means |
| --- | --- |
| `dismiss-stale-approval` succeeded, `reviewed:approve` attached | The approval stands for this head; the update may be carried forward |
| `dismiss-stale-approval` succeeded, label absent | There is no approval; the candidate needs review |
| `dismiss-stale-approval` failed | A drainer error; never read as either answer |

The job never adds the label itself. For a candidate GitHub reports `BEHIND`, the
drainer requests an `update-branch` with the expected head and waits for
`dismiss-stale-approval` on the new head. GitHub's update is exactly the two-parent
merge the replay recognizes, so the label survives and `build-test` reruns on the
integrated head.

An update the handshake cannot express is a Kanban prerequisite with its own owner.
**Do not edit the installed scripts and do not reattach the label by hand**: a label
the workflow did not decide on is indistinguishable from one it did.

## Branch protection

A ruleset on `master` requires the `build-test` and `review-approved` status checks
and requires branches to be up to date before merging, so GitHub reports a behind
candidate as `BEHIND`.

```bash
gh api -X POST repos/coghex/hetoimasia/rulesets --input - <<'JSON'
{
  "name": "master",
  "target": "branch",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/heads/master"], "exclude": []}},
  "bypass_actors": [
    {"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}
  ],
  "rules": [
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "do_not_enforce_on_create": false,
        "required_status_checks": [
          {"context": "build-test"},
          {"context": "review-approved"}
        ]
      }
    }
  ]
}
JSON
```

The active ruleset is `22930055`. Verify it with:

```bash
gh api repos/coghex/hetoimasia/rulesets
gh api repos/coghex/hetoimasia/rulesets/22930055
```

A ruleset's required checks apply to direct pushes too, and a commit pushed
straight to `master` cannot carry a passing `build-test` before it exists. So the
repository Admin role holds an `always` bypass, which keeps the standalone
documentation lane. **The bypass makes enforcement advisory for the owner, and for
the drainer, which merges under the owner's identity**: the drainer reads both
checks itself and will not merge without them, and the ruleset supplies the
freshness signal: `BEHIND` is reported with the bypass in place too. A candidate
whose checks have not passed reports `BLOCKED`.

## What the hosted platform cannot cover

Every worker runs on GitHub's hosted `ubuntu-latest` runners, inside the CI image:
Linux, CPU only, with no GPU. Vulkan evidence from CI is Mesa Lavapipe's: **API and
image correctness, never hardware behaviour or performance**. Displays there are
isolated virtual ones, so macOS, physical monitors, and real desktop interaction
stay local or optional. A headless success never stands in for rendering evidence,
which is offscreen capture. `runner` is declared per group so that an unsupported
runner is a visible requirement rather than a silently skipped success.

## Tests

`workflow-tests` drives the shipped planner, runner, reuse lookup, aggregate,
timing report, review-gate scripts, image tools and native recipe against temporary
Git repositories, fixture catalogs, and stub `gh`, registry, compilers and SDK
probes. Steps that live only in a workflow are tested by extracting their `run` body
and executing it. It also checks that the source distribution carries every file
these suites run out of the checkout, and every pin the provisioning script sources.

```bash
cabal test workflow-tests --test-show-details=direct
```

The display helpers have their own local-only suites, `x11-helper-tests` and
`wayland-helper-tests`; see
[the inventory](test_classification.md#local-probe-inventory).
