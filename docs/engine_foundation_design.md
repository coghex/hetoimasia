# Engine foundation and architectural boundaries

Use [the vision](vision.md) for design direction. Application composition
connects narrow services. Games remain outside the engine. For the original
bootstrap plan see [removed records](removed_records.md).

## Current implementation

Check the package lists for the [default](../cabal.project),
[CPU](../cabal.project.cpu) and [Vulkan](../cabal.project.vulkan) builds.
The [entry point](../app/Main.hs) selects console smoke, Lua and, in the
full product, the application launcher.

## Current capability owners

- [CPU resource lifetimes](resources.md), [supervision](supervision.md),
  [messaging](messaging.md) and [scheduling](scheduling.md) define runtime
  contracts. [GLFW](glfw.md) owns window and input integration.
- The [GPU model](gpu_model.md) tracks holds and retirement. The
  [Vulkan backend](gpu_backend.md) supplies native completion evidence.
  See the [triangle consumer](../samples/triangle/README.md).
- [Render API](../packages/render-api/README.md) and
  [2D rendering](../packages/render-2d/README.md) are buildable packages.
  The [Vulkan recorder](../packages/render-2d-vulkan/README.md) is selected
  in the Vulkan project. Do not infer 3D support from a 2D result.
- [Lua hosting](../packages/scripting-lua/README.md) and the
  [session coordinator](../packages/lua-engine/README.md) run trusted
  application and mod scripts in process. Filtering does not provide hostile
  code containment. See [V-9](vision.md#v-9-responsive-trusted-lua-domains-with-filtered-services).

## Component boundaries

Application composition knows concrete implementations. Lower libraries never
import applications, game managers or game types. Each Cabal component has its
own source directory and declared dependencies.

| Owner | State and lifetime | Public relationship |
| --- | --- | --- |
| Application | process composition and game sessions | creates and connects narrow services |
| Logging sink | caller-owned handle or scoped sink | borrowed logger; optional bounded asynchronous adapter |
| Runtime | lifecycle, reporting and supervision | supplied actions and owned worker drain |
| GLFW | main-thread session, windows, monitors, callbacks and input | command ports and coherent observations |
| Graphics owner | supervised graphics work and window retirement cooperation | explicit target controls and presentation data |
| Game session (application responsibility) | world, rules, simulation and save schema | presentation snapshots and explicit commands; no game is implemented here |
| Native Vulkan backend | device, GPU allocations, completion and disposal | opaque resources and managed submission |
| Rendering consumers | independent frame and scene preparation | shared backend infrastructure without game dependencies |
| Lua runtime | bounded VM services and session lifetime | application-defined capabilities for trusted scripts |

The application owns simulation and its commit policy. GLFW remains on the
process main thread; the supervised graphics owner is separate. This does not
promise input or gameplay progress during a Cocoa modal loop.

A CPU scope ending does not prove GPU completion. Establish completion before
reclaiming GPU resources; failure must not manufacture that evidence.
Cross-thread publication defines ownership, consistency, cancellation and
bounded admission. Introduce concurrency for a concrete consumer.

Use the failure-preserving CPU [resource contract](resources.md).
`runScopedApplication` composes scoped dependencies, supervision and pre-drain
quiescence using explicit IO and narrow handles. Ordinary uninterruptible
resource releases must remain bounded under that contract; arbitrary worker
joins, script finalization and GPU waits require their owning protected
lifetime. An application-wide monad remains an open choice and must not
reintroduce a universal environment or mutable registry.

## Authoring rules

- Dependency direction is part of correctness. Game code and integrations may
  depend on engine interfaces; engine libraries never import concrete games.
- Keep Cabal components in separate source directories. Expose small public
  interfaces; hide implementation modules. Do not share root `app/` sources
  with libraries to evade a component boundary.
- Follow [module conventions](module_conventions.md): `Base` and `Types`
  are flexible defaults; dedicated type modules are welcome. Preserve acyclic
  dependencies. The math package, `hetoimasia-math` at `packages/math`, imports
  no other local or graphics package; see [its contract](../packages/math/README.md).
- The application entry point assembles services. Pass narrow services or
  abstract handles to consumers; do not introduce a universal `EngineEnv`,
  service locator, or global mutable registry.
- Subsystems own construction, mutation, and teardown. Before adding state,
  document its owner, readers/writers, thread, lifetime, and reset/disposal
  behavior in its owning module or design. GPU completion is distinct from
  CPU scope exit.
- New subsystems follow the
  [module authoring guide](logging.md#module-authoring-guide) for logger
  injection, component naming, scoped context, level meaning, and which output
  is a diagnostic rather than application output.
- Publish coherent data across thread boundaries. Add concurrency for a
  concrete need and establish queue/snapshot ownership and cancellation first.
- Use explicit `IO` or a small local context initially. The resource design
  selects a scoped continuation facade; an application-wide monad remains an
  open choice and must not reintroduce application-wide state.
- Own CPU resources through `withResource`. The
  [resource contract](resources.md) fixes the argument order, the failure
  table, the mask discipline a release must respect, and how a caller inspects
  or discards the cleanup failures a scope retains. Do not hand-roll an
  acquire/release pair that drops one of two failures.
- Keep pure algorithms separate from resource effects. Strict fields and
  packed/mutable arrays are appropriate where measured costs justify them.
- Reuse Synarchy's lessons and isolated code deliberately. Do not copy its
  game managers, environment, giant prelude, or workflow audits wholesale.
  Inspect its existing logging and resource decisions before replacing them;
  the scratch bootstrap is not a decision to discard that design work.

## Accepted decisions

### D-1. Build a fresh modular Haskell/Vulkan/Lua engine

Accepted by the owner. The engine is a generic library: games are separate
projects that consume its packages (owner decision 2026-11-23,
[vision](vision.md) V-1). Synarchy remains a separate working project and a
source of experience. Reuse isolated lessons deliberately; do not copy its game
managers or EngineEnv.

### D-2. Support separate 2D and 3D modules over shared infrastructure

Keep game-specific adapters outside engine packages. Rendering consumers
share lower-level services without depending on each other.

### D-3. Use the installed issue and PR workflows

Follow [workflow.md](workflow.md). Land ordinary contracts and evidence via
`docs-push` and cite the landed commits before final PR review.

### D-4. License the project under GNU GPLv3

Requested explicitly by the owner. Cabal records `GPL-3.0-only`; packages
include the license text.

### D-5. Prefer Hspec for testing

Use Hspec for pure and effectful tests, including resource failure, cancellation
and integrations wherever possible. Python probes require a boundary that
cannot reasonably be exercised through Hspec.

### D-6. Publish the initial baseline on master

Historical authorization: the owner selected `coghex/hetoimasia`, requested
remote setup and the initial commit, and specified `master`. This is not
standing permission to publish later changes outside their delivery lane.

### D-7. Process the dedicated logging and resource designs

The owner requested readiness of the [logging](removed_records.md) and
[resource](removed_records.md) designs on 2026-09-10. Those arcs are
delivered. Their failure and ownership policies remain authoritative; FND-1's
old entry delegates to #22 rather than creating duplicate work.

### D-8. Complete reusable infrastructure before Vulkan

The owner prioritized methodical infrastructure over rushing another triangle.
Logging, CPU resource ownership, messaging, runtime initialization/lifecycle,
worker supervision and GLFW now have dedicated contracts and implementations.
The [backend contract](gpu_backend.md) owns GPU completion and qualification.

### D-9. Make terrain from a game's function and stored edits

Accepted by the owner. Every reader sees the ground a game's pure function
gives with the stored edits applied on top, through one source interface. A
hand-made or test arena is a simple function plus ordinary edits. The
[terrain](../packages/terrain/README.md#function-source) and
[terrain-runtime](../packages/terrain-runtime/README.md#function-arenas)
READMEs are the contracts.

- The game owns its generator, seed and content. Only its Haskell code
  supplies one; Lua reads and edits an arena its host opened. The engine
  ships no generation helpers until a second consumer wants them.
- The layered recipe and `api.terrain.open` are frozen and unsupported. They
  stay so that existing playtests run, and gain no feature.
- Terrain tests lean towards deletion. Keep an example only if it guards
  behaviour over function ground that nothing else covers, with expected
  outcomes the test states itself, never a recipe's answers. Delete the rest
  and give the reason in the pull request.
- A dropped chunk is generated again. Add a disk cache only if a measurement
  of a real generator shows that this is too slow.
- Any new or raised stated terrain figure (bank, cap, bound, reservation or
  format bound) goes to the owner with a measurement. Work that does not fit
  the present figures stops there.
- Saves across runs are a separate design. A save will hold the edits and a
  tag naming the generator, never untouched ground. A changed generator takes
  a new tag, and an old save opens only with its old generator, which the game
  keeps. No arena carries a tag today.

## Verification boundaries

Compile components against declared dependencies and keep CPU consumers
headless. Test failure, cancellation and cleanup contracts in their owning
packages. Graphics behavior needs native evidence and captured pixels where
applicable; headless tests alone prove no image. Performance claims require
retained measurements. Native desktop sessions require an explicit
per-command opt-in, given under the owner's standing approval (2026-09-26) for
runs an issue or pull request needs; approved isolated Linux displays need
none.

Game saves and game-specific determinism remain application-owned.
[Lua D-23](removed_records.md)
makes deterministic authoritative simulation a requirement: initially qualify
identical results on the same build/platform for identical initial state,
content, seed, tick-assigned inputs and scheduling configuration. Engine timing
and ownership contracts must support that application guarantee; UI/presentation
remain independently paced.
