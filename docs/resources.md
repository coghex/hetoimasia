# Resources

The contract of `Hetoimasia.Foundation.Resource`, the public CPU resource scope; of what is built on it (composite construction, the continuation
facade, the two resource collections, component construction); and of how an application composes them with logging, workers and supervision.

Not part of it: Vulkan, GPU completion, retirement queues and ownership transfer. Early release of an individual resource exists only through [the
scoped collection](#scoped-resource-collections) and its capability-owned counterpart. The module imports no logger, runtime environment, graphics or
scripting module and owns no application state; [Application lifecycle](#application-lifecycle) belongs to the application, not to the module.

## Public interface

| Operation | What it is |
|---|---|
| `withResource acquire release body` | one scoped resource; a cleanup failure is recorded under a default label |
| `withResourceLabelled label acquire release body` | the same with the operation's own label, so evidence from nested scopes says which scope each entry came from |

The acquisition comes first and the release second, as in `Control.Exception.bracket`.

**This is not an alias for `bracket`.** When the body and the release both fail, `bracket` reports one of them and discards the other; this scope
keeps the body's failure and retains every cleanup failure beside it.

## Ownership and borrowing

The scope owns the acquired value for exactly the duration of the body, which borrows it. The release runs when the body returns or throws, so the
value is already released when the scope's caller sees a result.

**Do not return the scoped value out of the body, or anything whose validity depends on it** (a handle, a pointer, a lazily read `String`, a record
holding one of those). The type does not prevent it; this contract does. Return ordinary, fully evaluated results.

There is no escape hatch and no transfer operation, and a scope cannot release one of its own allocations early. A resource whose lifetime must end
before its scope does, independently of its neighbours, belongs to a [scoped resource collection](#scoped-resource-collections). A value that must
outlast its scope belongs to an owner that is not designed yet, not to a scope that returns it.

## The failure table

| Body | Release | Outcome |
|---|---|---|
| Succeeds | Succeeds | The body's result is returned |
| Fails | Succeeds | The original exception propagates unchanged |
| Succeeds | Fails | The scope fails with the release's exception; the body's result is discarded |
| Fails | Fails | The body's failure propagates and every cleanup failure is retained beside it |

- A failed acquisition propagates and runs **no** release and no body.
- Cancellation is a failure: a cancelled body has failed, and its release runs.
- The propagating exception keeps its own type, value and attached context, so a typed catch above the scope still recognizes it.
- Successful cleanup is never reported for a body that threw or was cancelled, and a scope with nothing to retain attaches nothing.
- When only the release fails, its exception is primary **and** is retained as one labelled entry, so inspection reports it beside any failure an
  enclosing scope adds later.
- Nested scopes append to the evidence they receive and never rebuild the primary exception. Entries are ordered by when they were observed during
  unwinding: innermost first.

## Mask discipline

- **Acquisition** runs under `mask`, as `bracket`'s does: a blocking acquisition stays cancellable unless the caller already imposed an
  uninterruptible mask. The scope's handler is installed while still masked, so nothing runs unprotected between a successful acquisition and its
  cleanup protection.
- **The body** runs with the caller's masking state restored. An inner scope that completes normally hands control back to an enclosing body that is
  cancellable again: a cancellation requested then is delivered there, and the enclosing release runs under the protection below.
- **Each release** runs under `uninterruptibleMask_`, and the orchestration around it stays masked, with no interruptible gap between the releases of
  one unwind. An asynchronous exception from elsewhere is not delivered until that release and the remaining releases of the same unwind have
  finished. It is not swallowed: it stays pending until masking permits delivery.
- An exception a release raises **itself** is a cleanup failure under the table above and not an interruption, one of an asynchronous type included
  (`throwIO ThreadKilled`). It does not stop the remaining releases from being attempted.

### What a release may do

**A release must have a controlled blocking duration.** This is GHC's own condition for
[`uninterruptibleMask`](https://hackage.haskell.org/package/base-4.21.0.0/docs/Control-Exception.html#v:uninterruptibleMask), and the caller must
establish it for the actual operation and its synchronization. The names `close`, `free` and `destroy` are not proof. Closing an exclusively owned
file handle and freeing host memory are candidates.

**No fence, queue or device wait belongs inside a release**, even with a timeout: a timeout establishes neither completion nor permission to destroy
anything. A release that blocks indefinitely hangs its thread uninterruptibly, and no timeout inside the scope can rescue it.

### What the release guarantee covers

Each release registered in a scope is attempted exactly once per scope exit, provided the releases before it return or throw within the contract
above. A release that throws has been attempted, not completed, and is never retried automatically.

It does not cover:

- **Process termination.** Nothing runs after the process is gone: an unhandled signal, an `exitWith` from another thread unwinding past the scope in
  a way the runtime does not survive, a hard abort.
- **A release that never returns.** The guarantee is that the release is invoked, not that it finishes.
- **GPU completion.** This establishes CPU scope exit only. A wait placed in the body protects nothing when the body throws or is cancelled before
  reaching it. Completion on exceptional exits belongs to the backend's contract and must not be solved by making a release interruptible.

## Composite construction

A composite owner acquires several parts in sequence, may fail between any two of them, and must release them in an order its own API dictates. One
`withResource` per part cannot express that: it releases in reverse allocation order, and a part acquired inside another part's body cannot outlive
it.

| Operation | What it is |
|---|---|
| `Assembly a` | the construction: a `Functor`, `Applicative` and `Monad`, so a later stage may use what an earlier one produced |
| `releaseRank n` | a part's place in the release order |
| `acquirePart label rank acquire release` | one stage: acquires a part and installs its rollback |
| `restoredStep action` | work that acquires nothing, run with the caller's masking state |
| `withComposite assembly body` | `withResource` for the finished composite |

```haskell
allocation ∷ Device → Assembly Allocation
allocation device = do
  handle ← acquirePart "handle" (releaseRank 0)
             (createHandle device) (destroyHandle device)
  needs  ← restoredStep (queryRequirements device handle)
  memory ← acquirePart "handle memory" (releaseRank 1)
             (allocateMemory device needs) (freeMemory device)
  restoredStep (bindMemory device handle memory)
  pure (Allocation handle memory)

withComposite (allocation device) $ \owned → use owned
```

### Ownership of partial state

At every moment after an acquisition returns, exactly one authoritative release covers every part acquired so far. `acquirePart` extends that release;
nothing is unregistered to make room, and the accumulated release is taken out of the construction when it runs, so no part is released twice.

A failure before the first acquisition releases nothing. A failure at any later stage (while evaluating a part's label or rank, inside an acquisition,
inside a restored step, or at the final binding or publication step) releases exactly the parts acquired so far, each exactly once, and propagates the
triggering failure as primary. The body never runs on that path, so no half-built value is ever observable.

### The staged-protection guarantee

The whole assembly runs under `mask`. An acquisition and the installation of its rollback are one protected step: installing a rollback cannot block,
so there is no interruptible gap between the two.

Cancellation stays possible at an interruptible operation *inside* an acquisition; nothing was acquired when it is cancelled there. **An acquisition
that throws before returning its handle must itself release whatever it acquired internally**, as one passed to `withResource` must.

`restoredStep` runs with the caller's masking state restored. That is safe only because every part acquired so far is already covered: a cancellation
delivered inside such a step rolls exactly those parts back. It inherits the caller's state and does not force an unmasked one, so a caller that was
already masked stays masked. A step that acquires something belongs in `acquirePart`.

### When part metadata is evaluated

A part's label and rank may be thunks. Both are evaluated at the start of that stage, **before** its acquisition runs, because the authoritative
release needs both and must not be able to fail on either. They are forced exactly as far as the `Part` record forces them; nothing is deep-forced.

A label or rank that throws is an ordinary construction failure at its own stage:

- That stage acquires nothing and contributes no cleanup entry; the stages after it and the body do not run.
- The parts acquired before it are released in the declared order, each exactly once; a throwing release among them does not stop the rest, and those
  failures are retained under their own parts' labels.
- The fault is primary because it was raised first. A failure already being unwound stays primary: when an enclosing scope's body has failed and its
  release constructs a composite whose metadata faults, the fault arrives as that scope's own cleanup failure, with the composite's labelled evidence
  still reachable below it. A stage that fails before a later part's metadata would have thrown stays primary too.

### The declared release order

Lower ranks are released first, and parts sharing a rank in acquisition order. The rollback of a failed construction and the release after a body both
use that order. Every part's rank was evaluated before the part was acquired, so computing the order cannot fail.

The order is a property of the API the parts come from, not of when they were acquired. **A buffer is created before the memory behind it, and the
correct release destroys the buffer first and then frees the memory: acquisition order, not its reverse.**

### Handoff to the enclosing scope

On success the finished value is lent to the body under the borrowing rules above, and the declared release runs when that body returns or throws. The
release never becomes a value the caller holds. Each release runs under `uninterruptibleMask_` and the orchestration between them stays masked, so an
asynchronous exception from elsewhere is not delivered until the whole declared order has been attempted.

Cleanup failures obey the failure table. Each is retained under its own part's label, the remaining releases are still attempted, and a failure that
triggered a rollback stays primary. When the body succeeds and releases fail, the first cleanup failure becomes the scope's exception, the body's
result is discarded, and every labelled failure is retained beside it once, through an enclosing `withResource` as well.

### Patterns this constructor replaces

- **Delayed registration.** No helper returns an action that installs cleanup when it is run later; the stage that acquired the part installs it
  before it returns.
- **Returned cleanup closures.** A constructor hands a caller no manual release.
- **Unregistering rollback before publication.** Nothing is removed and reinstalled around the final binding or publication step, so a part is never
  acquired but unprotected.
- **A dependency scheduler.** `Assembly` is a sequence, not a graph. A part has no early-release token, and it cannot move to another live owner. A
  whole assembly can become one member of a [scoped resource collection](#scoped-resource-collections), which releases all of its parts together.

## The continuation facade

| Operation | What it is |
|---|---|
| `Scoped a` | a scope that has not been entered yet: a `Functor`, `Applicative`, `Monad` and `MonadIO` |
| `withScoped scope continuation` | the only runner |
| `allocResource acquire release` | `withResource` as a line of the block: acquisition first, release second |
| `allocComposite assembly` | an assembly under the same staged protection `withComposite` gives it. It allocates and is no second runner |
| `locally scope` | runs a group of lifetimes to its end inside the block |

Binding two scopes nests the second inside the first, so each allocation is one line of a `do` block:

```haskell
stagedUpload ∷ Device → Scoped Upload
stagedUpload device = do
  staging ← allocResource (createStaging device) (destroyStaging device)
  target  ← allocComposite (allocation device)
  size    ← liftIO (measure staging)
  pure (Upload staging target size)

withScoped (stagedUpload device) $ \upload → run upload
```

The facade changes no lifetime: `withScoped (allocResource acquire release)` is `withResource acquire release`. The failure table, the mask discipline
and the retained evidence are the primitive's: both paths produce the same primary exception and the same ordered secondary failures.

`Scoped` is opaque. There is no way to resume a scope's continuation, take a scope apart, or install cleanup for a resource acquired elsewhere. A
scope is built with `allocResource`, `allocComposite`, `locally`, `pure`, `liftIO`, the instances above, the collections' allocators and
[`allocComponent`](#component-construction), and is consumed by running it. The constructor is not exported and has no record field, so **a client
cannot express replacing a continuation, and the compiler checks that when the client is built.** Nothing counts entries or refuses a second one at
run time.

### The cleanup point

**A resource allocated with `allocResource` is released when the enclosing `withScoped` continuation returns or throws, not at the end of the `do`
block that allocated it.** The rest of the block and the final callback both run inside its lifetime. `locally` is the way to end a group of lifetimes
early. A failed action in a scope never runs a later acquisition.

### Release order

One scope releases its own allocations in reverse allocation order, on success, failure and asynchronous cancellation. That is the scope's own
lifetime boundary, not a global rule across nested ones: a `locally` releases its inner allocations before the outer scope resumes, and a composite
keeps the order its constructor declared with `releaseRank`. A different order within one scope needs the composite constructor.

### `locally`

`locally inner` runs `inner` to completion, releases everything `inner` allocated, and only then continues the enclosing scope with `inner`'s result:
for staging work whose buffers must be gone before the rest of a block runs. **Its result must be an ordinary, fully evaluated value**; a borrowed
handle returned from `inner` has already been cleaned up.

Cleanup failures inside `locally` propagate into the enclosing scope under the failure table and are retained there as evidence, beside anything the
outer scope's own releases add.

### Borrowing and documented misuse

A scoped callback borrows its values under the same rules as `withResource`: return no borrowed value, or anything whose validity depends on one, out
of `withScoped` or `locally`.

**`withScoped scope pure` is the documented misuse:** it hands back a handle whose cleanup has already run. The type does not prevent it, because
`pure` is a legitimate continuation when the scope's result is an ordinary value.

`Scoped` has no escape operation, no transfer operation and no early-release token: nothing allocated through it can be released before its enclosing
continuation ends, except as a group by `locally`. A collection's members are released early, but the collection is itself a `Scoped` allocation that
cannot outlive its scope.

## Scoped resource collections

`Hetoimasia.Foundation.Resource.Collection`: a collection owns independent resources whose lifetimes end when the application decides (windows created
while running and closed in any order), while its enclosing scope stays their final owner. The module imports no logger, runtime, messaging or
windowing module and exposes neither `Scoped`'s continuation nor a member's release ([the implementation seam](#the-implementation-seam)).

| Operation | What it is |
|---|---|
| `allocCollection limit` | a `Scoped` collection of at most `limit` live members |
| `acquireMember collection assembly` | builds and registers a member; answers its `Member` token |
| `acquireMemberThen collection assembly handoff` | the same, with the owner's handoff in the same masked step as the registration |
| `withMember collection member callback` | borrows a live member |
| `retireMember collection member` | ends a member now: `Retired`, `AlreadyRetired` or `RetirementInUse` |
| `liveMemberCount collection` | the live members |
| `memberStatus member` | `MemberLive`, `MemberRetired` or `MemberRetirementFailed` with the exception and its context |

A refused operation throws a `CollectionError`: `InvalidMemberLimit`, `NotOwnerThread`, `ForeignMember`, `CollectionReentered` with the running
activity (`Acquiring`, `Borrowing`, `Retiring`, `Closing`), `CollectionClosed`, `MemberLimitReached`, `CollectionPoisoned` or `MemberNotLive`.

```haskell
withScoped (allocCollection 8) $ \windows → do
  editor  ← acquireMember windows (windowAssembly editorConfig)
  preview ← acquireMember windows (windowAssembly previewConfig)
  withMember windows editor render
  _ ← retireMember windows preview    -- preview ends; editor stays live
  runUntilQuit windows editor
-- editor, and anything else still live, is released here
```

### Owner, thread, and lifetime

A limit below one is rejected with `InvalidMemberLimit` before the collection exists. The collection has a fresh identity, and **the thread that
entered the scope is its only owner**: `acquireMember`, `withMember`, `retireMember` and `liveMemberCount` from any other thread fail with
`NotOwnerThread` before any effect. Concurrent member operations from several threads are not supported. A native owner with a stricter thread
requirement enforces it itself.

The collection cannot outlive its scope. When the enclosing continuation returns or throws, admission closes; afterwards every operation on the
collection is rejected with `CollectionClosed`, `liveMemberCount` included.

### Acquisition

`acquireMember` checks, in order and before its `Assembly` runs:

1. the owner thread;
2. that the collection is not already busy (`CollectionReentered`) or closed;
3. that no borrowing callback is running;
4. that the collection is not poisoned (`CollectionPoisoned`);
5. that it holds fewer live members than its limit (`MemberLimitReached`).

It then chooses the member's identity and runs the assembly under the staged protection of [Composite construction](#composite-construction). Each
part's label and rank are evaluated at [that part's own stage](#when-part-metadata-is-evaluated); nothing is preflighted.

A failing stage rolls back exactly the parts acquired so far and propagates its own failure with their ordered cleanup evidence. No member is
registered and no capacity is consumed. On success the finished release is registered while still masked, with no interruptible operation in between,
and the token is returned only after that. A cancellation that arrives at that handoff therefore leaves a registered member, which the collection
releases at exit.

**An owner that keeps its own record of members uses `acquireMemberThen`** (the window host's registry of windows and their ports). The assembly runs
under the caller's masking state, so a cancellation during construction rolls it back; the owner's handoff then runs with the token in the same masked
step as the registration, so no cancellation lands between the two. The handoff must not block, since a blocking operation is interruptible even when
masked. It may borrow members. If it raises, the member stays registered, the exit releases it, and the failure propagates.

### Borrowing

`withMember` checks the owner thread, that the token was issued by this collection (`ForeignMember`), the collection's phase, and that the member is
live (`MemberNotLive`). It records a borrow, runs the callback with the caller's masking state, and drops the borrow on every exit, failure and
cancellation included. The borrowed value must not escape the callback ([Ownership and borrowing](#ownership-and-borrowing)); no linear typing is
claimed.

A borrowing callback may borrow other live members. It may not acquire a member or retire a different one (`CollectionReentered Borrowing`). Retiring
the member it is borrowing returns `RetirementInUse` and never waits for the callback; the caller retires it after the borrow has returned.

### Retirement

`retireMember` checks the owner thread, the token's collection and the phase, then answers from the member's state, in the order of this table:

| Member state | Outcome |
|---|---|
| Borrowed by a running callback | `RetirementInUse`; nothing runs |
| Any other member, live or terminal, while a callback is borrowing | Rejected with `CollectionReentered Borrowing`; nothing runs |
| Retired successfully | `AlreadyRetired`; nothing runs |
| Retirement failed | The stored failure is rethrown (the same exception, context and cleanup identities), and the release is not called again |
| Live | Its parts are released now, in their declared order, each once and uninterruptibly: `Retired`, or the failure below |

Retirement claims the release exactly once and makes access terminal. A successful one removes the member's ledger entry and its value and release
references, so what the owner keeps is proportional to its live members and not to every member it ever opened. A failed one discards the same
references and keeps only the exception it propagated: the first cleanup failure's, with every cleanup failure of that member retained beside it.

A `Member` is an identity, not a borrowed value. It holds neither the collection nor the member's value, and may be kept after retirement and after
the scope, where `memberStatus` reports its terminal state. A terminal state never changes, and `memberStatus` may be called from any thread. The
memory of retained tokens is the client's. The token's type parameter is nominal, so a `Member` cannot be coerced to a type that shares its
representation.

### Reentry

An `Assembly`, a release and a borrowing callback all run user code on the owner thread, which could call back into the same collection. While a
collection is acquiring, retiring or closing, an acquisition, borrow or retirement against it is rejected with `CollectionReentered Acquiring`,
`Retiring` or `Closing` before any effect. Borrowing is the lighter state described above.

### Poisoning and the exit outcome

Any release failure poisons the collection: a retirement whose release threw, and a failed acquisition whose rollback release threw. Further
acquisition is rejected with `CollectionPoisoned`; live members stay borrowable and retirable. A construction failure whose rollback succeeded does
not poison.

The failure is also latched. **Catching the exception of an early retirement or an acquisition cannot make the collection's exit succeed**, and no
release is attempted a second time. At exit:

| Body | Cleanup failures, latched or at exit | Outcome |
|---|---|---|
| Succeeds | None | The body's result is returned |
| Succeeds | Some | The first cleanup failure's exception is primary, with every cleanup failure retained beside it |
| Fails or is cancelled | Any | The body's exception propagates unchanged, with every cleanup failure retained beside it |

This is [the failure table](#the-failure-table) applied to everything the collection released. Exception types, contexts and `CleanupFailureId`s are
preserved; no textual collection exception replaces them.

### Release order at exit

Exit closes admission, then releases the members still live in reverse registration order, each member's parts in the order its assembly declared.
Every remaining member is attempted even when an earlier one fails, and every token is left in its terminal state. **Members must be independent:** a
dependency they share belongs outside the collection's scope, and a dependency between two members belongs in one composite or another explicit owner.

### State the collection holds

None of it is application state. All but the terminal state is the collection's, and only the owner thread reads and writes it, except that
`memberStatus` reads a member's status, live or terminal, on any thread without exposing its value or release. A terminal state belongs to whoever
retains the token.

| State | Written by | Read by | Lifetime | Reset or disposal |
|---|---|---|---|---|
| Phase | acquisition, retirement, exit | every operation | The scope | Closed at exit and never reopened |
| Active borrows | `withMember` | acquisition, retirement | The scope | Each borrow drops its count on every exit |
| Member identity counter | `acquireMember` | `acquireMember` | The scope | Monotone; never reused |
| Live-member ledger | acquisition inserts; retirement and exit remove | the owner's operations | Registration until retirement or exit | Entry removed at retirement; emptied at exit |
| Latched cleanup failures | failed retirements and rollbacks | acquisition, exit | First failure until exit | Handed to the exit outcome and cleared |
| Live member state: value, release, borrow count | registration, borrows | borrows read the value; retirement and exit take the release | Registration until retirement or exit | Replaced by a terminal state holding no value or release |
| Terminal member state, owned by whoever retains the token | retirement, exit | `memberStatus`, any thread | As long as the token is retained | Immutable; a failed state keeps only its exception |

## Capability-owned resource collections

`Hetoimasia.Foundation.Resource.OwnedCollection` keeps every guarantee of [the thread-owned collection](#scoped-resource-collections) and replaces the
owner thread with an explicit authority. It is for code that must acquire and retire members on threads its owner does not control: a Lua binding's
callback runs on a fresh thread for each call, while the owner's thread is blocked inside the Lua call that made it. The module imports no logger,
runtime, messaging, scripting or windowing module.

| Operation | What it is |
|---|---|
| `allocOwnedCollection limit` | a `Scoped` pair: the `OwnedCollection` and its `OwnerCapability` |
| `noCapability` | a capability that grants nothing |
| `lendCapability capability action` | runs `action` with a capability valid for exactly that action |
| `acquireOwnedMember`, `acquireOwnedMemberThen`, `withOwnedMember`, `retireOwnedMember`, `liveOwnedMemberCount` | the thread-owned operations, each taking the capability after the collection |

`Member`, `Retirement`, `MemberStatus`, `memberStatus` and `Activity` are the thread-owned collection's, re-exported.

```haskell
withScoped (allocOwnedCollection 8) $ \(collection, capability) → do
  -- The scope's thread holds the capability. It can present it itself, or lend
  -- it to code that runs on other threads for a bounded time.
  lendCapability capability $ \lent → onAnotherThread $ do
    member ← acquireOwnedMember collection lent (windowAssembly config)
    withOwnedMember collection lent member render
  -- The lending has ended: `lent` is stale everywhere. The member it acquired
  -- is the collection's, and the scope's own capability still reaches it.
  ...
```

### Ownership by capability

A limit below one is rejected with `OwnedInvalidMemberLimit` before the collection exists. The capability is created with the collection and is
unforgeable: its constructor is not exported. Every member operation takes it, and none looks at which thread made the call to decide whether it may
act. The capability is checked first, before any other check and before any effect:

| Presented | Outcome |
|---|---|
| `noCapability`, which grants nothing | `CapabilityMissing` |
| A capability issued for another collection | `CapabilityForeign` |
| A lent capability whose lending has ended | `CapabilityStale` |
| A valid capability, after the scope has exited | `OwnedClosed` |

The capability a collection is allocated with never goes stale; after its scope the collection answers `OwnedClosed`.

### Lending

`lendCapability capability action` derives a different capability from the one given. It is revoked on every exit from the action (a return, a
failure, a cancellation); from then on it, and any copy kept past the action, fails with `CapabilityStale` before any effect. It may be used on
whatever thread the action gives it to. **An operation admitted before the revocation is not interrupted;** revocation stops further admissions.
Lending needs a valid capability: `noCapability` and a stale one are refused without running the action.

The collection does not restrict a lent capability by thread. A client that must keep it to one thread, or to one callback of a VM, enforces that
itself before presenting it, as the scheduled Lua owner does ([scripting-lua](../packages/scripting-lua/README.md)): it lends its collection to its
VM's synchronous callbacks and refuses a presentation from any thread but the callback's own.

### Serialization

The collection is not a concurrent data structure, and it enforces that. Operations are admitted through one gate. While a thread is inside an
operation, one presented by a different thread with a valid capability fails at once with `ConcurrentPresentation`, before any effect. **Nothing
queues and nothing waits:** which of the two proceeds depends on which was admitted first, and the refused one may try again. The gate belongs to the
collection, not to a capability, so holders of different capabilities of one collection are serialized too.

The thread inside an operation is not refused its own nested calls. [Borrowing](#borrowing), [Retirement](#retirement) and [Reentry](#reentry) apply
to it exactly as to the thread-owned collection's owner: a borrowing callback may borrow other live members, retiring the member it borrows returns
`RetirementInUse`, acquiring or retiring another member from inside it is rejected with `OwnedReentered Borrowing`, and the handoff of
`acquireOwnedMemberThen` may borrow. `liveOwnedMemberCount` only reads, so the running thread may call it at any time. Another thread meets the gate
first.

### The shared guarantees

Acquisition, borrowing, retirement, poisoning and the exit's failure table are those stated in [Scoped resource
collections](#scoped-resource-collections): the live-member bound, staged protection and masked registration, the owner handoff, retirement exactly
once with the already-retired answer and the stored-failure rethrow, poisoning with latched evidence, release at exit newest first in each member's
declared order, and the closed collection rejecting every operation. The rejections, an `OwnedCollectionError`, have the same meaning under these
names:

| Thread-owned collection | Capability-owned collection |
|---|---|
| `InvalidMemberLimit` | `OwnedInvalidMemberLimit` |
| `NotOwnerThread` | `CapabilityMissing`, `CapabilityForeign`, `CapabilityStale`, `ConcurrentPresentation` |
| `ForeignMember` | `OwnedForeignMember` |
| `CollectionReentered` | `OwnedReentered` |
| `CollectionClosed` | `OwnedClosed` |
| `MemberLimitReached` | `OwnedLimitReached` |
| `CollectionPoisoned` | `OwnedPoisoned` |
| `MemberNotLive` | `OwnedMemberNotLive` |

A `Member` is the same token either way. One presented to another collection, or to a thread-owned one, is a foreign member.

### Leaving the scope

Another thread can race this collection's exit, so the exit is serialized with the operations:

1. It closes admission. From then on an operation on any thread is rejected with `OwnedReentered Closing`. The one exception is the thread running the
   exit, which may still call `liveOwnedMemberCount` while it releases members; no other thread may.
2. It waits for the operation that was already admitted (an acquisition, a handoff, a borrow or a retirement) to finish. An operation that fails
   meanwhile leaves the gate on its way out like any other.
3. It releases the members still live, newest first, in the order of [Release order at exit](#release-order-at-exit).

**The wait is uninterruptible.** A cancellation of the scope does not shorten it and is delivered once the exit has finished, so a member is never
released under an operation that is still using it.

**An admitted operation must therefore be bounded user code, like a release.** One that never returns holds its scope's exit, and a cancellation
cannot free it. A borrowing callback or an `Assembly` that blocks on something the exiting thread would have to provide is a deadlock the client has
built.

### State the capability-owned collection holds

The collection holds the [state of the thread-owned one](#state-the-collection-holds), with the same writers (under the owned names), lifetimes and
disposal, but what the collection owns is touched by the thread inside an operation, or by the exit once it has drained the gate, instead of by an
owner thread. A terminal state is still the token holder's, and `memberStatus` reads a status, live or terminal, on any thread without the gate. It
adds:

| State | Owner | Readers and writers | Thread | Lifetime | Reset or disposal |
|---|---|---|---|---|---|
| Gate: admission and the thread inside | The collection | Entered and left by every operation; closed by exit | Any | The scope | Shut at exit and never reopened |
| Capability validity | The capability and its lender | Read by every operation; cleared by the lending | Any | Allocation, or one lending | Cleared when the lending ends; the original is never cleared |

The gate is what makes the unprotected references safe: its transitions order those accesses between threads. None of this is application state.

## Component construction

`Hetoimasia.Foundation.Recovery.allocComponent name policy assembly` constructs a live component for the rest of the enclosing scope (`name` is an
`Operation`, as `operation "renderer"` makes one), choosing among `Assembly` alternatives when an attempt fails, and answers a `Scoped (Outcome a)`.
It uses the definitions of [recovery.md](recovery.md) unchanged (`RecoveryPolicy`, the budget rule, the exclusions, `Disposition`, `Outcome`,
`AttemptFailure`, `RecoveryHistory`), but it is a different boundary with a different lifetime: `recover` runs one complete operation and returns an
ordinary value after every scope inside it has closed, while `allocComponent` keeps the selected attempt's parts alive until the enclosing
`withScoped` continuation returns or throws. It never calls `recover`.

```haskell
renderer ∷ Device → RendererConfig → Disposition → Scoped (Outcome Renderer)
renderer device config disposition =
  allocComponent (operation "renderer") policy (rendererAssembly device config Vulkan)
  where
    policy = RecoveryPolicy
      { policyDisposition = disposition   -- the caller's choice
      , policyBudget      = 2             -- the initial attempt and one more
      , policyClassifier  = classify      -- the component's knowledge
      , policyWait        = \_ → pure () }
    classify failure = pure $ case failureOf failure of
      Just NoDiscreteDevice → Just (Fallback (operation "software") (pure (rendererAssembly device config Software)))
      _                     → Nothing

withScoped (renderer device config Optional) $ \availability → case availability of
  Available recovered → run (recoveredValue recovered)
  Unavailable reason  → runHeadless reason
```

### Alternatives and the policy

The assembly passed to `allocComponent` is the initial alternative. After a recognized failure the classifier names the next one:

- `Retry` runs the initial assembly again, even after a fallback.
- `Fallback name select` runs a named alternative. `select` is the first step of that attempt, run with the caller's masking state while nothing is
  acquired; the assembly it returns is the rest of it. A failure of `select` is that attempt's failure, classified like any other.

One budget counts the initial attempt and every later one, and switching between alternatives never resets it. The policy is evaluated and validated
when the scope is entered, before any alternative runs: a budget below one throws `InvalidRecoveryPolicy` and nothing else happens.

**Required or optional is the caller's decision**, through `policyDisposition`. The component decides only which of its failures another alternative
can survive, through the classifier, and owns its private sub-part invariants. Nothing about an exception's type makes a component optional.

### Attempt order

Each attempt starts with a fresh part ledger and runs its assembly under the rules of [Composite construction](#composite-construction). When it
fails:

1. **Rollback comes first.** Exactly the parts that attempt acquired are released, in their declared order, each exactly once, before anything looks
   at the failure. The construction failure stays primary and every cleanup failure is retained beside it.
2. **Cancellation propagates.** A cancellation that failed the attempt propagates with that rollback evidence. One requested while the rollback ran is
   deferred until every release has been attempted, then delivered with the caller's masking state restored: it propagates as itself, with the
   rollback's cleanup failures retained and the construction failure attached as `WhileHandling`. A caller that was already masked keeps its masking
   state, and the request stays pending.
3. **Failed cleanup propagates.** A failure carrying cleanup evidence is not classified and no other alternative runs: an attempted release is not
   proof of disposal. No override treats a failed rollback as complete.
4. **The classifier is consulted,** with the caller's masking state. A failure it does not recognize propagates.
5. **Budget remaining:** the wait runs, then the selected alternative starts.
6. **No budget left:** `Required` construction propagates the failure; `Optional` construction binds `Unavailable`.

A failure raised by the classifier, by evaluating its selection, or by the wait stops construction and propagates with the handled failure attached as
`WhileHandling`; a cancellation there propagates as itself. A propagated failure after earlier failed attempts carries one `RecoveryHistory` listing
them, oldest first, each with its own origin and cleanup evidence, as `recover` attaches it.

### The availability value

The continuation receives an immutable `Outcome`:

- **`Available`** carries the live handle as `recoveredValue`, the attempt kind that built it as `recoveredBy` (`InitialAttempt`, `RetryAttempt`, or
  `FallbackAttempt` with the alternative's name), and every failed attempt before it, oldest first, as `recoveredFailures`.
- **`Unavailable`** carries no handle. It names the component, the reason (the last attempt, which the classifier recognized with no budget left) and
  every attempt before it. It exists only for an `Optional` policy and only after the rollback has finished, so no release follows it.

A consumer of an optional component branches on that data; it does not catch.

### The protected handoff and the once-only consumer

A successful attempt's ledger becomes the scope's release without leaving the masked region. The continuation's failure handler is installed while
still masked; only then is the caller's masking state restored and the continuation invoked. No interval leaves the handle without its release or the
consumer without its failure protection, and no token lets a caller detach, duplicate or trigger that release.

A cancellation delivered at that handoff may preempt the continuation's first effect. It still releases every acquired part and propagates with the
evidence of that release; it cannot start another attempt.

Once construction resolves to `Available` or a permitted `Unavailable`, the continuation is invoked exactly once, subject to cancellation before
entry. Construction that propagates a failure never invokes it. **After the continuation has been entered, nothing can start another attempt:**

| Continuation | Final release | Outcome |
|---|---|---|
| Succeeds | Succeeds | The continuation's result is returned |
| Fails | Succeeds | The continuation's failure propagates unchanged |
| Succeeds | Fails | The scope fails with the release's exception and the result is discarded |
| Fails | Fails | The continuation's failure propagates with every cleanup failure retained |

A failure while the continuation forces a lazy value, and one after `Unavailable`, are continuation failures like any other.

### The handle never leaves the scope

The handle is borrowed under [Ownership and borrowing](#ownership-and-borrowing): valid only inside the enclosing `withScoped` continuation, whose
result must be an ordinary, fully evaluated value. There is no transfer, no early release, and no catch instance on `Scoped`.

### State the constructor holds

All of it is touched only by the thread entering the scope, is invisible outside that entry, and is no application state.

| State | Owner | Readers and writers | Lifetime | Reset or disposal |
|---|---|---|---|---|
| Per-attempt part ledger | One attempt of one entry into the scope | Written by that attempt's `acquirePart` stages; read and emptied by its rollback, or by the scope's release for the selected attempt | From the attempt's start until its rollback, or until the scope's release | Created empty per attempt and never reused; emptied when its releases run |
| Selected release | The scope, once construction succeeds | Run only by the scope when the continuation returns or throws; never exposed | From the successful attempt's last stage until the scope exits | Attempted exactly once; never reset |
| Attempt history | The entry into the scope while it builds; then the `Outcome` or the propagated failure | Appended after each failed, classified attempt; read by the continuation or by `recoveryHistory` | Bounded by the budget; lives as long as the value carrying it | Immutable once handed on; a new entry starts a new history |

### The component convention

A component that owns resources follows these conventions, which make [the working agreements](../AGENTS.md)' architecture rules concrete. The worked
example is `packages/foundation/test/Test/Foundation/Resources/Journal.hs`.

- **One constructor.** One construction function in `Scoped` (over `allocResource`, `allocComposite` or `allocComponent`), taking its dependencies and
  its configuration as ordinary arguments.
- **An opaque handle.** The handle's constructor and fields are not exported. Every consumer takes the handles it needs as parameters, as it takes a
  `Logger`. There is no environment record, `Reader` facade, capability class, service locator or global registry.
- **Pure, validated configuration.** The component defines its own configuration value and a pure validation for it, which the application runs before
  any acquisition. A component never reads a shared application configuration record.
- **Private state behind the handle,** created inside the constructor and reachable only through the handle's operations.
- **One state table per component module,** naming every state's owner, readers and writers, thread, lifetime, and reset or disposal.
- **The caller decides availability.** A component offers alternatives and a classifier; the application chooses the budget and whether the component
  is required.

### The implementation seam

`Scoped`, the composite ledger, the cleanup-failure primitives and the evidence traversal live in the foundation package's private `internal`
sublibrary (`packages/foundation/internal/`). `Hetoimasia.Foundation.Resource.Internal` is its package-private facade: it defines nothing and
re-exports what the rest of the package uses from four modules the sublibrary does not expose:

| Module | Owns |
| --- | --- |
| `Resource.Cleanup` | Cleanup identity and evidence: `CleanupFailureId`, `CleanupFailure` and its annotation instance, the counter that issues identities, the readers, rendering and inspection, and the release and retention primitives |
| `Resource.Types` | Release ranks and the assembly representation: `ReleaseRank`, `Part`, `Assembling`, `Assembly` with its instances and eliminator, and `Ledger` |
| `Resource.Assembly` | Staged acquisition, rollback and lending over those types: `acquirePart`, `restoredStep`, `assemble`, `assembleSeparately`, `lendAssembled`, `releaseAcquired` and `declaredOrder` |
| `Resource.Scoped` | The `Scoped` continuation type, its instances, and `withScoped` |

Dependencies run one way. `Resource.Assembly` imports `Resource.Types` and `Resource.Cleanup`; those two and `Resource.Scoped` import no other
resource module; the facade composes all four. Inside the sublibrary the modules, the worker group's included
([workers.md](workers.md#module-structure), [the coordination probe](workers.md#the-coordination-probe)), import one another directly, never the
facade, and nothing from the main library. Outside it (the public resource modules, `Hetoimasia.Foundation.Recovery`, and any test that needs the
seam) code imports only the facade.

`Resource.Cleanup` alone defines `CleanupFailureId`, `CleanupFailure` and the counter, and its release attempt is the only place an entry is created.
The counter is the one piece of state the resource family holds outside a scope:

| State | Owner | Readers and writers | Thread | Lifetime | Reset or disposal |
|---|---|---|---|---|---|
| Cleanup-failure identity counter | `Resource.Cleanup` | Written atomically by each failed release attempt, which reads it only to issue the next identity | Any thread releasing a resource | The process | Never reset; identities are never reused |

It carries no resource and is never read as application state.

The collections' representations live in hidden modules of the main library, `Hetoimasia.Foundation.Resource.Collection.Types` and
`Hetoimasia.Foundation.Resource.OwnedCollection.Types`. The public modules keep every operation, and so every write to the state above, and re-export
the types; the constructors of `Collection`, `Member`, `OwnedCollection` and `OwnerCapability` are not exported.

**No client can import any of these modules.** GHC refuses with `GHC-87110`, naming the unit `hetoimasia-foundation-0.1.0.0:internal` for the
sublibrary and `hetoimasia-foundation-0.1.0.0` for the two types modules.

## Inspecting secondary failures

| Reader | What it gives |
|---|---|
| `cleanupFailures exception` | the retained failures of a caught exception, in the order they were observed while the scopes unwound |
| `cleanupFailuresInContext context` | the same for a caller that holds the context, from `tryWithContext` or `catchNoPropagate` |
| `cleanupFailureId`, `cleanupFailureLabel`, `cleanupFailureException` | an entry's identity, its operation's label, and the exception with the context it had when the scope caught it |
| `displayCleanupFailure` | an entry rendered |

A retained failure is structured data, not a rendered message, and inspection needs no logger. No entry is lost or duplicated as nested scopes unwind:
evidence reached by more than one route is reported once, while two distinct failures that render identically stay distinct. Evidence nested inside a
`WhileHandling` annotation is found as well, and so is evidence a release carried out of a scope of its own.

### The evidence boundary

A `CleanupFailure` is read-only outside the foundation package. Entries are created only where a release is attempted and throws, or where an owner
that ran its own release hands the failure to [`composeCleanup`](#caller-run-cleanup); each is issued its `CleanupFailureId` at that moment. A caller
reads an entry with the readers above and may reattach it unchanged any number of times. It cannot build one or alter one: the constructor is not
exported and no record field exists, so the rewrite cannot be expressed, and the compiler checks that when the client is built.

The invariant this protects is that **one `CleanupFailureId` stands for one unchanging payload.** Inspection expands an identity's carried context the
first time it is reached and skips the identity afterwards; with two payloads behind one identity, evidence reachable only through the second would be
missing from the result.

### Caller-run cleanup

`composeCleanup primary cleanups` is for an owner whose release cannot promise controlled blocking and so cannot be handed to a scope, such as the Lua
host's `lua_close`, which runs arbitrary foreign code. The owner masks the release itself, runs it, and catches what it threw with `tryWithContext`.
`composeCleanup` records that through the same evidence the scopes leave; the foundation runs nothing.

Its arguments are the primary failure the owner's body or construction ended with, if any, and the caught cleanup failures in the order they were
observed, each with the label of the operation whose release threw. It returns what the owner should raise, **with `rethrowIO`**, so the primary keeps
its type, value and context:

| Primary | Cleanup failures | Result |
|---|---|---|
| None | None | `Nothing`: nothing failed |
| Some | None | The primary, exactly as given |
| Some | Some | The primary, with every cleanup failure retained beside it in observation order |
| None | Some | The first cleanup failure's exception as primary, with every failure, that first one included, retained |

Each cleanup failure is issued a fresh identity at the call, so identities are ordered by when they were recorded. Contexts a caught failure already
carried, with the annotations and evidence nested in them, stay reachable through it and are read back without duplication. A cancellation as the
primary stays an asynchronous exception and keeps the evidence on its context, which is what makes a worker's outcome `Cancelled` and its evidence
cleanup.

This is not a way to hide a failure: one given to it is cleanup evidence to anything that reads it, a supervisor included.

The Lua host's module loader is a second such owner. Stopping it, or abandoning a chain after a failure, closes each suspended module's coroutine on
the owner's thread, which runs arbitrary Lua, and releases each source interest the supplier holds. Every close and every release is attempted, and a
failed close is terminal and not retried. `composeCleanup` keeps the failures: when a chain is abandoned because its work threw, that failure is
primary and the cleanup failures stay beside it; with cleanup failures alone, the first is primary and the others stay beside it. See "Ordered import
chains" in [scripting-lua](../packages/scripting-lua/README.md).

### What inspection costs

- Each distinct `CleanupFailure`'s own carried context is expanded once per inspection, however many routes reach it. Nested releases can offer
  exponentially many routes to the same evidence; the cost stays proportional to the evidence retained.
- Every annotation on each expanded context is examined, not only the cleanup failures, and the result is ordered by identity.
- A `WhileHandling` annotation carries no identity, so the contexts below one are followed whenever they are reached. **A caller that nests handlers
  deeply pays for that scanning:** the cost is bounded by the retained evidence and the annotations beside it, not by the number of returned failures.
- Recognizing a repeated failure skips that one entry, never the context holding it: evidence beside it, directly or below a handler, is still
  reported.

```haskell
outcome ← try (withResourceLabelled "index buffer" acquire release body)
case outcome of
  Right result → use result
  Left (failure ∷ SomeException) →
    report failure (map displayCleanupFailure (cleanupFailures failure))
```

An engine failure raised with `throwFailure` also carries its origin and any operation context on the same exception context
([failures.md](failures.md)); neither kind of evidence displaces the other. `Hetoimasia.Foundation.Recovery` reads the cleanup evidence to refuse
automatic retry or fallback after a failed cleanup ([recovery.md](recovery.md)). A boundary that reports resource failures through a logger follows
[the authoring guide](logging.md#module-authoring-guide): the scope raises, the boundary decides what to log, and a broken logger must not erase the
outcome.

## Application lifecycle

Scopes and logging are peers: a scope runs its cleanup and exposes its outcome with no logger at all or with a broken one. Composing the two is the
application's job, by the rules below. [The application runner](#the-application-runner) composes them with workers and supervision for any
application. The worked example is `Hetoimasia.Runtime.Resources.resourceSmoke`, which the console executable runs as `--resource-smoke`.

### Where a logger call may go

**Never between an acquisition and its protection.** A sink write can fail, and nothing that can fail on its own belongs there. In the facade, the
line after an allocation is already covered by that allocation's release, so an acquisition record goes there:

```haskell
smokeScope ∷ Logger → Ledger → ReleaseOutcomes → Scoped SmokeResources
smokeScope scoped ledger outcomes = do
  workspace ←
    allocResource
      (openSlot ledger "workspace")
      (closeSlot ledger (onReleaseWorkspace outcomes))
  liftIO $
    logInfo scoped resourceComponent "Acquired resource"
      [("resource", slotName workspace), ("id", slotId workspace)]
  channel ← allocComposite (channelAssembly ledger outcomes)
  ...
  pure (SmokeResources workspace channel)
```

**Never inside a release.** A release must have a controlled blocking duration and a sink write has none; a sink that fails would become a cleanup
failure of a resource that was destroyed perfectly well. Collect a bounded lifecycle entry in the release, appended before anything in it can fail,
and emit it after the scope has unwound. The evidence then shows every release that was attempted, and a failed lifecycle log never skips a
destruction. The demonstration's release appends its record, closes the slot and only then runs the injected outcome, so an injected failure cannot
leave the slot open; the first two steps are bounded and write to no sink.

### The reporting boundary

A boundary that turns a resource failure into a diagnostic follows the worker example of [the logging contract](logging.md#usage), with one
difference: that worker is terminal and swallows what it reported, while a boundary with a caller must hand the structured outcome on.
`Hetoimasia.Runtime.Reporting` implements these rules once as `reportTerminalFailure` ([Recovery and terminal
reports](logging.md#recovery-and-terminal-reports)):

- Classify anything thrown as asynchronous as cancellation and let it escape unreported.
- Report an ordinary failure (of a resource, of a release, or of the work) exactly once, with the evidence `cleanupFailuresInContext` reads out of it
  and not a rendered message.
- **A resource failure and a diagnostic failure are different things.** When the sink of a lifecycle record failed, there is no second sink to say so
  through: release everything, then propagate with no reporting attempt at all. An exception's type cannot tell which it was, so mark the emission
  (`markDiagnostic`, which annotates with `DiagnosticFailure`) and check the mark. The mark rides on the exception's context through the scope's
  preserving rethrows.
- Make the one attempt guarded, and never a second one. A synchronous failure from it is discarded in favour of the original, and a cancellation
  arriving during it escapes as itself.
- **Rethrow preservingly, the cancellation included.** `rethrowIO` on the value `tryWithContext` returned keeps the exception's type, value and
  retained evidence. Guard the attempt with `tryWithContext` too and rethrow the cancellation it hands back: a plain `throwIO` gives it a fresh
  context, and the annotation and cleanup evidence it was carrying are lost.
- Never report successful completion for an action that threw or was interrupted.

`reportTerminalFailure` lets a cancellation, a marked diagnostic failure and a failure already given its terminal report propagate with no attempt.
For anything else it makes one guarded `Error` attempt carrying the cleanup evidence, the failure's origin, and the fields the caller supplies, which
are read inside that attempt. The demonstration's report is `Resource smoke abandoned`, with the released names from its ledger in the field
`released`; the whole run and its report log under the breadcrumb `resource-smoke`.

The reporter is injected so that a run has exactly one terminal report on either path. `resourceSmoke` uses `reportTerminalFailure`;
`managedResourceSmoke`, which the console runs inside a [logging lifetime](logging.md#logging-lifetime), uses `reportTerminalFailureWith` with the
lifetime's `recordReport`, so a report that failed reaches the lifetime owner while the original failure still propagates. Neither wraps the run in a
second reporter.

If the sink fails while a lifecycle record is written, everything is released first and the marked exception then propagates with nothing further
written: the caller learns that the sink failed by receiving the sink's own exception.

### The application runner

`Hetoimasia.Runtime.Application` has three entry points. Each takes, in order: the function that enters the logging lifetime,
`∀ r. (LoggingLifetime → IO r) → IO r`, the application's name, the dependencies, the quiescence action (not for the first), the startup callback and
the action, and answers the action's result.

| Runner | Dependencies | Quiescence |
|---|---|---|
| `runScopedApplication` | a `Scoped` value, in dependency order | none: exactly the next runner with `\_ → pure ()`, which adds no observable step |
| `runScopedApplicationWithQuiescence` | a `Scoped` value | an `STM` action over the dependencies ([quiescence](#quiescence)) |
| `runManagedApplication` | a [managed dependency lifetime](#managed-dependency-lifetimes); the runner above is exactly this one over `withScoped dependencies` | the same |

Both `Scoped` entry points keep their signatures, order and failure behaviour. All three record the application's call site in the terminal report.
`Hetoimasia.Runtime.runApplication`, the thin runner over a supplied logger, is separate and likewise unchanged. The runner adds no mechanics of its
own: supervision is [supervision.md](supervision.md)'s, worker ownership and the drain are [workers.md](workers.md)'s, the finalization matrix is the
[logging lifetime](logging.md#logging-lifetime)'s, the report is the [reporting adapter](logging.md#recovery-and-terminal-reports)'s, and every
release follows this document's failure table and mask discipline.

**The lifecycle order**, on every run:

1. The caller parses the configuration and constructs the logger before it calls the runner. A failure there propagates as its own typed failure with
   no record promised: no managed logger exists yet.
2. The runner enters the logging lifetime through its first argument; for the console, `withHandleLoggingLifetime configuration stderr`.
3. The dependencies are constructed inside it, by `withScoped` in the order the value allocates them, or by the managed lifetime. A required component
   propagates its failure after cleanup of what it acquired; an optional one built with [`allocComponent`](#component-construction) binds
   `Unavailable` only after its rollback. A construction failure disposes what was acquired without entering the worker group.
4. A supervised worker group is entered inside those scopes, with `withSupervision`, and the quiescence guard is installed immediately inside it,
   before the first `checkRuntime`.
5. The startup callback runs on the calling thread with the dependencies and the `RuntimeControl`. It may start and acknowledge workers with
   `startSupervised`, and it returns the application's services value.
6. `checkRuntime` runs before that value is handed over.
7. The action runs on the calling thread with the services value and the control; `checkRuntime` runs again before its result is accepted.
8. The quiescence action runs once, with the dependencies still live.
9. Supervision closes: registration closes, every live worker is asked to stop (a failed or cancelled request does not skip the rest), and every
   worker is drained with its dependencies live. Every outcome not yet handled is settled, a failure that arrived while closing included, and a
   latched failure is rethrown.
10. The dependency scope unwinds: dependents before their dependencies, a composite in its declared internal order. A managed lifetime's release, with
    any component-owned drain work, runs here.
11. A failed run gets one managed terminal report, while the logger is live.
12. The logging lifetime makes its one permitted final flush.
13. The runner returns the action's result, or rethrows.

Steps 9 onwards happen on every exit path: construction failure (from step 10), startup failure, action failure, a supervisor-detected failure, and
owner cancellation, which skips steps 11 and 12. Step 8 happens on every exit after the guard is installed and never after a construction failure.

#### Managed dependency lifetimes

`runManagedApplication` takes the dependencies as a lifetime of shape `∀ r. (dependencies → IO r) → IO r`. It occupies steps 3 and 10: its consumer is
everything from step 4 through step 9, so a component can enclose every borrower of its resources in a protected IO boundary of its own. Work the
lifetime places in its release runs after supervision has drained every worker and before any parent dependency the lifetime built on is released,
with the logger still live and the terminal report and flush still to come. Every other step keeps its order, thread and labels,
`application quiescence` and the single report included. The runner adds no shutdown callback list, no second supervisor and no resource registry.

The GLFW package's protected window host, `withProtectedWindowHost`, is one: its release retires a window's graphics dependents on the main thread,
after the worker drain and before its windows, its session and its parents unwind ([the protected host lifetime](glfw.md#the-protected-host-lifetime),
with what it retains when it cannot finish). `runWindowApplication` uses one for the host's wake-degradation report; `allocWindowHost` is an ordinary
`Scoped` dependency and accepts no attachment.

**The lifetime is trusted code;** the runner does not police arbitrary `IO`. Its contract, which `withScoped` honours, is that of the
[`allocComponent` continuation](#the-protected-handoff-and-the-once-only-consumer):

- Once construction succeeds, it invokes its consumer exactly once, subject to cancellation before entry, synchronously on the calling thread, with
  every dependency it built live.
- When construction fails, it invokes the consumer zero times: the runner enters no supervision and runs no quiescence, and the failure is reported
  once and flushed like any construction failure.
- It never forks, retains, retries or later re-enters the consumer, and never turns the consumer's failure into success.
- It owns acquisition, rollback and protected release under [the failure table](#the-failure-table) and [mask discipline](#mask-discipline). A
  consumer failure or cancellation stays primary with every release failure retained beside it; a release failure after a successful consumer fails
  the run, which is then reported and flushed. A cancellation requested while a release runs stays pending as the mask discipline describes, then
  propagates with the evidence of every release that ran, with no report and no flush.

#### Quiescence

A dependency may be a service the workers wait on, such as a component whose command port is executed by the calling thread's event loop. Once the
action returns nothing executes those commands, so a worker still awaiting a reply could not finish stopping, and step 9's drain would wait on it
while the port closed only in step 10. The quiescence action is the application's transaction over its dependencies that closes admission and settles
pending requests, so a waiting worker observes a refusal and can exit, as a [supervised inbox](messaging.md#supervised-inbox-services) does for its
own work.

The worked example is the [window host](glfw.md#the-window-host-and-owner-loop): `quiesceWindowHost`, which `runWindowApplication` installs, closes
the command port's admission and settles every queued command as `NotExecuted` in one transaction, destroying no window and pumping no event. A worker
waiting on a command's ticket observes `NotExecuted` before supervision asks it to stop, and is drained with the host's windows still live.

**When it runs.** Exactly once, whenever the supervised region exits: a startup callback failure, a checkpoint failure (the one before startup
included, although at present it cannot throw), an action failure, action cancellation, and a successful return. It does not run when dependency
construction fails.

**What it precedes.** It runs with the dependencies live and before supervision begins its boundary close: registration closure, the stop requests to
remaining workers, and the boundary drain. That is the whole guarantee. It does not precede:

- **A fatal-latch stop.** Settling a fatal worker outcome latches it and asks every pending worker to stop in the same transaction, before
  `checkRuntime` or `awaitSupervised` rethrows it and the guard runs.
- **A startup-local drain.** When `startSupervised` fails or is cancelled while preparing or waiting for a worker's startup, that worker is cancelled
  and drained before the failure reaches the guard.

**A worker finalizer therefore cannot depend on a calling-thread command after quiescence,** and in those two cases not on one issued before it
either.

**What the action may do.** It receives the dependencies and nothing else, and is finite, non-retrying component bookkeeping: it destroys nothing,
waits for no worker, executes no queued work, pumps no native event, flushes no log and invokes no application callback. It runs as a release, under
`uninterruptibleMask_` with [a release's controlled blocking duration](#mask-discipline). **A transaction that retries blocks the calling thread with
the drain never reached.** That is a defect in the action; the runtime does not try to make arbitrary STM non-retrying.

**When it fails.** It is entered with `withResourceLabelled` under the label `application quiescence`, so the [failure table](#the-failure-table)
applies:

- If startup, the action, a checkpoint or cancellation already failed the run, that failure propagates with its type, value and context, and the
  quiescence failure is retained beside it as `application quiescence` cleanup evidence.
- If the work succeeded, its result is discarded and the quiescence failure becomes primary, retained under the same label. Supervision then closes as
  for any failing body (stop requests, cancellation requests and the protected drain), and the dependencies unwind before the run is reported and
  flushed as a failure.

**What does not change.** After quiescence, supervision still performs its stop, drain, settlement and fatal delivery; dependents still unwind first;
the report and flush rules, their suppression included, stay; owner cancellation still propagates as itself with no report and no flush; and a worker
that cannot stop still keeps the protected wait, never detached and never outliving its dependencies.

**The application owns its types.** The runner is polymorphic over the dependencies and the services value, names no field of either, and passes each
callback only what it was given. The services value is an immutable snapshot assembled once by startup; nothing mutates or re-publishes it, and there
is no global availability registry. A component that degrades after startup says so through its own handle, under its own documented state ownership.

**The calling thread.** Construction, startup, the action and quiescence all run on the thread that called the runner, which keeps the process main
thread for the windowing owner. The action is never forked to race a monitor and no arbitrary `IO` is interrupted: a worker failure reaches the
application at a checkpoint or inside `awaitSupervised` ([supervision.md](supervision.md#checkpoints-and-supervised-waits)).

**A composition.** The application declares its own types and builds them from the handles its components expose, under [the component
convention](#the-component-convention):

```haskell
data Tools    = Tools    { toolsStore ∷ Store, toolsPreview ∷ Outcome Preview }
data Services = Services { servicesStore ∷ Store, servicesPreview ∷ Maybe Preview
                         , servicesIndexer ∷ SupervisedWorker () }

main ∷ IO ()
main = exitOnFailure $ do
  configuration ← resolveLogFilter variables readVariable defaultLogFilter
    >>= either (die . Text.unpack) pure
  runScopedApplication (withHandleLoggingLifetime configuration stderr) "example"
    tools startup action
  where
    tools = do
      store ← storeScope storeConfig                 -- required
      preview ← previewScope store Optional          -- allocComponent: data, not a catch
      pure (Tools store preview)

    startup (Tools store preview) control = do
      indexer ← startSupervised control indexerPolicy (indexerWorker store) >>= started
      pure (Services store (availableValue preview) indexer)

    action services control = loop
      where
        loop = do
          checkRuntime control
          request ← awaitSupervised control (nextRequest (servicesStore services))
          ...
```

`packages/runtime/test/Test/Runtime/Composition.hs` runs two unrelated applications through the same runner.

**Outcomes.**

| What happened | What the runner does |
|---|---|
| The action returned, nothing fatal was settled, every disposal succeeded, the flush succeeded | Returns the action's result |
| Construction, startup, or the action failed synchronously | Drains, disposes, reports once, flushes, and rethrows the failure with its type, value, and context |
| A supervised failure was latched, even one the action caught and ignored or one that arrived while closing | The same: a latched failure cannot become a successful run |
| The action succeeded and a component's disposal failed, including a managed lifetime's release | The same, with the cleanup failure primary and retained; the report carries `cleanup.failures` and `cleanup.labels` |
| The action succeeded and quiescence failed | The same: the result is discarded, the quiescence failure is primary and retained under `application quiescence`, and supervision closes as for a failing body |
| Quiescence failed while another failure or cancellation was already propagating | That failure or cancellation propagates unchanged under its own row, with the quiescence failure retained under `application quiescence` |
| The run succeeded and the final flush failed | The flush's failure propagates, with no report attempted and no retry |
| A managed report already failed on this lifetime, such as an optional worker's warning | No terminal report and no flush; the failure propagates with the failed attempts attached |
| The report's own write failed synchronously | The failure being reported propagates, with its evidence; the attempt is recorded on the lifetime, so no flush follows |
| Owner cancellation | Drains, disposes, and propagates the cancellation as itself, with no report and no flush |

The one report is `Error` `Application failed` under the `runtime` component, with an `application` field naming the run and the fields the adapter
derives: the primary failure's reason and origin, and every retained cleanup failure, component disposal failures included. A failure already reported
by a terminal boundary inside the action, or raised by a marked diagnostic, is not reported again. A filter may still drop the record, and a sink may
still refuse it.

**Exit mapping belongs to the executable.** The runtime never exits the host process. `Hetoimasia.Console.Exit.exitOnFailure`, in the root package's
private `console` library, maps what propagates: a failure exits 1 after one best-effort line on stderr, a cancellation exits 130 with nothing
written, and an explicit `ExitCode` passes through unchanged.

**What the runner does not own.** It defines no classifier, observation cursor, fatal latch, closing protocol or logging finalization rule; no worker
restart, deadline, detach or process termination; no environment record, service locator, application-wide monad or runtime-declared services record.

**The runner's state.** It holds no mutable state of its own, and nothing is global, shared between invocations, or reset:

| State | Owner | Readers and writers | Thread | Lifetime | Reset or disposal |
|---|---|---|---|---|---|
| The dependencies value | The application; its releases belong to the runner's `withScoped`, or to the managed lifetime | Built by construction; read by startup and by quiescence | The calling thread | From construction until the dependency scope unwinds, after workers drain | Released once, in reverse allocation order with each composite's declared order; never reset |
| The services value | The application | Written once, by startup's return; read by the action | The calling thread | From startup's return until the action returns or throws | Immutable; nothing re-publishes it and nothing disposes it |
| Worker, supervision, and latch state | The one `withSupervision` invocation | As [supervision.md](supervision.md#state) records | As recorded there | One invocation | As recorded there |
| Recorded reporting outcomes | The logging lifetime the runner entered | As [logging.md](logging.md#logging-lifetime) records; the runner reads them once before its report | As recorded there | One lifetime | As recorded there |

### Shutdown order

The order is the one [the logging contract](logging.md#ownership-and-failures) establishes:

1. Stop and join the producers, so nothing is still emitting.
2. Finish subsystem cleanup, which may itself emit diagnostics. A scope unwinds here, and the lifecycle records collected during the unwind are
   emitted after it.
3. Make the terminal report, once, through the boundary chosen to own it.
4. Make the final flush.
5. Close any handle the application owns.

Steps 1 to 3 happen inside the callback of a [logging lifetime](logging.md#logging-lifetime), and step 4 is that lifetime's own phase: it starts only
once the callback has returned or thrown, and so once every `withScoped` inside it has finished unwinding. **The flush never runs inside a release**,
where its unbounded blocking would break the release contract, and never before the cleanup whose records it carries. A lifetime is never entered from
a release callback.

The three application runners perform steps 1 to 4 in this order: quiescence and supervision closing are step 1, the dependency scope's unwind or the
managed lifetime's release is step 2, the one report is step 3, and the logging lifetime makes step 4. The console's sink borrows the process's
`stderr`, which it never closes and never rebuffers, so its step 5 is empty. An application that opened its own log file closes it after the lifetime
has returned, never before.

### What the demonstration owns

Two resources through the facade, and no file, thread or service. The workspace is a plain `allocResource`; the channel is an `allocComposite` of a
buffer and the backing store it is bound to, released in that declared order, because what holds the reference goes before what it refers to. The
enclosing scope releases the workspace, which it allocated first, last.

Cleanup failures from the composite carry its own part labels; the workspace's carry `withResource`'s default label, because **`allocResource` takes
no label**. Nesting a `withResourceLabelled` by hand is the way to name one today.

## Caller patterns that discard evidence

Recognizing an exception by type and keeping its attached context are separate properties. Two ordinary-looking patterns keep the former and throw
away the latter, and no scope can recover what its caller has discarded.

**A bare typed `try`.** `try @IOException` hands back the concrete exception value with no context, so `cleanupFailures` on it reports nothing.

```haskell
-- Loses the evidence:
outcome ← try @ErrorCall scope

-- Keeps it: a context-aware typed catch.
outcome ← tryWithContext @ErrorCall scope
case outcome of
  Left (ExceptionWithContext context (ErrorCall message)) →
    report message (cleanupFailuresInContext context)
  Right result → use result
```

`try @SomeException` keeps the context, reachable through `someExceptionContext`, so `cleanupFailures` works on its result directly.

**A `try` followed by a plain `throwIO`.** `throwIO` starts a fresh context, and the evidence is gone. An ordinary `catch` handler that does the same
leaves the original only nested inside a `WhileHandling` annotation; `cleanupFailures` does search there, but do not rely on incidental handler
nesting.

```haskell
-- Loses the evidence:
Left failure ← try @SomeException scope
throwIO failure

-- Keeps it: rethrow with the exception's own context.
Left failure ← try @SomeException scope
rethrowIO (ExceptionWithContext (someExceptionContext failure) failure)

-- Or do not take it apart at all:
scope `catchNoPropagate` \caught → case caught of
  ExceptionWithContext context (_ ∷ SomeException) → do
    note (cleanupFailuresInContext context)
    rethrowIO caught
```

Inside the scope module every rethrow uses a preserving path, so an annotation attached below a scope is directly reachable above it. See GHC's
[`rethrowIO`](https://hackage.haskell.org/package/base-4.21.0.0/docs/Control-Exception.html#v:rethrowIO) and
[`catchNoPropagate`](https://hackage.haskell.org/package/base-4.21.0.0/docs/Control-Exception.html#v:catchNoPropagate).

## Verification

| Examples | Suite and selection |
|---|---|
| Everything this document says of the foundation | `cabal test hetoimasia-foundation:foundation-tests --test-show-details=direct --test-options='--match Resources'` (floor group `test.foundation`) |
| Module visibility alone | the same suite with `--test-options='--match "Resource module visibility"'` |
| [The application runner](#the-application-runner); managed lifetimes alone | `hetoimasia-runtime:runtime-tests` with `--match 'Application lifecycle'`; `--match 'Managed lifetime'` (floor group `test.runtime`, which also runs the resource smoke) |
| `--resource-smoke` as a child process, and the exit mapping | the root suite's `Console startup` and `Exit mapping` groups in `test/Test/Engine/Console/Spec.hs` (floor group `test.engine`) |

See [validation.md](validation.md) for the groups. What decides whether a result counts:

- **Opacity and visibility** (`Opacity.hs`, `Visibility.hs`) compile small clients with the compiler on `PATH` against the package database this build
  produced, exposing only `base`, `text` and `hetoimasia-foundation`. A rejected client must fail for its own named reason: a missing package, a
  module that could not be found, an absent compiler or an unrelated error does not count as the guarantee holding. The accepted clients are also
  linked and run, but for the visibility client, which only has to compile.
- **Inspection cost** (`Cost.hs`) holds `cleanupFailures` and `cleanupFailuresInContext` each to an allocation budget, 128 MiB for twenty nested
  scopes and 512 MiB for forty, measured with `GHC.Stats` across garbage collections with the fixture built before the interval opens. Each reader
  must also return every failure, in the order observed, which is checked outside the interval. The two depths separate a changed growth rate from a
  constant factor. The suite is built with `-with-rtsopts=-T`; missing statistics fail the example, and an inspection that overruns a much larger
  bound is abandoned and named.
- Concurrency examples are coordinated with `MVar`s, STM, gates and `threadStatus`, never with sleeps.
