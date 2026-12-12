# Hetoimasia delivery and checks

## Delivery sequence

1. Use the installed issue and review skills for `coghex/hetoimasia`.
   Check the effective spec, authorization, dependencies and existing claims.
   Use `approve-issue` for cross-brand readiness. The manager records the
   assigned solver, issue, branch and endpoint. The default is **approved**.
2. Implement approved work in an isolated worktree under
   `~/worktrees/coghex/hetoimasia/`. Use `solve` or `autosolve` for the
   authorized endpoint. Validate the change and publish ordinary docs as below.
3. A manager or above may publish. A solver explicitly assigned the issue may
   open and update only their own PR on its assigned branch. Check the handoff,
   authorship and head before pushing. A different solver of the same brand
   hands local changes to the manager. Follow global PR body rules including
   the author brand marker as the final line.
4. Obtain independent cross-brand review on the current head. Never substitute
   a label. See [review gate](validation.md#the-review-gate) for proof and
   [base updates](validation.md#carrying-a-review-through-a-base-update) for
   the narrow cases where the gate itself carries approval.
5. Stop at the authorized endpoint. Leave the drainer service off. Merging
   requires separate owner or level-2 authorization for the named PRs, current
   approval and green CI. The manager uses `merge-pr` for those PRs only,
   honoring exclusions and caps. No solver merge authority.

## Worktrees and documentation

Publish ordinary designs, reports, guide ledgers, contracts, verdicts and
evidence to `master` with `docs-push [-m "message"] <paths...>` as soon as
ready. They need no approval, review or CI. Link each as
`Docs: docs/x.md @ <commit>` in the PR before final review.

Keep executable and test-read Markdown in the PR. Here that includes
`docs/vulkan/`, `docs/vulkan_compatibility_record.md` and
`tools/vulkan-proof/README.md` for VulkanProof.hs, plus `MEMORY.md` for the
validation planner. See the standalone MEMORY.md rule below.

Publish from any worktree. On conflict retrieve the current file with
`docs-push --get <path>`, reapply the edit and publish again.
AGENTS.md and CLAUDE.md use this docs lane. Never use the retired landing
scripts. Use the installed skills for design processing and reports.

## Files and documentation

- Keep build output, captures, profiling output, local configuration, secrets,
  and scratch data untracked. Retain requested evidence deliberately with its
  issue; an ignored capture alone is not a delivered artifact.
- Tests that write files use temporary locations and must not mutate personal
  configuration. Save schemas remain application-owned.
- Asset placeholders used for an explicit technical experiment must be labeled
  as such. Do not present them as approved production art.
- Implementation pull requests do not edit MEMORY.md; owner-requested changes
  belong in a standalone Markdown-only change. Status belongs in the PR body
  and the owning subsystem document. CI refuses a pull request that changes
  MEMORY.md together with non-Markdown files
  ([the MEMORY.md rule](validation.md#the-memorymd-rule)). Implementation docs
  describe current behavior; designs label proposals and unresolved choices.
  Update the relevant document with the change, without inventing completion.
- Git history is the archive; there is no `docs/archive/`. Once a design's
  work has merged, or a record's issue has closed, delete the file and add one
  line to [removed_records.md](removed_records.md) (path, conclusion,
  last commit), and land both with `docs-push`. Read a removed file with
  `git show <commit>:<path>` only when asked or when tracing why something was
  decided; it is never current behavior. `.ignore` hides from search the
  records tools read in place (`rg --no-ignore` reaches them).
- Keep documentation small. A contract states the interface, the ownership
  and failure tables, and the invariants. It does not list tests, cite issue
  numbers, narrate history, or restate what the code and its Haddock already
  say, and a behavior change edits the sentence it changes instead of
  appending one. Evidence is one short record per issue: the final numbers,
  the command and the commit. Review-round answers go in the pull request
  conversation. Never paste raw tool output, traces or logs into Markdown; a
  pull request that affects the Vulkan groups puts its receipt summary in its
  body and adds no record under `docs/vulkan/`.
- Keep instructions short. Add subsystem contracts where the subsystem lives,
  rather than growing a central inventory of every field and function.

## Local checks

Consult [suite ownership](test_suites.md) and [validation](validation.md#running-the-planner).
The planner and catalog define the groups. Routine build is `cabal build all`.
Check package metadata with `cabal check` in the root and each active package
when editing it. For planner or docs integration changes run
`cabal test workflow-tests --test-show-details=direct`. Its fixtures use
temporary repositories and a local bare origin.

- Without the GLFW SDK, build and run the foundation, runtime, Lua host, and
  root suites with `--project-file cabal.project.cpu`, which shares
  `cabal.project.common` with `cabal.project` and leaves out `hetoimasia-glfw`,
  the package that needs GLFW.
- The Lua host's binding settings live in `cabal.project.common`, not in
  `packages/scripting-lua/`: the bundled interpreter, and whether Lua's
  collection may run under unsafe calls. Read
  [its contract](../packages/scripting-lua/README.md) before changing them; a
  second Lua on the machine must never reach the build.
- Never import a helper from another component's spec module. Neutral
  utilities shared by more than one suite, currently the external-client
  compiler harness (`Test.Support.ExternalClient`) and the bounded test wait
  (`Test.Support.Bounded`), live in the test-only `hetoimasia-test-support`
  library at `tools/test-support/`; only test suites depend on it. Domain
  fixtures stay beside their owning suite, built through public APIs; see
  [its README](../tools/test-support/README.md) for what belongs there.
- Keep routine tests quick and deterministic. Real-deadline display quirks,
  deliberate nontermination, and platform feasibility experiments are optional
  local probes; even affected inputs do not select them. Preserve fast critical
  failure-path coverage. See [test_classification.md](test_classification.md)
  for all tiers and the `$test` probe inventory. Do not use
  `cabal test all` as a routine check: Cabal does not honor catalog optionality.
- Local test and flake work runs through the external
  [quruntul](https://github.com/coghex/quruntul) lab and its Codex skills
  (`$flake`, `$deflake`, `$test`, `$assess-tests`, `$profile`, `$performance`),
  which read this repository's [adapter](../.quruntul/adapter.py). The adapter
  derives every suite from the validation catalog; keep it in step (its
  `workflow-tests` examples check that). `$test` runs optional probes only;
  `$flake` measures every test once. Use quruntul's command for selection,
  claims and results; never rerun until green or hand-edit its ledger. Lab
  measurements are optional and never CI receipts.
- Keep builds warning-clean. `cabal.project` applies `-Werror` only to local
  packages and pins the Hackage index. Maintain bounds with dependency changes.
- Preserve `semaphore: False` for this multi-worktree GHC/Cabal baseline.
  Do not modify other repositories' build locks or stop their builds.
- Choose checks by changed behavior. Test failure paths and contracts rather
  than duplicating implementation details. Once suites grow, run focused
  checks locally; full sweeps require a request or an applicable project gate.
- Use Hspec wherever possible, including effectful, exception, integration,
  and resource-lifecycle tests. Use Python probes only for boundaries that
  cannot reasonably be exercised through Hspec, and document why. Keep pure
  ownership/retirement decisions testable without a GPU. No timing sleeps for
  concurrency correctness: coordinate tests explicitly.
- Headless success proves no visual result. Capture
  offscreen evidence for rendering changes and measure performance claims.

## Desktop consent

- `glfw-native-tests` shows, focuses, resizes, minimizes, maximizes, and takes
  fullscreen windows on the desktop it runs on, and refuses to enter a session
  without per-run consent. The same requirement applies to `vulkan-native-tests` and `run-native-tests`. The owner gave
  standing approval on 2026-09-26 for these desktop sessions on the owner's
  machine: when an issue or pull request needs a native group — the planner
  requires it, or a request or acceptance command names it — run it without
  asking, supplying `HETOIMASIA_NATIVE_SESSION=desktop` on that one command, as
  [docs/glfw.md](glfw.md#the-native-suite) shows. Saying that windows will
  appear is fine; never wait for a reply. The variable stays an operational
  guard, so a command that did not ask for a desktop never opens windows: never
  set it in a profile, a persistent environment, or a script that runs on its
  own. Owner decision 2026-09-29: a quruntul `$flake` batch of never-measured
  tests may run these suites under the same approval, one window-opening batch
  at a time, with the consent on the batch's own commands. Other periodic
  testing and profiling are not covered and use the desktop only when the owner
  asks for that run. The owner can withdraw this
  approval; per-session asking then applies again. On Linux,
  `bash tools/display/x11.sh -- <command>` runs the suite on an isolated X11
  display, supplies its own consent for that display alone, and needs no
  approval. Dry runs and the approval-free selections need none either.

The full product’s `run` command can launch a real application. Test consent
does not guard that command. Windowed launches must be explicit.

## Launching the board

From the Kanban checkout, in the owner's terminal:

```sh
cd ~/work/kanban
cabal run kanban -- --path ~/work/hetoimasia
```

Read-only workflow preflight:

```sh
cd ~/work/kanban
cabal run kanban -- --path ~/work/hetoimasia --doctor
```

These commands require a usable target checkout and GitHub identity. For setup
or a missing workflow component, consult Kanban's own `docs/workflow-setup.md`;
use its tracked setup tools instead of copying scripts or personal skills here.
Select the owner's intended CLI launch/provider settings in Kanban; the scaffold
does not install plugins, launch agent windows, or start background services.
