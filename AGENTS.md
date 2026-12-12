# Hetoimasia working agreements

This is a generic Haskell engine. Games, including Widdershins, own their rules,
content and presentation. Work in the assigned checkout and preserve unrelated
changes. Use [the vision](docs/vision.md) for owner direction. Open only the
references relevant to this task.

## Where to start

- **Continuity or owner decisions** — check the relevant section of
  [MEMORY.md](MEMORY.md) against the vision and the owning contract.
- **Design and architectural review** — use the
  [component boundaries](docs/engine_foundation_design.md#component-boundaries).
  Engine packages never import games. Use separate component roots, acyclic
  dependencies, narrow handles and explicit lifetimes. No universal EngineEnv,
  service locator or mutable global registry. State changes identify owners,
  access, threads, disposal and reset. CPU scope exit cannot prove GPU completion.
  Consult the [authoring rules](docs/engine_foundation_design.md#authoring-rules)
  before changing components, resources, logging or concurrency.
- **Implementation and validation** — read the applicable
  [build and testing rules](docs/workflow.md#local-checks) before editing
  or running checks. Use [toolchain.md](docs/toolchain.md) for qualified versions
  and put that GHC on PATH. Use GHC2024 and Unicode types (`∷`, `→`, `⇒`).
  Use standard Prelude and add only used extensions and dependencies.
  Preserve warning-free builds, dependency bounds, `semaphore: False` and
  other projects’ locks and builds.
- **Guide** — resume from [the cursor](docs/guide/CURSOR.md), report coverage
  against a pinned snapshot and the vision. Guide findings confer no approval.

## Checks and desktop access

Use `python3 tools/validation/plan.py --base origin/master --head HEAD` on
committed changes. Run focused deterministic checks and meaningful failure
cases. Prefer Hspec. Avoid timing sleeps. No routine `cabal test all` or full
sweep outside an applicable gate or request. Keep secrets, personal configuration, scratch files and builds untracked. Tests use temporary storage.
Preserve offscreen evidence for
rendering changes and measurements for performance claims.

Keep routine runs headless. `cabal run exe:hetoimasia -- --smoke` is a console
check. Other entry points can open windows. Before native work read the
[desktop consent rules](docs/workflow.md#desktop-consent). The owner’s standing
approval for required native tests and specified flake batches applies only
on the run’s own command. Never persist `HETOIMASIA_NATIVE_SESSION`. Other
periodic testing or profiling needs an explicit desktop request.

## Delivery and worktrees

Use the global GitHub rules and [delivery sequence](docs/workflow.md#delivery-sequence)
for `coghex/hetoimasia`, branch `master`, primary `~/work/hetoimasia`. The
default endpoint is an approved PR. Leave the drainer off. An explicitly
assigned solver may open and update only their own PR for that issue.
Merge authorization is separate. Keep the primary clean.

Publish ordinary docs and evidence via `docs-push` and link them before final
review. Executable or test-read Markdown stays in the code lane. MEMORY.md
changes require an owner-requested standalone Markdown PR. Before writing
documentation or retaining evidence see [file rules](docs/workflow.md#files-and-documentation).
