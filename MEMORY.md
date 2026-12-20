# Hetoimasia project memory

Owner decisions in force, open owner decisions, and facts that were expensive to
learn. Status lives in [README.md](README.md), the owning design or contract, and
the guide cursor; working rules live in [AGENTS.md](AGENTS.md). The memory as it
stood before 2026-10-21 is [archived](docs/removed_records.md):
history, not a work queue.

The heading is [the vision](docs/vision.md). `$guide` (`/guide` in Claude Code)
checks merged work and changed issues against it and resumes from
[the guide cursor](docs/guide/CURSOR.md). It is advisory and approves nothing.

## Where things stand

- Lua: the trusted foundation ([runtime design](docs/removed_records.md)) is
  delivered and owner-accepted 2026-10-21 (#500); #145 closed under its revised
  trusted scope. Confinement (LUA-9 to LUA-13, LUA-16, LUA-17) is deferred outside
  active delivery, not implemented. The [Lua-first engine design](docs/removed_records.md)
  defined M1, a Lua-driven textured quad in a window with a real logical VM and
  no gameplay state store or mod activation. M1 is delivered: epic #514 closed
  2026-11-01 with all 28 slices merged.
- Terrain: the engine keeps the terrain packages (`terrain`, `terrain-runtime`,
  `terrain-render-2d`, `terrain-render-2d-vulkan`). The game-side terrain work
  of epic #636 (views, the authored arena) moved to the consumer project on
  2026-11-23; its designs are in [removed records](docs/removed_records.md).
  The [world-generation split](docs/designs/world_generation_split_design.md)
  (epic #841) is delivered except deferred WGS-45: a game supplies its ground as
  a function, the engine generates chunks on workers and keeps edits and
  discovery on top, and the recipe is frozen for playtests (D-8). Owner
  2026-12-19: game rules use simulation-tick knowledge only; camera-loaded
  terrain is display only. Owner 2026-12-20: cave knowledge is equal for the
  same successfully staged chunks (D-13).
- Rendering: the [2D renderer design](docs/removed_records.md) is delivered.
  #446 closed 2026-11-24 without a consumer; #868 delivered the narrower
  `copyTargetToTexture`. [GPU backend contract](docs/gpu_backend.md);
  [samples](samples/README.md).
- Runtime and windowing contracts: [resources](docs/resources.md),
  [supervision](docs/supervision.md), [workers](docs/workers.md),
  [messaging](docs/messaging.md), [time](docs/time.md),
  [scheduling](docs/scheduling.md), [GLFW](docs/glfw.md), [logging](docs/logging.md),
  [failures](docs/failures.md), [recovery](docs/recovery.md).

## Owner decisions in force

- 2026-09-26, [module conventions](docs/module_conventions.md): flexible `Base`/`Types`,
  dedicated type modules, module types under the owning module's directory
  (`Camera/Types.hs`), `Base`/`Types` under about 600 lines. `packages/math`
  imports no other local or graphics package.
- 2026-10-21, [Lua-first design](docs/removed_records.md) D-2/D-5
  and [V-9](docs/vision.md): game and mod Lua alike are trusted, in-process code
  with one filtered standard library and no OS functionality. Filtering is not
  containment: trusted Lua can hang its VM or exhaust memory. This supersedes the
  2026-09-22 entry's "mods keep confined processes".
- 2026-09-22: first-party game scripts are trusted and run in-process in the UI
  and gameplay VM owners
  ([Lua D-12](docs/removed_records.md));
  mods keep confined processes, and both share one registration layer. D-13/D-14:
  trusted slices proceed independently of Q-5.
- 2026-09-22: quit may be bounded by an application-level watchdog that names the
  stuck owner, flushes best-effort and exits without unwinding. Foundation keeps
  its no-deadline drain
  ([V-3](docs/vision.md#v-3-ownership-and-completion-are-correctness-boundaries)).
- 2026-09-18: Lua cancellation targets a VM's execution owner. A callback never
  publishes its `ThreadId` or outlives its return; nothing promises to interrupt
  running Lua.
- GLFW stays on the main thread; rendering runs on a separate supervised graphics
  owner (Vulkan D-29 to D-33). A live resize is coalesced for 16 ms from its first
  sighting, built from the newest extent, and the active generation keeps
  presenting while a replacement waits (P-15 as amended).
- Vulkan: 1.3 minimum, one shared loader, managed retention, present-fence
  retirement, two frame slots by default.
- Never weaken isolation to turn an inconclusive confinement proof into support.
- 2026-11-23, [vision](docs/vision.md) V-1: Hetoimasia is a generic engine
  library. Games are separate projects that consume its packages; the first
  consumer is Widdershins, which owns its game's renderer, world and content.
  The engine holds no game-specific rule, content or design direction, and a
  consumer's need arrives as an ordinary engine change through the engine's own
  process. This supersedes the 2026-11-09 decision that one game was rebuilt
  on the engine.
- 2026-11-09, [vision](docs/vision.md) V-1: "Haskell mechanisms, Lua rules" is
  the general pattern for every system. The engine supplies reusable Haskell
  mechanisms through narrow services; the application defines its rules,
  recipes and authored choices, in Lua or in its own code. A system's design
  departs from it only by an explicit owner decision.
- Not committed: an application save schema, permanent RTS tuning, an
  engine-wide rendering abstraction.

## Open owner decisions

- Q-5, deferred; it matters again only if hostile-code support is revived. On
  Linux ([verdict](docs/removed_records.md)): Ubuntu 24.04's `kernel.apparmor_restrict_unprivileged_userns=1` and the CI container
  both deny usable unprivileged user namespaces. Options: relax the restriction,
  ship an AppArmor profile, a file-capability helper, or Landlock (unprivileged,
  no namespace), the one worth evaluating next.
- Q-5 on macOS, deferred likewise ([verdict](docs/removed_records.md)):
  accept the unsupported-SPI profile (`sandbox_init_with_parameters`,
  `posix_spawnattr_setjetsam_ext`), accept App Sandbox's weaker contract, or drop
  macOS from any future untrusted-mod targets.
- [Runtime tracing](docs/runtime_tracing_design.md): backend, viewer and cost
  choices; RTC-1 unprocessed.

## Facts not worth rediscovering

- Cocoa: a live resize or menu tracking blocks GLFW's event call for the whole
  interaction (68.9 s and 13.3 s measured); a window move does not. The graphics
  owner keeps presenting, but window commands and observations still wait
  ([verdict](docs/removed_records.md)).
- MoltenVK 1.4.2 or later: 1.4.0 sets the drawable to 1x1 when a swapchain is
  recreated over an in-flight presentation.
- The KHR swapchain-maintenance spelling is an alias neither MoltenVK nor
  Lavapipe resolves; use the EXT extension. A present fence's status before it
  is waited on is no contract: wait for it. Device idle is not presentation
  retirement. No device loss was induced natively; those rows are specification
  evidence.
- The `lua` package's `-allow-unsafe-gc` is a correctness setting: a VM that held
  a Haskell callback re-enters the RTS from its collector. An asynchronous
  exception cannot cancel a thread inside Lua.
- Linux confinement probe: `unshare(CLONE_NEWUSER)` is refused to a threaded
  process, so fork first; `RLIMIT_AS` counts the RTS reservation (`-xr256m`); a
  read-only bind remount must carry the source's locked flags; lowering
  `RLIMIT_NOFILE` closes nothing, so sweep descriptors before the exec.
- macOS confinement: a spawn-time jetsam limit is cleared by any later `exec` (so
  `sandbox-exec` drops it); the cap is physical footprint; `RLIMIT_AS`/`RLIMIT_DATA`
  cannot go below the RTS's ~1.44 TiB reservation; an unprivileged process cannot
  delete an App Sandbox container; a profile does not cover inherited descriptors
  (`FD_CLOEXEC`, `POSIX_SPAWN_CLOEXEC_DEFAULT`).
- Remote CI is Linux-only; macOS native evidence is local.
