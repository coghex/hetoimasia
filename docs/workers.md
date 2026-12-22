# Workers

The contract of `Hetoimasia.Foundation.Worker`: a worker group that owns CPU worker threads from a successful fork until terminal completion, and
keeps the dependencies those workers borrow alive on every exit.

Not part of it: supervision (services versus finite jobs, required versus optional workers, checkpoints, supervised waits, failure classification),
which is [the runtime's](supervision.md).

The module takes no logger, depends on `base`, `containers`, `text` and `stm`, and does not use `async`. It reads cleanup evidence through [the
resource contract](resources.md), which it does not change.

## Public interface

| Operation | What it is |
|---|---|
| `withWorkerGroup body`, `allocWorkerGroup` | [the group's lifetime](#the-group-lifetime-boundary), as an `IO` callback and in `Scoped` |
| `closeWorkerGroup group` | closes and drains from inside the body; answers the `GroupReport` |
| `activeWorkerCount`, `groupStatus` (`STM`) | the workers not yet retired; the [drain status](#drain-status) |
| `workerDefinition label startup run` | a `WorkerDefinition`: `startup` takes the `StopToken` and is a `Scoped` construction, `run` takes the token and what startup built |
| `stopRequested`, `awaitStopRequest` (`STM`) | what a worker reads of its `StopToken` |
| `startWorker`, `startWorkerWith`, `startWorkerWithIO` | [starting](#starting-a-worker) |
| `workerId`, `workerLabel` | a handle's identity and label |
| `requestStop` (`STM`), `requestCancel` (`IO`) | [stop and cancel](#stop-cancel-and-observe); cancellation is the asynchronous exception `WorkerCancelled` |
| `awaitStartup`, `awaitCompletion`, `pollCompletion`, `observeCompletion` (`STM`) | waiting and observing |
| `workerEvidence`, `workerEvidenceInContext` | the `WorkerEvidence` on a caught exception: `AbandonedStart` with a worker's summary, or `GroupExit` with the group's report |

| Value | Holds |
|---|---|
| `StartOutcome` | `Started` with the handle, `StartupFailed` with the handle and the completion, or `StartRejected` with `RegistrationClosed` |
| `Startup` | `Acknowledged`, or `NotAcknowledged` with the completion |
| `Completion` | `completionWorker` (identity), `completionLabel`, `completionExit` (the [run exit](#the-run-exit-record-and-terminal-publication)), `completionResult` (`Succeeded`, `Failed` or `Cancelled`, the last two with the exception and its context), and `completionCleanup` (the retained cleanup failures). A `WorkerSummary` is one without the success value |
| `RunExit` | `RunNotEntered`, or `RunExited` with the end (`RunReturned`, `RunFailed`, `RunCancelled`) and the strongest request (`NothingRequested`, `StopWasRequested`, `CancelWasRequested`) |
| `GroupReport` | summaries under `reportExitedBeforeClosing`, `reportDrained` and `reportObservedFailures` |

## The group lifetime boundary

Call `withWorkerGroup` **inside** the scopes of every component the group's workers borrow: the drain runs before the boundary returns or rethrows, so
those scopes cannot begin to unwind while a worker still uses them. **A worker must not borrow a component whose scope is shorter than the group's**,
merely because its handle can be captured in a closure; the [borrowing rules](resources.md#ownership-and-borrowing) still apply.

`allocWorkerGroup` is the same boundary composed in `Scoped`. Allocations made before that line outlive the drain; allocations made after it are
released before the drain begins and must not be lent to the group's workers. No catch instance is added to `Scoped`.

The drain is not an `allocResource` release. A release runs under `uninterruptibleMask_` and [must have a controlled blocking
duration](resources.md#what-a-release-may-do); waiting for a thread has none, and a `throwTo` sent from inside an uninterruptible region can block on
delivery.

A group's registration closes exactly once, and a closed group is never reused.

## Starting a worker

`startWorkerWith` takes the group, the definition, a `prepare` action and a `wait`, and performs the handoff in this order:

1. **Registration.** One transaction checks that registration is open and registers the worker, issuing its `WorkerId` in registration order. A closed
   group returns `Left RegistrationClosed` as an ordinary outcome, and nothing is forked.
2. **Fork.** The starter is masked, and nothing between registration and the fork is interruptible, so a successful fork is already registered and
   owned. The child inherits that mask, installs its outcome handler before anything interruptible, and waits at a closed gate: none of its definition
   runs yet. A fork that itself fails is published as that worker's terminal `Failed` outcome with `RunNotEntered`, and the failure propagates.
3. **Preparation.** The caller's `prepare` runs with the caller's masking state and the worker handle, before any child user code. A supervisor
   registers its own policy for the worker here.
4. **Wait.** The gate opens and the caller's `wait` runs with the caller's masking state, cancellably. For `startWorkerWith` it is one STM
   transaction, so a supervisor can combine `awaitStartup` with any other condition; its result is returned with the handle. `startWorkerWithIO` takes
   an `IO` wait, for a supervisor that must act between waits (commit a sibling's failure, say) while the new worker is still starting and before it
   is drained. `startWorkerWith` is exactly `startWorkerWithIO` with its wait run by `atomically`.

If `prepare` or `wait` fails or is cancelled, cancellation of the worker is requested and the starter waits, absorbing further interruptions, until
the worker is terminal and its helper has finished. The failure then propagates with its own type, value and context, an `AbandonedStart` annotation
carrying the worker's summary, and the worker's cleanup failures retained. The child therefore cannot outlive the dependencies the starter borrowed.
**A `wait` that returns without acknowledgement leaves the worker running and owned by the group.**

`startWorker` is `startWorkerWith` with no preparation and `awaitStartup` as the wait. It returns `Started` on acknowledgement, `StartupFailed` with
the completion when the worker ended first (its cleanup has already finished), and `StartRejected` for a closed group.

### Startup on the worker thread

Once the gate opens, the child enters its startup scope with asynchronous exceptions unmasked. When startup succeeds, the child masks, publishes
acknowledgement from **inside** the scope (so the worker-owned resources are protected and stay live), installs the handler for its run action's exit,
and only then unmasks the run action. The run action runs unmasked whatever masking state the starter had.

The run action's result is evaluated to weak head normal form inside the worker's scope. **A result whose validity depends on the worker's resources
must be fully produced there.**

`awaitStartup` retries until the worker acknowledges, or until it is terminal without acknowledging, which it reports as `NotAcknowledged`. A startup
failure is therefore reported only after the startup scope has unwound, with the failure's origin and cleanup evidence. Acknowledgement is independent
of completion, and both can be ready at once: a finite worker that already finished still reports `Acknowledged`.

Bounded recovery of worker-owned initialization can run inside the startup with `allocComponent`. **`startWorker` must not run inside `recover`** as
an attempt that returns a live handle.

## Stop, cancel, and observe

- **Stop.** `requestStop` is a non-blocking STM transition of the worker's own stop token. The worker reads it and decides how to exit. It is
  idempotent, runs no callback, never weakens a cancellation request, and never resets to running.
- **Cancel.** `requestCancel` records the request at once; it is also a stop request. The first request of a live worker registers and forks one
  group-owned helper thread that delivers `WorkerCancelled` with `throwTo`. Delivery can block for as long as the worker sits in an uninterruptible
  region or a foreign call, so it never runs on the requesting thread and never inside a resource release. The helper is registered before it is
  forked and joined by the drain, never detached. Repeated requests, and a request of a terminal worker, fork nothing. If the helper cannot be forked,
  the request stays recorded, `requestCancel` rethrows the fork's failure, and nothing retries by itself, but a later request of the still-live worker
  may fork again. When the helper's `throwTo` returns, the exception has been raised in the worker's thread: the helper records that delivery in the
  transaction that deregisters it, and the record is never cleared. A helper that found the worker already terminal, or whose attempt failed, records
  none.
- **Observe.** `awaitCompletion` and `pollCompletion` are raw reads: any number of readers, nothing consumed, no effect on the worker. A reader
  cancelled while waiting leaves the worker running and not stopped. `observeCompletion` is the owner's commit of an observation, which drives
  [retirement](#retirement). Observing a worker's cancellation never cancels the observer: a completion is data, never a rethrow.

**A worker that ignores both its stop token and cancellation is not interrupted by anything here** (a loop in an uninterruptible region, for example).

## The run-exit record and terminal publication

When the run action exits, the child records a `RunExit` under masking, before any of its own cleanup begins, in the same transaction that reads the
worker's requests: how the run action ended and the strongest request already made when it did. **A stop or cancellation request arriving while the
worker cleans up cannot change it**, so an unexpected exit is never retroactively made an expected one. A worker whose run action never started
(startup failed or was cancelled, the handoff was abandoned, or the fork failed) keeps `RunNotEntered`, which is never mistaken for a recorded exit
and never leaves a reader waiting.

After the startup scope and every allocation in it have unwound, the child publishes exactly one `Completion` under masking, in one transaction, and
does nothing else afterwards. It carries the identity, the run-exit record, the cleanup failures its terminal failure retained, and one `Result`:

| Result | When |
|---|---|
| `Succeeded r` | The run action returned and every release succeeded. |
| `Failed e` | A synchronous failure of startup, the run action, or a release, or a failed fork. |
| `Cancelled e` | An asynchronous exception ended the worker. |

Classification is by the terminal exception's type. A cancellation that becomes deliverable only after the run action returned (pending through an
uninterruptible release, for instance) ends the worker as `Cancelled` while its record still says `RunReturned`. The completion is terminal,
immutable, and readable through STM by any number of readers; after it, no worker code or finalizer of that worker touches a borrowed dependency.

## Closing and the drain

Closing begins once, in one transaction that is synchronized with terminal publication and registration:

1. It snapshots what has already happened: every published outcome not yet observed with `observeCompletion` becomes `reportExitedBeforeClosing`, and
   every non-success outcome an owner already observed becomes `reportObservedFailures`. A worker that already exited can therefore never appear to
   have stopped on request.
2. It closes registration, so a later start is rejected without forking.
3. It requests a stop from every live worker. All requests are made before any worker is waited for.

`withWorkerGroup` then runs the drain on every exit path (normal return, startup failure, body failure and owner cancellation):

- If the body failed or was cancelled, cancellation is also requested of every live worker.
- The owner waits until every worker has published its completion and every cancellation helper has finished, with every borrowed dependency still
  live.
- An asynchronous exception delivered to the owner during that wait does not end it. If the body had returned normally, the first such exception
  becomes the owner's pending failure and cancellation is requested of the live workers; later ones are absorbed. A helper that cannot be forked
  leaves that worker's requests in place, and the drain still waits for it.
- Once every worker is terminal, the body's result is returned, or the pending failure is rethrown with its own type, value and context, a `GroupExit`
  annotation carrying the `GroupReport`, and every cleanup failure the report's workers retained, which `cleanupFailures` reads back.

**A worker that never becomes terminal keeps the owner waiting with its dependencies live.** There is no deadline, detach or process termination.

`closeWorkerGroup` runs the same closing transaction from inside the body and waits for the report, which the body can use before its dependencies
unwind. Its wait is cancellable; a cancellation escapes to the owner, whose exit then requests cancellation and performs the protected drain. Calling
it again, or the owner's own exit after it, reuses the same report. A normal return from `withWorkerGroup` otherwise discards the report. **A worker
of the group must not call it**, since the wait includes that worker.

## Retirement

After the owner has observed a worker's completion with `observeCompletion` and its cancellation helper, if any, has finished, the group retires the
worker from active bookkeeping. A retired success is dropped from the group; a retired `Failed` or `Cancelled` outcome is kept for
`reportObservedFailures`. A retained handle still exposes the same immutable completion. Retirement never discards a running worker or an unobserved
outcome, and raw readers never retire anything: **a group whose owner does not observe its finite workers keeps them until it closes.**

## Drain status

`groupStatus` reads, in one STM transaction, the group's phase (`statusPhase`: `GroupOpen`, `GroupClosing` or `GroupClosed`) and every worker its
drain would still wait for (`statusOutstanding`), so one snapshot is always coherent. A worker is **outstanding** while it has not published its
terminal outcome or while a cancellation helper still targets it. Outstanding workers are listed in registration order with:

| Field | Meaning |
|---|---|
| `outstandingWorker`, `outstandingLabel` | Identity and the label the worker was defined with |
| `outstandingAcknowledged` | Startup was acknowledged |
| `outstandingRequested` | The strongest request so far; `CancelWasRequested` is also a stop |
| `outstandingCancelDelivered` | A helper's `throwTo` returned; see below |
| `outstandingState` | `AwaitingTerminal` before the terminal outcome; `AwaitingHelpers` once terminal while a helper still targets it |
| `outstandingHelpers` | Cancellation helpers still targeting the worker |

The same membership applies while the group is open and while it is closing. A terminal worker with no helper pending is settled and omitted, even
when it is still in active bookkeeping unobserved or kept for `reportObservedFailures`, so `activeWorkerCount` and the status can differ. A worker
that was already terminal when closing began stays listed while a helper targeting it is pending, because the drain waits for that helper too. Once
the report is published the phase is `GroupClosed` and nothing is listed. **While closing, the list can be empty for a moment before the report is
published;** an observer must not treat that as the drain having finished.

Confirmed delivery is narrow evidence. A reserved attempt, a helper still blocked in `throwTo`, a helper that found the worker already terminal and a
failed attempt are not delivery. Delivery does not mean that the worker's code handled the exception or that the worker terminated: a worker that
catches the cancellation and keeps running stays listed with delivery confirmed and no helper pending.

The query only reads. It never retries or waits for lifecycle progress, writes no group state, and changes neither when the drain completes nor its
report, the primary failure or the retained cleanup failures, whatever thread reads it and however often. Like any STM transaction it can restart on a
conflicting write, so it promises no bound on its own running time. It names no cause for a stall and says nothing about whether a worker's resources
are safe to release. Elapsed time, sampling cadence, output and any deadline belong to the observing application, such as the quit watchdog vision V-3
allows.

## The coordination probe

The implementation lives in the foundation package's private `internal` sublibrary beside [the resource seam](resources.md#the-implementation-seam),
behind the package-private facade `Hetoimasia.Foundation.Worker.Internal`. `Hetoimasia.Foundation.Worker` re-exports all of that facade except the
coordination probe: `GroupProbe`, `noProbe` and `withWorkerGroupProbed`. `withWorkerGroup` is `withWorkerGroupProbed noProbe`, so there is one
implementation, and a probe is installed per group and not through any global switch. A production group's probe does nothing, and no client can
install one: a private sublibrary is visible only to the package's own components.

Both points run on a cancellation helper's own thread, and a synchronous failure raised by either is discarded:

- `probeHelperDelivering` runs once the helper has found the worker's thread with the worker not yet terminal, immediately before its `throwTo`. It
  names the helper's thread, so an example can wait until that thread is actually blocked delivering.
- `probeHelperSettling` runs after the delivery attempt has ended and before the helper records it and deregisters, so an example can hold a terminal
  worker with a helper still pending.

## Module structure

The facade defines nothing. It re-exports from eight modules the sublibrary does not expose, each owning one responsibility:

| Module | Owns |
| --- | --- |
| `Worker.Base` | `WorkerId`, `Requested`, `StopToken` with `stopRequested` and `awaitStopRequest`, `WorkerCancelled` and its instance, `GroupPhase`, and the group's internal `Phase` |
| `Worker.Outcome` | `RunEnd`, `RunExit`, `Result`, `Completion`, `WorkerSummary`, `Startup`, `StartRejection`, `GroupReport` and `reportCleanup`, and the shared helpers `trySome`, `failureResult`, `resultCleanup`, and `succeeded` |
| `Worker.Types` | The state representation: `Outstanding`, `OutstandingWorker`, `GroupStatus`, `Entry`, `ClosingSnapshot`, `WorkerGroup`, `GroupProbe` and `noProbe`, `Worker` with `workerId` and `workerLabel`, `WorkerDefinition` and `workerDefinition`, and `StartOutcome` |
| `Worker.Evidence` | `WorkerEvidence`, the private `EvidenceEntry` annotation and its renderer, `workerEvidence`, `workerEvidenceInContext`, and `attachEvidence` |
| `Worker.Observation` | `groupStatus`, `activeWorkerCount`, `awaitStartup`, `awaitCompletion`, `pollCompletion`, `observeCompletion`, and the settled operations `retireIfSettled` and `settledSummary` |
| `Worker.Requests` | `requestStop`, `requestCancel`, `requestCancelEntry`, the helper `deliverCancellation`, and a failing starter's `drainWorker` |
| `Worker.Startup` | `startWorker`, `startWorkerWith`, `startWorkerWithIO`, `register`, the child thread `runChild`, and terminal `publish` |
| `Worker.Group` | `withWorkerGroup`, `withWorkerGroupProbed`, `allocWorkerGroup`, `closeWorkerGroup`, `newWorkerGroup`, `beginClosing`, `awaitReport`, the protected `drainGroup`, and `escalate` |

Dependencies run one way. `Worker.Base` imports no other worker module; `Worker.Outcome` imports `Base`; `Worker.Types` and `Worker.Evidence` import
`Base` and `Outcome`; `Worker.Observation` adds `Types`, and `Worker.Requests` adds `Observation`. `Worker.Startup` and `Worker.Group` may import
every module below them and never import each other: a start reaches the group, and the group a started worker, only through the state in
`Worker.Types`. An operation two of them share lives below both. The modules import the resource family's `Resource.Scoped` and `Resource.Cleanup`
directly, never `Resource.Internal` or this facade, and nothing from the main library. Code outside the sublibrary (the public module and the
foundation's worker examples) imports only the facade.

## State

Every variable is a field of `WorkerGroup`, `Entry` or `Worker`, declared in `Worker.Types`, which writes none of it; no other module keeps worker
state. After creation every read and write of a mutable variable is in STM; the coordination probe is fixed at creation and is not one. The writing
modules are the only ones that mutate a variable.

| State (fields) | Owner | Written by | Read by | Thread | Lifetime and reset |
|---|---|---|---|---|---|
| Group phase: open, closing, closed (`groupPhase`; `Phase` from `Worker.Base`) | The group | `Worker.Group` (`newWorkerGroup`, `beginClosing`, `awaitReport`) | Registration, retirement, `groupStatus` | Any thread holding the group | One `withWorkerGroup` invocation; closes once, never reopens |
| Registration order and active set (`groupNextId`, `groupActive`) | The group | `Worker.Startup` (`register` inserts), `Worker.Observation` (`retireIfSettled` deletes), `Worker.Group` (the report empties the active set) | Closing, escalation, the report, `activeWorkerCount`, `groupStatus` | Starter, owner, helpers, observers | One invocation; the report empties the active set, the order counter is never reset |
| Retained observed failures (`groupRetained`) | The group | `Worker.Observation` (`retireIfSettled` inserts), `Worker.Group` (the report empties it) | Closing | Observer and helpers | One invocation; emptied when the group closes |
| Closing snapshot and report (`groupClosing`, `groupReport`) | The group | `Worker.Group` (`beginClosing` the snapshot, `awaitReport` the report, clearing the snapshot) | The drain, `closeWorkerGroup` | Owner or `closeWorkerGroup` caller | The snapshot is written once and cleared when the report is published; the report is written once and never changes |
| Worker thread identity (`entryThread`) | The group | `Worker.Startup` (`startWorkerWithIO`, after the fork) | Helpers (`Worker.Requests`) | Starter, helpers | One worker; set once |
| Stop and cancellation request (`entryRequests`; `Requested` and `StopToken` from `Worker.Base`) | The worker's entry | `Worker.Requests` (`requestStop`, `requestCancelEntry`), `Worker.Group` (`beginClosing`) | The worker through its stop token, the run-exit record, `groupStatus` | Any thread | One worker; only strengthens, never reset to running |
| Start gate (`entryGate`) | The worker's entry | `Worker.Startup` (`startWorkerWithIO` opens it) | The child (`runChild`) | Starter, child | One worker; opened at most once |
| Startup acknowledgement (`entryAcknowledged`) | The worker | `Worker.Startup` (`runChild`, inside its startup scope) | Starter, `awaitStartup`, `groupStatus` | Child | One startup; set once; independent of completion |
| Run-exit record (`entryExit`) | The worker | `Worker.Startup` (`runChild`, before cleanup, reading the requests in the same transaction) | Publication | Child | One worker; written at most once, and `RunNotEntered` until then |
| Terminal completion and evidence (`workerCompletion`, `entrySummary`) | The worker | `Worker.Startup` (`publish`, once) | Any number of readers, including observation, requests and the drain | Child; the starter when the fork failed | Never taken, never reset; kept by every retained handle |
| Observed flag (`entryObserved`) | The worker's entry | `Worker.Observation` (`observeCompletion`) | Retirement, closing | Owner | One worker; never cleared |
| Helper count and helper sent flag (`entryHelpers`, `entryCancelSent`) | The worker's entry | `Worker.Requests` (`requestCancelEntry`, `deliverCancellation`) | Retirement, the drain, `groupStatus` | Requester, helpers | One worker; the count returns to zero when its helper finishes; a failed fork takes its count back and clears the sent flag |
| Cancellation delivered flag (`entryCancelDelivered`) | The worker's entry | `Worker.Requests` (`deliverCancellation`, when its `throwTo` returned, in the transaction that deregisters it) | `groupStatus` | Helper writes; any reader | One worker; set at most once, never cleared |
| Coordination probe (`groupProbe`) | The group | Fixed by `Worker.Group` (`newWorkerGroup`) | Helpers (`Worker.Requests`) run it | Helpers | One invocation; `noProbe` in every production group |

## What the contract does not promise

- **OS-thread affinity.** A worker is a Haskell thread, not a bound OS thread. Audio or other foreign owners that need a particular OS thread must
  select a bound-thread contract separately.
- **Wall-clock termination.** There is no deadline, and none can establish that a worker has stopped using its dependencies.
- **Interruption of arbitrary blocking IO.** Cancellation is delivered with `throwTo`; a foreign call or an uninterruptible region delays it, and the
  drain waits.
- **Supervision.** Nothing here decides whether an exit was expected, whether a failure is fatal, or whether a worker is required.

## Raw completion and supervision

The completion, the run-exit record, the closing snapshot and the report are raw evidence, and nothing is restarted or replayed. A supervisor built on
this group can tell a finite job's successful result from a service that returned before any stop was requested, an expected stop from an unexpected
exit, and an owner-requested cancellation from an unexpected one. It can register its policy in `prepare`, wait for startup alongside other failures
in one transaction, and commit observations with `observeCompletion`. `Hetoimasia.Runtime.Supervision` does exactly that
([supervision.md](supervision.md)).

The runtime's optional inbox adapter, `Hetoimasia.Runtime.Inbox`, is a supervised service built only from this contract
([messaging.md](messaging.md#supervised-inbox-services)):

- Its startup is one `Scoped` construction: the component context first, then the inbox with an abort release registered innermost, then a one-shot
  handoff write as the last step. The handoff is therefore full whenever `awaitStartup` reports `Acknowledged`, and a failed or cancelled startup
  hands off nothing.
- The abort runs under `uninterruptibleMask_`, without `retry`, waiting, or traversal of the backlog. It precedes both component teardown and
  completion on every exit, a cancellation delivered between acknowledgement and the first receive included.
- A graceful finish uses only the stop token and raw completion. After acknowledging its drain, the run waits for its stop request before returning,
  so the run-exit record shows the request, and the finish observes the completion only after that stop.
- When a stop is taken the run's result is an `InboxExit` with the cumulative discard count and the drain acknowledgement, if any; every other exit
  leaves the raw `Failed` or `Cancelled` result untouched.
- The component startup receives the worker's stop token, not the application's control.

## Verification

`cabal test hetoimasia-foundation:foundation-tests --test-show-details=direct --test-options='--match /Workers/'` runs the worker examples, with
injected CPU actions, real CPU scopes and explicit `MVar`, STM and `threadStatus` coordination, no sleeps and no wall-clock assertion. That the drain
status only reads is judged by running the same coordinated drain with and without status reads: the report, the owner's primary failure, the cleanup
labels and the release trace must be identical. The module-visibility examples run alone with
`--test-options='--match "Worker module visibility across the package boundary"'`; their clients, and those of the opacity examples, compile against
the package this build produced. The accepted ones must succeed too: one that reads `groupStatus` through the public module builds and runs, and one
that imports every public name, with its exported constructors and fields, compiles. A refused client counts only with its own diagnostic (`GHC-87110`
naming the `internal` unit for a private module, `GHC-10237` for a hidden constructor, `does not export` for the probe), never for a package or module
that was not found. The floor group is `test.foundation`; see [validation.md](validation.md).
