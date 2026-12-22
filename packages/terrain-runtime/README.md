# hetoimasia-terrain-runtime

The scoped, transactional terrain service (TRA-4 of epic #636). It executes the
pure residency model of [`hetoimasia-terrain`](../terrain/README.md#residency-and-admission)
against real owned data: one dedicated owner thread, bounded asynchronous loading
and eviction, atomic whole-cell removal and conditional corner narrowing, each written to the arena's private file and
then committed together with its successful settlement, discovery of what edits reveal,
immutable borrowed snapshots, reload of evicted regions from the arena's store, and an
orderly close.

It depends on `hetoimasia-terrain`, `hetoimasia-foundation` and
`hetoimasia-runtime`. It has no Lua, GLFW, graphics or game dependency. Its one native
dependency is the storage backend's small C shim (see
[the storage backend](#the-storage-backend-tra-21)), through which the service writes and
reads every arena. It has no global registry and no universal environment: everything it borrows is
injected through `Ports` (the parent session's admission, a supervision
capability, a logger and a diagnostics seam). The Lua request endpoint is TRA-5;
this package supplies a Lua-independent settlement seam it can attach to.

Every removal and narrowing the service acknowledges is in the arena's store, written to its private file
before the success is settled; nothing of it is kept in RAM. The store's pure model is
[the temporary store](#the-temporary-store-tra-20) and its writer is
[the storage backend](#the-storage-backend-tra-21).

## Using it

```haskell
withWorkerGroup $ \group →
  withTerrainService defaultConfig (Ports alwaysAdmitting (standaloneSupervisor group) logger noProbe (storagePort group storage directory)) $ \svc → do
    Right client ← registerClient svc
    Right opened ← openArena svc client "main" definition   -- a SourceSpec
    Right lease  ← await svc opened                          -- the creator's owner lease
    Right read   ← cellAt svc lease tile
    Right answer ← await svc read                            -- air, or a material and corner mask, with revision
    Right edit   ← removeAt svc lease tile Nothing
    Right done   ← await svc edit                            -- RemoveAnswer: changed flag, committed revision
    Right narrow ← narrowAt svc lease tile observed mask Nothing  -- clear corners of the observed solid; the answer is a RemoveAnswer
```

The arenas' private files go in `directory`, on a filesystem `storage` qualifies
(`mkStorageConfig`; `filesystemOf` names the one a directory is on, and qualifies nothing). Each
arena reserves its allowance: the service's own (`configStore`, 1 GiB by default), or one its open names
(`openArenaOptions`, `openArenaWithOptions` with `OpenOptions`), validated by the same store rules beside `configStore`'s other figures
(at least 64 MiB, a whole number of MiB, within the configured offset limit) and refused before admission (`RefusedInvalid`) when it can
never be granted. The storage
workers need the threaded runtime. There is no default directory.

An application supplies `supervisedOwner runtimeControl` (module
`Hetoimasia.Terrain.Runtime.Supervised`) in place of `standaloneSupervisor`, so the
owner is a required service of its supervised group. The control stays on the
application thread: the owner worker captures the service and nothing else.

Admission never blocks. A request is admitted and returns a handle, or it is refused
with a reason (`Refused`): `RefusedBusy` (temporary pressure: a bank or slot is
full, four arenas, 64 leases or eight views are in use), `RefusedAuthority` (forged, foreign, released or wrong-service authority),
`RefusedInvalid` (a request that can never succeed), `RefusedExhausted` (an
identity would wrap) or `RefusedClosed` (the service or its parent session is
closed). A refusal creates no request, no work and no reservation. An outcome
already known at admission (a duplicate name, a closed arena, an invalid
definition) is admitted as a request that is settled at once.

## The settlement seam

`Hetoimasia.Terrain.Runtime.Settlement` is the narrow, Lua-independent seam TRA-5
attaches its request endpoint to. A host supplies an `Endpoint` per request:

| Operation | Meaning | When the service calls it |
| --- | --- | --- |
| `endpointReady` | Work is staged and could be committed | In the transaction that publishes the staged work |
| `endpointEligible` | The host's grant to commit | Read in the arbitration, on every attempt |
| `endpointSettle` | The terminal outcome | Inside the one transaction that decides the race |

These are distinct: a provider-ready notification is not an eligibility grant, and
neither is a settlement. There is **one** winner. The success settlement is
delivered in the same transaction that applies the content change and advances the
revision, and that same transaction is the only place cancellation, the parent
session's admission and the arena's closure are decided against it. Do not run an
ordinary IO completion after a commit and call that atomic. What does not depend on the
race is prepared before it, outside every transaction, so the commit's transaction does not grow
with a definition or an answer: the owner interns an open's materials into its palette before it
stages the open, and, for a host that prepares a staged answer's settlement (`endpointPrepare`, a
pure function of the answer and of what the host fixed at admission, never of state that can
change before the commit), evaluates it before staging the answer, so the arbitration runs the
prepared transaction in place of `endpointSettle`. A callback that throws
is a provider defect: the transaction is abandoned with nothing committed, the
request ends without a second call into the host, and the defect reaches
supervision (the owner ends).

An open may name its arena's allowance: `openArenaWithOptions` takes `OpenOptions`, and `openArenaWith` is it with
`defaultOpenOptions`, the service's own allowance. The allowance feeds the arena's reservation and its first store, as the service's own
does; nothing else of an open changes.

### Read-only reads for a host's composition and precheck, and two transactional forms

Three queries are transactions and one is a pure read; none writes anything or changes any behaviour of the service. They were added for
TRA-5 (#641) at the manager's authorization under the owner's 2026-11-09 decision, and the owner's later decision for `inspectConfig`.

* `stagedEditEffect service request` answers what the edit the request has **staged** will do at its commit, by the one function the commit
  itself decides by (`editEffect`, applied to the arena as it is now): `StagedAdvances` (a removal of a cell, a narrowing that wins, or a
  replacement that changes a cell, whether the detour test certifies it or it [seals](#conditional-replacement): the arena's revision
  advances by one), `StagedUnchanged` (a removal of air, or a
  replacement asking for what its cells hold, which commits as unchanged at the revision it finds),
  `StagedStale` (the commit settles a failure that carries no revision: `stale_view` for a narrowing whose observed cell is not the cell now
  or a replacement whose observed cells are not the cells now, or an edit whose revision precondition the arena has moved past,
  and `IdentityConflict` for an operation identity held for another
  request; to a host's eligibility they are one answer, since there is no revision to withhold it for), `StagedReplay` (a receipted request
  answered by a retained receipt: it advances nothing), and `Nothing` for any request that has staged no edit (a read, an open or an
  attach, one not yet staged, a replacement whose cells are being compared again after a store publication other than a step of its own build, one settled, or another service's). `stagedRemovalChanges` is its coarse view: `Just True` for
  `StagedAdvances`, `Just False` for the others. A host's eligibility callback uses it to decide, before the commit, whether an edit needs
  a revision the host cannot publish, so that an edit that settles at the revision it finds, a failure included, is not withheld for one.
* `serviceAdmitting service` answers whether the service is running and its parent session open. A host asks it where a permanent
  refusal is decided, before it reserves anything of its own. It is a precheck only: every admission asks the same question again,
  atomically with its own effect (`RefusedClosed`), so a service that closes between the host's check and the hand-off still refuses it
  and leaves nothing behind. `Closure` examples cover running, the session's end, closing and closed, and the closure between check and
  admission.
* `replacementRefusalSTM service lease operation request` (`Settlement`) answers the refusal `replaceWith` would give this
  replacement now, or `Nothing` for one it would admit, whatever it would then settle as. It is admission's own decision in admission's
  order (the receipt table; for a free identity the request's validity, its obligations and a free slot; the precondition and the
  arena's state; then the edit's cell limit, extent and capacity), with nothing written: no identity, slot, request or reservation. A
  host asks it where it must tell a permanent refusal from pressure of its own, and the submission decides again.
* `inspectConfig service` answers the `Config` the service was built with: a pure read of its own immutable field, no transaction, no state. A
  host that composes over a service asks it, instead of being handed a configuration that might differ from the one the service enforces
  (the Lua adapter reads every limit it applies from it, and refuses a service configured above the caps Lua is promised). A terrain-runtime
  example reports the limits a service was built with whatever configuration a caller holds.
* `retireSTM service request` and `releaseArenaLeaseSTM service lease` are `retire` and `releaseLease` as transactions (`Settlement`): the same functions, writing the same
  state, for a host that gives a result or a lease back from inside a transaction of its own. The Lua host gives a request's credit back in the
  transaction that takes the result or accounts its work, on whichever thread does, so it retires the result in that transaction instead of
  queueing it for a later call; a `terrain-runtime` example shows both forms.

## Function arenas

`openGeneratedArena` (with `openGeneratedArenaOptions`, and `openGeneratedArenaWith` and `openGeneratedArenaWithOptions` in the
settlement seam; `openGeneratedArenaCorners` and `openGeneratedArenaWithCorners` also say whether its edits may name
[exact corner contents](#exact-corner-contents-in-a-function-arena)) opens a named arena over a `GeneratorSpec m` of
[the kernel's function source](../terrain/README.md#function-source), with everything `openArena` has: admission, the name, the caps,
the allowance, the store's file and every refusal. It checks, in order, the first failure deciding:

1. before admission, with no function of the game: the options' allowance, and a chunk figure (`limitChunkBytes`) below
   `maxPackedChunkBytes` (`RefusedInvalid`);
2. on the caller's thread, the specification, in `withGenerated`'s own order, then its definition bytes against `configSourceLimits`
   (`definitionHeaderBytes` once and, per declared material, `materialRecordBytes` and its identifier's UTF-8 bytes);
3. at admission: closure, identity exhaustion, then a refused, throwing or oversized specification settled at once before the name is
   looked at; a valid one meets the client, the name's form, a name in use and the caps.

The open settles with the creator's owner lease and calls neither of the game's functions. The arena compiles nothing, charges the
compile account nothing, and holds its source until its retirement completes.

**Where the game runs.** The chunk function runs only on the service's generation workers (`configGenerationWorkers`, 2 by default, at
least one), each packing one chunk at a time and forcing the whole of `packChunk`'s result before it reports. The sky-level function runs
there for a chunk's columns, and on the caller's thread for a read's own column (a knowledge read's own and the four beside it), once each, before the admitting transaction and only when
the answer can depend on it (a cell inside the stated levels, a column range that meets them), and only for a read admission would
take. Admission first decides the read with no level asked, in one transaction: it refuses it or settles it there, or, for a read it
would take, writes nothing; the level is then asked and the read submitted again, every check made anew (a refusal that only the
chunks the level asks for decide is made there). A read whose answer can depend on the level is never a request without it; a
column read that returns no run, starts below the lowest level and reaches into the stated levels settles `TooManyRuns` at
admission and loads nothing. That call is the caller's: no request exists while it runs, and nothing waits for it. A worker also
works out a held chunk's pockets for the arena's reveal chain or for the request in hand (the kernel's `groundChunk`, which calls the sky-level function and never
the chunk function), whole before it reports; a worker packs one chunk or analyses one at a time, taking the oldest of either, and an
analysis whose sky-level function throws ends with the failure a throwing chunk has, its text logged. Nothing of the game runs on the
owner or inside a transaction.

**Loads.** The service tells the model, for each region a read asks for, whether it asks for that region's chunk, as the kernel's read
does (`askedChunks`). A dispatched job that loads a chunk gets it from a generation call, and there is at most one call for a chunk at a
time: every job that loads the chunk takes that call's result, the chunk or the failure. A chunk that has arrived stays shareable until a
completion publishes it (the arena then holds it) or every job that took it has ended without publishing it (it is discarded). A load
asks the source only for the cells of its coverage that are not already resident and keeps resident cells as they are
(`materializeReusing`; `materializeReusingOrdinary` in an ordinary arena), so it never needs a chunk its own demand did not ask for. Its completion
reports `packedChunkBytes`. In an ordinary arena a load that reads or keeps exact corner contents fails whole before any detail of them is built and
publishes nothing, for its reservation covers ordinary cells only; in one that [may hold them](#exact-corner-contents-in-a-function-arena) it is reserved for them. A region
taken whole drops its detail and its chunk; a chunk taken alone (`admissionChunkVictims`) drops the chunk and keeps the region's detail.
A chunk needed again is generated again; nothing of a chunk is written to disk.

**Reads.** `cellAt` and `columnAt` answer what the kernel's reads answer over the arena's held chunks, with the same answer types, caps
and refusals as over a recipe. A read needs no chunk below the lowest level, at or above the highest or at or above its column's sky
level, and is evaluated once every chunk it named is held.

**Surface reads.** `surfaceAt` answers what the kernel's `highestOccupied` answers, with the answer type it has over a recipe. Its
column's sky level is asked as for any read's own column, and only when the stated lowest level is below the highest; over equal levels
neither function is called. It states its whole demand at admission: the demand of a column read of its column from the level under the
stated lowest, where the column has one, up to the level under its sky level (or under the highest, if lower). That demand is admitted
or refused at once, as that column read's would be: `RefusedInvalid` over the range limit, the regions a query may name or the extent,
`RefusedBusy` without room. Before the sky level is asked come a column outside the extent, a level under the lowest outside it, a
range limit below one with such a level, and the model's decision on that one tile, its step not kept: whatever refuses the tile
refuses every demand the level could give. An empty demand (no level under the lowest and a sky level at the lowest) takes its
command slot and its place in the arena's order, submits nothing to the model, whatever the caps, and settles with no cell unless a
solid was placed above its sky level (below). Once admitted the read asks for no more capacity. Before its walk the read looks at and
above its column's sky level, a read whose demand is empty too: there the ground is air, so a solid cell is a stored change, read from
the stored changes alone, under the read's own charge, asking the model for no region, chunk, job or room. Its first read finds the
column's last run; while that ends above the sky level, it reads at most a region's height of levels at a time from the top down,
each read stepping over a gap no run covers. The highest solid cell there is its answer, however high it was placed: the read gives up
its demand in one transaction and holds none, and the configured extent has no part in it. With none there the walk goes on. The owner walks the column from the top down, one region's levels a step, each once that
region's part of the demand is resident, and stops at the first solid cell without waiting for the regions below. It then gives up the
rest of its demand in one transaction, admitted again for its answer's tile alone; the jobs no interest needs end as any such job does,
a dispatched one when its call ends. A walk that finds no cell answers the named material under the lowest, or no cell where the column
has no such level, with the demand it holds. A walk that finds no solid cell down to the level under the stated lowest reads on down:
below that level only a stored change can differ from the named material, so each further step reads the stored changes alone, under
the read's own charge, asking the model for no region, chunk, job or room, and a run of removed cells is crossed in one step. It
answers the highest solid cell the stored changes leave there, or no cell where they leave none down to the lowest supported level;
with an answer below its demand it gives up that demand in one transaction and holds none. Until it stops the read fails exactly when
the model names it among a failed job's owners. A commit that supersedes the read starts it over: it is admitted again with the whole
demand of its first admission and walks again from the top, never answering from the tile an earlier walk found.

**Knowledge reads.** `knowledgeAt` answers one evaluation of the kernel's `queryCell` at one committed version, with the answer type it
has over a recipe and the revisions it was read at. Its sky levels are those of its tile's column and of the four beside it, each where
it lies in the supported coordinates. They are asked as a cell read's one is: on the caller's thread, each once, after the refusals
that need no function, only for a read admission would take, and only when the tile, the cell above it or the cell below it lies
between the stated levels. The first that throws or answers outside the stated levels settles the read `Generator (ColumnSkyFailed column)`, naming its
column.

The levels fix the read's whole demand, admitted or refused at once as a cell read's is and never changed after:

* the tile's region with the tile's cell, and its chunk where the untouched cell is read from it (`askedChunks`);
* for each cell across its six faces that is read from its chunk by its own column's level, that region's chunk alone, with no
  cell, whatever the tile is: a solid built in open sky looks across its faces, and the cell below it can be generated ground. It is
  still at most four regions and four chunks.

Demands of one region are one. A tile inside a chunk names one region and a tile at a chunk's corner four, so a service whose queries
may name fewer refuses that tile (`RefusedInvalid`). The extent bounds the tile only. What the read loads is explicit work, and reveals
as any load does. The read does not wait for the reveal chain: it answers what is known at its version. A chunk of the demand that
fails to load settles the read with that chunk's failure, `ChunkThrew` or `ChunkRefused`, naming it. An answer whose content or
knowledge revision has moved before it settles is read again with the demand it has.

**The request in hand (D-23 as amended).** A knowledge read that asks for a chunk, an [edit](#edits-of-a-function-arena) that
asked for its cells' chunks, one or two, and each part of a [regional copy](#a-copy-of-a-function-arena)'s knowledge that reads a chunk
are evaluated over analysed chunks, and at most one request of the service holds any. A read
takes the hand once its whole demand is in memory, a copy once every chunk of the part it is in is, an edit once it is the edit its arena would offer for the slot but for its ground
(every condition of that offer holds and every chunk it asked for is held), so in hand neither waits for a load. Requests that are ready wait for the hand
in one line: a request waiting there keeps its place, newly ready ones are appended in admission order, and a place is dropped when
its request stops being ready. Ready is one rule for both (`readyForHand`): the request needs the hand and its next step could run
by the preparation's own rule (not behind the slot or a growth, in a phase that prepares), judged with the hand's own decision set
aside, as if the hand were free and the request first in line. The owner's choice writes the line by it, the step that takes the
hand decides by it again, and the quiescence reading counts by it. One that waits takes no turn of the owner. In hand, a read's chunks are analysed one after another on
the generation workers, then its pinned read runs under the gates and the line every pinned read has, each step given the analysed
chunks and keeping none; an edit has its one or two chunks analysed, one after another, is then offered for the slot as any edit
is, and plans in the slot's transaction; a copy, whose build is already pinned, has its part's chunks analysed and goes on with them,
keeps those the next part reads too, and gives the hand up by the end of each region, to wait for it again at the back of the line. The hand ends in one step (`endReadHand`), which releases every analysed chunk: a read's at the staging of its answer,
its end for whatever reason (cancelled, failed, its arena or the service closed) or its admission again; an edit's when its plan's
transaction ends, published or not, and when it stops being the edit its arena would offer for any reason but a fresh staging
(settled, cancelled, its arena paused, closed or owing maintenance, its host no longer eligible). While the slot runs the edit's plan
and that plan still holds its planner, the hand outlives the edit's end: the planner holds the analysed chunks, so they stay counted
and no other request takes the hand until that transaction ends, cancelled or not. An edit staged again keeps the hand and its
analysed chunks, which depend on the chunks alone. Nothing that holds the slot waits for the hand. A request that asks for no
chunk takes no hand.

The request in hand holds at most four analysed chunks (an edit one or two, a copy its part's), one being made counted, apart from the chains' two: neither
waits for the other's. An analysis a worker has claimed when its request ends stays counted until the worker reports, its result is
dropped, and no other analysis for a request in hand starts before then. One place removes their records (`dropOrphanReadAnalyses`).
Their memory is a second reservation from the staging bank at construction, 16 MiB when the chunk figure is not zero: four analysed
chunks of at most 2,601,384 bytes, at
most about 383 KB of further face openings in each, about 3.42 MB to make one and one packed chunk of 18,008 bytes, about 15.4 MB. With both reservations
and the default retained allowance the default staging bank leaves the model 83,886,080 bytes, against a minimum of 67,086,480.
`inspectLimits` has the row "knowledge reads' analysed chunks", which counts an edit's and a copy's in hand as well, and `inspectInvariants` checks
the request in hand, the count, and that at most one is being made.

An analysis whose sky-level function throws settles the read `ChunkThrew` with that chunk, the text logged. The evaluation naming a
chunk the demand does not ask for is a defect of the service: the read settles `HostFailure` and the defect is recorded.

**Views.** `setViewDemand` is admitted as over a recipe, under the same shares, caps and refusals. A demanded region asks for its chunk
exactly when one of its levels lies between the stated lowest and highest; the caller never says which. Setting a demand calls neither
function. A job created for a view keeps no sky level: its load makes cells from the region's held chunk and the stated levels alone
(the kernel's `chunkGround`), so nothing of the game runs on the owner. A job it shares with a read keeps the read's checked sky level.
A view's region is failed exactly when the model's `viewFailed` lists it.

**A view's load failures (#982).** `setViewDemandTracked` is `setViewDemand` (the same transaction, admissions, refusals and
`DemandReceipt`) that also gives an opaque `ViewDemand` exactly when the model stores a nonempty description, pending regions
included, and a fresh one on every such replacement, identical input too. A description left empty by normalization and truncation
withdraws the demand and gives none; a refused replacement leaves the current demand, its handle and its failures as they were.
Its one refusal beyond `setViewDemand`'s is `RefusedExhausted`, for a description the model would store after the last handle
identity was issued; a withdrawal needs no identity.
`viewLoadFailuresSTM` reads, in one transaction and without consuming anything, calling the game or asking for work, the arena
incarnation the demand is over and, for each failed region, the content revision its load had and the original `Failure` the job
failed with: a generator's `ChunkThrew` or `ChunkRefused` with its reason and coordinates, a page read's `StorageFailed` with its
fault. Its regions are exactly the view's `viewFailed`; an empty map means no failure is recorded and claims nothing about
readiness. The owner records a failure in the transaction that applies the model's `JobFailedFor`, for exactly the views that report
names, with the job's arena, region and effective revision taken from the model before the report removes the job; a dropped
interest left pending, a cancellation's acknowledgement or a discarded result records nothing, and a later edit never relabels a
recorded fault. The first cause of each region is kept until the demand ends. A successful replacement through either setter,
`clearViewDemand`, `closeView`, the client's end, the arena's close (whenever the model retires it) and the service's close end the
handle and drop its failures in the same transaction; a handle read after that answers `RefusedAuthority`, or `RefusedClosed` once
the service is closed, and another service's handle is always `RefusedAuthority`. A value already read is a snapshot and grants no
authority over a later demand.

**Snapshots.** `withSnapshot` works as over a recipe: it gives the loaded detail of the regions it pins, with the same charges, and keeps
no chunk. A pinned region's chunk may still be taken alone as a victim; the snapshot answers every cell it answered, and the chunk is
generated again when a read or a load needs it.

**The reveal chain.** Any load reveals (D-13 of the [world generation split](../../docs/designs/world_generation_split_design.md)):
the owner works each function arena's reveal chain, which owes three kinds of work, each read from the arena's own state: the staging of
a held chunk not staged since it arrived (the store's `planChunk`); the staging of a chunk the store records as wanted (`queryWanted`,
read by a pinned query), from the held chunk if the arena holds it, whether or not it was staged before, and otherwise once the chain's
ask has loaded it, owed until the store no longer records the want; and the batches of an obligation queued in the store
(`planDiscovery`). A chunk that leaves memory before it was staged is owed nothing on that account; a want is the store's and stays
owed. Staging a chunk the store records already changes nothing, so a chunk fetched again reveals nothing in it (D-14).

The chain works one piece at a time, and each plan of it is one transaction of the session's slot, granted as discovery over a recipe
is: internal work of its arena, with the same fairness after explicit work and the same credits. A plan starts with no ground. One that
needs a chunk's ground it was not given ends with nothing planned; the chain asks for that chunk if the arena does not hold it, has it
analysed on a generation worker, and plans again with it. A batch that names a third chunk is planned again as one structural update
(`limitBatchUpdates` 1 in that plan's environment; no configured limit changes), since one inspection reads at most the chunk its
obligation belongs to and the one across the face. One that needs a third chunk even so is a defect, reported. A staging whose chunk
has left memory is dropped. Ground is outside a transaction's memory, and no figure or constant of the store changes.

**Analysed chunks.** A chunk's pockets are far larger than its packed bytes, so they are made on a generation worker for the piece of
chain work in hand and held only by that piece's record (D-23): the generator keeps no table of them, and the piece's end is their
only release. The chains hold at most two analysed chunks, one being made counted; a piece names at most two, so the count needs no
turn and no queue, and a piece that needs one while two are counted waits in hand for a report. An analysis a worker has claimed when
its piece ends is the worker's to let go of: it stays counted until the worker reports, and its result is dropped. One place
removes an analysed chunk's record (`dropOrphanAnalyses`), and only one no worker has claimed and no plan in the slot still holds;
the piece's end, an arena's end, the service's close and a worker's report or exit all go through it. Their memory, 8 MiB
each (`analysedChunkBytes`: what the analysis of the chunk with the most pockets keeps alive beside its packed chunk, at most
2,601,384 bytes, of which at most 2,656 are the sky levels of its columns and of those across its sides (#926), with what making it
takes beyond that), is reserved from the staging bank at construction when the chunk figure is not zero; no bank,
cap or limit moves. The request in hand has a count and a reservation of its own. `inspectLimits` has the row "analysed chunks", and `inspectInvariants` reads the piece's record and holds the count
to two. A plan's pages are evaluated before its transaction is admitted, so a run that has begun to write keeps no analysed ground.

**Asks.** The chain asks for a chunk with the model's `AskChunk` and releases it with `ReleaseChunkAsk`. Only the piece in hand holds
asks: from when a plan names a chunk, or it chooses a wanted chunk to stage, until the piece ends, at most three, so at most three chain
asks exist in the service (D-24). It makes them one at a time, each once the chunk before it is held. The model's own rules apply
(D-17): the ask is camera work, its victims are routed as a view's are, and one that does not fit is busy and changes nothing. An ask
the model drops (`reportChainDropped`), or whose job fails with the chain among the failed owners, ends the piece; its work stays owed.
`ReleaseChunkAsk` is on the service's one list of model events that may free room, so a view or request waiting for room is tried again
after the chain releases an ask.

**Waiting and trying again (D-24).** At most one piece of chain work, the staging of one chunk or one batch, is in hand in the
service. It takes its asks, then its analysed chunks, then the slot, and waits in hand only for what is in flight: a load, an
analysis, the slot's grant, its plan's transaction. A plan the store asks to be made again, or that waits for maintenance, is planned
again in hand, in either form the store reports it. Anything else ends the piece in one step: its asks and analysed chunks are
released, and its plan, if one runs, is cancelled at the owner's next step. Only its own publication completes it, and the store's
answer that a held chunk's staging has nothing to do (the chunk is staged; the store's version and the knowledge revision stay as
they were). When a piece ends, another arena with work ready goes before the same one again. Everything in flight (a load's
report, an analysis, a plan's result, a read of the wanted chunks) is applied in one place for its kind, which first checks it
against what started it (the piece and its attempt, or the store version and the place a read started from) and records nothing of
a result that is no longer current: not its page, its refusal, its pause or its pressure.

Each arena's chain tries its owed pieces in passes, in one order: the batch, the held chunks owed their staging, and the store's
wanted chunks in the store's order, read sixteen at a time. In a pass each piece is tried at most once. No record is kept per refused
piece: the pass keeps the store version it started at, and the oldest reader pin at its first plan a reader blocked. When the pass has
nothing left to try, a new one starts if the store's version or the oldest pin has moved; otherwise the chain rests until one does. A
chunk the piece in hand did not ask for starts the pass afresh when it arrives; one it asked for joins the current pass. What the
pass read of the wanted chunks counts only at the store version it was read at: when the version changes, the page in memory and a
read in flight are dropped, and the pass reads on after the last wanted chunk it tried. A commit that leaves the version as it was,
as a growth does, drops neither. So a failed
load or analysis, or a plan refused at a limit of the store, is tried again in a later pass, and not against unchanged state. A pause
and the storage service's pressure are gates, not refusals: a paused arena's chain does nothing, and its pass starts afresh when the
pause ends.

Room is waited for in one line. The first piece refused for room, by a busy ask or one dropped with no failure of its load, is the
head, and the line keeps nothing else. While there is a head, no other piece makes an ask that would load a chunk; a piece held back
is tried like any other of its pass. The line moves when the model, as it is, would admit the head's next ask (the held chunks at the
front of its asks, then the first not held; a dry run whose result is dropped): the head is tried before any other piece, whichever
arena's turn it is, and its try counts as its arena's turn. When that try ends every arena's pass starts afresh, and the piece is the
head again only if room refused it again. A head owed nothing any more, or whose arena pauses, closes or retires, leaves the line,
and every pass starts afresh then too. Starting afresh tries a piece the store refused once more: one more pass for each move of the
line. Every reading the owner makes to choose its work is a check, not a try: it takes no slot,
asks nothing and commits nothing, so against unchanged state the chain does nothing and the owner comes to rest with the work still
owed. A chain keeps the arena's held chunks owed their staging and one page of wanted chunks; nothing per wanted chunk.

A full edit file, a discovery limit and a paused arena stop its plans as they stop discovery over a recipe (D-19); nothing known is
forgotten, reads, views and loads go on, and the chain goes on when the condition ends. Closing or retiring the arena ends its chain
and its piece in hand: its asks go with its other demand (`RetireArena`), its analysed chunks are released, its plan is cancelled at the
owner's next step, and a claimed analysis ends as a claimed packing call does.

**Status.** Over a function arena `statusDiscovery` is `DiscoveryIdle` exactly when the chain owes nothing: no obligation is queued, no
chunk is recorded as wanted, and every held chunk is staged. With work owed it is `DiscoveryPaused` while the arena is paused and
`DiscoveryPending` otherwise. The knowledge revision is the store's: it advances exactly when hidden space becomes known. Air that
touches the sky was never hidden, so revealing it moves nothing; hidden air joined to it does.

### Exact corner contents in a function arena

A cell can hold a material and a fill of its own at each corner (`CornerExact`, see the kernel's
[exact corner contents](../terrain/README.md#exact-corner-contents)). Every native read of a function arena whose store takes them carries
such a cell whole: `cellAt`, `columnAt`, `surfaceAt`, `snapshotCell`, `regionTerrain`, `regionChanges` and `regionCell`. None answers one of
its materials in its place, runs join only where the whole cells are equal, and a cell whose material or fill alone changed moves no opening
and nothing that is known.

Two things are kept apart, and an arena takes such cells only with both:

* **The permission is the arena's**, its store's identity (`siExactCorners`), given by the open alone: `openGeneratedArenaCorners` for a
  direct caller and `openGeneratedArenaWithCorners` for a host take `AcceptExactCorners` or `RefuseExactCorners` beside the
  `OpenOptions`. Every other open refuses, and no open of a recipe can ask. It holds for the arena's incarnation and every lease on it;
  `exactCornersSTM svc lease` answers it for any live lease, with no request and no reservation.
* **The funding is the service's** (`configFundExactCorners`, off by default), fixed and checked when the service is built, and permits nothing by itself. An ordinary
  arena of a funded service is charged as in any other, and may ask for and edit as much. What the service sets aside for explicit requests is
  larger, so the room its arenas share for views and holds is smaller. An open that asks for the permission where nothing is funded is
  refused whole, `RefusedInvalid`, and holds nothing.

A working configuration is the default one, funded, which admits [three such cells](#three-cells-of-a-function-arena) in three regions with their chunks:

```haskell
withTerrainService defaultConfig {configFundExactCorners = True} ports $ \svc → do
  Right client ← registerClient svc
  Right opened ← openGeneratedArenaCorners svc client "main" generator AcceptExactCorners defaultOpenOptions
  Right lease  ← await svc opened
```

It costs every arena of the service 9,079,296 bytes of the default staging bank, set aside for explicit requests instead of shared by
views and holds: fewer camera loads at once.

What takes such a cell in an accepting arena, and what any other arena does with it:

| | Accepting arena | Any other |
| --- | --- | --- |
| An observed or final cell of a replacement | taken; a material the generator does not declare, at any corner, is `RefusedInvalid` | `RefusedInvalid`, before any reservation |
| The same under an identity already held | compared whole, every material and fill; one the arena cannot hold is a different request | a different request: `IdentityConflict` |
| `replacementRefusalSTM` | what admission answers | what admission answers |
| The observed cell of a narrowing | taken; the corners the target keeps keep their materials and fills | `RefusedInvalid`, before any reservation |
| The same, naming a material the generator does not declare | admitted, and settles `StaleView`: no cell of the arena is that one | `RefusedInvalid` |
| A whole-cell removal | leaves air and names no cell | the same |

A cell is held in its canonical form: four full corners of one material are that material's block, and a cell topped up to it keeps no detail.
Lua scripts read, replace and narrow such cells too, in up to three cells of a replacement (see
[exact corner contents](../lua-engine/README.md#exact-corner-contents) in the Lua contract).

Each figure is reserved before its read is admitted or its job dispatched. Exact contents are held compactly, four shared names and one word of
fills, so a cell takes 48 bytes where an ordinary solid takes 24. At the default limits:

| | Ordinary arena | Arena that may hold exact corner contents |
| --- | --- | --- |
| A gathered run | 24 | 24: the four lanes are its payload word |
| A returned run of a column | 96 | 120 |
| A column read's record | 384 + 96 a run, 98,688 at the most | 384 + 120 a run, 123,264 at the most |
| Any other read's record | 384 | 384 |
| A cell's waiting record, direct / preparing host | 256 / 280 | 280 / 304 |
| A surface's | 312 / 344 | 336 / 368 |
| A column's delivery, 8,192 levels and 1,024 runs, of the 480,256 a reader's pin credit holds | 303,200 | 327,776 |
| The most `limitReturnedRuns` may be there | 2,868 | 2,294 |
| A load's new interval of `n` cells, column entry apart | 100 | 120 + 8`n`, a column 1,024 at the most |
| The scratch of a load that decodes `c` cells | the kernel's | 4`c` + 2,560 more |
| The staging of an edit, for each cell | 576 | 3,412: the segment it rebuilds may hold 32 levels of them |
| The resident growth of an edit, for each cell | 66 | 94: the lanes of its cell, a map and the metadata its segment may not have had |
| Staging set aside for explicit requests | 66,826,296 | 75,905,592 |
| The least the staging bank may be | 67,086,480 | 76,201,104 |
| A copied region, its chunk apart | 66,832 | 107,792 |
| A copy of one region, with its scratch | 3,418,184 | 3,459,144 |
| Regions of the largest copy a 16 MiB retained bank admits | 158 | 106 |

A service is refused when it is built, and starts nothing, if its limits cannot fund what it claims to: `ConfigQueryKeep` where a column at
`limitReturnedRuns` does not fit the reader's credit at 120 bytes a run, and the model's `BankBelowMinimum` where a bank cannot hold what is set
aside. A region of an extent 1, 2, 3, 4, 5 or 7 levels high can hold more with exact corner contents than its ordinary worst, so a funded service
sets aside the larger of the two for it; no extent is refused for that. How many cells one edit may write is worked out for each kind of arena
apart (`limitEditCells`, `limitExactEditCells`, and with their chunks `limitEditChunkCells`, `limitExactEditChunkCells`): under small limits an
arena that may hold exact corner contents may be held to one, and a pair is then `RefusedInvalid` (`EditTooLarge`) whole. With queries of one
region and regions of the full extent, the last chunk figure that admits its pair is 122,084 bytes.

A region is charged the most its detail has held. A load that joins segments may shrink them; in such an arena what it gives back is credited to
the region, as an edit's is, and later growth spends the credit first (`chargeEdit`), so the charge never passes the region's maximum.

A column read is answered from its packed runs, folded over the ground the arena holds, in every function arena as over a recipe: it builds no
overlay. A page, a run or a copied part that is malformed is a defect or an unavailable part, never an ordinary cell, air or the source's.

### Edits of a function arena

Through a function arena's lease `removeAt`, `removeWith`, `narrowAt`, `narrowWith`, `replaceAt` and `replaceWith` are admitted,
staged, ordered, decided and answered as over a recipe arena, with every refusal and outcome decided at or before admission a recipe
arena's, in its order, and these differences (WGS-5 and WGS-34):

* **Its chunk.** An edit's demand is its cell's, and it asks for the region's chunk exactly when the tile lies between the stated
  levels, whatever its column's sky level: a cell of open sky between them asks too, and a tile below the lowest or at or above the
  highest asks for none. A replacement's demand is its cells', each asking by the same rule; cells of one region ask for one
  chunk. The asks go to the model at admission and wherever the edit is admitted again, and the whole demand is admitted or refused at
  once; an edit that asks and writes more cells than the limits hold with their chunks (`limitEditChunkCells`, three under the default
  configuration) is `RefusedInvalid` and creates nothing.
* **A replacement's checks.** Before admission they are a recipe arena's, in its order: the receipt table; for a free identity, that
  the request is well formed, its final materials checked against those the generator declares; `EditTooLarge` by its shape changes;
  a free receipt slot. Replay, an identity conflict, a busy table, a stale view, cancellation, acknowledgment and what a receipt
  outlives are a recipe arena's.
* **No function of the game.** An edit never asks a sky level on its caller's thread, nor anywhere but on the generation workers.
* **Its staging.** It is staged from the stored changes it read and the chunks the arena holds, by the kernel's removal, narrowing and
  replacement over function ground, read with the stated levels alone, by a recipe arena's rules: a replacement is judged stale,
  unchanged or advancing. Over a function arena no replacement seals and no closure is built, as the kernel has it. A read that lacks
  a chunk the edit's interest keeps is the service's defect: the edit settles `Failed (HostFailure …)` and the defect is recorded.
* **Its plan.** An edit that asked for chunks takes the [hand](#function-arenas) and plans over them analysed, in
  `mkFunctionEnvWithSkies` with no level named; a plan of one or two cells that names a chunk it was not given is the service's defect, as above, and
  nothing is published ([three cells](#three-cells-of-a-function-arena) differ). An analysis that fails settles the edit `Failed (Generator …)` with the failure, as a knowledge read's does
  (a sky-level function that throws there is `ChunkThrew` of the chunk's region), and ends the hand. An edit that asked for no chunk
  takes no hand and plans over the same environment with no chunk.
* **Its commit** is a recipe arena's: the answer, the revision and the stored change of each cell, a replacement's two in one
  decision, one content revision if either changes and none if neither does, with its receipt in the same transaction. The chunks it
  asked for are held at the commit, as the model requires; the commit ends the committing edit's interest in them and no other, and
  they stay held and charged until nothing keeps them. The obligation the commit queues is the [reveal chain's](#function-arenas), whose plans run
  over `mkFunctionEnvWithSkies` with the piece's analysed chunks; no plan or query over a function arena uses an environment that can
  call the game.

A later cell, column, surface or knowledge read answers what the kernel answers over the stored changes and the ground, and an edited
region whose detail or chunk left memory loads again and reads the same, also a region that needs no chunk and holds placed cells;
only the edited cells' changes are stored, so `editedIn` names no region an edit did not. A cell replaced by its generated cell is
kept as no change, as the kernel has it, and its region stays an edited region. `requestRegionSnapshot` copies whole regions of the
edited ground ([a copy of a function arena](#a-copy-of-a-function-arena)).

#### Three cells of a function arena

An arena opened to accept [exact corner contents](#exact-corner-contents-in-a-function-arena) also takes a replacement of three cells, in up
to three regions, by the same `replaceAt` and `replaceWith` and with the same answers, receipts and guarantees. A recipe arena, and one that
was not opened so, refuse it whole. The default configuration with `configFundExactCorners = True` is a working profile: three cells, each with
a chunk of its own.

`inspectReplacementCeilingsSTM svc lease` answers what the running limits hold (`ReplacementCeilings`): the most cells of any replacement
through the lease, and the most of one with a cell that asks for a chunk. Admission and `replacementRefusalSTM` refuse by the same figures. They are
two at most for any other arena, for limits whose explicit reserve holds no more, and where `configRetainedBytes` is under 2,296 bytes: a table,
a record and a third entry's 56, which no wait could make room for.

A fresh request of three cells meets its refusals in this order, so it is never told to try again when it never could succeed. One or two cells
keep the order under [Conditional replacement](#conditional-replacement).

| Checked, in this order | Refusal |
| --- | --- |
| The identity is not held | replay, `IdentityConflict`, or `RefusedBusy BusyReceipts` for the same request in flight |
| The request is well formed; the arena takes three; its cells are in the extent and within the ceilings | `RefusedInvalid` (`EditTooLarge` for a ceiling) |
| A receipt slot is free | `RefusedBusy BusyReceipts` |
| The incarnation, the revision and every observed cell | admitted and settled `StaleView` |
| The retained bank holds the 192-byte record | `RefusedBusy (BusyModel (BankFull StagingBank …))` |
| and 56 bytes more | `RefusedBusy BusyRetained` |
| The model admits every cell's growth, staging and chunks together | its own busy answer |

A refusal leaves no slot, charge or demand behind.

* **It is built in private steps.** One that changes a cell commits through [a build of its own](#private-work-for-three-cells-of-function-ground),
  a transaction a step. No reader, revision or receipt shows a step; the last one is the commit, one decision like any other edit's. One that
  changes nothing settles without a build.
* **Its chunks** are held and charged from admission until it settles or is withdrawn, whatever pressure the bank is under. Another request that
  asked for one of them keeps it when this one ends.
* **It holds the hand twice at most a build**: to begin, and for the comparison and switch. It gives it back in between, so other
  requests analyse their chunks meanwhile, and it never waits for it with a transaction open. The step that needs ground ends by naming a chunk;
  the build stays, and the step is planned again in a fresh driver with every chunk the request asked for. A chunk the request did not ask for is the
  service's defect, as for one cell. A request whose cells all lie outside the stated levels asks for no chunk, and commits
  without the hand. Either way the resident detail of its regions is patched from the final cells over the segments resident there, never from ground.
* **Discovery passes it once.** A reveal-chain batch may end its build, or lift the held boundary changes above what a build may begin over (102;
  the request has them folded and begins). From that batch on the arena's discovery waits until the request has ended, as long as its host is
  eligible and the first request in the arena's order, this one or another, does not wait for a reader's release: nothing of the arena
  could move until then.
* **An arena whose revisions have run out** settles an admitted edit that would change it, of any width, `Superseded`, also while it waits
  for maintenance: that could never be published either. An edit already stale is `StaleView` first, and one that changes nothing still succeeds.
  Three cells end so earlier, as a closure's build does: a private step always leaves as many revisions as the arena's allowance has pages.
* **Another request first in the arena's order** ends the build of one whose host withholds it. The withheld one is told nothing then: it
  is staged again from the records as they are, begins again if the other changed no content, and settles `StaleView` if it did.
* **A step the backing cannot hold** settles it as a closure's does: `storage_full` with the figures and the pause, or `AtCapacity` for a discovery
  limit. It is not begun again by itself. The build it leaves belongs to nobody, and the owner ends it before anything else of the
  arena takes the slot, as it ends the build of a cancelled request.

`editedIn`, leases, `arenaStatus`, `growArena`, `retryArena` and close work as for a recipe. A native attach, by name or from a lease,
reaches either kind.

## State, owner, thread and lifetime

All mutable state is one record behind one `TVar`. Admission, cancellation, release
and closure run as transactions on the caller's thread and write only
**bookkeeping**: the request table, leases, names, views and the accounting model.
The owner thread is the **sole writer of arena contents**: the resident detail, the
palette, the arena's store, the content revision and the residency generation.
Snapshots are the only way another thread reads contents, and they are immutable
values.

| State | Owner and writers | Readers | Thread | Bound | Commit point and retirement |
| --- | --- | --- | --- | --- | --- |
| Arena contents: resident detail, palette, the store (committed roots, reader pins, the active transaction, conditions, growth state), its backing, revisions, generation | The owner thread alone | Any thread through STM or a snapshot; the owner's own pure computations | The owner | Resident bank (256 MiB); the store's pages in the arena's allowance | Committed roots and revisions change only in the publication decision (and an open's first root at its adoption); every other write of the store is checked to keep them; resident detail is discarded by the owner when the model commits a victim |
| The session's one mutating transaction (`stateSlot`) and the pinned reads (`stateGathers`) | The owner | Inspection | The owner | One transaction per session; the configured readers per arena | The slot's edit-bank credits are reserved at its grant and released by its decision, or by its abort once its job has drained; a read's pin and credit go in the transaction that removes it |
| The line of reads (`stateReadLine`: the place of each pinned read found unable to start, and the next place) | The owner thread, by the transactions that decide (`nextWork` writes it with the work it chooses, and alone only before it waits; a start or the dispatch that finds a read waiting gives it its place); a read's start or a dispatch gives up its place; and the port and closing transactions that end an arena's chain or start a pass afresh (`leaveLine`: a lease's release, a client's end, the service's close, a worker's guard) drop a chain's read | Inspection | Owner | One number for each waiting read: bounded by the requests, loads and arenas the service already limits; nothing reserved or charged for it | A place goes when its read starts or is no longer wanted |
| Compile account | The owner | Inspection | The owner | Every other arena's per-arena bound plus one compilation's peak | An open's peak is charged before its first quantum; an arena keeps its share until its retirement completes |
| Accounting model (`Model`) | Port transactions (admission, cancel, release, close, holds, views) and the owner (job events, victims, commit) | The owner and inspection | Any, one transaction at a time | The three banks and three slots of #639 | Every credit is derived from the model's records, so none is freed twice |
| Receipt table (`arenaReceipts`): eight slots, each an operation identity, its exact request and, once settled, its receipt | The port reserves a slot in the transaction that admits a fresh identity, releases it in the transaction that ends the request without a commit, and frees it at an acknowledgment; the committing transaction (the publication decision, or the arbitration of an unchanged success) settles it | Admission (replay, conflict), acknowledgment, inspection | Any | Eight slots of 256 accounted bytes: 208 a slot's fixed layout takes (its map node, key, slot and request, two entries within the request's one closure) and 48 it does not use. A held request of three entries is charged 56 more beside the table while its slot holds it, 448 at most, so 2,496 bytes in all. The suite measures a full table of the largest requests against it: 1,696 bytes settled and 1,552 reserved, of 2,048, 2,048 bytes per arena, charged in the retained bank when the arena's open is admitted | A reserved slot ends with its request; a settled one stays through the request's retirement, later edits and eviction until acknowledged or the arena closes, which empties the table (a retiring arena keeps none of it) and returns its charge; the exact request lives only in the slot, its cells held by the arena's stable palette index and never by the material's name |
| Request table (`Req`) | The port inserts; whoever finds a request in the table removes and settles it | The owner, the port | Any | 256 accepted commands (model) | Removed in the transaction that settles it; a settled read stays until its result is taken |
| Staged work (answer, prepared edit or a replacement's verdict), tagged with incarnation and revision | The owner | The commit transaction | The owner | One per request | Published only if the arena still has the tagged revision; otherwise recomputed, never relabeled |
| Leases, clients, names | The port | The port, the owner | Any | 64 leases, four arenas | Released by `releaseLease`, `endClient`, arena closure or service closure; names freed at arena closure or when a pending open ends |
| View demand registrations, and each one's tracked demand (`viewTracked`: an identity, the arena incarnation and each failed region's revision and original `Failure`) | The port (the admitting, withdrawing and closing transactions install and drop a tracked demand); the owner adds a failure in the transaction that applies the model's `JobFailedFor`, for the views it names | The owner (`Service` quantum); `viewLoadFailuresSTM` and inspection read a tracked demand, never writing it | Any | Eight views; latest-value descriptions; one tracked demand per view, holding at most one entry per region of its stored description (the model's camera regions), each the value the job's requests are settled with, whose text, if any, is the service's own message and never an exception's. Bookkeeping like the line of reads: nothing reserved or charged for it in any bank | Cleared by `closeView`, `endClient`, arena or service closure; a tracked demand also by a successful replacement through either setter and by `clearViewDemand` |
| Snapshot holds and the borrower count | The port acquires and releases | The owner (for closure) | Any | `specHoldRegions` per hold | Released on every exit of `withSnapshot`; closure waits for the count to reach zero |
| Regional snapshot borrows (`stateRegional`): a copied hold, a retained-bank charge and a borrower each | The port admits, takes and releases; the owner settles (the charge becomes the footprint) and releases a borrow orphaned by its build | Inspection; the owner (closure) | Any | `specHoldRegions` regions each; the retained bank | Released exactly once, by whoever owns it then (see [Regional snapshots](#regional-snapshots)); closure waits for the borrower count |
| Edited-region reads (`CEdited`): a command slot and the request's record (128 bytes and 128 for each region it names, 128 more when its host prepares its settlement, until the answer is taken, or, once cancelled, until its read has drained), and a reader pin for the read's life | The port admits and settles; the owner reads | Inspection | Any | `specHoldRegions` regions each; no bank beyond the request's record | Settled with the version it read; the pin and its credit are released on every exit (see [Edited regions](#edited-regions)) |
| Regional deliveries (`stateDelivering`): the requests whose copies the owner is turning into a snapshot | The owner (from the transaction that ends the build to the end of the delivery) | Whatever ends the request (it leaves the borrow to the owner) | Owner | One per regional build | Emptied when the owner ends; an orphaned borrow is released at the delivery's end |
| Victim queue | The port appends (from admission decisions); the owner drains | The owner | Port, owner | Bounded by the banks | Drained by the owner, which discards the detail and then reports the release |
| Defect record | Any thread that detects one | Inspection | Any | The latest 16 | Kept for the life of the service |
| A function arena's chunks (`GenChunks`): those it holds and those a call made that no completion has published | The owner (a completion publishes, a victim drops, a job's end discards); a generation worker writes an arrival; the transaction that lets go of a call after the close | Reads' evaluation on the owner; inspection (`inspectInvariants` checks the held chunks are those the model charges) | Owner, worker | The resident bank's chunk charges; an arrival is paid by the chunk reservations of the jobs that took it | A held chunk until its region or chunk is a victim, or the arena retires; an arrival until it is published or its last taker ends |
| A function arena's reveal chain (`stateChains`: the chunks owed their staging, the count of wanted chunks the store holds, and the pass: its store version and reader pin, the pieces it has tried, one page of wanted chunks at the version it was read at and the last want tried), the piece in hand (`statePiece`: its target, asks, named chunks and ground) and the line's head (`stateLineHead`) | The owner thread, in transactions of the service's state; and any transaction that applies a model event (a port's admission or view demand whose report drops the piece's ask or fails its load, `applyEvent`) or ends the arena (a lease's release, a client's end, the service's close, a worker's guard: `endChainOf`, `leaveLine`); a chunk's arrival and departure and the model's dropped asks and failed loads mark it | The owner; inspection | Owner | One chain per function arena; one piece in the service, at most three asks | Ends with the arena (`endChainOf`); its piece's asks go with `RetireArena` |
| Analyses (`stateAnalyses`) and the analysed chunks (the piece in hand's ground) | The owner's chain creates one; a worker claims it and reports it into the piece's ground, or its guard lets it go; the piece's end releases them | The owner, the workers, inspection (`inspectLimits`, `inspectInvariants`) | Any, one transaction at a time | At most two in the service, 8 MiB each reserved from staging | Released when the piece ends, the arena closes or the service closes; a claimed one when its worker reports |
| The request in hand, a knowledge read, an edit or a regional copy (`stateReadHand`: its request, chunks, attempt and ground, the only holder of its analysed chunks), its analyses (`stateReadAnalyses`) and the places of the requests that wait for it (`stateHandLine`) | The owner: its choice writes the places, a request's preparation takes the hand and asks for each analysis; a worker claims an analysis and reports it into the ground, or its guard lets it go; any transaction that ends the request, admits a read again, ends an edit's plan, finds an edit no longer offered or ends a copy's build ends the hand (`endReadHand`); a copy's build passes it from one part of a region to the next (`followCopySTM`) | The owner, the workers, inspection (`inspectLimits`, `inspectInvariants`) | Any, one transaction at a time | One request in the service; at most four analyses (an edit one to three), one being made at a time; 16 MiB reserved from staging | Released when a read's answer is staged, the request ends or a read is admitted again, an edit's plan transaction ends or the edit is no longer offered, a copy's region or build ends or its next part's chunks are not all in memory; a claimed analysis when its worker reports |
| Generation calls (`stateCalls`), takers (`stateTakers`) and each job's kept sky level (one word of the model's job record) | The owner's dispatch creates a call; a worker claims it and lets go by its report or its guard; the owner gives its result to the jobs that wait; the closing transaction removes every unclaimed call | The owner, the workers, inspection | Any, one transaction at a time | One call per region; claimed calls at most the workers; jobs as the model bounds them | A call ends when its result is taken or the close removes it; a claimed one stays until its worker lets go; a job's sky level ends with the job |
| Running-work record (`RunningWork`: every accepted load job as granted and as its coverage must hold it; the preparation; each borrow's regions; each view description's regions) | The owner thread (running marks, preparation, a job's end) and the port transactions that admit the work (a job's grant, a borrow, a view's demand), each in the transaction of the model event it mirrors | Inspection only (`inspectCensusSTM`); no production decision reads it | Owner and port | What the model bounds (jobs, holds, views) plus one preparation | Each entry ends with the work it describes (a job's report, the owner's safe point, a borrow's release, a view's clearing); the owner's terminal step empties the owner's |

The owner runs bounded quanta: one dispatched load job, one staged computation or
one commit at a time. Waiting for a host's eligibility, for a load or for a caller is
a wait in the owner's selection transaction for state that changes; it never blocks
inside a quantum, so closure and other eligible work are always serviced. No Lua
callback, synchronous cross-VM call, native-window work or arbitrary client IO runs
on the owner. The owner never receives the runtime control.

## Removal, the commit point and ordering

A removal is staged, then committed:

1. **Admit** (port): validate authority, the incarnation and revision of an optional
   content precondition, and that no revision could pass its last value; the model
   reserves the request's command, result and control credits and its demand for the
   cell, all or nothing. Nothing of the transaction is reserved yet.
2. **Read** (owner): pin one committed version of the arena's store and read the runs
   of the cell's column through the backend.
3. **Stage** (owner, pure): remove the whole cell (a slope included) from those runs, or
   narrow it, and prove the cell's resident segment can be rebuilt. Nothing is published. The
   staged work is tagged with the incarnation and revision it was read at, and the host
   is told it is ready. (If that notification fails, nothing is staged: it is a
   provider defect.)
4. **Write** (owner): once the host is eligible the session's one mutating transaction
   is granted to it, reserving the worst transaction's edit-bank credits. It plans the
   removal and its connection obligation against the committed root, the store claims
   its pages, and the backend writes them to the arena's file. A transaction that ends
   without publishing aborts with no write, once its job has returned.
5. **Decide** (owner, one transaction, `Internal.Publish.decide`): read the parent
   session's admission, the arena's identity, version and active transaction, the
   request's presence (a cancellation removes it) and the currency of its staging, the
   host's eligibility and a supplied content precondition. If every check holds,
   publish the next committed root with its checked revisions, patch the resident
   segment holding the cell over the residency *as it is now* (that one cell becomes
   air, or the narrowed corner solid, every other cell stays as it was: nothing is re-derived from the runs the
   removal read, which are only those around its cell), record `RemovalCommitted` with
   nothing retained, delete the request, admit again at the new revision every reader
   that lost its work to the commit, release the transaction's credits and the slot,
   and deliver the success settlement last. Any failure before the host callback leaves
   nothing written; a failing callback abandons the whole transaction. Discovery
   batches, reclamation and growth publish through the same decision.

Every record the service itself holds for a request is charged **from admission** to
take, discard or cancellation, in the retained bank (160 accounted bytes each, a
one-region command record; a replacement's, of one cell or two, its replay's and its identity conflict's is a two-region one, 192, so that what the bank admits to commit it also admits to replay; a cell, surface, knowledge or regional snapshot read's is 384, 128 bytes and two of an edited-region read's 128-byte units, and a column read's is 384 + 96 × N (120 × N in an arena that [may hold exact corner contents](#exact-corner-contents-in-a-function-arena)), N being the levels its range asks for, at most the query limits' `limitReturnedRuns` (a limit below zero counting as zero), so that it covers every answer the read can stage (98,688 for a column of 1,024 or more levels under the default limit of 1,024), from its admission until its answer is settled, whatever it waits for meanwhile: its regions, its job, its host's grant, or a stale answer read again; it is never lowered before then, so a column never asks the bank for more after it is admitted): a removal's (pending, then its settled result, a no-op's
included, until the holder takes it with `await`, or `retire` for a host), a pending
open's or attach's, and a read's until it settles; a settled regional snapshot's, which keeps only its hold, is charged 160 until it is taken or released. An edit's record keeps no demand in any state: the regions a waiting edit needs resident, with their chunks, are made from its command and its arena's ground each time they are asked for, and one whose demand cannot be made is not ready. A settled edit's record keeps nothing of its command either. A settled result the model no longer records, and a pending open
or attach, also hold a command slot. Admission of any of them is busy once the slots
are full or the bank cannot hold one more record, and a snapshot cannot take space
promised to a pending request, nor the reverse; a read's record stays charged by the
model itself (128 accounted bytes and 32 for each region it demands), and a settled, untaken read keeps nothing of its
command or demand, so that its record fits that charge: of a cell, column, surface or knowledge read only the count of
regions demanded, of a regional snapshot only its hold. While its answer waits for its host's grant, a read's record keeps its
command (a regional snapshot's names no region, only its hold), the content and knowledge revisions the answer was read at
(none for a regional snapshot, which is never computed again) and one form of its delivery: the answer for a host that
settles directly, or the prepared settlement for one that prepares (`endpointPrepare`), never both. A preparing host's
surface keeps beside it the level of the top its answer found, and a regional snapshot keeps its footprint, evaluated when it
was staged, which its charge becomes at settlement. It keeps no demand: the regions the model charges it for are counted
from its command. In a recipe arena, a stale surface read is admitted again for the tile its answer found.
In a [function arena](#function-arenas), a walk can narrow its demand to the tile it finds. If an edit supersedes the read,
the owner discards the old window, restores the original range and starts the walk again from the top.
The registered clients are bounded too (`configMaxClients`, 256).

While an edit is staged, the service's whole record of it (its request, its command and what was staged) is held to the sum of what the
edit is charged for its records, not to its retained charge alone: the retained record, the 128 + 32 × R of its command record and 64 × R
of interests, R being the regions it writes in. That is 384 bytes for a removal or a narrowing, and for a replacement 416 in one region, 512
in two and 608 in three. A replacement's packed request and operation identity are its receipt slot's, which the table is charged for, and
are not counted again. The sum does not show that every byte is charged once: the command and interest charges are the accounting model's,
for its own records of the edit, which keep a copy of the demand and are not measured here.

Removing air is a no-op: `changed = false` and the unchanged revision. A removal
whose staged revision was superseded is recomputed against the current revision and
committed in order; it is not rejected. A supplied content precondition (the
incarnation plus the committed revision a displayed view was built from) that
differs from the arena's current state answers `stale_view`, even for a cell already
air, with nothing changed.

A narrowing (`narrowAt`, `narrowWith`) is staged, decided and answered as a removal is, with a removal's
authority (any live lease of the arena, creator or attached), pressure, lifecycle and storage outcomes. It names the
tile, the cell the caller observed (a corner solid of a nonzero mask) and the corners to keep, a
strict subset of the observed ones; the result keeps the observed material, or, of [exact corner contents](#exact-corner-contents-in-a-function-arena), each kept corner's own material and fill, and is air for no corner. A pair that is no
narrowing (air, a corner solid of mask 0, a target that equals or adds a corner), or that observes exact corner contents in an arena not opened to accept them, is
`RefusedInvalid` before anything is admitted. A cell that is not the observed one when the narrowing's turn comes (a
repeated request, a changed or removed cell, another material, mask or fill, a material the arena does not hold), after every earlier edit of the arena has committed,
and a precondition that does not hold settle `stale_view` with nothing changed; a narrowing whose precondition the arena has moved
past settles before anything of it is read, planned or written. An unrelated edit that overtakes the staging makes the owner compute the narrowing
again against the current contents: without a revision precondition it still succeeds if the observed cell is there. A
narrowing that wins always changes the cell, and its answer is a removal's with `changed = True`.

**Ordering.** Among the eligible commands of one arena the owner commits in
admission order. A command that is not yet eligible does not hold up the others; a
command that is eligible but not yet staged holds up the later ones. The same
ordered trace of eligible commands therefore yields the same terrain, results and
content revisions however loads and evictions interleave. The session's one mutating
transaction follows the same order: a removal takes it only after every earlier eligible
data request of its arena; while it holds it, nothing of its arena admitted after it is
prepared, so a granted removal is decided after no further preparation and waits at most
for the storage jobs already queued ahead of its own (eight descriptors). While the slot is
free and its next transaction is granted now, or waits only for credits that pinned reads in
flight hold, no new pinned read starts; for any other refusal reads go on. No pinned read starts
while the storage queue is full. **Waiting reads start first come, first served, in every arena**
(recipe arenas too): a pinned read of any kind (a request's read, a retry's probe and a snapshot's
build among them; a load's read at its dispatch; a load's read started later, once its chunk was
generated or again after pressure; a reveal chain's read of its wanted chunks) that the owner finds
unable to start, for want of a reader pin of its arena, the pin's credit, room in the storage queue,
or while every read is held, or behind an older read that can start now, takes a place at the back of one line (`stateReadLine`) and keeps it
until it starts or is no longer wanted. Of the reads that can start now, the one with the oldest
place starts first, and a read with no place starts only when no read with a place can; a read that
cannot start now holds back none that can. So a freed pin goes to the read of its arena that has
waited longest, and freed credit or queue room to the read that has waited longest in any arena
with a pin to spare; a regional copy's build of a function arena finds no pin to spare where its start would leave every pin of the
arena with such a build, so one pin stays free for other reads (`pinToSpare`), and it holds that pin back from none; while every read is held the line keeps its order. The loads not yet dispatched
share one place, since the model's round-robin and aging say which load is next. No kind of read goes
before another, so no read waits for ever while others start. Temporary pressure from the storage service never settles a
request or ends the owner: the refused caller keeps its place (a request stays waiting, a load
keeps its job, a growth or retry waits again, an open keeps its compiled result), and no new
storage work starts until what the storage service and the edit bank hold has changed. Internal work (discovery,
reclamation) takes one grant in every `internalTurn` (3) explicit grants while an
explicit removal waits, and its turns rotate over each arena's reclamation and discovery, starting after
the one granted last, so neither kind nor any arena keeps another from its turns (maintenance another
transaction needs first goes ahead of every choice, and so does the maintenance that makes [room for the next edit](#ordered-lookups)). Reads of other arenas, loads and borrowed snapshots continue
while a write is outstanding.

A [sealing replacement](#conditional-replacement) takes the writer one transaction at a time: each step of its closure build, and the
switch, is an explicit grant, with its host's eligibility read for each, so discovery and reclamation keep their turns between steps. It
is ordered as a removal is: while eligible, a later edit of its arena waits for it, and while its host withholds eligibility it holds up
no other command. A discovery batch of its arena that publishes between two steps ends the build, and the request is compared again and
prepared from the current records; from then the arena's discovery waits while that request's next build is live and its host eligible, so
discovery has the writer again no later than the end of that build. Pending opens and
attaches order among themselves the same way. An attach is decided in its own
commit against the names that have settled, so a pending open is invisible to it.

## Edit receipts

A committed operation's receipt outlives the request that produced it, so a reply that is lost stays recoverable until the caller acknowledges the operation. Each arena owns one table of `receiptSlots` (8) slots; a slot holds an operation identity, the exact request and the receipt (incarnation, committed content revision, changed flag). The vocabulary is `Hetoimasia.Terrain.Runtime.Receipt`; the table is private.

An `OperationId` is an integer from 1 to 9,223,372,036,854,775,807, so it round-trips through a Lua integer; zero, a negative integer and larger values cannot be built. A `ReceiptRequest` is the incarnation and content revision observed and one to three entries at distinct positions, each with its observed and final cell; [an arena must take three](#three-cells-of-a-function-arena). Entry order is ignored. For a free identity, a corner solid of mask 0, a cell of a material the source does not declare at any corner, or [exact corner contents](#exact-corner-contents-in-a-function-arena) in an arena not opened to accept them, observed or final, is `RefusedInvalid`. A slot keeps each cell, ordinary or not, as one word of the arena's palette indices and fills, so two requests that differ in one corner's fill differ. For a held identity the identity is checked first, on the request as given, and such a request is a different one, an `IdentityConflict`. The lease and the host endpoint are no part of it.

| Condition | Outcome |
| --- | --- |
| Fresh identity, a free slot | A slot is reserved at admission; the commit that settles the request writes the receipt in the same transaction |
| A settled identity with the same request | The original receipt, whatever the content is now and with the table full, from an ordinary request whose outcome the table fixed at admission: it takes a command slot and a record, settles in the owner's arbitration (its host's eligibility, a cancellation before delivery, a failed callback as a provider defect) and is taken like any result |
| An identity held for a different request, settled or not | `IdentityConflict`, settled the same way, nothing changed |
| An identity whose identical request is still in flight | `RefusedBusy BusyReceipts`; a retry replays its receipt, or finds the identity fresh if that request failed |
| Fresh identity, no free slot | `RefusedBusy BusyReceipts`, nothing reserved; retryable after an acknowledgment |
| Cancellation, a stale comparison, lease release, client end, arena or service closure, the parent session's end, a storage pause that settles the request | The reservation is released with the request, at the safe point at the latest; no receipt exists |
| Request retirement, regional eviction, later edits | The receipt is kept |

`acknowledgeReceipt` takes a lease and an identity and acts on the table of the arena incarnation that lease names. Any live lease of the arena may acknowledge any identity of its table; the identity is not tied to the lease that reserved it. A lease of another service or one that was released is `RefusedAuthority` and frees nothing; a lease whose arena closed finds `ArenaGone`. A retained receipt is freed (`Acknowledged`); an identity the table does not hold, including one already acknowledged, changes nothing (`NotRetained`); a reservation that has not settled is never freed (`NotSettled`), so no request commits without its receipt. After an acknowledgment the identity is fresh.

The table is charged whole in the retained bank when the open that creates its arena is admitted, and returned when the arena closes; an arena is created only where the bank funds its table and 160 bytes beside every table, or 192, a replacement record's, while any table holds a receipt or a reservation (otherwise `RefusedBusy BusyRetained`), and no later fresh identity of one or two entries can fail for table memory, only for a free slot. A request of three takes 56 bytes more with its slot, and returns them when the slot is free again: at its acknowledgment, at the safe point of a request that ended without a commit, or with the arena. `inspectLimits` counts the tables and those 56 bytes beside an enumeration of the arenas, pending opens and held requests that take them.

## Conditional replacement

`replaceAt` (`replaceWith` for a host) takes any live lease of the arena, an `OperationId` and a `ReceiptRequest`, and changes each entry's cell from the observed one to the final one, which may add solid. It is staged, ordered, decided and answered under a removal's lifecycle, pressure and storage rules, with every cell in one decision: one content revision if any cell changes (none, with `replacedChanged = False`, if the request asks for what they hold), one resident patch per region, the discovery the changes start, the receipt and the success settlement. `ReplaceAnswer` is the operation, the incarnation, the committed content revision and the changed flag. The cells may lie in as many regions, whose demand is admitted all or nothing. Each cell whose shape changes needs one pending obligation under the discovery limits (`configDiscovery`): a request with more shape changes than the limit holds is `RefusedInvalid` (`EditTooLarge`) at admission, and one that changes no shape needs none.

| Checked, in this order | Outcome if it fails |
| --- | --- |
| The receipt table | Replay, `IdentityConflict` or `RefusedBusy BusyReceipts` as under [Edit receipts](#edit-receipts) |
| The request is well formed, for a free identity | `RefusedInvalid`, nothing retained |
| A receipt slot is free | `RefusedBusy BusyReceipts`, nothing reserved |
| The incarnation, the content revision and every observed cell | `StaleView`, nothing changed |
| The [detour test](../terrain/README.md#replacing-cells), when a cell adds solid | Not a failure: a request it does not certify seals, below |

`StaleView` releases the reservation, so the identity is fresh again, and changes no cell, knowledge, revision or receipt. A request that only adds void always passes the detour test. The outcome is decided on the arena as at settlement: a replacement whose revision the arena has moved past gives back its reservations and reads nothing more (a read in progress is cancelled, and a storage pause does not end it), is staged again and settles `StaleView` when its host grants it; a publication that leaves the content revision alone (discovery, reclamation) also has it compared and checked again, and it commits once. A limits profile whose explicit reserve cannot hold two cells ([validated limits](../terrain/README.md#validated-limits)) refuses a two-cell replacement.

**Sealing.** A replacement the detour test does not certify, of one entry or two, commits once the store has [built its closure](#preparing-a-closure), which may take several transactions. A step of the build is private: no cell, revision, knowledge, receipt or settlement shows it, and the request stays reserved (a second submission is `RefusedBusy BusyReceipts`, an acknowledgment `NotSettled`). The switch is the commit, one decision like any other edit's: it installs the candidate, patches each changed cell, advances the content revision once (the knowledge revision if the candidate's differs), settles the receipt and delivers the success. It consumes the pending obligations inside the rebuilt domain and keeps the rest. Until then:

| What happens first | The request |
| --- | --- |
| It is cancelled, or its lease released | `Cancelled`, nothing of it published |
| The arena closes | `ArenaClosed` |
| The content revision moves | `StaleView`, the other commit intact |
| A publication that leaves content alone ends the build | compared again, and prepared from the current records |
| The backing cannot hold the build, at its first step or a later one | `storage_full` with the needed and available figures, and the pause it brings |
| A private step would leave fewer store revisions or versions than the backing has pages | `Superseded`, the step unpublished: enough remain to end the build and give its pages back |
| A write or read of it fails, or its records fail their checks | `storage_io` / `storage_integrity` |
| Its change does not fit a discovery limit | `AtCapacity`, no pause |

A build ends with its request. The owner ends one that no request wants before anything else of the arena takes the slot, and gives its pages back wherever the pause rules let reclamation run, and otherwise after `retryArena`, or with the arena. A request that waits for what an earlier build left, or for a reader of the pages a switch replaced, settles nothing; internal work and other arenas go on. `MaySeal` stays in the vocabulary and is no longer produced.

**Application recovery.** Choose one operation identity per logical operation and, before asking, record under it the cells (observed and final) and what the operation is worth. On success record the credit under the identity, then acknowledge. If the reply is lost, ask again with the same identity and request: the original receipt answers, whatever has changed since. The store and the receipt table end with the arena, and the engine keeps no journal across sessions: to rebuild, replay the application's own log against the new incarnation, naming its incarnation and revision with the logged cells, and credit an identity only if it is not credited already. A failed comparison earns nothing.

## Offload and reload

Resident detail is a cache; the authority is the immutable source plus the arena's
store. A commit retains nothing in RAM: its region is a cache again at once. A load job
pins one committed version and reads the runs of every column it touches over the
region's loadable extent through the backend, not only its cells (what it makes resident
merges with the column's resident segments there, which are rebuilt with it); its scratch
charges what those columns can hold, 816 bytes a column at 32 levels (a 24-byte run for each level, whatever its tag, and the column's entry), so an evicted region is loaded again from source plus the stored removals and
identical terrain is reconstructed across repeated cycles, buried edits, authored gaps
and deep shafts included, without materializing the cells between. A page that does not
arrive keeps its read pending; one that arrives damaged is `storage_integrity`; neither is
ever replaced with source, air or fog.

A request's pinned read reads only the levels it needs, from the run at or below their floor (the
store reader's `RangeFloor`), never a column's whole history: a cell its level; a removal its level
and the two beside it (the runs it coalesces with); a column query its range; a surface one window at
a time: first the topmost level alone, whose floor lookup finds the column's last run (every level above that run's end and above the
source's top reads the source, which is air there), then windows down from the higher of the two, the first 32 levels deep
(`limitRangeLevels` when smaller), and while a window holds no occupied cell, the window ending at the next level that can be occupied
below it: the source's highest occupied cell below it, or the end of the nearest run below it (the read keeps that run, one more a
window), or the start of a run that reaches into it from below. Each is twice as deep as the last and at most `limitRangeLevels`, and
keeps nothing of the one above (no cell above it is occupied at the pinned version). A window is read only at the content revision its predecessor was read at: a
version committed between two windows starts the read over from its first read. A run can hold a solid in source air, above the
source's top included, so neither the source nor "a change only removes" bounds the column. Its reads grow with the runs and the
source's occupied cells it meets, never with the width of an empty gap. A read keeps at most what its levels can hold, a run for each
(replacement runs are disjoint and adjacent runs may differ in value, so values can alternate at every level): it never cuts an answer
short, and keeping more is a defect. Every gather but a load's holds the runs it has read as the 24 bytes a kept run is charged (two ends and a payload word), in chunks of packed bytes (at most 64 runs of one column each, whatever the batch sizes), never as boxed runs, and a consumer reads them by folds that each decode afresh, so none holds a list of them. A step folds its records one at a time (at most one decoded, and one group of at most 64 runs waiting to be packed or written), and what it holds in flight is charged at 57,344 bytes. The credit is held until the delivery ends, so it covers the gather while it reads and what is delivered from it: for a cell read the packed runs with the packed overlay built from them (16 bytes an air run, 24 another, 32 a column and one fixed overhead: [the packed form](../terrain/README.md)) and the answer (an edit's read builds instead the map form its preparation rewrites); for a column read the packed runs and the answer, folded from them and the source with no overlay, at most `limitReturnedRuns` coalesced runs of 96 bytes (`returnedRunBytes`), with 2,048 bytes for what the fold holds beside them; and for a surface the packed runs alone (its highest solid cell is folded from them and the source). The B-tree nodes a reader call parses on its way are not part of the reader credit. A load's gather keeps no runs, only the packed overlay it writes as it reads, in arrays allocated at its first step in the job's scratch for the most its ranges can hold (32 bytes a column and 24 a run); a step reads at most 64 records and writes their runs into it. It pins the credit less its step in flight (98 pages). Its window pins only what the reader's pin credit (112 pages)
leaves beside those runs, so the two never pass the one credit, and construction refuses query limits
under which a surface's read would leave fewer than the 43 pages one read step needs (at most two landings, each a root-to-leaf path and the path of the neighbouring subtree on each side, the root shared), or a column read would hold more than the credit through its delivery (`ConfigQueryKeep`: a surface's window keeps one run more than its levels, the nearest run below it, and a column returns an answer a surface does not, charged at the whole of `limitReturnedRuns`). `limitRangeLevels` is at most 9,631: a surface read at it keeps 295,856 bytes (24 a run, 48 a column, 48 a chunk and one more chunk for the column, and the step in flight), leaving the 43 pages, and holds 238,640 through its delivery; a column read at it with the default 1,024 returned runs holds 338,840 of the credit's 480,256 through delivery. At the default 8,192 a surface keeps 260,264 (51 pages) and holds 203,048, and a column holds 303,200, so `limitReturnedRuns` is at most 2,868 there (480,224 held). Each cell a staged edit writes reserves 576 bytes of staging (the decoded segment 128, its rebuilt copy 68,
the overlay 216, the settlement's record), and a two-cell replacement twice that; construction checks the parts of one and of two
cells against it (`ConfigRemovalStaging`). The overlay ends with the preparation: a staged edit keeps its verdict alone. A replacement reads, around each of its cells, the nine columns of the detour test from the
level below to two above.

`arenaStatus` answers the arena's storage (ready, or paused with its cause), its reserved,
used, pending-reclaim and pending-reserved bytes, discovery (idle, pending with its items,
or paused) and the content and knowledge revisions. While an arena is paused its reads
continue where their pages validate. Reclamation continues under a pause for capacity or I/O,
never for integrity; internal work whose own I/O failure paused the arena waits for `retryArena`
to clear it. `growArena` (creator only) commits a larger cap through the publication decision,
releasing any extra a failed growth left pending first, and clears only `storage_full`. An extra
that a growth or release could not give back has one owner, the backend's pending reservation:
every end of a growth or release run sets the arena's growth state from it (releasing those bytes,
or idle), and `statusPendingReservedBytes` counts it once (the backend's pending figure, plus the
extra a growth still executing holds and has not committed).
`retryArena` (creator only) releases a pending extra under the slot and re-tests the evidence each
condition recorded (every failing operation and page, each once, at most 8): a page whose read
failed or read back invalid is read again, validated; a page whose write failed is written again by
a probe-only transaction under the slot, which writes a known pattern, reads it back while it still
holds the page and is then abandoned, never published (a page committed since was written after the
failure and needs no probe). A condition clears only at the retry's own publication decision, while
what it was prepared on still holds: any failure recorded meanwhile, a repeat on a page already
recorded included, makes its certification stale and it is prepared again on the record as it then
is (a growth's or a release's preparation is made stale only by a failure that adds evidence, so a
stream of repeat failures cannot keep it from its turn), and a retry that is cancelled, not eligible or whose settlement
fails clears nothing. The probe's own failure is decided as any transaction's (pressure waits, a
defect ends the owner, a closure ends it, a failure of another cause pauses for that cause). A
condition whose evidence passed the bound, or holds a failure with no page, cannot be re-tested: the
retry answers it remaining and `retriedUntilClosed`, and the arena then stays paused, readable, until
it is closed. Capacity clears when the next transaction fits beside the protected reserve. A growth or retry is prepared against the arena's allowance and
growth state: it is not prepared while the slot runs a growth or release of its arena, and what
it staged is prepared again if either moves before its grant, so equal, larger and smaller are
decided against the allowance it is answered at.

## Snapshots

`withSnapshot` takes a borrow (`AcquireHold`, which charges one staging record per
region and protects the regions from eviction) and builds an immutable `Snapshot`
whose resident detail is restricted to exactly the held regions. Its **backing
allocation is accounted**: each outstanding snapshot is charged the payload and
metadata bytes of its restricted detail, conservatively per snapshot, against a
retained bank (`configRetainedBytes`, 16 MiB by default) that is carved out of the
configured staging bank, which the accounting model is built without (so the two
cannot overbook the approved 128 MiB). An edit rebuilds a segment while an earlier
snapshot keeps the old one alive; a borrow that would retain a further version
beyond the bank is refused `RefusedBusy BusySnapshots`, and the charge returns when
the borrow is released. It is coherent through later edits, eviction and the
arena's closure until released, and grants no authority: it cannot make a request or
publish. Unknown detail is distinct from air (`NotHeld`, `Unloaded`, `Known`). The
borrow is released on every exit.

### Regional snapshots

`requestRegionSnapshot svc lease regions` (`regionsWith` on the settlement seam) asks for an immutable
terrain-and-knowledge copy of at most `specHoldRegions` whole regions (16 × 16 × 32), resident or not.
It is admitted at once or refused, creating nothing: `RefusedInvalid` for an empty set, a duplicate
region, a region of unsupported coordinates, more than `specHoldRegions` regions, or any region set
under a configured extent smaller than a region (a copy covers whole regions, and a request may touch
only cells inside the extent); `RefusedBusy (BusyModel (BankFull StagingBank …))` when the retained bank
cannot fund the request's record (384), checked first, and `RefusedBusy BusyRetained` when it cannot
make its reservation beside that record; the usual authority and closure refusals.

**The value** (`RegionSnapshot`, abstract, accessors only): the arena incarnation; the content and
knowledge revisions of the one committed version it was read from; the residency generation read in the
transaction that pinned that version; its ground (`regionSnapshotGround`), which is the incarnation's immutable recipe
(`RegionRecipe`, shared, never copied: the incarnation is its identity) or, of a function arena, the ground held by the copy's own chunks
(`RegionHeld`, see [below](#a-copy-of-a-function-arena)); and for each held region two parts, each `PartReady` or `PartUnavailable`
(`PartNotHeld` for a region not held):

* terrain (`regionTerrain`): the replacement runs of its 256 columns, clipped to its 32 levels, each air, a nonzero corner mask of
  the source's own cell, or one exact cell (`Retained`): the two ends and a tag byte, and for an exact cell the three bytes of
  the arena's palette (tag 16; six bytes a run at the most, one run for each level at the most), or for exact corner contents their four
  lanes in eight bytes, high byte first, as the store writes them (tag 17, eleven bytes). A run that only names a void changes no
  cell and is not copied. The palette is the incarnation's own, shared by every snapshot as the source is. With the source the runs
  answer every cell, as `cellAt` does at the copy's content revision (`regionCell`), and `regionChanges` gives them as packed
  `Changes`. A native consumer that inspects the runs handles every kind, an air run being a removed cell, a mask run a narrowed
  one and an exact run a placed or replaced one, or reads cells through `regionCell`;
* knowledge (`regionKnowledge`): what #661 knows of every cell (`queryCell`, as `knowledgeAt` answers at
  the copy's knowledge revision) as compressed column runs; a uniform region is one class of one run.

`regionCell` and `regionCellKnowledge` answer one cell. Both parts are packed, so what a copy holds grows
with a region's intervals and knowledge runs, never with its cells (`regionSnapshotFootprint`, every heap
object of the copy counted, an upper bound of a walk of its heap without the shared source: a 128-byte
record and, per region, a 200-byte entry and each part's short byte string, 32 bytes (its boxed array and
the array's header) and the payload rounded to a word). A copy holds no store reader, pin, page or window, and grants no authority: no
request, removal, precondition or settlement accepts it.

**The build** (owner) is a pinned read like any other: the gather table, a reader pin and its credit,
the per-arena reader cap, the fairness kind, the storage-queue and grant-yield rules. It keeps ONE pin
for the whole build; the revisions and the generation it is labelled with are taken in the transaction
that pins it. Region by region, each from a fresh window on that pin, it reads the runs of the region's
256 columns and of the 64 beside it over its levels and one beyond each end, plans with the discovery
package's region query, evaluates `queryCell` at the plan's tiles and assembles the runs; only the
requested regions are copied. The window has one owner at a time (the read in progress, or the step about
to start the next), so a read that starts a fresh window drops the one it replaced and a build never holds
more pages than a reader may pin. A region's copy is evaluated in full at the region's end, failures
included: between regions a build keeps its packed copies alone, nothing of their reads, plans or answers.
A quantum is at most 16 steps (a ranged read or an evaluation) and ends at
any wait and at the end of a region; the owner then serves its other ready work. The copy settles
labelled with the pinned version's identities and is never recomputed: a version committed during the
build is wholly excluded, and staleness is the consumer's to judge. A page that has not arrived keeps the
request pending. A page that fails or reads back invalid makes unavailable every part that needed it, is
recorded as any failed read's pause (`storage_io`, `storage_integrity`) and is never read again by the
build, so every part that depends on it is unavailable and parts established without it stay usable; the
request still settles with the copy. Pressure keeps the build and starts the interrupted read again once
it has changed. A copy discovers nothing, materializes nothing and changes no residency, recency or
revision.

**Its charge**, from admission: a command slot and the request's record, a read's 384 bytes while the
request is pending, beside the backing reservation, and 160 once it is settled and not taken, beside the
footprint; a copied hold in the model (`Copied`: hold records on the camera's share of staging; no
residency, protection or recency); and, in the snapshot backing bank (`configRetainedBytes`), a
reservation of the most the result can hold (`regionSnapshotReservation`: the snapshot's header,
`worstRegionBytes` a region and one region's build scratch, `buildScratchBytes`). A region at its worst is its 200-byte entry, a terrain part of 256 columns of `2 + 6 × 32` bytes and a knowledge part of 256 classes of 32 runs
with the column map: 66,832 bytes. The scratch is 320 columns of 34 levels, a gathered run a level at `gatheredRunBytes` (256: the packed run its read keeps and the run it is decoded into in the map of its plan)
with the column's entry, the plan's pieces (256 classes of 34 at 16) and the evaluated tiles (8,192 at 48): 3,333,120 bytes. In the settlement transaction the charge becomes the copy's
footprint, kept until the release. The borrow counts among the borrowers service closure waits for.
`inspectRegionalSTM` reports each borrow's reservation and footprint apart.

| State of the borrow | Its owner | Released by |
| --- | --- | --- |
| Pending: admitted, building, delivered or staged | its request | the request's end (cancellation, lease release, client end, arena or service closure): at once, or, while its build has a read in flight or the owner is turning its copies into the snapshot, at the owner's safe point (the build drained, the delivery ended); the outcome is decided at once |
| Settled, not taken | the service | `retire`, the client's end, the arena's or the service's closure (a holder's `releaseRegionBorrow` takes and releases it) |
| Taken (`await`, `takeSTM`, `withRegionSnapshot`) | the holder | `releaseRegionBorrow` or the scope's exit, only: no retirement, client end or closure releases it, and its arena stays retiring until then |

**The take** moves the borrow in the transaction that checks the request still owns it: `takeSTM` answers
`Taken` (the borrow is the caller's) or `TakeReleased` (nothing handed over: the request is not settled, or
was taken, retired or released with its lease, client, arena or the service). `await` and
`withRegionSnapshot` take in the transaction that reads the settlement; a regional result given up before
it was taken answers `Cancelled`, and its released borrow is never returned. A host that settles through
the seam uses a regional answer only on `Taken`. `borrowHeldSTM` answers whether the service still holds a
borrow charged to a request: pending, staged or untaken, or orphaned until the owner's safe point when the
request ended while its build or delivery ran. It is read-only; a host reads it to prove its work on the
request over, because the request's own record can be gone while its charge is not.

A release is idempotent: the borrow is found and released once, in one place (`releaseRegionalSTM`),
whichever path finds it first.

#### A copy of a function arena

`requestRegionSnapshot` and `regionsWith` serve an arena whose ground is a function as they do a recipe arena: the same checks in the
same order, one pinned version, the same two parts a region, the same borrow. What differs:

* **Limits that can never serve one.** Under a query limit of fewer than four regions (`specQueryRegions`), or an edit bank of fewer than
  two reader pins an arena (`ebsReadersPerArena`), every copy of a function arena is `RefusedInvalid`, decided from the configuration
  with the region set's validity, before any busy refusal; nothing is created and the generator is not called.
* **The ground.** The copy holds the packed chunk of each copied region that has a level between the stated ones: the very chunk the
  arena held, shared, never packed again. `regionSnapshotGround` answers `RegionHeld` with the kernel's `HeldGround` over those chunks,
  which `cellAt` reads with the region's `regionChanges`; `regionCell` does the same. A chunk the arena lets go of stays alive in the copy.
  No read of a copy calls the chunk function or the sky-level function, and neither runs for a copy on its caller's thread or the owner's.
* **The asks.** The build asks for chunks with an explicit query, one part of one region at a time, at most four chunks and no cell: the
  region's own, and for its knowledge, in eight corner parts, those across the faces a part's cells can lie on. An ask ends with its part, or
  with the build. What it loads is explicit work, reveals as any load does, and may stay in memory afterwards, also after a copy that
  failed or was cancelled. An ask refused for room holds nothing and is made again when room is freed; a copy is never refused or failed for it.
* **Knowledge** is the region query's, one evaluation a tile over the part's analysed chunks, in [the hand](#function-arenas) as above. Its plan
  is cell by cell, so the build reads no column beside a region ahead of its evaluations.
* **The pin.** A build keeps its one pin while it waits for chunks, for the hand and for room, with the labels of the version it pinned.
  It takes the pin only where one pin of the arena is left that no such build holds. There is one exception to the held pin
  (`copyMove`): a build lets go exactly when its ask was refused for room, its own arena owes maintenance before any other
  work of the slot, and the store version it pinned is older than the committed one. Its pin could then hold up the maintenance, and the
  maintenance the work that holds the room. It gives up the pin, what it copied, its ask and the hand in one transaction, and its
  request is an ordinary read waiting to start: it starts from the beginning in its turn in the line of reads, whether the maintenance has
  published, is pending or is held up by a pause. The copy carries the version and labels of its last start. A build pinned at the committed
  version holds no page back, so it waits for room with its pin.
* **Its charge** is the recipe form's with the chunks: the reservation (`generatedRegionSnapshotReservation`) is a 144-byte record, for each
  region the 66,832 bytes above (107,792 in an arena that may hold exact corner contents, each of the 8,192 runs at eleven bytes), the largest packed chunk and the 80 bytes that hold one in the copy, and one region's build scratch. The footprint counts each chunk's accounted bytes and those 80. The generator's own value is
  the incarnation's, shared, and not counted. Under the default 16 MiB, beside one idle open arena, the largest copy admitted is 158 regions.
* **Failure.** A chunk the generator refuses, or a game function that throws for it, settles the copy `Failed (Generator (ChunkRefused …))` or
  `Failed (Generator (ChunkThrew …))`, and what the request owned returns: its slot, hold, reservation, pin, ask and analysed chunks. A
  cancellation is decided at once; a claimed call or analysis ends when its worker reports. A page that fails makes parts unavailable, as
  above, also where it fails the load of another request that was bringing the copy's chunk: the copy asks for the chunk again, in a load that
  reads no page, and its own reads decide what is unavailable. An evaluation that names a chunk its part did not ask for is a defect of the service: the copy settles `HostFailure` and the
  defect is recorded.

### Edited regions

`editedIn svc lease regions` (`editedWith` on the settlement seam) asks, for each of at most `specHoldRegions` whole regions
(16 × 16 × 32), whether an explicit edit has changed a cell of it since the arena opened, and answers an `EditedAnswer`: the arena
incarnation, the content revision of the one committed version it was read from (`editedContent`) and one yes or no for each region named,
in the order named (`editedRegions`, `regionEdited`).

* **What yes means.** A region answers yes once a removal, a narrowing, a placement or a replacement has changed a cell of it, and stays yes
  for the arena's session, also after every changed cell is restored to its source cell. Discovery, joins and splits of runs, a closure's
  re-stored runs, folds, spills and reclamation change no answer.
* **The mark.** The answer is the region's mark, a record of the links tree (see [the indexes](#the-indexes)) that an explicit edit writes
  once, in its own transaction, for the region of each cell it changes, and that nothing deletes. A sealing replacement prepares its marks in
  its private candidate, so its switch publishes them and writes no page; a build that is abandoned or overtaken publishes none. A reader
  pinned at a version reads that version's marks.
* **Residency is not asked.** The answer is one point lookup of the region's mark, so it is the same for a region that is resident, was
  evicted or was never loaded. The read demands nothing of the model: it loads no region, discovers nothing, and changes no residency,
  recency or revision, and it reads no run.
* **Admission** is the regional snapshot's, for its set: `RefusedInvalid` for an empty set, a duplicate region, a region of unsupported
  coordinates, more than `specHoldRegions` regions or any set under an extent smaller than a region, and the usual authority and closure
  refusals. It takes a command slot and the request's record, charged 128 bytes and 128 for each region it names (256 bytes and 128 for each
  region when its host prepares its settlement, `endpointPrepare`), until the answer is taken, or, once cancelled, until its read has drained; no hold, reservation or retained-bank charge for copied content. It adds no limit of its own.
* **The read** is a pinned read on one reader pin: for each region in turn one lookup of its mark (`startEditedBuild`), down one path of the
  links tree. Its work follows the regions named, never the edits the arena holds elsewhere. A quantum ends at a wait and at the end of a
  region; a page that has not arrived keeps the request pending, and temporary pressure keeps the read to start again once it has changed.
* **Failure.** A page that fails or reads back invalid fails the request with the storage failure and pauses the arena for its cause, as for
  any read. It is never answered no.
* **Settlement.** The answer is labelled with the version it read and is never recomputed: a version committed during the read is wholly
  excluded, and staleness is the consumer's to judge. The request's record keeps one form of the delivery and nothing else until its host
  takes it: the answer, or, for a host that prepares its settlement (`endpointPrepare`), the settlement prepared outside every transaction
  before the host is told it is ready, never both; the arbitration runs only that. The region count the record is charged for is the
  read's own, so no transaction walks the answer. A preparing host's value keeps alive the boxed answer the engine handed it, which the
  further 128 bytes cover; the host's callback and its own state are the host's, as its endpoint is. The request is removed with its result
  like any read's.

## Closure and shutdown

Closure order: close admission first, withdraw demand, settle or cancel pending
requests at bounded safe points, retire outstanding work, join the owner, and release
the stores only after the borrowers finish.

* The parent session's admission dominates every gate. It is read at admission,
  inside the commit arbitration and wherever the service settles a request with an
  outcome it decided (an answer, a failure of its work): once it closes, no such
  outcome is delivered, the owner closes the service, and the close settles every
  accepted request with one terminal outcome.
* **Effect and record are not separated by an asynchronous exception.** The owner's loop
  runs masked; only its deliberate wait for work is interruptible. Each storage effect (a
  job submitted, cancelled or taken, a backing opened or closed) and its record in the
  owner's state are made with no interruptible point between them, so an owner that ends
  has recorded every job it started; while its slot's run holds a job in flight (a write
  holds page images under the transaction's staging credit) the slot and its credit stay
  reserved.
* **Generation workers.** They start after the owner, through the `Supervisor` in `Ports` with the owner's policy, and the service
  is constructed only once each has acknowledged; a worker that exits before then fails the construction, which closes the service
  and stops and joins the owner and the workers started. Each registers a guard in its scoped startup that runs on every exit: in one transaction it closes the service as
  `closeService` does and lets go of the call it had claimed. The closing transaction, whoever runs it, removes every unclaimed call
  and ends its jobs; a call is created or claimed only while the service admits, its parent session included, so each is taken by the close or by a
  worker. A claimed call runs to its end, never interrupted, and the jobs waiting for it keep their credits until its worker lets
  go, which ends them. A job ends in the model in the transaction that ends its call (acknowledged when cancelling; failed, with
  nothing stored, when a read the owner withdraws only at its safe point still keeps it running), so its every credit returns then. The end of the scope waits for the workers with no deadline, as for the owner and borrowers, and not for a caller's sky-level
  call.
* An attach through a creator lease (`attachArenaFrom`, `attachArenaFromWith`) gives the requesting client its own lease on the arena
  incarnation the source names, with no name to resolve. The source must be a live owner lease of the same service, checked when the
  request is admitted and again where the lease is issued. The new lease is never an owner lease, whichever client asks: releasing it
  never closes the arena, and growth and retry through it are refused. It counts against the lease bank as any attach does, and a
  declined or cancelled request leaves no reservation and no lease. `creatorLeaseSTM` answers whether a lease is now a live creator lease.
* Releasing a lease cancels the requests made through it. Releasing the creator's
  final owner lease, or ending the creator, closes the arena even if attached leases
  remain: other clients' requests settle `arena_closed` and their leases answer
  `arena_closed` until released. Replacement is close plus a fresh incarnation.
* `withTerrainService` builds the service in a `withResource` scope whose release is
  non-blocking bookkeeping (close admission, settle what is pending). The drain is in
  the protected boundary around the body, outside that release: it waits for **both**
  proofs, the owner worker's own terminal acknowledgement (`OwnerControl`'s
  `awaitOwnerEnd`, so nothing of the owner, its logging included, still runs) and no
  outstanding borrower, with no deadline, detach or timeout. The owner's
  start, the body and the drain are one masked region (the start's own wait is
  interruptible, and the foundation's start drains a worker it could not
  acknowledge), so there is no window between a started owner and the drain that
  joins it. The drain survives *any* exception delivered while it waits, of whatever
  type (a cancellation can deliver any): it is remembered with its context, not
  obeyed, and delivered after the drain and the body's own failure, with its context, is the one
  that propagates. The owner's cleanup is installed before its first fallible step and, whatever
  ended the owner, retires every in-flight account at its terminal safe point:
  each cancelling load is acknowledged and each committed victim's release is finished, so no reservation outlives it (a
  hold still outstanding keeps only its own arena retiring until released).
* Reporting is tracked **per defect**: a defect the owner is about to throw is marked
  reported, and every other unreported one is attached to it, so nothing hides behind
  a later failure.
* A defect recorded where nothing could throw (a host settlement callback that
  failed inside a closing transaction) never hides: every settlement is still
  attempted, and then it reaches supervision whatever the owner ended with: as the
  owner's failure when it would have returned, or attached to its failure as cleanup
  evidence (`composeCleanup`) when it had already failed.
* **Nothing ready is starved by work that cannot progress.** The chooser offers a piece of
  work only when its step would change something: a commit's arbitration and the chooser ask
  one question (`commitWaits`), so an older open whose host is not eligible holds a younger
  one back without either being chosen in vain, and a storage wait that is met is ready work
  in its turn. An arena whose removal needs maintenance first (its loose list or its
  retirement backlog past its bound) offers only its reclaim, ahead of every fairness choice,
  and its other removals and discovery wait until that reclaim publishes; a reclaim that finds
  nothing to do while so marked is a defect.
* **The fairness rule.** Staging, commits, retries, load dispatches, the backed steps
  (opens, pinned reads, the slot's transaction, grants and file closes) and the reveal
  chains' own steps (those that take no slot and start no read: a piece taken in hand, an
  ask, an analysis started, a piece's end, the bookkeeping of the passes and the line) take
  turns whenever two or more are ready: each ready kind gets one quantum in every six,
  whatever the others are being fed (`stateTurn` hands the next choice to the kind after
  the one that just ran). A continuous stream of new, cancelled or replaced reads cannot
  starve an eligible commit or a queued load: a load's read that cannot start waits in the line of
  reads (see Ordering), and starts first come, first served. A retry pass is run only when it can matter
  (a registered view has pending demand, or a request waits to be admitted again); a
  freed credit alone does not make one. Within commits, and for the slot, the per-arena
  admission order holds (see Ordering); waiting pinned reads start first come, first served
  (see Ordering), and ready pinned reads are stepped in turn; the model's round-robin and aging
  choose among loads.
* **The retained-bank reservation.** Every request reserves one result record
  (`resultRecordBytes`, 160; a cell, surface, knowledge or regional snapshot read's
  `readRecordBytes`, 384, and a column read's `columnRecordBytes`, 384 and 96 for each run its answer can hold, until it settles) in the retained bank when it is admitted, because
  every request can come to hold a record the model does not charge (a result not yet taken,
  a wait to be admitted again). The reservation is simply kept through such a transition, so a wait
  never adds to a full bank; only a settled read, whose record the model still charges,
  holds none.
* **Readmission.** When a commit supersedes a pending request's revision it is admitted
  to the model again. Every refusal is classified: temporary pressure keeps the request
  waiting, and it stays charged (a command slot and a retained record) until it is
  readmitted or ends; a permanent refusal (its demand left the configured extent, its
  arena ended) ends it at once with a typed failure
  (`Superseded`, or `ArenaClosed`). Nothing waits on a refusal that will not clear.
* **R1: credits are released only at the owner's safe point.** A request's model record
  owns its command slot, staging and growth credits, and the arena's
  retirement gives back everything its requests hold. They are released through one
  function, `withdrawRecord` (and `retireArenaRecord` for an arena), and a release
  never touches credits that running work still uses. The owner runs a preparation
  (`running`, which records `stateRunning`) with the request's captured values; while it
  runs, a cancellation, lease release, client end or closure ends the request for its
  holder at once (the outcome is decided in the transaction that finds it) but the
  request becomes a ghost: the table forgets it, the model keeps its record, and
  the service keeps its reserved record, so no admission can spend them. The safe point
  (`safePointSTM`, run when the preparation ends, however it ends, and again by the
  owner's terminal step) is the only other code that issues those events: it withdraws
  the ghosts, then retires the arenas whose retirement waited. The release sites this
  replaces: `releaseReq` (every settlement: cancel, retire a result, lease release,
  client end, closure), the removal's `retainResult` at commit, `resubmitSTM`, and
  `closeArena`'s retirement. Releases that cannot overlap a preparation (victims,
  job acknowledgements, holds, camera demand) run on the owner thread
  or touch no request's credits, and are unchanged.
* **R2: a capacity refusal is never terminal.** A `Busy` refusal leaves the item pending,
  reconsidered whenever capacity is returned. The refusal sites: admission returns it to
  the caller and creates nothing; a read superseded by a commit and refused on readmission
  waits, charged, and the retry pass reconsiders it; a camera demand the model cannot yet
  admit stays pending in the model and the retry pass reconsiders it; a grant that does not
  fit waits for the cache reads in flight hold. Only refusals that can never clear (the
  arena is gone, the demand left the extent) end an item.
* **Diagnostics never decide.** A defect is thrown with a failing logger's failure attached
  as cleanup evidence, never replaced by it; a logger that fails on a routine record is
  itself recorded as a defect and the work goes on.
* Every release path steps the model through one function that says which events
  may have returned credits (`freesCapacity`); what waits for capacity (pending
  camera demand, a request waiting to be admitted again) is retried after each, so
  a release can never be a missed wake-up. The owner returns only when the service is closed, no
  borrower is outstanding, nothing is left to settle and it has been asked to stop
  (`OwnerControl`, returned by the `Supervisor`): a supervised service that returned
  on its own would be an unexpected exit, so an orderly close ends only at a stop
  request, and a parent session that closes first leaves the owner waiting for it.
* A settlement callback that fails during closure is recorded as a defect and does
  not stop the remaining requests from being settled.

## Expected failures and refusals

| Condition | Result |
| --- | --- |
| Duplicate name | `NameInUse` (settled) |
| Absent name, or a pending open, on attach | `NotFound` (settled) |
| Source lease of an attach-from-lease that is gone, ended, or whose arena closed (at admission or at the commit that issues the lease) | `NotFound` (settled) |
| Source lease of an attach-from-lease that is another service's, or a live lease that is not an owner lease | `RefusedAuthority` |
| Arena incarnation closed, through a well-formed lease | `ArenaClosed` (settled), no work admitted |
| Stale content precondition | `StaleView` (settled), nothing changed |
| An operation identity held for a different request; a fresh identity with no free receipt slot, or an identical request still in flight | `IdentityConflict` (settled); `RefusedBusy BusyReceipts` (see [Edit receipts](#edit-receipts)) |
| Invalid source definition | `Definition` (settled), no name claimed |
| Column answer over 1,024 runs | `TooLarge` (settled), never truncated |
| A narrowing that is no narrowing: air, a corner solid of mask 0, a target that equals or adds a corner | `RefusedInvalid` before admission |
| A narrowing or replacement whose observed cell is not the cell now, or whose precondition is stale | `StaleView` (settled), nothing changed |
| A replacement that is no replacement: a corner solid of mask 0, or a cell of a material the source does not declare | `RefusedInvalid` before admission |
| A replacement that adds solid where it could sever a way through | Not a failure: it [seals](#conditional-replacement). `MaySeal` is no longer produced |
| A removal, narrowing or replacement whose published change would not fit what is left of a discovery limit (pending obligations, retained bytes) | `AtCapacity` (settled) naming the resource: nothing changed, its credits and receipt reservation released, no pause. The service never retries it; the caller may submit the edit again. It counts as an explicit grant of the writer, so queued edits do not keep discovery from its turn. Internal work that does not fit stays pending until the committed version moves |
| Column range over 8,192 levels (refused in constant time, before any region is enumerated), a name that is empty or over 256 characters, a borrow naming more regions than a hold may, coordinates outside the extent | `RefusedInvalid` before admission |
| A regional snapshot or an edited-regions read naming no region, a region twice, a region of unsupported coordinates or more regions than a hold may | `RefusedInvalid` before admission |
| A page an edited-regions read needs fails or reads back invalid | The request fails with the storage failure and the arena pauses for the cause; never a region answered no |
| A page a regional snapshot's build needs fails or reads back invalid | The parts that needed it `PartUnavailable` (never air, fog or the source), the arena paused for the cause as for any read, the snapshot settled; other regions unaffected |
| Forged, foreign, released or wrong-service authority | `RefusedAuthority` before admission |
| Bank, slot, arena, lease or view cap | `RefusedBusy`, nothing created |
| An identity, or a content, knowledge or store revision, that would wrap | `RefusedExhausted` before admission; an edit admitted before that settles `Superseded`; internal work whose next commit would wrap stops |
| The arena's allowance cannot take the next transaction beside the protected reserve; a page write or read fails; a page reads back invalid | `storage_full` / `storage_io` / `storage_integrity`: the arena pauses for that cause, its uncommitted removals settle with it and new ones at once while it holds, its committed terrain stays readable, other arenas continue; growth clears only `storage_full`, an explicit retry re-tests the recorded pages (a read again, a write by a probe it abandons) and clears, at its own publication, what it verified, and no failed removal is ever repeated |
| An open on an unqualified filesystem; a reservation that fails; a source past a compile bound | `storage_unsupported` / `reservation_failed` / `source_complexity` (settled), nothing published, the name released |
| A smaller growth | `storage_size_not_increased`; an equal one succeeds unchanged |
| Over a function arena: a specification `withGenerated` refuses, or one that throws while the open makes it; a chunk `packChunk` refuses; a function that throws while a chunk is packed; a read's own column's sky level outside the stated levels or throwing | `Generator` (settled) with `SpecificationRefused`, `SpecificationThrew`, `ChunkRefused region failure`, `ChunkThrew region` or `ColumnSkyFailed column`. The model decides which requests of a failed job settle; every credit returns, nothing of the chunk is held, nothing reads as air, the arena is not paused, and a later job gets a new call. An asynchronous exception propagates in the thread it reached instead. The exception's text goes to the log |
| An open over a generator when the chunk figure is below `maxPackedChunkBytes`; a regional copy of a function arena under [limits that can never serve one](#a-copy-of-a-function-arena): a query limit under four regions, or fewer than two reader pins an arena | `RefusedInvalid` before admission, nothing created |
| Preparation failure (unexpected) | `HostFailure` (settled); the previous state is kept |
| Accounting defect after valid admission | `HostFailure`, a recorded `AccountingDefect`, and the owner ends |
| Provider defect: a settlement, readiness or eligibility callback that throws | A recorded `ProviderDefect`, nothing committed or staged, every request settled once, and the owner ends |

An accounting defect or a provider defect ends the owner, which surfaces through
supervision; it is never reported as busy and never as air. Diagnostics carry
bounded arena, request and revision context, never a per-cell stream.

## Bounds

The banks are those of the residency model (`defaultLimits`: 256 MiB resident,
128 MiB CPU staging, 128 load jobs, 256 queued commands; its edit bank charges only a
pending removal's record, as nothing is retained). The store's edit bank (48 MiB cache,
8 MiB staging, 8 MiB control) is validated at construction to hold the worst transaction
beside every configured reader pin and one read's result page and transfer buffer, so some
read is always funded, and its control account the store's minimum beside the storage
service's own records at their most (every job record at its largest, one per backing up to
the arena cap, every kept failure: `maxRecordControlBytes`) and the 557,056 bytes held for parsed B-tree
nodes. Every call that parses them, a reader's or a transaction's, runs on the owner's thread, which
holds that one reservation, so no reader's credit includes them. A closed arena does not count in the
cap; its record is held only until its file is closed, which is work in flight. A held close (a failed close where it is not established to release
the descriptor) keeps its record to the service's end and is not bounded: if held closes take the
room, the next transaction that can never be funded, or a submission refused with nothing in
flight, is a recorded defect, never a wait. The compile account is every other arena's per-arena bound (16 MiB
of connectivity plus 32 bytes per node: 18 MiB) plus one compilation's 48 MiB peak, 102 MiB
for four arenas, and a configuration it cannot hold is refused. A source the compiler
accepted before can now be refused at that bound: a column of 1,024 one-level patches two
levels apart compiles to 16,777,224 bytes and is `source_complexity`.
The compile account and the source it compiles are frozen legacy: they gain no feature, are unsupported, and are kept so that existing content runs. No example of this package covers the account, and one opens a recipe arena, to have it refuse three cells: the suites stand on ground stated by a function.
The service gives its model the configured chunk figure (`limitChunkBytes`, `maxPackedChunkBytes` by default), so the model's
minimum budgets include it, and a configuration whose staging after the retained allowance and the analysed chunks' reservations (two
of `analysedChunkBytes` for the chains and 16 MiB for the request in hand, when the chunk figure is not zero) is below that
minimum fails construction.
A chunk figure of zero starts as before, serves recipe arenas and refuses an open over a generator. The number of generation workers is
the one figure a function arena adds.
The service adds the approved caps of four arenas, 64 arena leases and eight views,
a snapshot backing bank carved from the staging bank (see Snapshots; a regional snapshot names at most
`specHoldRegions` regions and is charged there too),
and uses the source (256 KiB, 8,192 authored runs) and query (1,024 runs, 8,192
levels) limits of `hetoimasia-terrain`. All are configurable through `Config`
within the model's minimum-budget rule.

### Every limit counts every state that holds the resource

A limit is checked against what is held, in every state, until the release has
actually completed (owner directive, round 10). Each service-wide limit is computed by
one function, and `inspectLimits` (the `LimitRow` list) sets each count beside an
independent enumeration of the entities holding the resource; `inspectInvariants`
requires the two to agree and the count never to exceed the limit.

| Limit | States counted | Function |
| --- | --- | --- |
| Arenas (four) | live arenas; pending opens (admitted, not settled); **retiring** arenas (closed, an outstanding snapshot or an unfinished release keeps them in the model) until the model reports their retirement complete | `arenaUse` |
| Arena leases (64) | every lease record, live or revoked, until it is released; pending opens and attaches | `leasesInUse` |
| Views (eight) | open views, until closed or their client ends | `Map.size stateViews` |
| Clients (256) | registered clients, until `endClient` | `Map.size stateClients` |
| Command slots | the model's accepted commands; untaken results; pending opens and attaches; pending regional snapshots; reads and removals waiting to be admitted again; every ghost (a request withdrawn while its preparation runs) | `slotsHeldHere` with the model |
| Retained bank | outstanding snapshots' backing; regional snapshots' reservations, then footprints, to their release; one result record per request, from admission to take, including ghosts; each receipt table (2,048 bytes), from the admission of its arena's open to the arena's closure | `retainedBankUse` |
| Resident, edit and staging banks, holds, jobs | the residency model's own accounting, whose records (live or retiring arenas, ghosts, running preparations) stay charged until released at the owner's safe point | the model's `chargeCheck` and invariants |

The enumeration reads the model's arenas, each client's lease and view sets, and the
request and ghost tables, so a state that one count forgot is a disagreement, not a
silent over-admission.

Identities (clients, leases, requests, the admission sequence, arenas, views, holds) and
content revisions are checked 64-bit counters; the residency generation saturates. The last value is never issued, and an admission that would
need it is refused before any work (`RefusedExhausted`); a replacement whose final cells are all its observed ones needs no further content revision.

## Invariants, traced from admission to release

Counts alone do not prove safe ownership. Each item below names where it is
admitted, what holds it, every way it is released and the example that exercises
that exit. `inspectInvariants` checks the structural rules after every example: the
model's own invariants and charge rules, the two-way agreement between the request
table and the model's records, lease and name consistency, no arena both live and
retiring, the borrower count against the model's holds, every tracked view demand's failed
regions and arena against the model's view (a demand whose arena has closed, or whose view the model no longer holds, keeps
nothing), and every service-wide limit's count against the entities that hold it (retiring arenas included).

| Item | Admitted by | Held in | Released by | Exercised by |
| --- | --- | --- | --- | --- |
| Reservation (command slot, record, interest, staging and growth credits) | `SubmitQuery` / `SubmitRemoval` / `SubmitReplacement` in the admission transaction | The model's request record | `Withdraw` on settlement, cancellation, closure or a read being taken; `RemovalCommitted` or `ReplacementCommitted` at a commit | Races, Closure ("returns every credit"), Offload |
| Transaction (the slot and its edit-bank credits; the store's claim) | The grant; the store's admission of its plan | `stateSlot`, the store's active transaction | The decision, or an abort once its job has returned | the backed ending-path sweeps |
| Pinned read (a pin and its credit) | A gather's start | `stateGathers`, the store's pin | The transaction that removes the gather, once its read has returned | the backed ending-path sweeps |
| Pending open (arena slot, lease slot, name claim) | `admit` | The request table and the name map | Commit (becomes an arena, a lease and a live name) or termination (cancel, client end, closure, session end) | Closure ("pending open"), Races |
| Arena and lease | The open commit | `stateArenas`, `stateLeases`, the client record | `releaseLease`, `endClient`, `closeArena`, `closeService` | Closure (names, leases and authority; limits) |
| Queued command | `admit` | `stateRequests` (Waiting, then Staged) | Settled by commit or termination in one transaction; a read stays Done until taken | Races, Closure, Lifecycle |
| Staged edit | The owner's staging transaction | The request's `Staged` phase, tagged with incarnation and revision | Commit, or recomputed when superseded, or terminated by cancellation or closure | Races, Revalidation |
| Load job | `Dispatch` | The model's job record and slot | `JobCompleted` (published or discarded), `JobFailed`, or `JobAcknowledged` after its interests are gone | Budgets ("safe point"), Closure |
| Victim | An admission's eviction set | The victim queue and the model | The owner discards the detail, then `VictimReleased` | Offload, Budgets |
| Snapshot hold | `AcquireHold` | The model's hold, the borrower count and the snapshot backing ledger | `ReleaseHold` on every exit of `withSnapshot`; closure waits for zero | Budgets (snapshot), Lifecycle (borrower) |
| Regional borrow (copied hold, reservation then footprint, borrower) | `SubRegions` in the admission transaction | The model's copied hold, `stateRegional`, the borrower count | `releaseRegionalSTM`, by the owner of the moment (see [Regional snapshots](#regional-snapshots)); closure waits for zero | Regional |
| Tracked view demand (identity and failures) | `setViewDemandTracked` storing a description | The view's registration (`viewTracked`) | The next successful replacement through either setter, `clearViewDemand`, `closeView`, `endClient`, `closeArena`, `closeService`, each in its own transaction | FunctionGround ("a tracked demand keeps each failed region's original failure", "the views still sharing the held load"), Backed recovery ("view load failure") |
| Defect | Detection | The bounded defect record | Never; read by inspection | Races, Lifecycle |

## Tests

`hetoimasia-terrain-runtime:terrain-runtime-tests` is the non-optional CPU group
`test.terrain-runtime`:

```sh
cabal test --project-file cabal.project.cpu hetoimasia-terrain-runtime:terrain-runtime-tests --test-show-details=direct
```

The store's long families run at bounded representatives, the pure ones in parallel, and a large fixture is built by the
first example that reads it; the rule, the time budget and the optional full-depth probe
(`hetoimasia-terrain-runtime:terrain-runtime-full-depth-tests`, group `test.terrain-runtime-full-depth`) are in
[the classification policy](../../docs/test_classification.md#the-suites-budget-and-its-parallel-group). A new example joins
the parallel group (`Test.TerrainRuntime.Parallel`) only if it touches no file, thread, clock, runtime statistic or shared
mutable state.

No example opens an arena or a store over a recipe, and no client does: every ground of the suite is stated by a function.
What only the frozen recipe has (a sealing replacement, a closure's build, the compile's bound and account, the validation
of a recipe at an open) has no example.

`Test.TerrainRuntime.Hardening` includes an owner interrupted at each phase of
its work (a load, a read's capture, staging, the commit boundary, the slot's grant, a
victim's release), after which nothing may remain reserved, running or retiring.

`Test.TerrainRuntime.Interleaving` runs a randomized interleaving of submit, cancel,
grant, release, end, edit, borrow and view demand (four seeds a family, 300 steps each, the
sequence a function of the seed) beside the running owner, checking after every step
that the structural invariants and the model's charge rules hold and that no defect
was recorded, and at the end that every accepted request reached exactly one terminal
outcome and every bank is empty. The fourth family, of four seeds, runs under tight
service-wide limits (two arenas, five leases, two views, three clients) and, after
every step including those taken inside a held borrow, requires each limit's count to
equal the entities of every state that hold it (a closed arena whose snapshot is still
borrowed included) and never to exceed the limit. `Test.TerrainRuntime.Limits` holds a
borrowed snapshot across arena closure and checks that the arena still occupies its place
until the borrow is released. The model-backed banks are checked too, in every run, under the owner's
accounting rule: **nothing is ever under-charged**. The model must charge at least what the
service holds, for every bank, slot and arena in every state, and exactly only where the
issue states an exact charge (a request's record, a removal's reservations, the slots and
holds); over-charging is allowed where the model is conservative by design. `Test.TerrainRuntime.Usage` states what each bank and
slot must hold from **the service's own data**, never from the accounting model's fields.
`inspectCensusSTM` (read-only, for verification, used by no production caller or decision; read in one
transaction with the model) reports, from the service's own structures, the bytes each
arena's resident detail holds in every vertical region (a region's fixed metadata, an index
entry per column and each segment's metadata and payload, measured on the `Resident` value),
each arena's retained-changes bytes, live or retiring, every request the service holds
(table and withdrawn ghosts) with whether it holds a removal reservation, its
outstanding snapshots, and **the service's record of the work it runs and holds**. That record
(`RunningWork`, the owner's ruling of 2026-11-08 on the issue, comment 6728512155) is written in the
transaction of the model event it mirrors, and no production decision reads it:

* **every accepted load job**, from its admission to its report (completed, failed or acknowledged),
  whether it is running, queued or waiting for victims: the resident reservation and the scratch the
  model **granted** it at that moment (404 and 1,200 for a one-cell read in a fresh region), so a later
  reduction while the job still holds them is seen (a stability check of the model against its own grant,
  not an expectation); and, once the owner **runs** it, the **least the job holds**, worked out from the
  coverage the owner is given to load and the data layer's own sizes and not from the model's cost
  functions (a column index entry is 48 bytes, a segment 32 of metadata and at least 2 of payload, the
  scratch a 256-byte frame, four bytes for each cell it decodes (the whole segment each interval merges into, at most 32 cells and at most the extent's levels in a column) and the removed runs of every column it touches over the
  region's 32 levels, 32 runs of 24 and a column entry of 48 for one cell: 82 and 1,200) together with the load-job slot (1 from its
  dispatch, 0 while it waits: a waiting job holds only a promise, so it contributes no expectation). The
  owner marks a job it runs and ends it with its report, so a model that forgets a running job is seen;
* the **preparation** the owner is running (for each cell an edit writes, its resident growth, 66 bytes, staging, 576 (94 and 3,412 in an arena that accepts exact corner contents), and
  edit record, 72; and the command record it reads under), from its start to the owner's safe point;
* each outstanding **borrow**, the regions the snapshot handed out covers and the **accounted bytes it backs**
  (its payload, segment metadata and column index entries, measured on the snapshot value at hand-out, never
  read from the retained-bank ledger), until its borrower releases it, whether its arena is live or closed and
  retiring behind it; and each **view** with an accepted demand and the regions that demand describes
  (admitted and pending, from the receipt): the service's own account of what it lent and accepted.

Every inspection type (`Census`, `ArenaCensus`, `RequestCensus`, `RunningWork`, `JobWork`,
`PreparationWork`) is abstract with read-only accessors that are functions, never field
labels: an external client cannot construct, forge or update one, and none carries an authority, a handle
or a snapshot. Reading them takes no hold, interest or reservation and changes no residency, LRU order or
scheduling. The check requires: each region charged at least what its detail
holds, and no region held by the service with no model record (nor charged, unless
evicting, when the service holds none; over a function arena a region listed with a chunk and no
detail is no such charge, and `inspectInvariants` compares the chunks held with those charged); the model charging no handoff duplicate for any region
(nothing is transferred); a removal's resident growth at
least the worst case of a segment (two bytes and a tag bit a cell for a dense segment, 68, less the two bytes
of a uniform one) and its edit and staging reservations as stated; the staging bank's
request records exactly what the service's requests hold; the command slots exactly the
service's requests that hold a model record; and the snapshot holds exactly the service's
outstanding snapshots. The running work is compared in its own amounts, entity by entity and bank by
bank: every job the owner runs must be charged at least what its coverage needs, and every accepted job, running or
waiting, at least its grant less the reservations the model has returned to it (its region's record, its chunk
figure), both read from the model and neither re-derived (a charge one byte short of that fails, as does a waiting
job whose charge was released early); the load-job slots at least the jobs the owner runs; the resident bank's
reservations (counting what still waits for victims) at least every job's plus the removals' growth;
the staging bank's reservations at least the removals' staging plus the running jobs' scratch; the retained-snapshot bank at least the backing of every snapshot handed out and still borrowed (per snapshot and in total, live and retiring incarnations alike) plus one record for each request the service holds; the view pin slots zero (the service never pins a view's revision); the service-wide limits (arenas, leases, views, clients, command slots, the retained bank) against enumerations that read only the service's own structures; the model must still hold, with its growth, the request the
owner is preparing; each borrow's hold must name at least the regions of the snapshot handed out and
each view's description at least the regions of the accepted demand; and the staging bank's
occupied bytes at least what the service's own records need (the request records, one interest for each region
each held request demands, one hold record for each region each borrow covers and each view's description). A camera demand's interests exist only in the model's own records, so they are not claimed;
the ledger is also compared exactly with the model's own entity lists (consistency of the model with itself,
named as such, not an independent expectation). These comparisons
run after every step of the property, inside every held borrow, at every job (where the record
must also show the job running, with a slot and non-zero amounts, but for the detail reservation
of a job that loads a chunk alone) and, with releases
injected, inside the preparation hook right after each cancellation, lease release or
client end, before the owner resumes. The property ends with every bank, occupied as well as reserved,
every slot and every arena at zero: no charge outlives its holder.
`Test.TerrainRuntime.Oracle` pins the record's literal amounts at a gated job (running and waiting),
preparation, borrow and view, and holds the controls that must fail: a model that charges the running job
1 byte of resident and 1 of scratch instead of 404 and 1,200 (and one byte short of each figure), a waiting job
whose 404 and 1,200 were released while another job runs (and one byte short), a job the model forgot while it
runs, a 64-byte handoff duplicate charged that the owner never holds, a preparation whose request the model dropped
or for which it reserved no growth, a borrow's hold shortened from two regions to one (the staging charge with
it) or dropped, a view's description shortened or dropped, a model rebuilt without the arena beside the
service's real census (every bank it uses disagrees), and two arenas' resident charges swapped. It also shows that
reading the census changes neither the model, its clock, its requests nor its limits, and that an arena with
committed edits returns every account when it retires.
`Test.TerrainRuntime.Budgets` pins D-42: a twelve-region camera demand over a resident bank of about two
regions is admitted best effort with a pending remainder (asserted, so the example cannot pass
without capacity pressure), and an explicit query and a removal are admitted and complete
while that demand stays registered and is never withdrawn.
`Test.TerrainRuntime.Limits` pins the examples: with the default limits, four closed
incarnations each held by a snapshot refuse a fifth admission; exactly one borrow is
released, three stay outstanding, and a replacement is admitted (and a further one is
refused again); and a transaction's write in flight, a removal's reservation and a borrow
are all accounted together.

The examples drive the production service. A **gate** is an `MVar` the owner blocks
on at a named point (`Probe`), so an example decides which side of a race wins by
what it does, not by how long it waits; no example sleeps. Every thread an example
starts is owned through `Test.Support.Owned`, and every wait is bounded
(`Test.Support.Bounded`). Expected cell values come from an independent model that
shares no code with the library. The suite is built `-threaded`. Outside the pure parallel group every
example runs on one capability, in place. The examples whose guarantee depends on concurrency run once more, last, on two
(the pass's count, [one setting](../../docs/test_classification.md#the-multi-capability-pass)); an example that checks a
settled value, a refusal or a delivered footprint does not. `Test.TerrainRuntime.Concurrent` declares which are which, fragment
by fragment, with the reasons. Nothing else runs on more than one capability. `Test.TerrainRuntime.Opacity` compiles clients outside the
package through `Test.Support.ExternalClient`: one composes the public service, and
every attempt to name an authority, snapshot, service or inspection-type constructor, forge
one, rewrite a snapshot or an inspection value (the census, its arenas and requests, the
record of the owner's running work) with record-update syntax or import a private module is
refused for the specific diagnostic that names the cause. Retained gated traces with before and after
accounting are in
[the TRA-4 evidence](../../docs/removed_records.md).

## The temporary store (TRA-20)

The store is the **pure model** of the disk backing of design P-15 (D-40, D-41,
D-43, D-52, D-59): the private page format, the copy-on-write indexes over it, the
allocator and retirement work, staged transaction planning, pinned readers,
reclamation, the allowance and its growth, and the edit bank's storage-aware
admission. It performs **no file I/O, starts no thread, runs no STM and reads no
clock**. The service above drives it (one owner thread, the storage backend's workers).

| Surface | What it is |
| --- | --- |
| `Hetoimasia.Terrain.Runtime.Store` | the narrow public interface: configuration, windows, `Store`, planning, the transaction, readers, growth, feasibility |
| `Hetoimasia.Terrain.Runtime.Store.Admission` | the edit bank's division and its all-or-nothing, backed-only-eviction credits; every cache entry is charged at least a page (`minCacheEntryBytes`) and every grant at least 128 bytes in each account it draws on (`minGrantBytes`), so no number of tiny credits holds records the ledger does not show |
| private library `store` (`store/`) | the codec, trees, allocator, planner, state machine and, since TRA-21, the edit bank's admission (`Store.Internal.Admission`, moved here unchanged so the storage backend can charge it without a dependency cycle; the public `Store.Admission` re-exports it); visible to no client; this package's suite reaches it to check them against independent references |
| `Hetoimasia.Terrain.Runtime.Storage` | the storage backend's narrow public interface (TRA-21): the service, opaque handles, jobs, outcomes and typed failures |
| private library `storage` (`storage/`) | the backend's native shim, file layer, volume qualification and service; visible to no client; this package's suite reaches it to drive the production adapter through a seam |

A client, such as the later storage backend, holds a `Store` value, plans through a
`Window` (a bounded set of validated page buffers for one store and one version), writes the pages a `Plan`
names, and reports outcomes:

```haskell
plan <- planRemoval env store window tile      -- or planDiscovery, planMaintenance, planChunk
case plan of
  Pending page  -> fetch it, addPage it to the window, plan again
  ChunkNeeded r -> supply chunk r's ground to the env, plan again (a function source)
  Planned p     -> admit p store            -- one active transaction, claims its pages
                   -- write planPages p; report dispatchWrite / completeWrite
                   -- publish tid store      (the owner's decision) or abortTransaction
  NoWork        -> nothing to append (a no-op appends no history)
  Refused why   -> classifyPlan why           -- busy, invalid, disk, integrity, replan, too large
```

**The caller protocol is a requirement on every consumer** (the storage backend of #663 and the owner of #665
among them). A plan reads through the window the caller gives it, and the window is the only state the caller
carries from one call to the next, so the retry for a window that outgrew its bounds is the caller's, through
the window: when a plan answers `Refused (Capacity (WindowExceeded _ _ | WindowBytesExceeded _ _ | ProbesExceeded _ _))`
the larger unit of work did not fit. The caller builds a fresh window for the same version, `reduceWork old fresh`
(the work the plan may take on, `windowWork`, halves: the pages one maintenance transaction frees, the writes of
one discovery batch), and plans again. The limit counts units of the planner's own work and a planner never does
less than its **atomic unit**: a limit below it means the unit (`windowWorkAtLeast`; `State.hs` defines each unit
once: `maintenanceUnitPages`, one page, and `discoveryUnitWrites`, the three writes of one connection inspection,
which is #661's `worstEdgeWrites`). A standalone removal is one atomic edit and reads no work limit: a window it
outgrows is a hard capacity result, bounded by `removalWindowPages`. The unit needs a bounded window (the discovery
unit holds at most `discoveryUnitWindowPages` at the deepest trees, inside the explicit edit's `removalWindowPages`), so the retry ends in at most six steps with the work done, and never in
`Invalid`, `Integrity` or `Stale`: a driver that follows this protocol exactly succeeds from every starting limit
from 1 to 64 (`Test.TerrainRuntime.Store.Protocol`; the table of the refusals `classifyPlan` maps to `FailInvalid`,
none of which a valid store reaches, is in the evidence); a caller that retries the same window or restarts at the full work gets the same answer for ever (the
failure round 12 found). Every other capacity result either is handled inside the call (`TxnPagesExceeded`,
`TxnRamExceeded`, `ListTooLarge`, `OverlayExceeded`, `BookkeepingExceeded`: discovery halves its writes and
maintenance its chunk) or waits for a reader's release and maintenance (`DiskFull`, `RetirementBacklog`: the
`BlockedByReader` result names the reader), or is the typed refusal of a store beyond its format (`TreeTooTall`).
`Hetoimasia.Terrain.Runtime.Store` documents the same loop beside `Pending`; the suites drive it as a caller
does (`fillRetry`).

**A function source's chunks (WGS-24).** `planChunk env store window region` plans what the kernel's `stageChunk`
stages for the chunk: one candidate in one transaction, the chunk's processed record and what goes with it (its
want dropped, its obligation), at most three record writes (`discoveryUnitWrites`). It changes no cell, writes no region
mark and keeps the content revision. A chunk with nothing to record (`ChunkUnchanged`: solid rock nobody asked
for, or open air) is `NoWork`. A chunk over a recipe environment is `Refused (Invalid ChunkOverRecipe)`: only a
function source has chunks. `planDiscovery` over a function source plans the kernel's batch, its unit at most the
same three writes, and both are proved inside the bounds of a unit of discovery (`discoveryUnitWindowPages`,
`discoveryUnitPagesWritten`, `minimumDiscoveryUnitRam`). A plan that needs a chunk the environment does not
supply, the chunk itself or a processed neighbour whose ground a comparison reads, answers `ChunkNeeded region`
naming it: nothing is planned, and the store and the window are unchanged. This is one rule, made where a
suspended lookup becomes a result, for every plan. Planned again with the chunk supplied, the plan gives what it
gives from the start. The protocol driver stops with it (`Stuck (ChunkUnsupplied region)`), since the chunk is not
the driver's to supply: the slot's transaction ends a reveal chain's plan with `NeedsChunk region`, and the chain
plans again with the chunk (requirement 4 of #905). The build of [three cells of function ground](#three-cells-the-chunks-it-needs) is the
second caller that may end with it. For any other planner it is a defect. The queries (`queryChunk`, `queryWanted`, `queryCell`, ...) read the records through the window's
provider: exact lookup and next-after-key answer as the model does, across the boundaries between kinds.

**The loose list has a caller rule too.** A page a plan replaces in the allocator or retirement trees returns to the
root set's loose list, which is capped (`looseCap`, 1,024). Maintenance drains it before it frees any page: a list above its
soft cap (`looseSoftCap`, 512) makes the next maintenance transaction a *spill*, which only inserts up to
`maxSpillPages` (8) loose pages into the allocator tree (each proven unreachable and unowned like a page a plan
writes), strictly lowers the list, and runs even when no retirement entry is left to reclaim (`NoWork` is answered only
once the list is at the soft cap) and while a reader holds the oldest entry. A transaction of one page that frees pages
adds at most `looseGrowthUnit` to a list at the soft cap or below, and an ordinary plan, a standalone removal included,
adds none while the list holds what the plan claims, so neither reaches the cap on a valid store. The whole list
(at most `looseCap` numbers) is validated at every plan and every maintenance transaction before any piece is used:
every page inside the used space and no page listed twice, wherever it sits in the list. A plan that
nevertheless answers `Capacity (LooseExceeded _ _)` is shrunk like any other batch, and at the smallest unit the caller
runs maintenance and plans again; maintenance is never refused for it.

**Every consumer of the planner must also handle `Checkpoint`.** A plan about to overwrite or free a page
first proves that nobody but the allocator owns it (a path of its first key in the committed tree and in every
pinned reader's tree, the retired-page index, a build's marks, the free extents); a plan that frees pages also verifies the
last 64 pages its entry consumed are gone from the index. Each proof is a read-only fact about the committed and
pinned state, and the proofs are the only part of a plan whose window grows with the readers and the tree
heights. A plan whose window would outgrow its bound while proving answers `Checkpoint facts` instead: build a
fresh window of the same version with `windowCheckpoint facts old` (it drops the pages and probes, keeps the
facts, the work limit and the trust) and plan again; the plan does not repeat a proof it carries a fact for. The
`Facts` are opaque (no constructor reaches a client; the read facts in them are packed when they are created, never typed) and carry the state they were proven against (the store, the
version, the committed roots and the pinned roots with their versions): a window trusts them only for exactly
that state, so a reader acquired in between or a commit costs a proof again and never skips one it should have
made. A checkpoint always carries a new fact (a window that cannot hold the plan's edit and ONE step is the typed
`WindowExceeded`), so a transaction takes at most as many checkpoints as the facts it can make (`maxCheckpoints`: a proof of each
page it writes against each owner, the proof that a number it retires is absent from the index, the memos below, the 64 it
verifies). A lookup of an edit that concludes an absence, a floor or a ceiling reads the chains of the two neighbouring subtrees
and memoises each (a fact with its tree and its bounds by value, at most `maxMemoBytes` held), so a window need not
keep their pages and a checkpoint carries the memo. What a plan holds of facts is ONE ledger (the window's and its own, each once, at
`factBytesOf`): every way a plan ends is charged from it and the memo budget is checked where a memo is recorded, as the shrinkable
`TxnRamExceeded`; a checkpoint hands on the memos the plan made or used and releases the rest, and a smaller reclamation chunk starts
without the larger one's memos. What a window holds at once is the edit and one step (one landing), `workOneWindowPages` for a unit of one page and
`removalWindowPages` for a standalone removal, which cannot shrink (the edit phase's formula plus `readResiduePages`,
below); both rest on `maxLevel` and `maxReaders`
alone, and both are asserted against `maxWindowBytes / windowPageBytes` (382 pages) for every height 1 to 8 and
every number of pinned readers (the removal's retirement-tree term, at most 17 internal pages, rests on two
checks the store makes: a non-root page below a quarter of a payload is refused when a plan descends to it
(`UnderFull`), and a root set retiring more than `maxRetiredPages` pages is refused at every plan).

**The read phase of a removal and of a discovery step is a checkpoint phase too.** A removal reads logical records
(union-find chains, floor runs and the mark of each region the edit changes, up to `maxEditReads`, 199: a narrowing's `worstNarrowReads` (198) and the mark of its one region; a removal reads `worstEditReads` (197) and one, a replacement `worstPlaceReads` (196) and two) before it can say what it writes, and a discovery step up
to `worstEdgeReads` (132) an inspection; every page of every read stays in the caller's window until the plan ends,
which no formula over the write paths can bound. The records a plan has read are therefore facts it carries through
`Checkpoint`, exactly as it carries its proofs: the provider answers from them first. A read phase ends in a
`Checkpoint` of everything read so far when it needs a page the window cannot take (the proof phase's rule, under the
plan's own bounds), and once more when it ends holding more than `readResiduePages` (2) read pages, so that the edit
starts from an empty window; a checkpoint with no new fact is the typed window result. The window holds at once the
phase's own pages: the read phase at most the bound it runs under (every promised bound holds one whole read, at most
`2 * height` pages), the edit phase the edit formula plus the residue. `readResiduePages` is derived from the byte
limit (what the worst explicit edit, `removalWindowPages`, leaves beside its `removalWorstProbes` probes at the
deepest trees, at the measured page and probe costs below); the probe figures are counted from the pages written
(`minimumRemovalPages`, 240 for the ten writes of `maxEditWrites`: a removal's 7 and the count of its region, a narrowing's 8 and one, a replacement's 8 and the counts of its two regions; the discovery unit's `discoveryUnitPagesWritten`, 121). The facts are RAM, in the plan's
charge as a retained continuation (held PACKED, the encoded key and value as two compact byte arrays, and charged from what is held plus 128 bytes an entry: at most
304 bytes a fact, 60,496 B for an edit's 199 reads and 40,128 B for a unit's 132, under
`maxReadFactBytes`; past it the shrinkable `TxnRamExceeded`), and the feasibility proofs count them. They are for the
retries of ONE plan, and a window of another version drops them. The cost of the rule is one more checkpoint (and one
replay of staging from the facts) when a read phase held more than the residue. The read-only queries (`queryCell`,
`queryObligation`, ...) are not plans and make no at-once claim: #661 bounds each by its own read limits, and the
window a query reads through is the caller's.

### The page format

A page is exactly **4,096 bytes** and immutable once written. Header fields are
little-endian; keys inside entries are order-preserving big-endian (a signed number
has its sign bit flipped) so that the byte order of a key is its logical order.

| Offset | Bytes | Field |
| --- | --- | --- |
| 0 | 4 | magic `HTRP` |
| 4 | 2 | format version (8; any other is refused: one version covers every tree and the retirement lists, and there is no reader of an older one and no migration) |
| 6 | 1 | kind: 1 leaf, 2 internal, 3 retirement list |
| 7 | 1 | tree: 0 runs, 1 links, 2 todo, 3 free, 4 retire (a list page is tree 4), 5 order, 6 pending, 7 work |
| 8 | 8 | arena incarnation |
| 16 | 8 | source identity |
| 24 | 8 | the page's own number |
| 32 | 1 | level: 0 for a leaf or a list, 1 to 7 for an internal page |
| 33 | 1 | reserved, zero |
| 34 | 2 | entry count (at least 1) |
| 36 | 2 | end of the payload (40 + payload bytes, at most 4,092) |
| 38 | 2 | reserved, zero |
| 40 | to 4,092 | payload, then zero padding |
| 4092 | 4 | CRC32C of bytes 0 to 4,091 (Castagnoli, reflected polynomial `0x82F63B78`, initial and final `0xFFFFFFFF`) |

Leaf entries are `keyLen(1) valueLen(1) key value` (key 8 to 64 bytes, value at most
72, `maxValueBytes`, D-19 as amended; 15 bytes an entry at least and 138 at most, `maxEntryBytes`, so a leaf's 4,052-byte payload holds
29 entries of the largest size, 31 at the 130 bytes before the limit rose); internal entries are `keyLen(1) key childPage(8) childCrc(4)` (at most 77 bytes, so at most 52 children a page; a 24-byte key leaves room for 109); the size of an internal entry is defined once, `innerKeyBytes` in `Page.hs`, and every sizing decision (split, merge, redistribution, the accounting of a node, the page decoder) uses it, the key being the least key
the child may hold; a list is the eight-byte version of the retirement entry that
names it, then a strictly increasing run of eight-byte page numbers (at most 505). The records of each tree:

| Tree | Key | Value |
| --- | --- | --- |
| runs | column x(8) y(8), lower level(8): 24 | upper level(8), a tag naming what the run does to its levels, the tag's payload and, when the levels keep a void the key does not imply, that void's node key; at most 69 bytes. Tag `0` air (9 bytes), `1` and a mask(1), 1 to 15 (10), `2` and the palette's packed cell(3): one exact solid, `3` nothing, the run only names the void, `4` and four corner lanes(8): exact corner contents, below, in a store that takes them |
| links | `0` tile(24) and three optional parameters `present(1) coord(8)` (52), `1` column(16) level(8) (25) for an air run's void, `2` column(16) level(8) (25) for a narrowed cell's void, `3` revision(8) tile(24) for a void born by a replacement, or `4` revision(8) tile(24) known(1) for a class a closure made, or `5` region(24) level(1) y(1) x(1) for a pocket of a function source's chunk, named by its region and its first cell; `6` region(24) for a chunk recorded as processed, `7` region(24) for a chunk wanted; every key padded with zeros to 52 | a node: `0` size(8) known(1), or `1` parent node key; over a function source, a root or child that names a next or carries an ask: `2` size(8) known(1) ask(1) next (11 to 44), or `3` parent ask(1) next (27 to 68); the names in these two forms are unpadded (25 bytes a run or cell node, 28 a pocket, 33 a born node), a next may be absent and an ask (1 up, 2 down) is carried only by a pocket; a link with no next and no ask is the plain `0` or `1` in today's bytes. A processed chunk: the faces its pockets open on(1), below 64; a wanted chunk: `0` |
| todo | sequence(8) | tile(24) done(1), `done` at most 6; 0 is an obligation a closure finished (25 bytes). A function source's: `1` region(24) faces(1) left(1) at(2), a chunk obligation, faces never 0 (29); an obligation holding owed members, its first unpadded: `2` tile(24) done(1) first, an edit's (51 to 59), `3` and the chunk obligation's 28 bytes then first (54 to 62), or `4` first, finished (26 to 34) |
| free | start page(8) | length(8), at least 1 |
| order | a boundary: kind and axis(1) coordinate(8) | the number of records that name it(8), at least 1 |
| order | `0x08` a group of area shapes(3) and five zeros, or `0x09` an area's place in the order by neighbourhood (61) | a count(8); the area's upper end(24) |
| order | `0x10` an area's lower end(24) | its upper end(24) and the class that fills it(33) |
| pending | a boundary, as above | the change(4) of its count that the order does not hold yet |
| work | a private record of a closure under construction, a page it made or a page it replaced (9 to 54) | the record's own bytes; four zeros for a page or a record's removal |
| work | the private work of [three cells of function ground](#private-work-for-three-cells-of-function-ground), in a store that takes exact corner contents: `11` part(8), one of 3; `12` tree(1) and the key of an output (10 to 54) | 64 bytes of its control record; an output's value after a `1`, four zeros for a removal, or `1` alone for a region's mark (1 to 70) |
| retire | `0x00` and the version that replaced the pages(8), or `0xFF` and a retired page number(8): both 9 bytes | list page(8) count(2) done(2), `done` below `count`; or the version of the entry that owns the page(8) |

**The key table: every tree, every kind of key, its length and first byte** (printed by the suite's `Keys` example from the
encoders, never typed here; the processed and wanted chunks' rows are checked from the encoders by the round trip of
"a function source's records in the store"). One key length for each of these trees but the work tree; the kinds of a tree never share a first byte or a length, and a region's mark is the last key of the links tree.

| Tree | Kind | Length | First byte |
| --- | --- | --- | --- |
| runs | run | 24 | `0x80` |
| links | source node | 52 | `0x00` |
| links | run node | 52 (padded with zeros) | `0x01` |
| links | cell node | 52 (padded with zeros) | `0x02` |
| links | born node | 52 | `0x03` |
| links | pocket | 52 (padded with zeros) | `0x05` |
| links | processed chunk | 52 (padded with zeros) | `0x06` |
| links | wanted chunk | 52 (padded with zeros) | `0x07` |
| links | region mark | 52 (padded with zeros) | `0xFF` |
| todo | sequence | 8 | the number's own first byte |
| free | extent | 8 | the number's own first byte |
| retire | entry (version) | 9 | `0x00` |
| retire | retired page | 9 | `0xFF` |
| work | function work: control part | 9 | `0x0B` |
| work | function work: output | 10 to 54 | `0x0C` |

The retirement tree's two kinds are told apart by that tag byte alone: the 8-byte version key it had before round 19 began with
the high byte of the version, so from version `0xff00000000000000` an entry's key looked like a retired page's marker (a replaced
run was then a retired page that maintenance answered `NoWork` for). The property: over the full range of the 64-bit version and
page number (both edges, every byte boundary), the two kinds are disjoint, and each is ordered by its number.

**What a decode checks, in order**, before anything uses the page: the buffer length
(short and oversized are refused before they are read), the checksum, magic,
version, kind, tree, arena, source and the page's own number (a page read from the
wrong place is refused), the reserved bytes, the level against the kind (an
internal page claims 1 to 7, so a malformed or cyclic structure cannot loop), the
count and payload end against the bytes available, every entry's lengths against
the bounds before it is sliced, that the entries end exactly at the stated end and
the padding is zero, strictly increasing keys, every child or list reference inside
the page space and never the page itself, **an internal page's separators as keys of the tree
it indexes** (a record tree's key decodes; a free extent's key is a page number; a retirement key is
an entry's tag and version or a retired page's tag and number: a separator no decoder accepts would make a
descent skip records that exist and answer that they are absent), and the structure of each leaf entry (a
well-formed key and value of the tree's own category: coordinates in range,
`lo < hi` inside the level limits (a link's run-node level too, in a key and in a parent value), a class size of at least 1, runs of one column disjoint and, when they touch, of different values, the cell they make and the void they name together (an air run, each mask and each exact cell are distinct; a zero, larger or unknown mask or tag, an exact cell that is not a canonical solid of a material the arena's palette assigns, exact corner contents the store does not take or that break their rules below, and a node key that does not decode are malformed values, a run that names a node covers one level unless it is air, a run that only names a node names one, and touching runs of one value that name no void, or touching air runs that name one void, are uncoalesced and refused) and free
extents already coalesced). A **valid checksum never rescues a malformed page**: the
same structure checks refuse a re-sealed page. A refusal is an explicit
`PageError`; it is never an empty index, absent history, air or the pristine source. A page is checked alone: the records a read returns are
checked as well against the header of the version it reads and beside their neighbours. A run that is an exact cell, only names a void or names a node, and a void born by a
replacement, exist only once the header records a replacement, and a void is born no later than that version's content revision. The boundary between the leaf a run lies in and the leaf before it is read with it (the last run before the boundary against the first run after it,
whichever run the read found; the run after the one a read returns, which may start the following leaf, is checked with it too, and none of this loads a page the check of the neighbours did not), and runs of one column that overlap, or touch inside a region as one run left unjoined
(two air runs that name one void, or, in a history before any replacement, any two air runs), are an integrity result at that read (`ReadCorrupt`), never a cell or the source.
Page numbers convert to file offsets only through `pageFileOffset` and
`rangeFileEnd`, which check the page space, the allowance and the native signed
offset limit with no wrapping. This is an internal session format: not a game-save
schema, not `Show`/`Read`, never read by another run.

### The indexes

The pages hold every record kind an edit or a closure stages: an air run (`RecRun`), a run limited to a corner mask (`RecMaskRun`) and any other run
(`RecRunWith`: one exact solid cell, exact corner contents where the store takes them, or only the void its levels keep, with the node of the void when the key does not imply it), and
the voids of air runs, of narrowed cells (`CellNode`), of source components and of voids born by a replacement (`BornNode`, named by the
content revision of the edit that opened it and its cell). The arena's palette gives an exact cell its index: it is part of the store's
identity, interned from the immutable source when the arena opens and never changed, so a decoder checks every index against it. A candidate
that holds an exact cell of a material the palette does not assign, or air as an exact cell, is refused as `UnsupportedRecordKind` before anything
is encoded; a value that reached the codec anyway encodes as a reserved value that reads back as malformed, never as another record.
Every write, whatever its kind, is held to the rule its reads hold records to (`recordAllowed`): a record the reader would refuse in the
version the delta leads to (a void born after that version's content revision, a replacement-only run before the history records a
replacement, a rebuilt node in a history that holds no closure) is refused as `UnsupportedRecordKind` before anything is encoded, and
nothing is written. A deletion leaves nothing to hold. An area, a name a closure gave and a finished obligation are refused in a history that holds no [closure](../terrain/README.md#closures), and no edit
writes one. A mask is
resolved against the source material of the level it is asked at, so a run of one mask can cover levels of different materials. Adjacent runs
of different values are legal and a level can be a run of its own, so a column can hold one run for each level; touching runs with the
same cell and the same void never exist, and a run may cross the boundaries of regions. A floor lookup answers the run with its value, and the read facts of a plan keep it (the run's lower end and
its encoded value, at most 77 bytes).

**Exact corner contents (MAT-4).** A cell whose corners differ in material or fill, or are partial, is held as a run of tag `4`: after the
upper end, one big-endian 64-bit word of four 16-bit lanes, north-west in the least significant, then north-east, south-east and
south-west, then the void it names, if any. A lane is zero for a corner that is not raised; for a raised one its low 12 bits are the
material's index (1 to 4,095) and its high 4 the fill (0 full, 1 to 15 partial). The widest is 69 bytes (8 + 1 + 8 + 52), so with its
24-byte key and the two lengths 95, and 42 fit in a leaf. A fill with no index, an index the palette does not assign, a word that raises
no corner and a cell of one material full at each corner it raises (which is tag `2`, so a cell has one form) are malformed. Runs that
differ in one fill alone are different runs, and touching runs of equal contents that name no void are one run left unjoined. No history
only a recipe has holds one (`recordAllowed`): not one with a closure, nor under a compiled component's or a closure's void.

Whether a store takes them is its owner's to say, in the store's identity (`siExactCorners`: `AcceptExactCorners` or
`RefuseExactCorners`), and nothing derives it: not the palette, not what a history lacks. The codec takes the cells it may read and write
from that identity (`storeCells`), for a write, a page, a restored window, a checkpoint's packed answers and a pinned reader alike, so in
a store that refuses them a write is refused as `UnsupportedRecordKind` and the same bytes are a malformed value. **It is for a function
source's store only.** A closure's private records, and what it publishes, go by the refusing form whatever the store takes
(`ordinaryCells`): a control record or an output that holds such contents is refused as `UnsupportedRecordKind` before it is planned
(`storableWork`), and its bytes are never read as a deletion. Every read of the live side (a gather, a load, a query, a regional build)
[carries them](#exact-corner-contents-in-a-function-arena), and its edits write them where the arena was opened to accept them.

**A function source's records** are held too: a chunk recorded as processed (`RecProcessed`, the faces its pockets open on), a
chunk wanted (`RecWanted`), a processed chunk's obligation (`RecChunkTodo`), a link that names the next member of its class's ring
or carries an ask (`RecLink`), and an obligation that holds a list of members owed a visit (`RecOwed`, over an edit's, a chunk's or a
finished obligation). The processed and wanted chunks are keys of the links tree after every node's and before a region's mark, so
the next-after-key lookup crosses from one kind to the next as the model's key order does, and an exact lookup or a page of
`queryWanted` reads them as the model would. The longest value of any kind is a function source's child that names a born parent and
a born next: 68 bytes, within the 72 of the page. The decoder refuses as malformed an unknown tag, a name of the wrong kind, a pocket
name the kernel refuses, leftover bytes, a new-form link with no next and no ask, and an ask on a key that is not a pocket. A name of
open sky is still refused.

**A region's mark** says that an explicit edit has changed a cell of the region (16 × 16 columns × 32 levels, by floor division). It is one
record of the links tree: the key is the tag `0xFF`, the region's three biased 64-bit coordinates and zeros to 52 bytes, and the value is
empty. It is not a `RecordKey`: it is the store's own, never returned by a traversal and never part of a candidate's logical byte total; the
ranged reads and the closure's reads of the links tree stop before it, and the record after the last link is the next kind's. A region's
coordinates must name supported tiles, and a value or a key of another shape is a malformed page. An explicit edit's transaction reads the
mark of the region of each cell its candidate changes (a pair's one or two) and writes it when it is absent, within the edit's
`maxEditWrites` (10) and `maxEditReads`; a sealing replacement writes its marks into its private candidate at its first step. No other
transaction writes or deletes one.

`planReplacement` plans the replacement of one or two observed cells (`maxPlannedCells`; more is `PlacedInvalid`, over a function source too, whose staging takes three) by their exact final cells as one candidate, in one transaction, so one
committed version carries the pair and no pinned reader sees half of it. It resolves both entries against one committed version, decides the local
detour test and answers `PlacedMaySeal` for a matched request that adds solid and fails it: nothing was planned, no page was claimed, the root, the
pending work and the cells are as they were, and the answer is distinct from `NoWork` (a request that changes no cell), from `PlacedStale` and
`PlacedInvalid`, and from every capacity, window, page and integrity result of the ordinary plans, which it shares. Its read set and writes are the
explicit edit's, counted from `maxEditWrites` and `maxEditReads`. The certificate's buffers, 3,968 bytes (`certificateScratchBytes`), are a term of the scratch of
every plan's charge, so the worst charge and the accounts sized from it hold them by construction.

`planNarrowing` plans one corner-mask narrowing with its obligation as one candidate: the run holding the cell is
split, or the cell joins the neighbour that carries its payload (across a leaf boundary too), and the void the cell
held is joined to the new one. A pair that is not a narrowing is `NoWork`. Every explicit edit is proved
against `maxEditWrites` (10) and `maxEditReads` (199), a certified pair's 8 writes and the counts of its two regions and its 196 read facts and their two reads among them, for every tree height 1 to 8 and every
number of pinned readers: 240 pages written of 256, and a window need of 1,635,136 bytes within the 1,638,400 the window may hold.

Eight B+trees share one generic implementation over the page window: the three record
categories (`KeyRun`, `KeyLink`, `KeyTodo`), the **free** tree of free page
extents (coalesced), the **retire** tree of retirement work, the **order** and **pending** trees
of [ordered lookups](#ordered-lookups) and the **work** tree of a [closure under construction](#preparing-a-closure). A tree reads only
through a window of validated page buffers: a page it needs and does not have is the
**pending** result (`Pending page`), never an empty answer; a page that contradicts
its place (a wrong tree, a wrong level, a key outside its parent's separators) is an
integrity failure. Updates copy the changed path into an overlay and never touch a
committed page. A node that falls under a quarter of a payload after a deletion is
repacked with a neighbour (both checked against the separators their parent promises before they are merged) (merged, or split evenly), so every non-root node is at
least a quarter full; an insertion that overflows splits by bytes. Insertion and deletion leave through ONE exit
(`exitNode` for every node, `exitRoot` for the root): a node that fits is rewritten, an emptied one is dropped, a node
that holds more than a payload is split into two halves (a deletion's repack can install a longer separator in its
parent, so a deletion can split a node as an insertion can), a root that
splits adds a level and a root left with one child gives it back (the collapse walks down one level at a time, checking each child's level and its parent's separator bounds, so a malformed or cyclic subtree is refused, never followed). A tree is at most
**8 levels** (0 to 7); a plan that would need more is refused with a typed
`TreeTooTall`, never truncated. A legitimate tree needs a ninth level only past
about 6.7e7 records (more than 36 GiB of leaves), so the default 1 GiB allowance and
every allowance below 36 GiB can never reach it. One update costs at most
`2 * 8 + 1 = 17` new pages at that height (a copy of the path, a split at every level
and a new root). The bounds of a window and of a plan (`workOneWindowPages`, `removalWindowPages`, `maxRetireInternals`,
`looseGrowthUnit`) count a deletion's pages as rewrite-only: they assume a deletion never splits a node. That holds for
this format's key sizes: every tree an explicit edit or a reclamation writes has ONE key length (the links tree's keys are all 52 bytes: a run, cell, born or pocket node key is padded with zeros to a source node's width, so a repack installs a separator of the length it replaces). The retirement tree HAD two, 8 bytes
for an entry and 9 for a retired page, until round 19 (a parent of 18 entries and 167 page children filled 4,052 of 4,052 bytes, and a
deletion split it); its keys are now all 9 bytes, tagged by kind (the key table above), so a parent cannot sit
within a separator difference of full. A tripwire test per tree (`Rebalance`, every tree including both kinds of the retirement
tree) fails if it stops holding; a key size that makes it false must
re-derive the bounds. A page is held to the minimum fill whenever it is reached from its parent, whether it is decoded or
still in the hot cache after it was read as a root. A write that changes nothing (the same value, a deletion of an
absent key) copies no page.

### Ordered lookups

`fetchArea`, `fetchNext` and `fetchBound` are answered from the pinned version's own trees, as every other lookup is: found, absent, or
unavailable with the lookup that waits, whose missing page `missingAt` and `readerMissing` name. One the window cannot supply is never absent.
A read that fills its window, a plan's or a reader's, keeps the answers it was given and drops the pages, so the window must hold one lookup and not all of them.

| Lookup | Answered from |
| --- | --- |
| `fetchArea tile` | the order tree: areas are indexed by neighbourhood, so a lookup meets the area shapes near its tile |
| `fetchNext after` | the record trees, which hold the record kinds in the order of their keys |
| `fetchBound` | the order tree's count of the records that name each boundary, with the changes the pending tree holds |

A lookup of an area that fills the window is the exception: what is kept is how far it got, and it goes on from there.

An edit changes the boundaries its records name. The changes are held in the pending tree, one leaf of at most 270 (`maxPendingEntries`), so an
edit writes one page for them; the leaf is under the versioned root and a reader pins it with the rest, so every version answers exactly.

| Bound, from one record write changing at most 14 boundaries | Changes |
| --- | --- |
| The largest edit, `maxEditWrites` writes | 140 |
| Held when an edit is admitted (`pendingSoftCap`) | 130 |
| Folded by one maintenance transaction | at least 8 |

After each commit the arena's owner runs maintenance until no more than `pendingSoftCap` are held (`upkeepOwed`), at most 18 transactions, before it
plans another edit, so an edit commits in one transaction and is never refused for them. A fold the retirement backlog has no room for waits for a
reclamation, as an edit does. A batch larger than an edit folds what is held itself. `UpkeepExceeded` is the answer to a caller that plans an edit without the room.

### Preparing a closure

`planClosure` answers as `planReplacement` does, except that a request which may seal begins a build. `planBuildStep` plans the build's next
step from the committed roots and the build's own records alone: the caller keeps nothing between steps, and a build whose builder was dropped goes on
from its last committed step. Each step is an ordinary transaction under the ordinary limits. The last one switches the committed root to the complete
candidate, and writes no page. A complete closure's runs are stored in two passes: the runs its output replaces are deleted, then the output is written, so
the pages of every step decode. Readers see the committed version until then and their pinned one after. The build's records
are decoded through `Hetoimasia.Terrain.Discovery.Stored` and served as a `WorkProvider`, under the trust rule of the terrain
contract's "Missing data and replay".

| State (`rPrivate`) | Meaning | Ends |
| --- | --- | --- |
| `NoBuild` | the work tree is empty | `planClosure` begins a build |
| `Building` | one closure is prepared, pinned to the committed records | the switch; `planAbandon`; or any publication that changes a record tree or the header's records |
| `Discarded` | the build ended without a switch; its pages are unreachable | maintenance gives them back |
| `Switched` | the candidate is committed | maintenance gives back the pages it replaced, once no reader is at a version that reaches them (`BlockedByReader` until then) |

| Failure | Result |
| --- | --- |
| A publication overtakes the build | `BuildEnded`: the build cannot switch, and the newer version and its obligations stand |
| A second closure while one is prepared | `BuildActive` |
| A closure while an ended build's pages or the held boundary changes wait for maintenance | `MaintenanceDue` |
| A step larger than a limit, or than the room the backing has beside the protected reserve | planned again with half the work; at the smallest unit, the capacity refusal with its need and its limit |
| A step that stores a complete closure's output, or switches to it, with fewer reads allowed than `publicationReads`: 66, for its 64 outputs, the control record and the gains | a capacity refusal with both figures before the step begins. No such step reads more, and no accepted limits allow fewer |
| Too little backing for a step of the smallest unit | `BuildExhausted`: the plan ends the build, the records and their obligations stand, and maintenance gives the build's pages back; if that plan does not fit its limits, its own refusal |
| Records read together that contradict each other, a header that miscounts its finished obligations, or a candidate's that miscounts its bytes | an `Integrity` refusal, before anything is staged |
| A build whose stored request is not the one it began with (the roots keep that one), or whose candidate does not hold the cells it asks for | an `Integrity` refusal at the switch: the committed version stands |
| A stored number outside the range its writer produces (`Internal.Ranges`, through which every stored number is read), a boundary count that would leave its range, or a run of exact air in any record (a request may ask for air) | an integrity failure: nothing is added, written or answered |

The service prepares a [sealing replacement](#conditional-replacement) this way and no other.

The records of a build are the owner's: no reader, lookup or replay reads them. A page the candidate made and a base page it replaced are each listed in
the work tree, which every proof that a page is free consults.

### Private work for three cells of function ground

The planner, the format and the bounds of a three-cell replacement over function ground (`FunctionBuild`, `FunctionWork`). It is internal to the store;
the service plans it for [a replacement of three cells](#three-cells-of-a-function-arena). Every other public planner takes two cells at most.

#### Three cells: planning a build

| Planner (`FunctionBuild`, `Model`) | Driver (`Internal.Protocol`) | What it plans |
| --- | --- | --- |
| `planFunction` | `functionPlanner` | the beginning: the request is staged over the committed records, and one that changes a cell begins a build |
| `planFunctionStep` | `functionBuildPlanner` | the next output, or, once all are taken, the comparison and the switch |
| `planFunctionRoom` | `functionRoomPlanner` | the maintenance a waiting request needs, down to 102 held boundary changes (`functionHeldCap`) |
| `planAbandon`, `planMaintenance` | `abandonPlanner`, `maintenancePlanner` | a closure's: the end without the candidate, and the pages given back |

The states are a [closure's](#preparing-a-closure) (`rPrivate`), with its exclusions: one build at a time, of either kind. The caller keeps nothing between
steps. The next is planned from the committed roots and the work they reach, so a build whose caller was dropped goes on from its last committed step.

`planFunction` answers in this order, and an answer above hides every one below it:

1. a window of another store or version, or past its bounds: its refusal;
2. a request of another number of cells than three: `PlacedInvalid`;
3. a store that does not take exact corner contents: `UnsupportedRecordKind`;
4. what staging answers: `PlacedInvalid` for any other malformed request, `PlacedStale`, `NoWork` for a request that changes nothing, a page (`Pending`), a chunk (`ChunkNeeded`), or its refusal;
5. `BuildActive` while a build is live;
6. `MaintenanceDue` while an ended build's pages wait, or more than 102 boundary changes are held.

So an invalid, stale or unchanged request has its own answer whatever build there is, and only one that needs a build waits for one.

**Room to begin.** Other maintenance leaves up to 130 held changes, which an edit may add to and this work may not. Whoever holds a waiting request plans
`planFunctionRoom` until `functionReady`, and begins next, before any other edit. Each of its folds lowers what is held. A fold the retirement
backlog has no room for reclaims first, and answers `BlockedByReader` when a reader holds the oldest entry, as maintenance does. While a build is live
nothing folds.

**The comparison before the switch.** The candidate becomes the committed version only if all of these hold, and anything else is `RecordsContradict`:

* the stored work is the roots' request and the last step's control record (below), and is complete;
* the header the candidate is pinned to is the committed one but for the store revision, which steps and maintenance move;
* the work is all the request makes and no more. The request is staged again over the committed records, which are still the ones it was staged
  over, and has to give the same outputs, the same change in retained bytes and the same change of knowledge. The work's own checks
  hold what it lists; only this finds a run, an obligation or a mark left out of it with its counts and checksums in order;
* every output is in the candidate byte for byte: a record, the absence of one it removes, a region's mark;
* each of the three cells, read from the candidate, is the cell the request asks for. A cell the request leaves to the ground is compared with the ground;
* the header is the one the outputs leave over the pinned base, and counts the obligations and bytes the candidate holds.

The switch publishes the record roots, the marks and the header in one transaction. The content revision advances once, and the knowledge revision only if
staging said so.

#### Three cells: the chunks it needs

Staging and the comparison read the ground of the request's own three tiles and no other. The steps between read none. **One planning call needs at most
three chunks**, one for the region of each tile. A call names one it lacks at a time (`ChunkNeeded region`; the driver stops with `ChunkUnsupplied`), plans
nothing, and leaves the last committed step as it is.

* **All together.** The caller keeps the regions named so far and gives the next call the chunks of all of them, in a fresh driver. A caller that
  gave only the last one named could be asked for two in turn for ever. The service gives every chunk its request asked for at once.
* **Borrowed for one call.** No plan, root or stored work keeps a chunk or anything read from one, so every step can be given them afresh and a caller may
  let them go between steps. The live hold, its charge and its release are the service's: an analysed chunk is held, and charged,
  until the transaction it was given to has ended, and is released then, also when the build ends any other way. The packed chunks stay with the request.
* A missing chunk is never a missing page (`Pending`), and never air.

#### Three cells: how a build ends

| End | The caller sees | Readers see | Pages given back by maintenance |
| --- | --- | --- | --- |
| switched | the plan of a step that changes terrain | the new version; an older pin its own | the base's pages the candidate replaced, once no pin reaches them |
| unchanged, invalid or stale when asked | `NoWork`, `PlacedInvalid`, `PlacedStale`; nothing begun | no change | none |
| overtaken by an edit | `BuildEnded`, and `ContentChanged` | the edit | the candidate's alone |
| overtaken by discovery | `BuildEnded`, and `ContentSame` | the discovery batch | the candidate's alone |
| a step's write failed, or the step was cancelled | the transaction's abort, after every write has drained | no change | none: the step's claims are released, and the build is at its last step |
| given up | `planAbandon`'s plan | no change | the candidate's alone |
| no room in the backing | `BuildExhausted`, with the plan that ends the build and writes no page | no change | the candidate's alone |

Another build begins after maintenance has given the pages back (`NoBuild`). An arena that closes takes its whole store with it, a build's pages too.

**Overtaken: was the content changed?** `BuildEnded` alone does not say. `contentSince authority store` does: given the authority the beginning published
(`effAuthority`), it answers `ContentSame` when no cell has changed since, so that the same request may be begun again over the newer records and
keeps what discovery added, or `ContentChanged` when an edit was committed, *whichever cells it changed*. The store compares the three cells and not
the content revision, as it does for a pair, so a request begun again after `ContentChanged` whose own cells stand would be taken. To refuse it is its
caller's duty, as the service already does for a pair.

**`BuildExhausted` is a final answer to its request.** The caller does not begin the request again by itself: a full arena would begin and discard for ever.
A step that is refused for another limit than room (`Capacity`) has changed nothing, and its caller ends the build with `planAbandon`. A step that would leave
too few versions to end a build and clean up after it is refused (`RevisionArithmetic`), and the end itself is not.

#### Three cells: the stored work

**Format.** The work is in the work tree, under keys no closure's record has. Integers are big-endian, a coordinate with its sign bit flipped.

| Record | Key | Value |
| --- | --- | --- |
| control, in 3 parts of 64 bytes | `11` part(8) | the base's authority(32), the request(121), the cells it changes(1), its outputs(1), their CRC32C(4, little-endian), the change in retained bytes(8), whether knowledge changes(1), the stage(1) and the place in it(1); 22 zeros |
| output | `12` tree(1) and the record's own key | `1` and the record's value; four zeros: the record is removed; for a region's mark, `1` alone |

The request is a count, 3, and for each tile in tile order its coordinates(24), the observed cell(8) and the final one(8). A cell is four lanes, each
an index into the arena's palette and the fill less one, all zeros for air. The stage is `0`, clearing runs, `1`, writing outputs, or `2`, complete.
The outputs are the records staging answered, at most 12, and the mark of each region a cell changes in, at most 3.

**What ties it together.** Nothing is told the same thing twice, so there are no two copies to disagree:

* making, beginning and taking are given the store as one value: its identity, roots, readers and header. Work carries the identity of the store it was
  made over, and no other store begins it (`ForeignArena`);
* work is made by staging the request over that store (`functionWork`) and by nothing else: the constructor is not exported, and what is made is what
  its own bytes read back as. An answer other than staged records is a replacement's own: malformed, stale, without a change, a page to fetch, or a refusal;
* the roots keep the request, byte for byte, and after it the checksum of the control record as it stands. That record holds the outputs' checksum, the
  change in retained bytes, whether knowledge changes and the place the work has come to. The transaction of each step replaces the checksum with the record, so stored
  work that is not what the last step left is refused whatever is wrong with it, with every checksum of its own in order. A closure's copy is never replaced;
* each page checks its records alone: ranges, padding, palette, a key with its value and its tree, and no recipe's void named in a key or a value;
* where it is made, begun and read before every step: at most three runs and four records for each cell that changes, which the steps are counted from;
  the count and checksum of the outputs; records the history can hold; and the exact cells against the request.

Stored work that disagrees is `RecordsContradict`; work the pages cannot hold is `UnsupportedRecordKind` where it would begin; a page that is not held is asked
for. A window of another store or version, or past its bounds, is refused before anything else, whatever the build has come to.
One pair is the caller's to keep: the environment is the one of the store's source, as for every planner. Nothing in an environment says which store it is of.

**Units.** The work is prepared privately in steps, as a closure's is. These parts cannot be split, at trees of eight levels with sixteen readers:

| Unit | What must be in one transaction | Pages written, at most | RAM, at most |
| --- | --- | --- | --- |
| begin | the control record's 3 values and all 15 outputs (one leaf of 4,052 bytes: 2,115 at the widest); the facts of 297 reads | 68 | 3,294,672 |
| take one output | the output (17 pages) and the held boundary changes (1); the control record; a mark for each of the 18 pages made and the 16 replaced | 86 | 3,377,464 |
| compare and switch | nothing is written: the root's request, the control record, the outputs and the three cells of the candidate are read; the request is staged again, so the facts of 297 reads | 0 | 2,681,216 |
| abandon | nothing is written | 0 | 2,590,928 |
| reclaim | one page given back, with its mark | 68 | 3,193,504 |

The limits are 256 pages and 4,784,128 bytes. The pages are all a transaction writes: the records', the work tree's and the allocator's (68 at
most). There is no metadata page to add: the root set is kept in memory and no plan writes it.

Each component of a charge has its own cap (`chargeFor`), and each unit is under every one:

| Bytes | begin | take | switch | abandon | reclaim | Cap |
| --- | --- | --- | --- | --- | --- | --- |
| I/O buffers | 291,584 | 368,768 | 0 | 0 | 291,584 | 1,097,728 |
| decoded copies | 2,190,464 | 2,272,616 | 1,880,112 | 1,880,112 | 2,190,464 | 3,048,496 |
| keys | 11,520 | 24,960 | 0 | 0 | 640 | 122,880 |
| scratch | 617,344 | 617,344 | 617,344 | 617,344 | 617,344 | 617,344 |
| page pins | 8,192 | 8,192 | 8,192 | 8,192 | 8,192 | 8,192 |
| root and control | 70,944 | 70,944 | 70,944 | 70,944 | 70,944 | 70,944 |
| continuation | 104,624 | 14,640 | 104,624 | 14,336 | 14,336 | 1,062,912 |

Scratch, pins and root are counted at their caps for every unit. A beginning's continuation and a switch's hold the facts of 297 reads, where an edit's ceiling is
199; a take's keys are its 39 writes. `the joint edit's bounds` recomputes this table and prints it.

* **Steps.** At most 24: the 9 run outputs' keys are cleared first and the 15 outputs are written after, so the pages between two steps
  hold only runs of the base or only runs of the result, and always decode.
* **The work tree** holds at most 24 x (18 + 16) marks of 15 bytes, the outputs and the control record: 14,355 bytes, which is 14 leaves at the
  least fill (1,013 bytes) and a root.
* **Why 34 marks a step are all of them.** A mark is for a page of a record tree: 18 made, 17 by the output's own update and the leaf of held
  changes, and 16 replaced, 15 on that update's path and beside it and that leaf. The work tree's own pages, and the allocator's, are never marked: no reader and no candidate reaches
  them, so one that is replaced is loose at once, and the tree's live pages are counted from its root.
* **Memos.** A step's are at most 2 for each of those leaves, 2 for the output's own key and the allocator's 48: 28 x 360 + 2 x 360 + 48 x 248 =
  22,704 of `maxMemoBytes`, 23,600.
* **Window.** A take holds at most 99 pages of 382: 16 replaced, 15 of the work tree, 24 of the allocator, and the landings of one read and one proof (22 each).
* **The comparison** holds at most 169 pages of 382, 724,672 of 1,638,400 bytes: 1 that staging may leave (`readResiduePages`); 15 of the work tree; for each
  cell 29 on the paths to its run keys in the candidate and 7 to the run after them; for each cell a path to its obligation and
  one to its region's mark, 22 for the three with the root; and the leaf of held changes.
* **A beginning, or a switch,** whose window fills while it stages hands on the records it read (`Checkpoint`) and plans the same.
* **Boundary changes** are not outputs. They are derived from an output and the record it replaces when it is taken, and held in the
  candidate's leaf in the same transaction. Twelve record writes change at most 168 of the 270 the leaf holds, so the work begins only over 102
  held or fewer (`functionHeldCap`), and no step folds.
* **The root's copy of the request**, with the checksum of the work, retains 160 bytes (125 packed). It is charged to every plan: `requestBytes` rises from 128 to 160, and the
  minimum edit needs 4,782,304 bytes, 1,824 below the limit.
* **The edit bank.** The root record is part of one worst transaction's control, which the control account holds once for the whole bank and not for
  each arena. Its need rises by 32 bytes of 8 MiB, the default of four arenas stands, and a store's `controlBytes` rises by the same 32.

**Storage of the whole work.** Until the switch it holds at most 432 pages more than the store did (24 steps of 18), the work tree's 15 and one
step's claim, 86: 533. The base's pages it replaces, at most 384, are the store's already; they stay until the switch, and maintenance then
gives them back one by one from their marks, once no reader is at a version that reaches them. They never enter the retirement tree or its backlog. The smallest arena
(64 MiB) has 16,128 pages after its default overhead, and the 2,048 of the protected reserve leave 14,080 for ordinary work. An overhead stated larger may leave as few
as 325. A work begins only when 324 pages are free beside the reserve, as an edit does, and each step claims what it writes. A step the free pages cannot hold is the
typed `DiskFull` and ends the build (`BuildExhausted`), with a plan that writes no page. What gives pages back may use the reserve.

### Page states, ownership and accounting

Every page below the high-water mark is in exactly one state:

| State | Meaning | Reachable by |
| --- | --- | --- |
| live | in a committed tree, a closure's candidate or a retirement list | the committed roots; a candidate's, the owner alone |
| retired | replaced by a commit, listed in a retirement entry | readers pinned before the commit |
| free | a free extent of the allocator tree | nobody |
| loose | an owner-private bookkeeping page, kept in the root set for the next plan | nobody |

Pages at or above the high-water mark, below the usable page count, are the untouched
tail: free, taken by raising the mark with no allocator record. The identity
`hw = live + retired + free + loose` holds after every commit, and the suite checks
it from the bytes of the disk by an independent traversal, not from the counters.
**Used** bytes are live, retired, loose and staged pages plus the overhead; **free
reserved extents are not used bytes**; **pending reclaim** (the retired pages) is a
subset of used and never extra free capacity; a page reached by several roots is one
page; each reader and control record has its own accounted cost (`controlBytes`).

*Why loose pages are safe to reuse.* A reader pins the **record** trees only; the
allocator and retirement trees are the owner's, read only while planning against the
committed roots. A bookkeeping page a commit replaced is unreachable from the new
roots and from every reader, so the next plan may take it at once. This is what
stops reclamation from retiring its own metadata forever. Record pages a commit
replaced are never loose: they go to a retirement entry and wait for the readers.

### Transactions

At most **one** mutating transaction is active. A plan takes
`d + 1 + 68` pages from the supply (loose pages first, then free extents lowest
first, then the untouched tail), writes the pages it needs and returns the rest as
loose pages, so the allocator's own updates need no fixed point and never overwrite a
committed page. The supply is checked as it is read: a loose page or free extent outside
the used page space, a free extent overlapping the one before it, or any page that would be
handed out twice is corruption (an `Integrity` refusal), never an allocation. It writes at most **256 pages (1 MiB), index, allocator and
retirement pages included**; reserves at most **4,784,128 bytes of RAM**; reads through a window of at
most **1,638,400 bytes of validated page buffers** (382 pages at the measured page cost); and a discovery batch performs at most **64 structural
updates**, where a structural update is #661's: one connection inspected, at most one
pair of classes joined, and the obligation's progress. The batch keeps its
continuation in the obligation records; when a tighter bound stops it earlier, it is
planned again with fewer writes, never truncated.

| RAM item | Sub-budget of the 64 MiB edit bank |
| --- | --- |
| encoded I/O buffers, keys, scratch | staging (8 MiB, 4 MiB protected for a foreground mutation) |
| the window's page buffers and the plan's new pages (held packed) | caches (48 MiB), pinned while the plan runs |
| page-pin records, root and control records, retained continuation | control and frontier (8 MiB) |

*What the RAM figure counts.* It is the memory a plan really holds: the window keeps the
validated 4 KiB buffer of each page it read (a small header more, at most `maxWindowBytes`) and
parses entries from a buffer only while a node is visited; the new pages a plan builds
are held **packed** (their entries as one byte string, about 4.2 KiB each, 256 pages at
most when it ends) except for the last eight nodes the plan read or wrote, which stay
parsed; a plan is charged 17 parsed nodes, with those a descent holds, at 32,768 bytes each (30,339 measured at the largest); the pages it writes are charged at what its page list retains, 4,288 bytes a page (4,245 measured). The discovery
header is charged at its fixed 128-byte record size: its byte total counts the retained
*history*, which lives in pages, and is not transaction memory, so a history of any size
plans like an empty one. A plan whose window or new pages would hold more is refused
(`WindowBytesExceeded`, `OverlayExceeded`) with nothing changed. Every kind of plan (a candidate, a header-only
candidate whose writes are all no-ops, a reclamation) takes its charge from ONE function, `chargeFor`, which refuses it
(`TxnRamExceeded`, with the plan's total: the figure may be under the limit when a component is past its own worst case)
when its total is past `txnRamLimit` or any component is past the worst case the admission is sized for; that worst case holds at most
three record writes for each of the 64 updates of a batch (192, #661's default), so a candidate with more is the shrinkable
`TxnRamExceeded`. A plan numbers and encodes its new
pages one at a time and forces each output buffer and page number before the next page is
built, so no parsed page outlives the plan (a dense 180-leaf plan's measured live heap is
checked against what it reports).

A removal and its minimum connection obligation are **one** candidate, and so are a
discovery batch's knowledge, exposed-boundary records and remaining obligations: the
plan applies every write of the candidate or none. A plan names its base (the store,
the committed version and the authority); a transaction's token carries its store, so an
outcome for another store's transaction with the same serial changes nothing; an `admit` of a plan whose base is no
longer the committed root is `StalePlan`, never relabelled. Revision arithmetic is
checked (`RevisionArithmetic`, `VersionArithmetic`); a candidate that changes no page
and no header is `NoWork`.

```text
plan -> admit -> ( dispatchWrite -> completeWrite )* -> publish
                    |                                    ^
                    cancel (a request)                   | only when every page is Written
                    abort (after the writes have drained)
```

`admit` stages the plan's pages (unreachable from the committed roots, claimed by this
transaction alone). The owner reports each page's outcome (`WriteDone`,
`WriteFailed`). A transaction is `Eligible` only when every page completed and none
is in flight; **an I/O completion is not publication**. A cancellation is a request:
it is recorded and releases nothing. `abortTransaction` releases the claims once no
write is in flight and **needs no write**: the committed roots were never changed, so
the old content, knowledge and frontier are exactly as they were. After `publish` the
new roots are authoritative and a late cancellation or outcome changes nothing;
duplicate, stale and foreign outcomes change nothing. A successful write here means
the OS accepted it, not an `fsync` or power-loss durability.

### Readers and reclamation

`acquireReader` pins the record trees of one committed version (at most 16 per store,
each with an accounted record). Writes, publication and reclamation cannot change its
answers. A commit retires only the record pages it replaced, in one retirement entry
keyed by its version; an entry is reclaimable once the oldest pinned version is at
least that version (`BlockedByReader` otherwise). `planMaintenance` first checks that every page it frees is
a retired one: inside the used space, a record-tree page and not the page a committed
tree **or any pinned reader's tree** still reaches on the path of its first key (the
owner supplies the candidate pages as probes; a retirement entry naming a live root, a
shared live subtree, a bookkeeping page, a list page or a page a reader still pins, as a
lowered version does, is `RetiredPageLive`; a list whose stamped version is not its
entry's version is `MalformedRetirement`), and
that none is already free, loose or claimed by its own supply (`DoubleFree`), so
a corrupt retirement list never yields a page with two owners. It then frees an entry's
pages incrementally (at most 64 per transaction, fewer when a bound is tighter), is a
maintenance transaction and **may spend the protected reserve**. A token of a released
reader, of another store or of another incarnation reads nothing (`ReadStale`).

### Ownership: what no persisted record is trusted for

The store decides which pages are live, free, pinned or reclaimable from records it wrote
itself, and any of them can be re-sealed with a valid checksum and name the wrong page. It
therefore trusts none of them to say a page is *safe to overwrite*. **One proof**, at the one
place a page is overwritten or freed, asks every owner a page can have:

| Owner | Decided by | A page it owns is refused as |
| --- | --- | --- |
| a committed tree (live roots) | the page is on the path of its own first key at its level in the tree it belongs to | `SuppliedPageLive` |
| a pinned reader's tree (at most 16) | the same descent from each pinned record root | `SuppliedPageLive` / `RetiredPageLive` |
| a retirement list | looked for under the version it is stamped with in the retirement tree | `SuppliedPageLive` |
| an outstanding retirement entry | **one lookup in the retired-page index** (below) | `SuppliedPageRetired` |
| a live build | one lookup of each mark it keeps of the page | `SuppliedPageLive` |
| the free extents, for a page taken from the loose list | one floor lookup in the allocator tree | `SuppliedPageDoubleOwned` |
| the supply itself | the pages a plan takes are distinct; each loose page is inside the used space; extents are ordered, disjoint and inside the used space | `BrokenInvariant` |

Only a page that no owner but the allocator claims is written, and a refusal writes nothing. Each owner is a unit of its own: the window holds one
lookup beside the edit, and a checkpoint carries the owners done.

* **A probe, not a page.** A plan that is about to write a page below the used space, or to
  free one, asks for all of them at once with `PendingProbes`; the owner reads each and calls
  `addProbe`, which keeps only a classification: *nothing a store could read* (it does not
  decode as a page of this store at that number: garbage, never written, another store's), a
  tree page with the first key it holds, or a retirement list with the version it is stamped
  with. A probe is accounted at `probeBytes` (256; 168 measured, its key held as a compact byte array) and a window may hold at most 512
  (`ProbesExceeded` past that); costs no window page.
* **The retired-page index.** Every retired page is also recorded in the retirement tree under
  `0xFF` and its page number (a 9-byte key, tagged), valued with the version of the entry that owns it; the entries
  (`0x00` and the version, also 9 bytes) sort before them. A commit indexes every page it replaced (a page already indexed is
  `DoubleFree`); reclamation frees a page only if the index holds it under that entry's version
  (`RetiredIndexMismatch`) and removes it as it frees it. An entry is finished only when none of the
  pages its progress field says were already reclaimed is still indexed *under this entry or an older
  one*: a reclaimed page may have been reused and retired again under a newer version (its list keeps the
  number), which is history, not corruption, and an index record under the entry's own version means the
  page was skipped (`RetiredIndexMismatch`). A re-sealed progress field therefore cannot drop a page
  from the obligation for good, and legitimate reuse cannot block maintenance (`History`: a randomized
  model of edits, partial maintenance, reuse and pinned readers, and the reclaimed-prefix regression). The index is bounded by bounding the
  backlog: an ordinary plan that would take the retired pages past `maxRetiredPages` (16,384)
  is refused with `RetirementBacklog` until a reader releases and maintenance reclaims; a
  maintenance transaction never adds to it.
* **The used space bounds every reference.** A tree root, a child reference or a retirement
  list at or past the high-water mark has never been numbered: every descent, plan or read
  (through a reader's own used space for a pinned read) refuses it with `BadReference`.
* **A pointer names a version of its child.** Every internal entry records the checksum its child
  page carries (the four bytes at the end of that page), and a node loaded through a parent is refused
  (`ChildChecksum`) when its page carries another: a stale page that is valid in itself (a replaced copy
  of the same node, in the same tree and at the same level, its keys inside the same bounds) can no
  longer stand in for the page a pointer meant, and a re-sealed change to a child page fails the
  record its parent holds. A new page's entries get the checksums of the children encoded before
  it, and the **root record anchors the chain**: it carries the checksum each tree root's page must carry
  (a window holds them, a transaction publishes those of the roots it wrote, a reader's pin records those of
  its version), so one re-sealed page anywhere on a path, the root included, fails the record above it.
  A root with no recorded checksum **fails closed** (`RootChecksumMissing`): every window a store hands out carries
  the trust of the root record or the pin, a plan's window also that of every pinned reader's roots, and only the
  test-only `windowUnchecked`, which the facade does not export, reads a root no record names.
  The residual, out of the model, is a *consistent* re-seal of the root record together with what it
  names, or of a whole path of pages together with the record above it: the trees then say a different
  thing consistently, which no local check can tell from a different true history.
* **An absence is concluded only from checked separators.** A lookup that finds nothing, a floor,
  a ceiling, the start of a ranged scan and the unreachability of a page are each concluded from the
  leaf (or node) a key leads to, which is only as true as the separators that led there. Before any
  such conclusion the neighbouring subtrees of the landing node are loaded through their own
  separators (`validateLanding`), so a separator moved to another valid key, raised or lowered, the first
  or a later one, is checked against the leaves on both sides of it and surfaces as an integrity
  failure, never as an absent record; a key below the first separator descends into the first child.
  The cost is bounded by the height: a conclusion reads the landing path (at most 8 pages) and, for each
  side, the extreme leaf of the nearest sibling subtree (at most 7 pages each, shared with what is already
  in the window), so at most `2 * (height - 1)` more pages than before, 2 in a two-level tree and 4 in a
  three-level one; they count as read steps and against the window, and a plan that cannot afford them is
  refused with the typed window result. The regression is a re-seal fuzz (`Fuzz`, `FuzzTrees`): fixed seeds
  change one field of one live page of each of five trees (a byte, or a child pointer retargeted to a
  dead page) and recompute its checksum, and every lookup, floor, ceiling, ranged scan and
  page-reachability answer must be the reference's or an integrity failure.
* **No decoded buffer outlives its decode unaccounted.** A window keeps its own copy of the 4 KiB
  buffer it is given (a caller's buffer may be a slice of a much larger read) and a probe keeps a
  copy of its key, never a slice of the page; a hot or new node is either a parsed view of a
  window page (accounted as that page) or packed into a buffer of its own; a plan's output pages,
  keys and records are built fresh or decoded into values. The audit is by `grep` of every
  `ByteString` that crosses a window, probe, overlay or plan boundary; the regression is
  `keeps nothing of a page buffer behind a probe...` (500 probes read as slices of one large buffer
  retain less than they account and far less than the pages; a window given one page of a large
  read keeps one page; 513 probes are refused, 512 accepted).

The sites, and what stops a forged record at each (tests are in
`Test.TerrainRuntime.Store.Ownership` unless named):

| Site (record trusted) | Guard | Tamper test |
| --- | --- | --- |
| loose list (root set) | the whole list validated at every plan and maintenance transaction (length, inside the used space, distinct); the pages taken or spilled also not a free extent, and the proof above | loose page is live; loose page is retired; loose list holds a page twice; loose page is also a free extent |
| free extents (allocator tree) | extent inside the used space, ordered, disjoint; the proof above, for a plan and for maintenance | extent offers a live page (every tree root, a page below a root, a list page); a retired page of the oldest or the newest entry with no reader pinned; a page only a pinned reader reaches, and with its index record dropped; wholly past the used space; a garbage page is overwritten, not refused |
| retirement entry version | the list's stamp must equal it; the freed pages are indexed under it; and unreachable from every pinned tree | version lowered past a pinned reader: key only, key and stamp, key and stamp and index |
| retirement entry list page, count, done | list inside the used space, a list page, the stamped version and the counted length | list past the used space, not a list, wrong counts |
| retirement list pages | inside the used space, record pages only, indexed under the entry, unreachable from committed and pinned roots, not already free, loose or claimed | names a bookkeeping page or a page past the used space; names a page another entry retired; `Readers`: a double free; a page the committed trees reach |
| the retired-page index | a commit refuses to index a page twice; reclamation refuses a page the index does not hold under its entry | a page retired twice; the backlog bound (and never for maintenance) |
| a child pointer (which version of the child it means) | the child's checksum is recorded in the entry and compared when the node is loaded (`ChildChecksum`); a cached node is used only for the checksum its pointer records | `Fuzz` / `FuzzTrees`: a pointer retargeted to a stale valid page of the same tree and level answers as corrupt, never from the stale page; `Codec`: `a child's checksum` |
| tree roots and every child reference | used-space bound in every descent; tree, level, bounds (earlier rounds) | a root past the used space; a child past it, for a plan, a committed read and a pinned read; `Codec`: bounds, cycles, levels |
| a reader's pinned roots | pinned used space, proof against pinned trees | the pinned-read half of the child test; the pinned extent and lowered-version tests |
| decoded buffers held past their decode | copies, accounted, bounded | `Bounds`: `keeps nothing of a page buffer behind a probe...` |
| counters (live, retired, free, loose list) | the identity `hw = live + retired + free + loose` and the empty-tree implications are checked at every plan and maintenance transaction (`CorruptCounters`, whatever the sign). A counter forged consistently (a transfer between two) can change only capacity and reporting (`freePool`, the retired backlog bound, the usage report), never which page is overwritten | a re-sealed counter moved up and down (`Ownership`); a consistent transfer writes only dead pages |

### The allowance

`mkStoreConfig` validates the per-arena allowance (default **1 GiB**, at least
**64 MiB**, a multiple of **1 MiB**, inside the native signed file-offset limit, binary
units) and a stated overhead (default 1/256 of it, at least 1 MiB), which counts as
used. **8 MiB inside the allowance is protected** for allocator and reclamation
progress: an ordinary transaction (an edit or a discovery batch) is admitted only if
the free pool beside its worst-case claim (324 pages) leaves the reserve intact, and
that claim is reserved before any work, so a refusal (`DiskFull`) precedes any change
and leaves the prior contents and every discovery obligation intact. The owner maps it
to `storage_full` and the pause. `minimumRemovalFeasible` shows the supported minimum
edit (10 record writes at the tallest height, the upkeep page, a list page and the bookkeeping
reserve: 240 pages, 4,782,304 bytes of RAM at the measured costs) fits any accepted configuration in an empty
workspace; if a configuration could not hold it, the counterexample is returned for a
design decision and no budget is relaxed.

*Growth* is a conservative, serialised, accounted proposal: `proposeGrowth` is pure
(the size rules are checked first and alone: equal size is `GrowthNoOp`, an idempotent success; a well-formed smaller size is
`GrowthNotIncreased` whatever overhead the configuration carries (a replacement configuration is built only for an increase), which the owner maps to `storage_size_not_increased`; a malformed,
misaligned, too small or out-of-range size is `GrowthInvalid`, a validation refusal
before any provider work); `beginGrowth` is refused while a transaction is active;
`growthReserved` records the extra reservation as pending, not spendable;
`commitGrowth` enlarges the allowance only after that and clears **only** the capacity
pause. A failure before commitment keeps the old allowance and records, and an extra
reservation it had obtained stays accounted until its release is reported (a failed
release keeps it, and another growth is refused until it is released). Nothing grows
or deletes history by itself, and an integrity or I/O pause is not cleared by a larger
allowance.

### Memory is measured, not reasoned

Every constant that says how many bytes something retains is checked by the suite's `Memory` examples against the live heap, on
the LARGEST valid instance of what it stands for. "Largest valid instance" is a claim about a type, so it is checked, not
assumed: a row measures every variant of its type (each constructor; each optional field populated and not; each list at its
cap; numbers near 2^62, so no small `Int` box is shared), asserts that every variant is within its accounted figure, and asserts
that the variant the row names as the largest is the largest measured. No field is an unbounded integer: every coordinate, level
and counter is 64 bits and range-checked by the codec (`axisFromInteger`), so none is a bignum.

The method: build the structure inside the measured step from plain numbers (so nothing is allocated before the first reading),
force it all the way down, hold it, take two major collections and read `gcdetails_live_bytes` before and after, and divide. The
inputs are kept alive to the end, so a buffer that is copied into the structure is counted and not netted out against its own
dying input (the first form of the measurement read a window page as 33 bytes for that reason). A margin is accounted over every
maximum; the thin ones are named in the table. A value whose retention a
reading must attribute is measured by walking it exactly (every closure reachable from it, each once), not from the live heap.

| Constant | Largest valid instance, and why | Variants measured | Measured B | Accounted B | Margin |
| --- | --- | --- | --- | --- | --- |
| `windowPageBytes` | a 4,096-byte validated buffer whatever the page says | leaf and internal page of every tree | 4,265 | 4,288 | **23 B (thin)** |
| `probeBytes` | the links tree's 52-byte first key (the longest a valid page holds); the bound a page could carry, 64, is measured too | keys of 8, 24, 25, 52, 64 bytes, a retirement list, nothing | 176 (168 at 52) | 256 | 80 B |
| `recordFactBytes` | the link after a link, with the widest link: the question (54) and the answer (122, a function source's child that names a born parent and a born next); encoded, so the typed form's optional coordinates do not matter | every valid key and record pairing, a floor answer, the widest floor answer (four partial corners naming a pocket, 77 bytes, beside its record), an absent answer, the link after a link, the 64 + 72 bound; **each against its OWN charge** (its question's length, its answer's length and 128) | 296 | 304 | 8 B |
| `factBytes` | the constructor with the most fields | every `Fact` constructor | 72 (`FactOutOf`) | 80 | 8 B |
| `pageListCellBytes` | a cons cell and a boxed number | list of page numbers | 40 | 48 | 8 B |
| `pageSetElemBytes` | a set node, the boxed number and the pointers | set of page numbers (the replaced pages of an edit) | 56 | 64 | 8 B |
| `rootRecordBytes` | every root present, the header at its largest, every checksum, a live build with its request, the loose list at its cap of 1,024 distinct pages | with and without roots, with and without the loose list | 42,506 | 49,824 (512 + 160 + 1,024 cells) | 7,318 B |
| `readerRecordBytes` | every record root pinned with its checksum, and the pinned version's header | with and without | 353 | 640 | 287 B |
| `writeRetainedBytes` | a source-node key and a source-node child, each with ALL THREE optional coordinates populated, held three times at once (the candidate's list, the planner's map, its canonical list); a run of four partial corners naming a pocket is smaller | every pairing of a key kind and a record kind the planner accepts | 560 (272 with no optional coordinate) | 640 | 80 B |
| `hotNodeBytes` | the densest valid page of any tree: 270 changes of 9 + 4 bytes fill a leaf of the pending tree | the densest leaf and internal page of every tree and kind | 30,339 | 32,768 | 2,429 B |
| `pageStateEntryBytes` | every state is nullary: one cost | the four states | 64 | 80 | 16 B |
| `overlayNodeBytes` | a leaf packs to its page payload; an internal page packs each entry one byte larger (the tag of its reference), so the shortest separator (`minKeyBytes`, 8) gives the most entries: 4,232 bytes packed | leaf and internal page of the free, retirement and runs trees | 4,478 (for its own 4,552) | payload + 320; the worst 4,564 | **74 B (2%)** |
| `writtenPageBytes` | a plan's page list holds a cons cell, a tuple, a page number and a pinned buffer around each 4,096 bytes | tree leaf, tree internal, retirement list at its cap | 4,245 | 4,288 | **43 B (thin)** |
| a `Facts` value | N packed read facts at the largest kind, N proof facts of the largest constructor (a LIST there, not the window's set), the worst fingerprint | reads 296 B each (own charge 304, the link after a link with the widest link); proof facts 56 B each (80); one fingerprint of a live build with 16 readers, each on a version of its own, 8,533 B (`fingerprintBytes` 9,216) | a Facts of 3,449 reads and 1,088 proof facts: 1,081,800 | 1,144,752 (`factsRetainedBytes`) | 62,952 B |
| `typedReadBytes` | a floor answer that found one level of an exact cell naming a source node, as #661's core holds a read: in the floor map and as its record, each in its ascending list, a cell of its own for every entry and the palette's material shared | the pairings of a key and a record and the floor queries | 665 (577 for four partial corners naming a pocket) | 768 | 103 B |
| `headerBytes` | an authority and three counters, all at their largest | one | 113 | 128 | 15 B |

The read facts at their ceiling (3,449, each the link after a link with the widest link, a function source's child) retain 1,021,480 of `maxReadFactBytes` (1,048,576). The terms of the charge
with no heap structure behind them are LEDGER terms, named as such and not measured: `ramPagePins` (16 a window page), the
continuation's base (1,024 + 8 a window page), the 4,096-byte scratch, and the descriptor records of the admission.

**What the audit found beyond the finding that opened the round.** (1) The replaced pages of an edit are a SET, 56 bytes an
element, not the 40-byte list cell the charge used for them: `pageSetElemBytes`. (2) `overlayWorstBytes` still carried a literal
`+ 160` after the overlay overhead became 320, and the overlay budgets (1,100,000 and 300,000 bytes) were fixed numbers that a dense
256-page plan exceeds: such a plan could have been refused for a promise it keeps. Every overlay figure is now one definition,
`overlayPageWorstBytes = overlayNodeBytes maxPackedPayloadBytes` (a worst packed page of 4,244 bytes, the internal page's tag byte
included, and the key table asserts `minKeyBytes`); the budgets and the worst charge are derived from it. (3) The measurement kept
the inputs alive (above).

**The design change: the overlay worst scales with the pages written.** `worstChargeWith` charges the overlay at `overlayWorstFor
written = written x overlayPageWorstBytes` instead of a constant for 256 pages. It is sound because every overlay page is a written
page (a new page is written), so a plan that writes fewer pages holds fewer overlay pages; it is why the minimum removal got smaller
although the write charge rose.

**What a plan holds that the first measured table did not count** (the manager's read of the table against the charge). (1) The
pages it writes: `ramIoBuffers` charges `writtenPageBytes` (4,288) a written page, not the 4,096 of the buffer. (2) `Facts`
cross the API PACKED: a `Facts` holds the read facts in the form a window holds them, packed when the facts are created
(`factsOf`), so nothing typed leaves the planner; `factsRetainedBytes` counts what the caller keeps between a `Checkpoint` and
`windowCheckpoint` (the fingerprint, the proof facts as a list, the packed reads) and the ceiling on the reads a plan carries is
checked against those bytes. The type is the control: `Facts` has no typed field. (3) The read phase IN FLIGHT: #661 holds the typed
read set while it reads (`typedReadBytes` 768, measured 665). It checks its read allowance only as it reads, so the allowance is
what bounds that memory: `maxTypedReads` is derived to fill a plan's `txnRamLimit` exactly from its seven terms, the typed reads, a full
window (1,638,400), the ownership probes (131,072), the packed facts at their ceiling (1,048,576), the proof facts a replayed read
phase carries (110,640), the writes staging has accumulated (122,880: 192 at `writeRetainedBytes`) and the fixed records with the nodes
a lookup holds parsed (641,312): **1,420 reads** (1,550 before a run could hold exact corner contents). It is one cap for every store, whether it takes them or not. Both planners pass it as the read allowance (`bdMaxReads`), so a discovery batch that would read more ENDS EARLY as
progress with the inspections it completed. It is never a refusal: the cap is above what an edit reads (`maxEditReads`, 199) and
what one inspection reads (`worstEdgeReads`, 132), as a property of the suite. #661's own scratch figure (`worstEdgeScratch` and its
kin) is an accounting limit of that package, a bound it checks its own work against, and not a structure counted here.

**Consequences, stated plainly.** (1) A window holds **382 pages** at `maxWindowBytes`. (2) `readResiduePages` is **1**: the promised
edit bound is **367** pages. (3) The sum of every component's worst case is an ACCOUNT bound, **6,028,496** bytes with the read facts at
their ceiling, above the limit of one transaction. The one gate is `chargeFor`, which
refuses (`TxnRamExceeded`) a plan whose own total is past the limit. The promised extremes are each planned and fit: the minimum
edit needs **4,782,304** bytes and a discovery unit **3,704,068** of 4,784,128.

### Edit-bank admission

**The worst case is the charge builder, not a copy of it.** The accounts are sized from `worstTransactionCharge`, which is
`ramFor`, the builder a real plan is charged by, applied to worst-case arguments (`worstChargeWith`, with the read facts at
`maxReadFactBytes`); the minimum removal and the smallest unit of discovery are the same function at their own arguments. A
term the charge gains is therefore in every worst case, and the suite checks, for every plan it commits, that each component
and each account's credit is at most the worst case's. The defaults (8 MiB of staging, 4 MiB of it protected, 48 MiB of cache and 8 MiB of control) hold them. The component-wise
worst total is a bound for the accounts and not for one plan, which `chargeFor` holds to `txnRamLimit` (see
*Memory is measured* above).

`Hetoimasia.Terrain.Runtime.Store.Admission` divides the 64 MiB edit bank into 48 MiB
caches, 8 MiB staging (4 MiB protected for a foreground mutation) and 8 MiB control,
shared across arenas, and validates that a worst-case foreground transaction could
always be funded. `reserve` funds all the credits of a request or none. A cached copy
is `Backed` (a copy of a written page) or `RamOnly` (the only copy: a staged page
whose write has not completed, or a baseline authoritative record); eviction releases
only backed, unpinned copies, least recently used first, and `dropEntry` refuses a
`RamOnly` one, so eviction never deletes authoritative history or pending discovery.
Camera work cannot take the protected staging or hold a control record, so a
foreground mutation's credits are protected from camera reads or reclaimable by
evicting backed copies, and no request waits in a circle. The failure classes stay
apart: temporary pressure (`RefusedBusy`), a request that can never fit
(`RefusedInvalid`), disk exhaustion, integrity failure, a plan to redo and a pause an
explicit recovery clears (`classifyPlan`, `classifyAdmit`). The residency model's own
edit bank charges only a pending removal's record: nothing is retained in RAM, and its
`RetainedEditsExhausted` outcome is an accounting defect if it ever occurs.

### Ownership of the store's state

| State | Owner and writers | Readers | Lifetime |
| --- | --- | --- | --- |
| the committed roots, counters, loose pages and header | the terrain owner alone, only through `publish` of an admitted plan | planning and readers (as copies) | the arena's incarnation |
| the staged claim and its buffers | the one active transaction | the owner | `admit` to `publish` or `abortTransaction` after the writes drain |
| reader pins | the owner (`acquireReader`, `releaseReader`) | the reader's token | until released; an arena close drains them before the file closes |
| a window | the caller of one plan or read | that plan or read | one store and one version; a window of another arena, source or version is refused by every read and plan, and never carried across a publication |
| the edit-bank occupancy | the owner | the owner | the service |

### What later slices supply

TRA-21 (supplied; see [the storage backend](#the-storage-backend-tra-21)): the temporary
file, its descriptor lifecycle, real preallocation and free-space checks, the I/O workers,
short-write loops and filesystem overhead qualification.
TRA-22 (supplied: the service at the top of this document): opening, the live owner's root
publication, write-backed request settlement, discovery scheduling, pause and retry and close.
TRA-23: the Lua facade and status. No result of this model is proof of physical preallocation,
durable writes, live settlement or crash recovery.

## The storage backend (TRA-21)

`Hetoimasia.Terrain.Runtime.Storage` performs the effects the pure store above describes: one
private, reserved, unlinked temporary file per arena incarnation, bounded asynchronous page I/O on
two workers, and checked growth. It **publishes nothing**. No outcome changes a root, a revision or
a request's result: the terrain owner (TRA-22) holds the one current `Store`, hands the backend the
pages a transaction staged (`stageWrite`), reports each page's outcome to the model
(`writeOutcomes`) and alone decides publication or abort. A claim that the writes were durable,
that a crash is recoverable or that a live terrain publication works is not made here: a successful
write is the operating system accepting it, never an `fsync`.

```haskell
withStorage config admission group logger $ \svc → do      -- two workers start in the caller's group
  Right t ← submitOpen svc ExplicitWork (OpenSpec dir identity (storeConfig store))
  atomically (awaitTicket svc t)
  Just (Opened backing reservation) ← withOutcome svc t pure   -- reserved, proven, unlinked: only now ready
  Right w ← pure (stageWrite store txn)                        -- the active transaction's staged pages
  Right t2 ← submitWrite svc backing w                         -- at most 256 pages, 1 MiB
  ...
  closeBacking svc backing                                     -- drain, then close the descriptor once
```

The storage location is an explicit input (`osDirectory`): the backend uses no implicit current
directory and has no default: the terrain service takes it as an input of its construction
(`storagePort`), and application assembly supplies it. `filesystemOf` names the filesystem a
directory is on as the backend itself reads it, and qualifies nothing; it profiles a private file it
creates there and owns it through a scope: its unlink and its close are attempted on every exit, and a
cleanup that fails is never dropped (a profiling failure stays primary, each cleanup failure is
retained beside it). Space and support are
asked of the opened descriptor (`fstat`, `fstatfs`), never of a path.

### State, owner, thread and lifetime

All service state is one record behind one `TVar` (the changes of the queue and the private files' names have
a counter each beside it), with the shared edit-bank `Admission` the caller injects: a submission, a dispatch,
a completion, a cancellation and a close are each one transaction on them, so no credit is taken twice or
released twice. A waiting worker reads neither the record nor a job, which a blocked transaction would keep
alive until the worker next ran: it waits for a change of the queue and, only while a queued read is
unfunded, for admission that funds it.

| State | Owner and writers | Readers | Thread | Bound | Release |
| --- | --- | --- | --- | --- | --- |
| The descriptor of a backing | The backing entry, from the open job's success to `closeBacking`; only a worker touches it | The two workers | Workers | One per arena (four) | Closed once, by `closeBacking`, after its jobs and borrowers have retired; the entry MOVES into a closing record that keeps every charge it paid for until the native close has returned, and its control grant until the close's diagnostics are done (shutdown joins it); a failed close is reported, never retried |
| The file | The backing; unlinked at creation, so it lives until the last close | Borrowers | Any | Its length is the PAYLOAD (the model's usable pages) and what it occupies never exceeds the ALLOWANCE (64 MiB to the configured size, 1 GiB by default; item 22) | Reclaimed by the filesystem after the last close |
| A job record (queued, running or finished) | `submit*` creates and charges it; the workers complete it; `withOutcome`, `discardTicket` or the close retires it | The submitter | Callers, workers | 8 queued, 2 running, 32 records in all | Credits released at retirement |
| A read's transfer buffer and result | Charged at dispatch (staging for the buffer, the cache for the result copy); the service owns the bytes until retired | `withOutcome`'s body | Worker, caller | One page to 1 MiB per running read | Staging at the end of the transfer; the cache at retirement |
| A write's pages | The transaction (already accounted); the job only references them | The worker | Worker | 256 pages, 1 MiB | With the transaction |
| The volume's reservation coordination | The service; one holder at a time per volume | Workers | Workers | One per volume | Released on every exit of a reservation |
| A prepared growth and a pending reservation | The backing entry | The owner | Worker, owner | One each | Committed or abandoned by the owner; the pending record until a retry or the close; a preparation nobody received becomes a pending reservation |
| A closing record | The service, from the claim of a backing until its close has ended: the native close and then its diagnostics | Shutdown (joins it, and the seal waits for it) | Closing caller | One per backing being closed, bounded by the control account (it keeps the backing's grant: `backingRecordBytes`) | Charged for as long as it lives: once the native close has returned one transaction releases the volume's reservation (unless the close is HELD, below) and keeps a failing close, and the record (`CrReporting`) CARRIES the backing's grant through the diagnostics until the transaction that deletes it releases it |
| A running open's presecured charge (`stOpening`, round 8) | `execOpen`, from before anything is created to its registration or unwind | The snapshot, the checker (it names the descriptor the open owns) | The worker running the open | One per running open: at most the two workers; it holds the backing-record grant (`backingRecordBytes`) | Taken BEFORE anything is created or allocated (a control account under pressure refuses the open at once, before it touches the platform); registered, it becomes the entry's grant in the same transaction; a clean unwind releases it; a held unwind moves it to the held record; the job's finish releases whatever no exit consumed |
| A held close (`stHeld`, round 7; unregistered backings, round 8) | The ONE classified close (`classifiedClose`): ONE record per backing, or per open that failed after its file existed (it never registered), whose close failed where a failed close is not established to have released the descriptor (an errno on macOS) or RAISED (anywhere); the seal clears them | The snapshot, the checker | The closing caller (insert), the drain (clear) | One per such backing or open, bounded by the control account: it holds THE grant (`backingRecordBytes`; a registered backing's, or the open's presecured one), and the reporting record of the same close carries none (one grant, two records); it names the descriptor | Counted on the volume's figure (a registered backing: its contribution, reserved plus pending; an unregistered open: the larger of the allowance asked and what was observed, nothing if no reservation was attempted) and charged until the SERVICE ENDS; the seal releases the grant and the volume's figure |
| A kept failure (a cleanup nobody received, or a close that failed) | The service's evidence | The scope that ends the service | Any | At most 64, charged `keptEntryBytes` (2,048) each, a cleanup note or the typed failure of a close (the backing, and the errno or the bounded text of the exception); more are counted | Composed into the scope's failure at the end (a close as `BackingCloseFailed` or `BackingCloseRaised`), its charge released in the seal transaction |

**Handles are opaque.** A `Backing` names no descriptor: the service resolves it, so a closed,
foreign or reused handle is refused before any I/O, and a descriptor number reused by a later file
is unreachable through an old handle. A `Ticket` names one job of one service; a late, duplicated
or cancelled outcome cannot target a replacement arena. The constructors are hidden and the suite
compiles a client outside the package to show it. **A handle is checked against its service in ONE place**
(item 20): every service numbers its backings and jobs from 1, so a handle of another service, or of one that has ended,
names nothing here, in every function that takes one, queries included.

**A worker's exit is one thing.** The cooperative stop its token carries is the only normal way a worker leaves; every other way out of its loop (a cancellation delivered to its dispatch wait, a defect or cancellation out of a job, a remembered cancellation delivered after a finished job) runs the one `stopService` first: admission closes, queued work settles as cancelled, running work is asked to stop, the reason is recorded, and then the exception propagates. What the loop cannot see is the worker's guard's: registered in its scoped startup before it is acknowledged, released on every exit after that (a cancellation before the loop takes its mask, a return through the stop token, as when the caller closes the worker group it lent while the service runs), it closes admission that is still open, keeping the first reason recorded, or "a storage worker ended" when none was; where admission is already closed (the drain, the start's rollback) it changes nothing, the reason included. A failure before the guard is registered is construction failure, which the start's rollback owns. Admission never stays open over a worker that is gone, and running jobs never outnumber the workers alive (both are invariants the suite checks).

**Cancellation is an ownership protocol.** A cancel before dispatch withdraws the job at once. A
cancel of a running job releases nothing: the job stops at its next safe point (before the next
page), and its buffer, record and descriptor use stay charged and held until the native call has
returned. A cancel after completion changes nothing. Closing waits, with no deadline, no detach and
no timeout, for the running calls and the borrowers of that backing, in the caller's protected
boundary and not in an uninterruptibly masked release; an interruption delivered while it waits is
remembered and delivered afterwards. The close itself is one bounded, uninterruptible native call.

### Foreign calls

Every call is `safe`: a call may block in the kernel as long as the filesystem takes, and a `safe`
call releases its capability so the terrain owner and the other worker keep running. None is
`unsafe` (an unsafe call holds its capability for the whole call, and even an `fstat` on a network
filesystem is not guaranteed to be quick) and none is `interruptible` (an asynchronous exception
never interrupts a call in progress, and a descriptor is never closed under one). This needs the
threaded runtime; the service refuses to start without it (`NotThreaded`).

### The reservation, and what is proved

`reserveRange` obtains a real native reservation and then proves it: (1) the filesystem the
descriptor is on is on the qualified list (`apfs`, `ext4`; anything else, tmpfs, ramfs, network and
copy-on-write configurations included, is `storage_unsupported` even if the native call would
succeed); (2) the free space the unprivileged process sees leaves at least 256 MiB after the
ALLOWANCE the request is for (`f_bavail`, never root-reserved blocks; the file can occupy up to the allowance, so the
headroom holds however the platform's overhead falls), the check and the allocation being one step under
the volume's coordination so two arenas cannot spend the same observed headroom; (3) the native
allocation, `F_PREALLOCATE` with `F_ALLOCATEALL` on macOS and `fallocate` mode 0 on Linux (never
`posix_fallocate`, never a write loop), whose own count of allocated bytes must equal the request;
(4) the checked file length; (5) the filesystem's own report of allocated bytes covers the whole
length, so a sparse file of the right length fails. **What is asked of the platform is the PAYLOAD, not the allowance
(item 22):** the file holds the model's usable pages and nothing else, its length is the payload, and the platform's own
overhead (allocated beyond the length: an extent block, a rounding) is reported in `Reservation` and must fit in what the
allowance leaves for it, so that **the physical allocation never exceeds the allowance**: an allocation above the allowance
refuses the open or the growth (`OverheadExceedsModel`, the overhead obtained and the budget) and gives it back. **A check
uses what was obtained, not what was asked:** the precheck (2) is made after the allowance, but the allocation may occupy
more than the payload (an extent block on ext4), so, after the allocation and under the same volume coordination, the
headroom is verified again with the bytes the file actually gained (its allocated bytes after minus before); if it
is no longer left the reservation is refused (`InsufficientHeadroom` with the available, obtained and
required bytes) and given back, for an open and for a growth.

| Where a size is used | Requested | Obtained | What counts |
| --- | --- | --- | --- |
| The request to the platform (open) | the PAYLOAD: `((allowance - overhead) div page) x page`, the model's usable pages | the count the platform reports | the request: a short allocation is refused |
| The request to the platform (growth) | the extra payload `[payload(from), payload(to))` | the same | the request |
| Headroom, precheck | the ALLOWANCE the request is for (a growth: `to - from`), never less than the payload | | the request (early refusal, kept) |
| Headroom, after the allocation | | the file's allocated bytes after minus before, overhead included | **the obtained bytes** |
| Length established | the end of the range (the payload) | `fstat` size | equal, else `LengthMismatch` |
| Allocated coverage | the end of the range | the file's allocated bytes | the obtained bytes (a sparse file fails) |
| **The physical allocation fits the allowance** | the allowance (a growth: the new one) | the file's allocated bytes | **allocated <= allowance, else refused and unwound**: the overhead obtained above the budget (`allowance - payload`) refuses the open and the growth |
| The volume's reserved figure | | | the ALLOWANCE (a growth: the new one once published, plus a pending extra in allowance units): the upper bound of what the file can occupy, so it is never less than the physical allocation; a held close (item 22) keeps counting |
| A release, a give-back, a rollback | the payload range `[payload(from), payload(to))` | the freed extent (overhead included), then a FRESH report of the file's allocation | the request frees the range; the volume's figure leaves by `to - from` allowance units, **except that whatever the fresh report still shows above the committed reservation stays PENDING** (a release that succeeded but left the file larger did not free everything); a release that FAILS keeps the pending charge at **what was observed** beyond the committed reservation (the allocation the reservation's verification saw and a fresh report, whichever is larger; the nominal `to - from` only when nothing can be observed), never the nominal extra alone (item 23) |
| A read or a write of a page | the model's usable pages (`pageFileOffset`: page < usable pages) AND the backing's own payload | | refused before any native call when the request's configuration reaches past the BACKING's payload (`PayloadBeyondBacking`), whatever overhead the caller's configuration names |

| Platform | Filesystem | Reservation | Rewrite inside the reservation, volume exhausted (measured, below) | Release |
| --- | --- | --- | --- | --- |
| macOS 26 (arm64) | APFS, 3 GiB disk image | the file's length is the payload (66,060,288 / 267,386,880 / 1,069,547,520 bytes at 64 MiB / 256 MiB / 1 GiB); allocated equals the payload (overhead 0), inside the allowance | the backing's allocated bytes 66,060,288 before and after, 0 bytes of the volume's space consumed | Preallocation beyond the end of the file is released only by raising the length and shortening it; the last close reclaimed the space within the first observation |
| Linux 6.8 (aarch64) | ext4, 3 GiB loop image | the same payloads; allocated equals the payload at 64 MiB and 256 MiB; 4,096 bytes over at 1 GiB (an extent block, inside the budget the allowance leaves: 1,069,551,616 <= 1,073,741,824) | the same: 66,060,288 before and after, 0 consumed | one block of ext4 bookkeeping stays accounted after a release (66,064,384, inside the allowance); the space returned at the last close |

The qualification is a probe, not a claim of universal support; the table is what was run, and the
records, the commands and the run identifiers are in the evidence.

**The probe measures each claim it makes; it does not assume one.** "The volume is exhausted" is the platform's own
statement, not an inference from the fill: the filler (`fillWith`) reserves in halving chunks until the platform answers
its out-of-space result for one block, and **only** that result ends it (`ENOSPC`, errno 28, on both hosts: macOS
`F_PREALLOCATE` with `F_ALLOCATEALL` and Linux `fallocate`; `EIO`, `EINVAL`, `EDQUOT`, an unsupported allocation and a
length that cannot be established all FAIL the example); then ONE more reservation of a single block is asked through
the same adapter and must be refused with that result (`exhaustionVerdict`); the volume's residue is read through the
probe's meter (`fstatfs` on a descriptor opened before anything was allocated), recorded
(`exhausted.available.bytes`) and asserted below 64 MiB, which is the bound the refused growth (a 64 MiB request) relies
on and **not** a proof about a rewrite. The two claims are then measured on their own: "the rewrite needs no NEW
allocation" is the backing's allocated bytes (`fstat`) not growing across the rewrite and still covering the allowance,
and the volume's available bytes not going down by more than the probe's 4 MiB tolerance (`rewriteVerdict`: a decrease
that still covers the allowance passes, because a filesystem may give a metadata block back); "growth is refused under
exhaustion" is the refusal plus the file's length and allocated bytes unchanged (`growthVerdict`). **Observed and not
explained:** after the fill APFS reports 33,681,408 bytes (32.12 MiB) available that a native all-or-none allocation of
one block is refused for (ext4 reports 0); a first version of the probe asserted less than 4 MiB, an invented bound, and
failed on APFS before reaching the service (run `bb26a88a`, in the evidence). No claim rests on the cause. The pure
verdict functions and the routine controls that feed them values are in the suite (the probe's filler class), and the
probe examples themselves run only on a real fixture.

### Failures

Expected failures are values (`StorageFailure`, `failureCode`): `storage_unsupported`,
`reservation_failed`, `storage_io` (a transfer or setup error with its operation, page, file offset
and bytes moved) and `storage_integrity` (a page that decoded with a failure, or a file that ended
inside an expected page: never absent history, empty terrain or regenerated source), and the
refusals made before any work (`invalid_request`, `busy`, a closed or foreign handle). A defect
(an exception that is not a storage result) is `host_failure`: it is recorded, completes its job as
a host failure, stops the service and ends the worker, which supervision sees.

A native allocation the platform answers as unsupported is `storage_unsupported` with the step that was refused
(`NativeUnsupported StepAllocate errno`: the allocation is the only step with an unsupported form, so `ReservationOp` has
that one member; an error from the length or a release is a reservation or I/O failure, never "unsupported"), and the
refusal to start on a runtime that is not threaded is `StartFailure`'s `NotThreaded`. No constructor of these types is
unused.

A transfer advances the checked offset and the buffer by what was moved; an interrupted call is
retried without repeating moved bytes, at most 64 times in a row; a write that makes no progress is
`storage_io` and is not retried; a read that reaches the end of the file inside a page is
`storage_integrity`. Nothing is retried automatically after a failure, and a successful scratch
write or a larger allowance does not clear an integrity failure.

### Scheduling and accounting

Explicit work precedes camera prefetch; maintenance (accepted work and reclamation) is served after
at most three explicit jobs while it waits, camera after at most seven jobs of the other classes.
There is one mutating job (a transaction's write or a growth step) in the session at a time; reads
proceed beside it. Camera reads cannot take the protected 4 MiB of staging. A refusal creates
nothing. The 8 MiB protected allocator allowance of the model stays inside the allowance; the backend
neither enlarges it nor bypasses the model.

Every thing the service holds is charged at what it holds, through one gate each, and every figure is measured against
the live heap (`Test.TerrainRuntime.Storage.Memory`), never reasoned from an encoded size.

**How a row is measured (rewritten in round 5, and again in round 10).** The difference of two readings of the live heap
is a measurement only above a **floor**, which the suite measures in the process. The first version of these rows took the
least of fifteen samples ("noise only adds"): on the CI runner (Linux) the difference was negative and the rows passed
vacuously. Round 5 measured a floor (the largest difference of 300 pairs of readings) and required every row's signal to be
50 times it. **The CI job `haskell-engine` then failed at `2388b285`** (run `43368432676`, 827 examples, 1 failure, seed
1431804430): the floor of that run was 8,768 bytes, set by ONE pair of readings with nothing between them that differed by 497,536
bytes, and a row whose signal was 387,032 failed the 50-times rule (it needed 438,400). **The cause of that pair is not known**:
it did not reproduce off the runner (the same code with the same seed passed on macOS, floor 1,208, and in the aarch64 Linux guest,
floor 1,080), and a process in which another thread allocates showed only stack-chunk steps of about 33 KB. The measurement was
therefore rebuilt so that it does not depend on that cause (round 10, `Memory.hs` only; no charge and no service code changed):

* **A reading is valid, and settled.** A reading is taken after a major collection and is valid only when the last collection the
  runtime reports was a major one; a reading that is not is discarded and retaken, and the discards are counted and printed (zero on
  every host so far). It is a guard, not a diagnosis. A measurement's reading is then SETTLED: valid readings are taken until two
  consecutive ones agree within 1,024 bytes, at most 60 attempts, and a heap that does not settle fails the example with its
  readings. **What settling excludes, and what it does not:** a transient that lives for ONE collection only (a finalizer that runs after
  a collection, a thread still ending) cannot be in two consecutive readings, so it is excluded; a change that lasts longer is not
  excluded, it disturbs ONE sample, and the next layer absorbs it.
* **A row's value is established by a majority of its samples.** A sample is a per-instance figure with its own settled readings
  (for a row in the service, its own service). Three samples are taken after a discarded warm-up run (the first run in a process pays
  costs that are not the row's); the value is ESTABLISHED when a majority of the samples taken (more than half) agree within the row's
  tolerance (a stack chunk, 40,000 bytes in total, or a quarter of the signal, whichever is larger); if the first three do not
  agree, samples are taken one at a time up to seven. The value is the MEDIAN OF ALL the samples taken (the upper middle for an even
  count, the conservative side of "charged at least measured"): it lies in every agreeing majority, so the choice among agreeing
  groups never biases it low. A row fails as UNSTABLE only when seven samples have no agreeing majority, with every sample in the
  message. One bad sample never fails a row and never moves its figure; a real retention shows in every sample, the majority agrees on
  the larger figure, and the row fails as over its charge. How many samples each row needed, and how many agreed, is printed
  (`memory samples | row | [samples] | needed | agreeing | value`).
* **The floor is a robust statistic of settled readings**, measured once at the start of the Memory group: seven batches of 20
  pairs of settled readings with nothing between them and seven with a change that leaves nothing behind; each batch contributes its
  maximum, each series its median of batches, and the floor is the larger of the two. A contaminated batch is absorbed by the median.
  The LARGEST single difference of any pair is printed beside the floor, so a runner's behaviour is visible (the old floor was that
  number).
* **Every standalone row has a signal of at least `neededSignal`** (printed as `memory signal | row | instances | signal | needed |
  floor`): the larger of 50 times the floor and 40,000 bytes (one stack chunk, the step a sample may take). One definition, used by
  `checkSignal` and by `sound`, which raises a standalone row's instances until it is reached. The settled floor is small (16 bytes
  where readings agree) and the 50-times rule alone would ask for 800 bytes while samples may step by 32,768 and agree within 40,000:
  a row whose signal is below what its samples may disagree by has not measured its figure. Four standalone rows raised their
  instances for this (a retained Opened 200 to 588, GrowthPrepared 200 to 500, Released or GrowthNoChange 200 to 3,312, the probe's
  log entry 200 to 1,662); the other 22 already had a signal of at least 46,432. A signal below it fails (a control on values:
  30,000 at a floor of 16).
* **A row read in the service has no needed signal, and a lower bound of its own.** It holds a fixed number of instances, so it cannot raise
  its signal, and a high floor would fail it whatever the service retains (issue 932: 24 write reports, always about 385,970 bytes, failed at
  every floor above about 7,720). What fails it when it measured nothing or too little: for the finished write reports, 15 percent of
  the standalone model, both ways; for the held transfer buffer and the finished 256-page result, half of the page bytes an instance holds
  (`holdsItsPages`: 524,288 of 1,048,576, printed as `memory pages | row | measured | at least`); for the retention rows,
  `smallestCopiedByteString`. **The measured floor still decides how far the samples of every measured row may disagree** (a quarter of the
  signal, and the signal is taken as at least 50 times the floor).
* **How a standalone row is built** (unchanged since round 5): a structure built **standalone, N at a time**, with N raised until the total added
  reaches the needed signal (up to 60,000). The standalone rows
  rebuild what the service holds per element with the constructors the service uses: the job table node, the queue element and the
  admission's own entry for the grant (a job); the backing map's node, the volume ledger's node and the grant's entry (an entry,
  a closing record, **a reporting record**); the list cell and the grant (a kept failure). The built value is held live across
  the second reading through a cell (an evaluated thunk drops what it was built from: a closure over a structure measured
  zero, and the rule caught it).
* **No row passes vacuously**: a measured value of zero or below fails (`max 0` and the least-of-N are gone), and a signal below
  `neededSignal` fails a standalone row; both are shown on values (`rulesSpec`). A row read in the service fails at its own lower bound
  (above), which a measurement of zero is under. The majority rule is shown on values at fixed floors (`quietFloor`, 16, and `noisyFloor`, 12,368,
  where the same samples are shown to agree that are UNSTABLE at 16), so what those examples say does not depend on the floor the process
  measured.
* **The retention rows** (a directory, a filesystem name, the names of a configuration: views of 2 MiB buffers copied, K held at once)
  are bounded by the service's own limits and have a signal BELOW `neededSignal` (about 21,700, 3,400, 8,700 and 11,400 bytes at K = 24, 8, 24
  and 24, against 40,000). Their power is not their signal but the control: with the copy undone the service retains megabytes a job,
  orders of magnitude above the bound, which a 40,000-byte disagreement cannot hide. Each asserts, per instance, at least
  `smallestCopiedByteString` (64 bytes: the constructor 32, the `PlainPtr` box 16 and the pinned array 24 sum to 72, rounded down to the
  allocator's granule) and at most its bound; a figure under 64 is noise or a copy shared instead of built, and half the time noise
  is above zero. The established figures over the 200 repeats, per instance (macOS, then Linux): finished untaken open 915 to 2,246 and 904 to 2,233; queued open 910 to 933 and 916 to 932; configuration 359 to 367 and 362 to 363; volume profile 303 to 481 and 306 to 474.
* **Controls on values** (`rulesSpec`): `[calm, spike, calm]` establishes calm, in any order; `[spike, spike, spike]` establishes the
  spike; a single bad sample at any of seven positions never changes the figure; five samples whose sorted totals are
  `[0, 20K, 30K, 55K, far]` give the median of all (30K), not a lower window's; an even count takes the upper middle; three clusters
  cycling to the bound fail as UNSTABLE; a transient of 497,536 bytes live for one collection is never in a settled reading (and the
  control asserts that a valid reading taken while it is held DOES contain it, so it cannot pass without the transient in a reading).
  The transient is built at run time: a first form built it from a constant that GHC floated into a live constant, which the 200
  repeats caught at repeat 1.
* **The service itself is held against the model** for one structure: K = 24 finished, **untaken** write
  reports held at once, produced by real jobs, the test's own pages and the harness's log of native calls dropped before the
  second reading; asserted at most the charge and within 15 percent of the standalone row for the same structure, for the
  all-written and the first-page-failed variants. The 15 percent holds both ways: the lower side is the row's guard against having measured
  nothing, and the row is not held against `neededSignal`. A service-level reading with no lower bound of its own (eight queued records,
  one backing, a running write) is **printed as an observation and never asserted**.

The 200 repeats of the Memory group at `ef998aa3`, one process on each host: 200 of 200 passed on macOS and 200 of 200 in the
Linux guest. The floor was 16 bytes on macOS and 16 on Linux; the LARGEST single difference of any floor pair, 712 (macOS) and
10344 (Linux), is what the old floor would have been. Across 7000 measurements on macOS and 7000 on Linux, the most samples any row needed was
3 (macOS) and 3 (Linux). The figures in the table below are those of the 200 repeats under the former measurement, which carried the former floor's noise in each reading; the figures at
`ef998aa3` are in the evidence record, row by row, and differ from them: by under 200 bytes an instance for most rows (mostly lower, a few by single digits higher) and by up to about 1,100 for the two large buffers (a held transfer buffer, a finished result); every one is within its charge.

| Held thing | Charged to, and when | Figure | Standalone row, 200 repeats, both hosts (minimum to maximum) | In the service, held at once |
| --- | --- | --- | --- | --- |
| A job record (queued, running or finished), per ticket | control, from submission to retirement (`admitJob`, `jobCharge`, kept as `jCharge`) | `jobRecordBytes` 4,096 | a queued read 537 to 538; a queued open, a 512-byte path of its own, 1,118 to 1,137; with the largest retained outcome: `Opened` 1,255 to 1,276, `GrowthPrepared` 1,280 to 1,300, `Released` or `GrowthNoChange` 1,142 to 1,163, `Cancelled` with 4 notes 1,353 to 1,373, `Failed` (a 256 four-byte-character text, 4 notes) 2,452 to 2,472 | an observation only |
| A write's report | control, at admission, with the record: `writeEntryBytes` 112 a staged page and `writeFailureBytes` 512 for the one failure | 29,184 + 4,096 at 256 pages: 33,280 | the report of 256 pages written 16,496 to 16,501; with its first page failed 16,649 to 16,654; a queued write job 322 to 481; a running write (record and 255 results) 16,611 to 16,616 | **24 finished untaken reports: 15,410 to 16,739 a job (all written), 15,684 to 17,786 (first page failed)**, at most 17,136 modelled (ratio 0.91 to 1.04) |
| A read's transfer buffer while it runs | staging (camera work the unprotected share only), at dispatch (`dispatchNext`) | `transferBufferBytes n` | n/a: 1 MB, above the floor in the service | two held 256-page reads, per read with its record: 1,055,868 to 1,067,300 of 1,089,536 |
| A read's result until it is taken or discarded | cache, pinned, at dispatch | `resultPageBytes` 4,864 a page | n/a | a finished, untaken 256-page result with its record: 1,077,816 to 1,132,048 of 1,249,280 |
| A backing's record (per arena) | control, from the open's success to `endClosing` (`register`, then the closing record) | `backingRecordBytes` 4,096 | the entry at its largest variant (`GReleasing (Just prepared)`, a pending reservation) with its backing-map node, its volume-ledger node and its grant's entry 388 to 505 | an observation only (one backing is below the floor) |
| A closing record | control, the same grant | `backingRecordBytes` 4,096 | native close pending (the entry moved, per backing) 402 to 502; **reporting (the carried grant, per record) 217 to 275** | the pressure example (below) |
| A running open's presecured charge (round 8: the record, its map node and its grant, per open) | control, the open's backing-record grant, from before the create to the registration, the unwind or the job's finish | `backingRecordBytes` 4,096 | the record, its map node and its grant: **299 (macOS) and 239 to 299 (Linux)** per open | the pressure refusal before any allocation (the "refused open" example), the 36 failed-open examples |
| A held close (round 7, and of an unregistered open, round 8: its two records, the held record and the reporting record that carries no grant, with the volume's ledger node) | control, the backing's grant, held to the service's end | `backingRecordBytes` 4,096 | the two records TOGETHER, per backing: **366 to 385 (macOS) and 362 to 366 (Linux)** | the pressure example (repeated open and failing close with the logger held; the pressure outlives the logger) |
| A kept failure (a cleanup nobody received, or a close that failed) | control, while kept | `keptEntryBytes` 2,048 | the largest instance, a close that RAISED with a 256-character text of four-byte characters, with its list cell and its grant's entry: 1,517 (constant) | 64 asserted kept |
| A write's pages | nothing while the job is queued or running: the transaction's own, already accounted in its reservation, referenced and never copied; **nothing once the job has finished** (`scrubWork`) | n/a | n/a | the finished-report row above |

**What the service retains of what it is handed is its own (round 6).** The same method holds the rows that guard against
a *view*: a `ByteString` keeps the whole buffer it was cut from. Each is asserted per instance within the record's charge, K at
once, the test dropping its buffers (every slice is a 48-byte or 4-byte view of a fresh 2 MiB buffer); with the copy undone
the service retains megabytes an instance:

| Retained field | In the service, K at once | macOS | Linux | With the copy undone (control) |
| --- | --- | --- | --- | --- |
| an open's directory, finished and untaken | 24 jobs | 792 to 2,123 a job | 960 to 2,293 | 2,011,718 a job (R6-B1) |
| an open's directory, queued | 8 jobs | 552 to 1,073 | 1,057 to 1,078 | 2,097,771 (R6-B1) |
| the filesystem name of a volume profile | 24 profiles | 346 to 525 a profile | 345 to 526 | 2,097,527 (R6-B2) |
| the qualified names of a configuration (two names) | 24 configurations | 237 to 433 a configuration | 233 to 407 | 4,194,589 (R6-B3) |

The in-service write-report validation takes BOTH readings with the workers idle (blocked in their wait, observed by thread
status): a worker that has committed a job's outcome is still inside its frame for a moment, holding the work it ran, so a
reading taken then counts that job's pages (positive: 62,676 a job once in 26 repeats on macOS, against 33,280) or, if it is the
first reading, counts what the second no longer does (-28,248 a job on Linux in 3 repeats). Both were races of the test, found by
the repeats, not of the service. **Known sensitivity (round 6, measured under the former floor):** the former noise-floor example forced about 1,500
major collections and did not finish inside the 10-second bounded wait when the machine ran at load average 23 to 26 from other work; the
floor is now measured differently (settled readings, bounded at 60 attempts each) and its cost under load has not been re-measured.

Two figures moved or were corrected in round 5. `keptEntryBytes` is **2,048** (it was 320, then 1,536): the largest instance now
includes the admission's entry for the grant (1,517 where 1,326 left it out), which would have been 1.2 percent under 1,536. The
write report's standalone row is **16.5 KB, not 20.6 KB**: the old model was itself lazy (a page-number thunk per entry) and
overstated; the standalone instances now go through the same `forceOutcome` the service applies.

**The old running-write reading, explained.** The first rows read a running write held at its last page at 25 to 29 KB in the
service where the standalone model says 16.6 KB. The difference of the same job held at its last page and at its first page is
24,496 bytes; the harness's own log of the 255 native writes (the probe records every call) is 12,361 of them (measured as a
standalone value), and the rest, 12,135, is the 255 results at 48 bytes each (a cons cell and a pair: while the job runs the
results share the page number with the owner's staged page; the model's 64 bytes include the page-number box a *retained* report
owns once the transaction has ended, so it is the right figure for the retained report). **The same state read twenty times is
stable in 191 of 200 repeats (12,984) and steps by 31.5 to 31.9 KB to 44.5 to 44.9 KB in 9 repeats on macOS and 3 on Linux: one
32 KiB stack chunk of the worker.** That step is what made the in-service differences negative on the CI runner: a blocked
worker's stack is present in one reading and not the other. The running-write reading is therefore an observation, and its bound is
carried by the standalone row and by the finished report against the 33,280 charge. The Linux validation host (the Lima guest) is
**aarch64**; the CI runner is **x86_64**: the failure of the old rows reproduced on the guest, but the x86_64 figures were not
measured here.

A read's buffer and its result are two physical copies at the moment of completion, so both are
charged from dispatch. A job whose dispatch would need an **eviction** is not dispatched: `A.reserve`
may choose to evict backed, unpinned copies, and those copies belong to the terrain owner's caches, so
the service never takes that choice. The job stays queued, and the owner sees it:
`ServiceView.svWaitingForCache` counts the queued jobs refused for want of an eviction. **The owner
must drop (release) backed, unpinned cached copies when it is greater than zero**; the job runs the
next time the dispatch fits, and nothing else is signalled or retried.

The **volume ledger** (`svReserved`, per volume) has one definition: a backing contributes its file's
length plus any extra reservation still pending (`backingContribution`), the open adds it, a prepared
growth adds its extra, an abandon or a successful release subtracts the extra **after its set-length
has returned**, and a close subtracts exactly the backing's contribution **after its native close has
returned** (the closing record holds it until then); once every backing is closed every volume's figure
is zero. The
suite asserts both ledgers, the admission's and the volume's, after every sweep case, every close and
every random sequence.

### Growth

`submitGrowth` executes a growth the model proposed, against the committed allowance. Sizes are
validated here again (the minimum, the 1 MiB grid, the native offset limit) before any native work. An
**equal size is an idempotent no-op** (`GrowthNoChange`: nothing reserved, nothing changed); a smaller
size is refused. It reserves the extra range under the same proof and answers a `PreparedGrowth`,
which carries the service's identity and a fresh identity of this preparation, so a token of another
service, or of an earlier, abandoned or committed preparation, is refused. A prepared growth is **not
spendable**: a request naming the larger allowance is refused until the owner commits the model's
growth and then `commitBackingGrowth`. Old contents and the old allowance are authoritative throughout.

Every event is one transaction on the backing's growth slot; this is the table (the comment on
`GrowthSlot` in `Service.hs` is its source):

| State | submit growth | prepare finishes | cancel | commit p | abandon p | release finishes / fails | close |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `GIdle` | to `GRunning`, in the admission's transaction | n/a | n/a | refused | refused | n/a | closes |
| `GRunning` | refused (busy) | one transaction checks cancellation: published as `GPrepared`, or cancelled: the extra is released (a failed release leaves a charged pending record) and the slot is idle | the job stops at its next safe point and the same arbitration decides | refused | refused | n/a | waits for the job |
| `GPrepared p` | refused (busy) | n/a | n/a | the token must match: `GIdle` and the cap rises | to `GReleasing`, in the admission's transaction: the commit authority is gone from then on | n/a | released with the file |
| `GReleasing` | refused (busy) | n/a | not applicable | refused | refused | `GIdle`; a failed release is `GIdle` with the extra pending and charged | waits for the job |

A queued growth, abandonment or pending release that leaves the queue (a cancel, a discard, the closing of admission, the close of its backing) goes through the one withdrawal, which reverses what its admission installed (`GRunning` back to `GIdle`; `GReleasing (Just p)` back to `GPrepared p` with the token valid; `GReleasing Nothing` back to pending), so a cancelled queued job never leaves the slot stuck. An undelivered `GrowthPrepared` outcome that is discarded, or whose delivery failed (the callback raised or was cancelled and no other borrower received it), becomes a pending reservation `submitReleasePending` recovers.

A release that fails keeps a bounded **pending reservation**, charged on the volume and blocking
another growth, until `submitReleasePending` succeeds or the close releases it with the file.

### Ownership at every instant, exceptions included

A typed failure is not the only way out. Rounds 2 to 6 of review found one class under twenty-one findings:
*an exit, a release or a failure taken between a state change and the bookkeeping that completes it*. Each
exit of a thing the service holds now has **one mechanism that owns it**, and every table below enumerates
every member of its class (the ones generated from code are marked, and the suite fails to compile when a
member is added without a row).

**1. One withdrawal for a queued job** (`withdrawQueued`, `undoAdmission`). A queued job leaves the queue by
this one transaction whatever sends it away (`cancelTicket`, `discardTicket`, the closing of admission, the
close of its backing). It dequeues, reverses what admission of that kind installed (a growth gives its slot
back, an abandonment returns to `GPrepared` with its token valid, a pending release returns to pending), and
settles the job as cancelled. The case is total over the work kinds.

**2. One disposal for an outcome nobody received** (`disposeUndelivered`, total over every `Outcome`
constructor, no wildcard). A discard of a finished job, the end of a discarded running job, the close of the
backing a job names, the shutdown sweep and a **failed delivery** all call it: `Opened` closes the backing it
created; `GrowthPrepared` becomes an explicit pending reservation `submitReleasePending` recovers, the volume
figure unchanged; `Failed` and `Cancelled` keep their cleanup notes as evidence; `Pages` releases the cache
charge; the others own nothing.

**3. A charge ends when what it pays for is gone.** A backing claimed for close MOVES whole into a closing
record (`stClosingRecs`): its grant, its volume contribution, its pending reservation and its descriptor, and
nothing is released by the claim. One transaction after the native close has returned (`finishClosing`)
subtracts the reservation and keeps a failing close (a HELD close subtracts nothing and moves the grant to the held record:
item 22), and the record (reporting) CARRIES the grant until the
transaction that deletes it (`endClosing`) releases it; the drain joins the records. The same
question was asked of every other release (below) and none releases before the native call that frees the
thing has returned. The table is `Lifecycle.chargeRow` (total over `ChargeKind`) and the suite holds each
native call and asserts both ledgers *during* it:

| Charge | What it pays for | The one release site | Why the thing is gone there |
| --- | --- | --- | --- |
| JobRecord | the job's record (and a write's report metadata) | retireJob, after the outcome is taken or disposed of | the record is deleted in the same transaction; no native thing is behind it |
| DispatchStaging | a read's transfer buffer | finishJob, when the job ends | execute has returned: the native read is over and the buffer is released |
| ResultBytes | a finished read's result copy (cache, pinned) | retireJob | the bytes are dropped with the record when the outcome is taken or discarded |
| BackingRecord | a backing's entry, descriptor and file | endClosing, the one transaction that deletes the closing record, after the native close has returned and the close's diagnostics are done | the descriptor is closed and nothing of the close is left: the closing record, reporting or not, carried the grant until then |
| VolumeReserved | the ALLOWANCE reserved for the backing and any pending extra on the volume (allowance units) | finishClosing (a close that is not held), the seal (a held close), execRelease (a release) | the native close, or the release's set-length, has returned; for a held close, the service has ended |
| PendingReservation | an extra range a failed release left allocated | execRelease on success, finishClosing | the retried release's set-length has returned |
| GrowthExtra | an abandoned or failed growth's extra range | execRelease and giveBack on success | the set-length that frees it has returned: until then the extra stays counted |

**4. Every cleanup step runs independently**, whatever the step before it did; an exception from a step is a
cleanup failure of that step and never an exit that skips the next:

| Scope | Steps, each attempted whatever the others do | What an exception from a step becomes |
| --- | --- | --- |
| `execOpen` unwind | unlink retry; a fresh report of the descriptor's allocation (once a reservation was attempted); **the one classified close** of the descriptor (recorded as attempted before it is made); the settlement of the presecured charge (released, or moved to a held record) | a cleanup note of the step, and for the close the same typed identity as a registered backing's (an errno, or the text it raised); the close is never repeated; a held close is kept as labelled evidence (`BackingCloseFailed` / `BackingCloseRaised`) |
| `giveBack` (a growth that did not publish) | the release of the extra range | a release that failed: the extra stays pending and charged |
| `execRelease` | the release | the same; the exception propagates with its context after the pending record is made |
| `closeBackingCore` | the claim (the entry moves into the closing record, `CrNative`); the one native close; `finishClosing` (ONE transaction: subtract the volume reservation and carry the grant on the reporting record, or, for a HELD close, keep the reservation and move the grant to the held record; KEEP a failing close; mark the record `CrReporting`); three diagnostics; `endClosing` (ONE transaction deleting the record) | the close's exception is recorded, never retried, and kept like any failure; `finishClosing` precedes the diagnostics, and the record outlives them |
| `drainService` | closing admission; stopping the workers; joining them; closing every backing; joining the closing records (and saying so before it waits); disposing of every record; the SEAL (one transaction: every closing record has ended, the kept failures are read and their charges released, the phase becomes `Sealed`); composing the evidence | each wait is in the protected boundary; a cancellation is remembered (first wins) and delivered after the drain |
| start sequence | stop every started worker; join every started worker | a cancellation of either is remembered; the primary failure propagates |

**5. Every catch keeps its context.** The complete list of sites that catch an exception:

| Site | What happens to the exception |
| --- | --- |
| `withStorageService` (the body) | composed with the drain's cleanup evidence and rethrown with its context |
| `startWorkers` | the abort sequence runs, then rethrown with its context; the fresh throws (`NotThreaded`, `WorkerNotStarted`) have no cause to keep |
| `workerLoop` | anything out of the loop runs the one `stopService`, then is rethrown with its context |
| `quietly` | a diagnostic: a synchronous exception is dropped, an asynchronous one is returned to the caller |
| `evidenceOf`, `protectedly` | evidence carries the context of what it describes; an asynchronous exception is remembered and delivered after the wait, any other is rethrown |
| `withOutcome`, `withUse` | the borrow is released, the delivery counted (delivered or failed), then rethrown with its context |
| `runJob` | a defect finishes the job as a host failure (text bounded), stops the service, then rethrows; remembered cancellations of the close and the log are rethrown after the job finished |
| `execOpen` and its steps | an exception closes the descriptor once, unlinks again, and is rethrown composed with the cleanup failures |
| `execGrow` | the extra range is rolled back or left pending, then rethrown composed with the cleanup failures |
| `giveBack`, `execRelease` | a release that raised is a release that failed: kept as a pending reservation; `giveBack` keeps a cleanup note (errno -1) and not the exception itself |
| `closeBackingCore` (native close) | recorded as the close's exception in the report; never retried |
| `closeBackingId`, `closeUnwaited` | a remembered cancellation is delivered after the record has ended; the failing close was already kept inside `closeBackingCore`, so neither keeps anything itself |
| `Volume.linuxFilesystemName` | a failed read of the mount table is an unnamed filesystem, which is never qualified: a deliberate conversion to a typed result, not a rethrow |

**6. No failure without a keeper** (`keepEvidence`, the one keeper). Every cleanup note and every failed close has
exactly one keeper, and a failed close's is **always the service**: `closeBackingCore` keeps it inside the transaction
that releases the close's charges (`finishClosing`), whoever asked for the close. The `CloseReport` a caller receives
is a **copy**: receiving it does not discharge the failure, and a failed close always ends the service's scope with its
labelled typed failure (`BackingCloseFailed backing errno`, or `BackingCloseRaised backing text` for a close that raised,
the text bounded by `maxHostFailureChars`). The service's evidence holds at most 64 failures, charges each `keptEntryBytes`,
**counts** one that does not fit (or whose charge is refused) and reports the count at the end as one more labelled
failure; every kept entry is evaluated when it is kept. Every site that closes a backing, and every discarded result
that can carry a failure:

| Call site | What it can carry | Keeper |
| --- | --- | --- |
| `closeBackingCore`, for every close: `closeBacking` (public, through `closeBackingId`), `discardTicket` of a finished `Opened`, `runJob` after `finishJob`, a failed delivery of an `Opened`, and the drain | the failing close, typed (`KeptClose`) | the service, inside the core: `finishClosing` keeps it in the same transaction that releases the close's charges and marks the record; the caller's `CloseReport` is a copy |
| `disposeUndelivered` of `Failed` or `Cancelled` | cleanup notes | `keepEvidence` |
| `withdrawQueued`, `finishJob` of `Cancelled []` | nothing (no notes) | none needed |
| `runJob` defect, `finishJob` of `Failed HostFailure` | the defect's bounded text (a copy) | the outcome, `stDefect` and the rethrown exception |
| `startWorkers` abort, `protectedly` waits | a remembered cancellation | subsumed by the primary failure that is rethrown |
| `drainService` waits | a remembered cancellation | the late value delivered after the drain |
| `closeBackingCore`'s claim, `disposeUndelivered` | the `Opened` of the backing being closed | the close itself (no second close) |
| `quietly` | a log's cancellation | folded into the caller's remembered one |
| `keepEvidence` on a sealed service | (nothing may be kept after the seal) | a defect: `SealedMutation` is thrown, nothing is kept or charged |

**7. A delivery has three ends.** *Delivered*: a `withOutcome` callback returned normally, the caller owns what
the outcome carries (a token, an opened backing), the record is retired. *Failed*: the callback raised or was
cancelled and no borrower received it: nobody owns it, and it goes through the one disposal (a preparation
becomes a pending reservation, an opened backing is closed with its report kept, notes go to the evidence).
*Undelivered*: the discard. A nested take that raises while another borrower holds the outcome disposes of
nothing; the borrower's delivery stands. For an `Opened` outcome a failed delivery **closes** the backing:
nobody can name it, so leaving it open until shutdown would be a descriptor and a volume charge nobody can
reach. A cancellation delivered after the callback returned is counted as a failed delivery (the caller sees
the exception).

**8. One worker exit** (`stopService`). The worker's loop is masked with **no unmasked region** around the
dispatch: under `mask`, `atomically` is interruptible exactly while it is blocked in a retry, so the wait for
work or for the stop can still be cancelled, and a transaction that committed (the job is running) is always
followed by `runJob`. Every exit of the loop but the stop token runs `stopService` (admission closed, queued work
settled, the reason recorded) and then propagates; any exit that leaves admission open, before the mask included,
meets the worker's guard, released before its completion is published. Of the other restore sites, `withStorageService`'s body, `withOutcome`'s
callback and `withUse`'s action, nothing is committed inside the unmasked region (a borrow is committed before
and released after, both masked). The suite enumerates the exit points (`ExitPoint`) with the service kept
running: a later submission is refused with `ServiceStopped`, work queued before settles, the other worker's
held job finishes, and the invariants hold (admission open implies both workers alive, running jobs do not
exceed workers alive):

| Exit point | How it is reached | Asserted after it |
| --- | --- | --- |
| the diagnostic after a finished job | a sink that cancels the "Backing opened" log | stop reason recorded and admission closed (observed); typed refusal; queued work settled; the other worker's held read finished; service ends normally |
| the dispatch wait | `throwTo` the worker threads the seam noted at start | the same |
| a defect in a job | an injected exception in a read | the same |

Not a row: the cancellation window between the dispatch commit and the return of the (now removed) unmasked
region, and a remembered cancellation out of an unwaited close inside `runJob`: there is no seam or gate to
hook (the first is closed by structure and the invariant, the second runs the same function as the closes the
examples hold).

**9. A diagnostic is never an exit.** Every log call goes through `quietly`: a synchronous exception from a
logger is dropped, an *asynchronous* one reaching a log (a cancellation at the interruptible point of a sink
that blocks) is **returned** to the caller, which finishes its bookkeeping and delivers it after. **Policy,
reversed in round 3:** a worker that ends at any point, a cancellation at the "Backing opened" log included,
**stops the service** (the one stop above): a `Logger` is a public port, so a cancellation at the log is
reachable through the public API.

**10. Why a backing's descriptor is owned by a table (requirement 7), and the lexical final owner.**
[`docs/resources.md`](../../docs/resources.md) makes every lifetime lexical except two collections, and both are
single-operation structures: the thread-owned collection refuses every thread but its owner
(`NotOwnerThread`) and does not support concurrent member operations, the capability-owned collection is
"not a concurrent data structure" and refuses a second thread, and both answer `RetirementInUse` for a
borrowed member and never wait. This backend needs two workers inside native calls on the same descriptor at
once and a close that **waits** for its running calls and borrowers with no deadline, so neither collection
can own a backing's descriptor. `withStorageService` is the lexical final owner: it starts the two workers in
the caller's group (`allocResource`), runs the body, and, in its protected final step, closes admission, stops and
joins the workers, closes every backing, joins the closes in flight, disposes of every record and composes the
failures with `composeCleanup`; nothing outlives it. The guarantees of the failure table and the mask
discipline, each with its proof:

| Guarantee | Mechanism | Example |
| --- | --- | --- |
| Closed exactly once | the claim removes the entry and the close is recorded as attempted before it is made | Lifetime "never closes twice... descriptor number reused"; the sweep's close rows; the matrix's Close cells; control: a failed close retried |
| The close is a bounded call made uninterruptibly | `uninterruptibleMask_` around the one native call, the hand-off masked | the sweep's close row with a cancellation injected while the closing thread waits for a held call |
| The wait is outside any masked release, interruptions remembered | `protectedly` in the caller's boundary | "joins a close another caller claimed" (the drain observed blocked, no timer); "still waits for a close in flight when a cancellation reaches the log of that wait" |
| The primary failure and the labelled cleanup failures are composed | `composeCleanup`, `cleanupFailuresInContext` | Lifetime "keeps the primary failure and the cleanup failure of a close, and a defect stops the service"; "attempts the descriptor's close even when the unlink cleanup throws (twice)"; the cleanup-exception cells |
| Nothing is dropped | the one keeper, counted drops | the keeper examples (a discarded open whose close fails; a close with a cancellation instead of its report; 64 kept and the rest counted; a close that RAISED keeps its typed identity) |
| A failed close always ends the scope with its typed failure | `finishClosing` keeps it inside the core; the report is a copy | Lifetime "never closes twice" and the sweep's close rows end with the labelled failure; the discard and `closeBacking` examples with a cancellation pending during a held failing close; "keeps a close that RAISED as its own typed failure" |
| The service cannot end, nor its logger be used, while a close is in its diagnostics, and the records a held logger can leave are bounded | the closing record lives through them (`CrReporting`) CARRYING the grant; the drain and the seal join it | "keeps a close tracked through its post-native diagnostics" (the diagnostic held, the drain observed waiting by its own log, then released); "charges a closing record for as long as it lives" (repeated open, take and close against a held logger meets pressure) |
| Nothing commits to a service after its scope ended | the seal transaction and `SealedMutation` | the sealed-service example over every public mutator (the table in item 14) |

**11. A real failure of `close` cannot be induced, and what the backend does about it** (owner decision, round 7). On the two
qualified filesystems a `close` of a regular file cannot be made to fail inside the approved fixtures (no network or
delayed-write filesystem is qualified), so the macOS close-error ownership is **not qualified**, by the owner's decision
(option A: [the amendment](https://github.com/coghex/hetoimasia/issues/663#issuecomment-6838600845), marker `owner-decision:663-macos-close-error`, and the issue's re-approval at the
amended spec, [https://github.com/coghex/hetoimasia/issues/663#issuecomment-6838757655](https://github.com/coghex/hetoimasia/issues/663#issuecomment-6838757655)); item 22 has the behaviour. **The backend assumes nothing a platform has
not established:** the close is made once and never retried on every platform (nor is an `EINTR`: the close is a bounded
call made uninterruptibly); a failure or an exception is kept and reported; and what happens to the backing's reservation
follows the platform-fact table in `Native.hs` (item 22).

**12. An effect is owned before its after-hook runs** (`around`, `Owns`; round 4, finding 1). A native effect runs
through ONE function, `around seam op owns act`: the before-hook, the effect, **the recorder of what the effect
obtained**, and only then the after-hook. `Owns a = NothingAcquired | Acquires (a → IO ())` makes every site say what
it acquires. For an `Acquires` site the effect and its recorder run together under `mask_` **inside `around`**: a
`safe` foreign call is not interruptible, so the mask delays nothing, and `around` does not depend on its caller
being masked (the worker is, by `workerLoop`; the probe and the fixture call `createPrivate` unmasked); the hooks stay
outside the mask, where a cancellation can reach a blocked one. The mask is structure, not an example: the window it
closes is between two instructions, with no seam and no gate to hook (stated in the evidence's honest list). Every
`around` site, with what it acquired or released and who owns it when the after-hook raises:

| Site, native op | What the call acquired or released | Who owns it if the after-hook raises | Example |
| --- | --- | --- | --- |
| `createPrivate`, `OpCreateFile` | a descriptor and a name (**acquired**) | the recorder, run before the hook: `execOpen`'s reference to the created file; its handler unwinds (one close, the unlink retried) whatever the hook did | the sweep, open/create after the effect (thrown, asynchronous); "a worker blocked in the after-hook of a create, cancelled while blocked, leaves no descriptor and no name" |
| `unlinkFile`, `OpUnlinkFile` | releases the name | a lost `Right ()` is an exception; the unwind retries the unlink (ENOENT on the retry is success) | the sweep, open/unlink, after the effect |
| `verifyPrivate`, `OpCloexecFlag`, `OpStatFile` | nothing | n/a: the open unwinds as for any failure | the sweep, open/cloexec and stat (verify private) |
| `reserveRange`, `OpReserveRange` | allocated space (the extra range) | the descriptor's file: an open closes its descriptor, a growth's `giveBack` rolls the extra back on any exception | the sweep, open/reserve and grow/reserve, after the effect |
| `reserveRange`, `OpSetFileLength` (establish) | the length | the same | the sweep, set length rows |
| `reserveRange`, `OpStatFile` (verify) | nothing | n/a | the sweep, stat rows |
| `releaseExtra`, `OpStatFile` and `OpSetFileLength` (up, down) | frees space | a lost result is a release that FAILED: the extra stays a pending reservation, accounted (never less than physical) | the sweep, grow/set length (rollback) and release rows: "reported covers physical, and a larger figure is a pending reservation" |
| `readFully`, `OpReadAt` | bytes in the transfer buffer | nothing to release; the job fails as a defect (`runJob`) and the service stops | the sweep, read |
| `writeFully`, `OpWriteAt` | bytes in the file (nothing to release) | the same | the sweep, write |
| `closeFile`, `OpCloseFile` | releases the descriptor | recorded as RAISED, never repeated; `closeBackingCore` keeps it (item 13); one native close is asserted | the sweep, close and the cleanup-close rows, after the effect |
| `Volume.profileOf`, `OpStatFile`, `OpStatFilesystem` | nothing | n/a | the sweep, stat (profile) and statfs |
| `Service`: `OpWorkerStart`, `OpWorkerStop`, `OpVolumeWait` | before-hooks only (`seamBefore`; no after-hook) | nothing is acquired before them | the startup rows; "still waits for a close in flight" |

The ownership sweep has an **after dimension**: each of its 21 native calls at its stage is injected five ways (a typed
failure, a thrown exception, a cancellation, and, **after the effect has happened**, a thrown exception and an
asynchronous-typed one) = **105 cases**, each ending with the descriptors and names gone, the tracked backings equal to
the open descriptors, both ledgers and the volume figure right, the invariants holding, and (for a close) exactly one
native close made. The sweep found one real state: after a rollback's set-length happened and its after-hook raised,
the result is lost, so the service keeps the extra as a pending reservation although the file is already freed: an
**over-count, never an under-count**, recoverable by an explicit release (the sweep asserts the figure covers what is
physical, and that a larger one is a pending reservation).

**13. The close core owns everything until it returns, and a record is charged for as long as it lives**
(`closeBackingCore`; round 4 finding 2, reversed in part by round 5). In order, masked end to end: the claim moves the entry
whole into `stClosingRecs` as `CrNative` (every charge stays paid); the **one** native close (uninterruptible, its hooks
inside); ONE transaction, `finishClosing`, subtracts the volume reservation (the space is free; the node leaves the ledger at
zero), **keeps a failing close in the evidence** and marks the record `CrReporting`, **which carries the backing's control
grant**; the diagnostics, through `quietly`; ONE transaction, `endClosing`, releases that grant and deletes the record;
return. **Round 4 had released the grant at `finishClosing` ("a reporting record no longer pays"): that was wrong.** With a
logger held on the log "Backing closed", a caller could open, take and close again and again: each native close freed its
credits for the next open and left one more uncharged reporting record and blocked close behind, bounded by nothing. The
records are now bounded by the control account like every other record: a held logger meets pressure (a typed
`BusyNow (AccountPressure _)` for the next open), asserted by a test that narrows the account to three backing records,
holds the log, repeats open, take and close until the refusal, and checks the account and the invariants at every step. Shutdown joins the records
in its explicit wait and again in the seal, so the service cannot end, and its logger cannot be used after its scope,
while a close is in its diagnostics. The keeping is inside the core (item 6): a failed close always ends the service's
scope with its typed failure, whoever asked, and the `CloseReport` a caller receives is a copy. `discardTicket` is masked
end to end too (it was the one public function that was not).

**14. The service seals** (`Phase = Running | Closing | Stopped | Sealed`; round 4, finding 4(iii)). The last
transaction of the drain waits for every closing record to end, reads the kept failures, releases their charges, clears
them and sets `Sealed`; `closeAdmission` keeps a sealed service sealed (it could have downgraded it). After it nothing
can commit to the service or charge it: every public mutator, on a drained service whose handle escaped, is asserted
(table generated from the example's own rows) to refuse or find nothing, to leave the snapshot unchanged (compared whole)
and the admission ledger at zero:

| Function | On a sealed service |
| --- | --- |
| `submitOpen` | refused: ServiceStopped |
| `submitRead` | refused: BackingClosed (the backing is gone) |
| `submitWrite` | refused: BackingClosed |
| `submitGrowth` | refused: BackingClosed |
| `submitAbandon` | refused: BackingClosed |
| `submitReleasePending` | refused: BackingClosed |
| `commitBackingGrowth` | refused: BackingClosed |
| `withUse` | refused: BackingClosed, the action never runs |
| `withOutcome` | answers Nothing: the ticket names nothing, the callback never runs |
| `discardTicket` | finds nothing: no effect |
| `cancelTicket` | answers CancelUnknown |
| `closeBacking` | finds no backing: nothing closed, no native call |
| `keepEvidence` | a defect: SealedMutation is thrown, nothing is kept or charged |

The borrow releases of `withOutcome` and `withUse` and `finishDelivery` cannot run after the drain (it waits for
borrowers), so the entry points above are the complete set.

**15. Public functions: masking, and every effect-then-record pair** (round 4, finding 4(i)):

| Function | Masked? | Effect-then-record pairs | Unmasked point between them |
| --- | --- | --- | --- |
| `withStorageService` | workers started under `mask`, body unmasked, the drain masked | workers started then counted in `startWorkers`'s own handler | none |
| `submitOpen`, `submitRead`, `submitWrite`, `submitGrowth`, `submitAbandon`, `submitReleasePending`, `commitBackingGrowth`, `cancelTicket` | one STM transaction each | none (the effect is the record) | none |
| `awaitTicket`, `pollTicket`, `backingView`, `serviceView`, `snapshotOf` | STM reads | none | none |
| `withOutcome` | `mask`: the borrow committed in one transaction, the body unmasked, release and `finishDelivery` in one transaction, the disposal's close masked | the borrow, then the release | none unmasked between an effect and its record |
| `withUse` | the same | the same | none |
| `discardTicket` | **`mask_` end to end (it was unmasked between the transaction that retires the record and the close of the backing nobody can name: found in round 4)** | the retiring transaction, then the close | none |
| `closeBacking` | `closeBackingCore` is `mask_` end to end; the late cancellation is rethrown only after the record ended | the claim, the close, the keeping, the record's end | none |

**16. Every log call** (round 4, finding 4(ii)): seven sites, all through `quietly`, none able to be an exit.

| Log | Thread | What makes shutdown wait for it |
| --- | --- | --- |
| "Drain waits for closes in flight" | the drain's own | it is the drain |
| "Backing close failed", "Backing close raised", "Backing closed" | the closing caller (a caller, a worker or the drain) | the closing record stays `CrReporting` until `endClosing`; the drain and the seal join it |
| "Backing opened", "Storage worker defect", "Open cleanup step raised" | worker threads | the drain joins the workers |

No log runs on a caller's thread outside a tracked record.

**17. Hooks that can block, not only raise** (round 4, finding 4(iv)): a before-hook gate was covered (a cancellation
delivered while blocked: the effect has not happened). An after-hook gate: "a worker blocked in the after-hook of a
create, cancelled while blocked" (observed blocked after the create succeeded, `throwTo`, then no descriptor, no name,
the job finished as a failure, the service stopped, the invariants hold). The close's hooks run inside its
`uninterruptibleMask_` by design: a blocked hook holds the bounded close and a cancellation is **pending until it
returns**; the examples hold exactly that (a failing native close held, a cancellation pending, the close returning its
error, the cancellation delivered after, the failure kept and the record gone).

**18. The service retains only evaluated values** (`forceOutcome`, `scrubWork`, `forceSpine`; round 5). A thunk is a hidden
reference to what it was built from, and a record that keeps one keeps all of it, uncharged. The round 4 write report was the
instance: `execWrite` ended a failed or cancelled write with `reverse acc <> [(q, NotAttempted) | (q, _) <- (p, bytes) : rest]`,
and a strict field forces only the first cell, so the finished job retained a thunk that held `rest`, **the staged pages with
their bytes** (about 1 MiB a job, measured: 1,034,851 bytes a job with 24 held untaken), for as long as the outcome was untaken
and after the transaction that owned those buffers had ended. Looking for it found a second retention: the finished job's own
work (`WWrite sw`) kept the staged pages (1,050,673 bytes a job), and a first scrub that replaced the bytes still kept a 256-cell
list of pairs (12 KB a job). Now: `finishJob` stores an outcome only after a total walk of it (`forceOutcome`: every list to its
end and each element, the pages of a read, the report's pages and results, the notes, a failure through its derived `Show`,
which reaches the `Maybe` contents and `String`s the strict fields do not), `execWrite` builds its report completely, a finished
job drops its work to its shape (`scrubWork`: no pages, no list; the record keeps what it paid as the number `jCharge`).
Every other retained record, the fields that could hold a thunk and what forces them:

| Record | Fields that could hold a thunk | What forces them |
| --- | --- | --- |
| a job at admission | `jBacking` (it was `Just` of a lazy selection of the id from the `Backing`); the work (an open's directory is the caller's view; the staged pages are the owner's list, shared) | `jBacking` is forced; the directory is copied at `submitOpen` (item 20); the owner's list is shared and is dropped at finish |
| a finished job | the outcome; the work | `forceOutcome`, in the strict `jPhase` that the strict map insert evaluates inside the transaction; `scrubWork` |
| a backing's entry | `ePending` (`Just (to - from)`, built lazily at three sites: growth commit, abandon, rollback) | forced at each site; every other field is a strict scalar or record, and the growth slot's `PreparedGrowth` is strict |
| a kept failure | the evidence list's spine (a lazy `<>` chain); the close's text | `forceSpine`; an evaluated copy forced when kept |
| a closing record | none | `CrNative !Entry`, `CrReporting !Grant` |
| the stop reason, the defect text | the text | evaluated copies (`T.copy`) forced when stored |
| the shared admission | not this module's | not changed |

The measurement that found it is a test, not a reading: the standalone model of the report, **validated against real jobs held
untaken** (the row table above), with two controls: the outcome not walked and the report built lazily makes the first-page-failed
row read 1,034,851 bytes a job and fail, and a finished write that keeps its pages makes the all-written row read 1,050,673 and fail.
The validation found three flaws in the test itself, each of which would have hidden the finding: the standalone model was lazy
(it overstated by 4 KB), `bigWrite` took no argument so the compiler floated its page list out as ONE shared constant (every write
shared the same pages), and the harness's log of native calls keeps 256 entries a write (the test's memory, not the service's).

**19. Every container the service holds is bounded and charged, and so is every thread it can be asked to hold** (round 5).
Each container and counter of the service's state, what bounds it, what pays for each element, where the charge is taken and
released, and the proof (the invariant checker asserts the bound at every checkpoint of the matrix, the sweep, the property, the
exits and shutdown):

| Container | Bounded by | Charge per element | Taken by | Released by | No element outlives its charge: |
| --- | --- | --- | --- | --- | --- |
| jobs | `maxJobRecords` (32) and the control account | `jobCharge` in `jControl` (4,096; a write adds its report metadata) | `admitJob`, with the insertion | `retireJob`, with the deletion | the control equation (the sum of the records' charges) |
| queue | `maxQueuedJobs` (8); its elements are live jobs' ids | inside the job's record | `admitJob` | `withdrawQueued`, `dispatchNext` | queued <= 8 and equals the queued jobs |
| backings | the control account | `backingRecordBytes` in `eGrant` | the open's registering transaction | not at the close claim (the entry MOVES); `endClosing` | the control equation |
| closing records, native | the same account | the same grant | the claim (the move) | `endClosing` | the control equation; the descriptor bounds |
| closing records, **reporting** | the same account | **the same grant, carried** | `finishClosing` | **`endClosing`, with the deletion** | the control equation; the pressure example |
| evidence | `maxKept` (64), drops counted | `keptEntryBytes` in the `Kept` | `keepEvidence`, with the insertion | the seal transaction | evidence <= 64; the equation; the sealed example |
| the volume ledger | one node per volume with a contribution | inside `backingRecordBytes` (a node per backing, conservatively) | the open's registration | `subReserved`: **the node leaves the map at zero** | no node at zero (round 5 found one that stayed after the last close); the reserved-figure equation |
| busy volumes | one per worker (2) | none: at most the two workers | `withVolume`'s acquire | its bracket | busy <= workers |
| counters and words (`stNextJob`, `stNextBacking`, `svNames`, `stFair`, `stRunning`, `stWorkers`, `stMutation`, `stEvidenceDropped`) | one machine word each | none | n/a | n/a | not collections |
| `stDefect`, `stStopReason` | one bounded text each (an evaluated copy), per service | none: a constant of the service | the first reason, the latest defect | the service's end | one value |
| the configuration's qualified names (`scQualified`) | `maxQualifiedNames` (16) names of at most `maxQualifiedNameBytes` (32) bytes, checked where it is made (round 6) | none: a constant of the service, at most 16 x 32 = 512 bytes of names | `mkStorageConfig`, after every check passed | the service's end | one value, bounded by the two limits; a refusal copies nothing |

The dual: every place a thread of a caller or a worker can be held by something the service does not control (a logger sink, a
seam hook, a callback body), the record that exists while it is held, and what that record is charged:

| A thread held in | The record while it is held | Charged |
| --- | --- | --- |
| a log sink after the native close (a closing caller: `closeBacking`, `discardTicket`, `runJob`'s discarded open, a failed delivery, the drain) | the reporting closing record | `backingRecordBytes`, carried (it was **uncharged** in round 4: the finding) |
| a seam hook inside the native close | the native closing record | `backingRecordBytes` |
| the claim, waiting for jobs and borrowers | the entry in the backing map (closing); the waiter is a blocked retry with no record | `backingRecordBytes` |
| a worker in a seam hook inside a job's native call | the running job | `jobCharge` (and the buffer and result of a read) |
| a worker in "Backing opened", "Storage worker defect" or "Open cleanup step raised" | the finished job's outcome until it is taken | the job record; the worker is one of two |
| a caller inside a `withOutcome` or `withUse` body | counters on the job and the entry | their own |
| an open in a hook before its registration | the running job, and the file owned by `execOpen` (at most one per worker) | `jobCharge` (the backing record is charged at registration, all or nothing) |
| the drain in a log or a protected wait | none (the phase is closing) | n/a |
| `startWorkers` in the start hook | the worker counter | n/a (at most 2) |
| `withVolume`'s wait | the busy-volume set | none |

Round 5 found two members unbounded or outliving their charge: the reporting closing record and the volume ledger's node.

**20. A handle is checked against its service in one place, and the service retains its own copies of what it is handed**
(round 6). The first five rounds were about the inside of the service; round 6's two findings were at its edge.

*Handles.* `backingView` discarded the handle's service identity and looked the bare id up: every service numbers its backings from
1, so another service's handle, or one from a service that had ended, read an unrelated backing's capacity, pending reservation
and lifecycle state. The fix is one resolver per handle type and nothing else reads a caller-supplied handle's fields:
`resolveBacking` (the service identity first, then the id and identity), `lookBacking` (the entry a handle names in a state, or
`ForeignHandle` or `BackingClosed`), `resolveTicket` (the job id a ticket names *here*, else nothing; `lookupTicket` is built on it)
and `ownsPrepared` (a growth token is this service's); `madeBacking` reads the id of a handle this service *made*, never one a
caller supplied. Every function that takes a handle goes through them (about nine had each pattern-matched the handle themselves,
each with its own foreign check in its own order; `growthBlocks` read the bare id; `submitWrite` compared the handle's identity
before its service). **Public behaviour that changed:** `backingView` of a foreign handle is `Nothing` (it was an unrelated
backing's view); a foreign growth token to `submitAbandon` is `ForeignHandle` (it was `NoPreparedGrowth`, like
`commitBackingGrowth`); a foreign handle to `submitWrite` is `ForeignHandle` even when its store identity also mismatches. The
sweep (`Test.TerrainRuntime.Storage.Boundary`) runs every function that takes a handle, 14 of them, with a handle of a **live
foreign service** and with a handle of an **ended service**, against a service whose ids overlap (it holds a backing 1 and a finished
untaken job 1): the typed refusal or `Nothing`, and the whole snapshot and view of the service that was handed the handle (and of the
one that made it, while it is live) compared before and after. Controls: R6-A1 (`backingView` by the bare id) and R6-A2 (the resolver
without the identity check) each fail it.

*Owned copies.* A `ByteString` is a view: a 4-byte directory cut from a 16 MiB buffer keeps all 16 MiB alive, and the service kept the
caller's `OpenSpec` in queued and finished jobs for the price of one record. It is the third member of "it retains what it was made
from" (the lazy tail and `jWork`'s pages, item 18, were the others), closed this time by type. Every retained field whose type can
alias a larger allocation, where it comes from, whether it can be a view, and what makes it the service's own:

| Retained field | Comes from | Can it be a view or share with the caller | What makes it the service's own, or why sharing is the contract |
| --- | --- | --- | --- |
| a job's `WOpen` directory | the caller | **yes** (the finding) | an own copy (`BS.copy`) forced at `submitOpen`, the one place the record is built; bounded by `maxDirectoryBytes`, charged inside `jobRecordBytes` |
| a job's `WOpen` identity and configuration, `WRead`, `WGrow`, `WRelease` | the caller | no: `Word64` scalars | n/a |
| a job's `WWrite` page list | the owner's transaction | yes, by contract: shared, never copied | the owner's, paid by the transaction's reservation; dropped when the job finishes (`scrubWork`) |
| an `Opened` outcome's `Reservation` filesystem name; a `FilesystemNotQualified` name | the platform: on Linux a view into the whole text of `/proc/self/mountinfo` (`BC.words` slices), on macOS a copy | **yes** (Linux: one outcome kept the whole mount table) | the profile's own copy, built evaluated in `profileOf` (the result is a value, not a thunk holding the name) |
| a `Pages` outcome's pages | the service: one `BS.packCStringLen` copy per page | no: each page is its own 4 KiB allocation | charged `resultPageBytes` a page until taken |
| a `Written` report, an entry, a `Kept`, a closing record, the stop reason, the defect | the service | no: scalars, or bounded evaluated texts (`T.copy`) | item 18 |
| the configuration's `scQualified` names | the caller (`mkStorageConfig`) | **yes** (found while checking this table: the code kept the caller's lazy list of views for the life of the service, and the first draft of the table claimed a copy) | an own, evaluated copy of every name, **after every check passed** (a refusal copies nothing), at most `maxQualifiedNames` (16) names of 1 to `maxQualifiedNameBytes` (32) bytes of printable non-space ASCII: a macOS type name is at most 15 characters and a Linux one a short registered word (`fuse.` and a subtype the longest: `fuse.gocryptfs`, `fuse.vmhgfs-fuse`); a type name has no space or control byte and is ASCII; the list is walked at most one name past the limit |
| a `CloseReport`'s exception text | the service (`T.pack` of `show`), returned to the caller | no: not retained by the service, which keeps a bounded copy | n/a |

Typed refusals of a configuration: `HeadroomBelowMinimum` (still first), `TooManyQualifiedNames`, `QualifiedNameEmpty`,
`QualifiedNameTooLong n`, `QualifiedNameNotPrintable`. Evidence: the retention rows (under "Scheduling and accounting") and the
configuration examples (each limit accepted, each refusal asserted, an infinite list refused without hanging). Controls: R6-B1
(directory not copied), R6-B2 (filesystem name not copied), R6-B3 (names as views), R6-C1, R6-C2, R6-C3 (no count bound, no length
bound, no byte check) each fail their example. The row for the profile found one more thing: `profileOf` returned the profile as a
lazy constructor application that held the name (2,097,655 bytes a profile with the copy in place); it now builds and forces it.

**21. The public boundary** (round 6). Every export of `Hetoimasia.Terrain.Runtime.Storage`, one row each, as data in
`Test.TerrainRuntime.Storage.Boundary`; the suite **reads the module's export list from its source** and fails when an export has no
row or a row has no export, and when a function that takes a handle is not in the sweep (control: removing a row fails both
checks). The tables below are generated from that data. What validates each argument, what each function retains and how it makes
that its own, what it returns and whether that aliases anything, whether it is masked or atomic, and its answer on a stopped, a
sealed and a foreign service; the queries are checked as carefully as the mutators (`backingView`, `serviceView`, `pollTicket`,
`awaitTicket`, `backingIdentity`, the prepared-growth accessors):

| Export | Arguments and what validates each | Retains, and how it is its own | Returns (aliasing, exposure) | Masked or atomic | Stopped, sealed, foreign |
| --- | --- | --- | --- | --- | --- |
| `withStorage` | config (validated when made), the shared admission, a worker group, a logger; the threaded runtime is checked | nothing of the arguments beyond the handles it was given (the group and the logger are the caller's) | the body's result; a service whose scope ends with the body | workers started masked, the body unmasked, the drain masked | n/a (starts); a refusal to start is `StartFailure` |
| `mkStorageConfig` | the qualified list (at most `maxQualifiedNames` names, each non-empty, at most `maxQualifiedNameBytes` bytes, printable non-space ASCII; the list is walked at most one name past the limit) and the headroom (at least `minHeadroomBytes`) | its own EVALUATED copy of every name, made only after every check has passed (a refusal copies nothing); a constant of the service, charged to nothing, bounded by the two limits | a typed `StorageConfigError` (`HeadroomBelowMinimum`, `TooManyQualifiedNames`, `QualifiedNameEmpty`, `QualifiedNameTooLong`, `QualifiedNameNotPrintable`) or a config | pure | n/a |
| `backingIdentity` | a backing handle | nothing | the store identity the handle was made for (two scalars); reads nothing of any service | pure | the same for any service: a handle carries its identity |
| `preparedFrom` | a growth token | nothing | a scalar | pure | n/a |
| `preparedTo` | a growth token | nothing | a scalar | pure | n/a |
| `preparedAllocated` | a growth token | nothing | a scalar | pure | n/a |
| `stageWrite` | a store and its active transaction (the model's) | the transaction's pages, shared (the owner's) | a staged write or a typed `WriteRefusal` | pure | n/a |
| `stagedPages` | a staged write | nothing | the owner's page list, shared | pure | n/a |
| `stagedTxn` | a staged write | nothing | a scalar | pure | n/a |
| `submitOpen` | the directory (non-empty, at most `maxDirectoryBytes`, no NUL), a store identity, a configuration | an OWN COPY of the directory (`BS.copy`, forced) in the queued and the finished job; the identity and the configuration are scalars | a ticket, or a typed refusal; nothing aliasing service state | one transaction | stopped: `ServiceStopped`; sealed: `ServiceStopped`; no handle to be foreign |
| `submitRead` | a backing handle (service identity, then id, then phase), a configuration (against the committed allowance), a first page and a count (1 to 256, inside the file) | scalars only | a ticket or a typed refusal | one transaction | stopped/sealed: `ServiceStopped` or `BackingClosed`; foreign: `ForeignHandle` |
| `submitWrite` | a backing handle, a staged write (the identity equals the backing's, at most 256 pages, each exactly one page, inside the file, each named once) | the owner's page list, shared while the job is queued or running and DROPPED when it finishes | a ticket or a typed refusal | one transaction | stopped/sealed: `ServiceStopped` or `BackingClosed`; foreign: `ForeignHandle` |
| `submitGrowth` | a backing handle, a base (the committed allowance) and a target (larger, 1 MiB grid, minimum, offset limit) | scalars only | a ticket or a typed refusal | one transaction (the slot moves with the admission) | stopped/sealed: `ServiceStopped` or `BackingClosed`; foreign: `ForeignHandle` |
| `submitAbandon` | a backing handle, a growth token (this service's, the current preparation) | scalars | a ticket or a typed refusal | one transaction | foreign handle or foreign token: `ForeignHandle`; sealed: `BackingClosed` |
| `submitReleasePending` | a backing handle | scalars | a ticket or a typed refusal | one transaction | foreign: `ForeignHandle`; sealed: `BackingClosed` |
| `commitBackingGrowth` | a backing handle, a growth token (this service's, the current preparation) | scalars | `()` or a typed refusal | one transaction | foreign handle or foreign token: `ForeignHandle`; sealed: `BackingClosed` |
| `writeOutcomes` | a write report | nothing | a fresh list of page numbers and outcomes | pure | n/a |
| `awaitTicket` | a ticket (service identity, then id) | nothing | `()` once the job has finished; a ticket that names no job here (taken, discarded or foreign) is finished at once, which shows nothing of another service | an STM read | stopped/sealed/foreign: returns at once |
| `pollTicket` | a ticket | nothing | whether the job has finished (a ticket that names nothing here: yes) | an STM read | stopped/sealed/foreign: `True` |
| `withOutcome` | a ticket, a body | nothing: the body runs over an EVALUATED outcome the service made | the body's result, or `Nothing` (not finished, taken, discarded or foreign); the callback never runs then | borrow committed masked, body unmasked, release masked | foreign: `Nothing`; sealed: `Nothing` |
| `discardTicket` | a ticket | nothing | unit; no effect on a ticket that names nothing here | masked end to end | foreign: no effect; sealed: no effect |
| `cancelTicket` | a ticket | nothing | `CancelResult` (foreign or unknown: `CancelUnknown`) | one transaction | foreign/sealed: `CancelUnknown` |
| `withUse` | a backing handle, an action | nothing | the action's result or a typed refusal; the action never runs on a refusal | borrow committed masked, action unmasked, release masked | foreign: `ForeignHandle`; sealed: `BackingClosed` |
| `closeBacking` | a backing handle | nothing | a copy of the close's report (a foreign or closed handle: nothing closed, no native call) | masked end to end | foreign/sealed: a report that closed nothing |
| `backingView` | a backing handle (service identity, then id) | nothing | a COPY of scalars (committed, length, pending, borrows, flags), or `Nothing` for a handle of another service or a closed backing | an STM read | foreign/sealed: `Nothing` |
| `maxQueuedJobs` | none | n/a | a constant (8) | pure | n/a |
| `maxRunningJobs` | none | n/a | a constant (2) | pure | n/a |
| `maxIoJobBytes` | none | n/a | a constant | pure | n/a |
| `maxIoPages` | none | n/a | a constant (256) | pure | n/a |
| `maxJobRecords` | none | n/a | a constant (32) | pure | n/a |
| `jobRecordBytes` | none | n/a | a constant (4,096) | pure | n/a |
| `writeEntryBytes` | none | n/a | a constant (112) | pure | n/a |
| `writeFailureBytes` | none | n/a | a constant (512) | pure | n/a |
| `transferBufferBytes` | a page count | n/a | a number | pure | n/a |
| `resultPageBytes` | none | n/a | a constant (4,864) | pure | n/a |
| `backingRecordBytes` | none | n/a | a constant (4,096) | pure | n/a |
| `serviceView` | none | nothing | a COPY of counts and the volume figures of THIS service; no handle to be foreign | an STM read | stopped/sealed: the counts of that state |
| `failureCode` | a failure | nothing | a stable code | pure | n/a |
| `defaultQualified` | none | n/a | the qualified list | pure | n/a |
| `minHeadroomBytes` | none | n/a | a constant (256 MiB) | pure | n/a |
| `maxQualifiedNames` | none | n/a | a constant (16) | pure | n/a |
| `maxQualifiedNameBytes` | none | n/a | a constant (32) | pure | n/a |

The exported types:

| Type | Kind | Built by | Checked when a caller supplies it | Aliasing, and what makes a retained value the service's own |
| --- | --- | --- | --- | --- |
| `StorageService` | a service | `withStorage` | n/a | an abstract handle to the running service; a value is valid only inside its scope |
| `StartFailure` | a failure value | the service | n/a | scalars |
| `StorageConfig` | an input a caller builds (abstract) | `mkStorageConfig` | the headroom at least `minHeadroomBytes`; at most `maxQualifiedNames` names, each non-empty, at most `maxQualifiedNameBytes` bytes, printable non-space ASCII | the qualified names are the configuration's OWN evaluated copies, made after every check passed (a name cut from a large buffer would keep it alive); the whole is a constant of the service bounded by the two limits |
| `StorageConfigError` | a failure value | `mkStorageConfig` | n/a | scalars (the length of a name that is too long) |
| `Backing` | a handle (abstract) | the service, in an opened backing's outcome | service identity, then id, in the one resolver | two scalars and the store identity; names nothing of another service |
| `Ticket` | a handle (abstract) | the service, at each submission | service identity, then id, in the one resolver | two scalars |
| `PreparedGrowth` | a handle (abstract) | the service, in a growth outcome | its service identity, in the one place (`ownsPrepared`), and the current preparation | scalars |
| `WorkClass` | an input a caller builds | the caller | total | a tag |
| `OpenSpec` | an input a caller builds | the caller | the directory: non-empty, at most `maxDirectoryBytes`, no NUL | the directory is COPIED at `submitOpen` before anything retains it; the identity and the configuration are scalars |
| `ReadMode` | an input a caller builds | the caller | total | a tag |
| `StagedWrite` | an input a caller builds (abstract) | `stageWrite` | the identity equals the backing's; at most 256 pages, each one page, in the file, each once | the page list is the OWNER's, shared while the job is queued or running and dropped when it finishes (documented; the transaction's own reservation pays for it) |
| `WriteRefusal` | a failure value | `stageWrite` | n/a | scalars |
| `Outcome` | an output the service makes | the service | n/a | an EVALUATED value (`forceOutcome`): a read's pages are the service's own per-page copies, charged; no view into a caller's or the platform's buffer |
| `Reservation` | an output the service makes | the service | n/a | scalars and the filesystem name, which is the profile's own copy |
| `WriteReport` | an output the service makes | the service | n/a | page numbers and results, evaluated; never the pages |
| `PageResult` | an output the service makes | the service | n/a | a tag or a failure value |
| `CancelResult` | an output the service makes | the service | n/a | a tag |
| `CloseReport` | an output the service makes | the service | n/a | a COPY of the close's result (the service keeps its own typed failure) |
| `BackingView` | an output the service makes | the service | n/a | scalars copied out of the entry |
| `ServiceView` | an output the service makes | the service | n/a | counts and the volume figures of THIS service; copies |
| `StorageFailure` | a failure value | the service | n/a | strict scalars; a text is a bounded evaluated copy |
| `IoOp` | a failure value | the service | n/a | a tag |
| `IoKind` | a failure value | the service | n/a | a tag and an errno |
| `IoFailure` | a failure value | the service | n/a | scalars |
| `IntegrityFailure` | a failure value | the service | n/a | scalars |
| `UnsupportedWhy` | a failure value | the service | n/a | the refused filesystem's name is the profile's own copy |
| `ReservationFailure` | a failure value | the service | n/a | scalars |
| `ReservationOp` | a failure value | the service | n/a | a tag |
| `InvalidWhy` | a failure value | the service | n/a | scalars |
| `BusyReason` | a failure value | the service | n/a | scalars |
| `CleanupNote` | a failure value | the service | n/a | scalars |
| `Errno` | a failure value | the platform | n/a | a scalar |

**22. The payload rule, the request checked against its backing, and the platform close-fact table** (round 7).

*A. The physical allocation fits the allowance* (issue item 2: the native allocation and format overhead are accounted "within
the allowance"). The first design asked the platform for the whole allowance and charged the model's overhead beside it, so
the file could occupy the allowance plus the platform's overhead. **The rule, in one place (`payloadOf` and `budgetOf` in
`Service.hs`, which every caller uses):**

```
payload(allowance, overhead) = ((allowance - overhead) div page) x page      -- the model's cfgUsablePages x page, the same expression
budget(allowance, overhead)  = allowance - payload                           -- what the allowance leaves for the platform's overhead
the file's length            = payload;   what it occupies = payload + the platform's overhead <= allowance, always
```

*Why no page lies beyond the payload.* The model hands out page `n` only when `n < cfgUsablePages` (`pageFileOffset`, which
the backend uses unchanged: the model is not changed), so the end of any page is `(n + 1) x page <= usable pages x page =
payload`. A test asserts that `payloadOf` equals the model's usable pages times the page size for every configuration the
suite builds, and that a page in the tail between the payload and the allowance is refused before any native call, with the
file's length and allocation unchanged (so a write can never extend the file past its payload). **The request is checked
against the BACKING, not the caller's configuration:** `capRefusal`, the one place a request meets its backing, refuses a
request whose configuration has more usable pages than the backing's payload (the same allowance with a smaller overhead, say)
with `PayloadBeyondBacking` (the request's payload, the backing's); a growth cannot make the overheads differ, because
`growConfig` keeps the configuration's overhead and the backing sizes every growth from the overhead it was opened with.

The size table (every place a size is computed or compared, and which figure it uses) is the one in "The reservation, and what
is proved" above. The unit of the volume's reserved figure is the ALLOWANCE (the upper bound of what the file can occupy), so
"the reserved figure is never less than what the files occupy" holds by construction, and the checker asserts it (`bsAllocated`
is the last admitted physical report of each backing; the invariants are `bsAllocated <= bsReserved + pending` for every backing
and `reserved >= sum of bsAllocated` for every volume).

*What changed for a reader.* The file's length is the payload, not the allowance. `Reservation`'s fields: `rsLength` is the
payload, `rsAllocated` what the platform reports occupied (always at most the allowance), `rsOverhead = rsAllocated - rsLength`
(at most the budget). The backing view's field that was `bvLengthBytes` is **`bvReservedBytes`**, the ALLOWANCE reserved for the
backing (the committed one, or the prepared one while a growth is prepared), as are the internal `eReserved` and `bsReserved`:
none is the file's length. A new typed refusal, `PayloadBeyondBacking`, and the refused overhead is reported as the overhead
obtained against the budget. The probe's expectations follow the rule: the file's length is the payload, the allocation fits the
allowance, the whole payload (every page the model can address) is written, read back and rewritten.

*B. A failed close assumes nothing the platform has not established.* The table, next to the native adapter (`closeFactOf`,
`nativeCloseFact` in `Native.hs`), is one row per supported platform with the ground it stands on:

| Platform | Fact | Ground |
| --- | --- | --- |
| Linux | a failed `close` has RELEASED the descriptor (`CloseReleasesOnFailure`) | ESTABLISHED by its documentation, `close(2)` NOTES: "Retrying the close() after a failure return is the wrong thing to do, since this may cause a reused file descriptor from another thread to be closed. This can occur because the Linux kernel always releases the file descriptor early in the close operation, freeing it for reuse; the steps that may return an error, such as flushing data to the filesystem or device, occur only later in the close operation." |
| macOS | NOT ESTABLISHED (`CloseNotEstablished`) | `close(2)` on macOS documents no such guarantee. Its open-source kernel (XNU) is cited to release the descriptor before it calls the file's close operation, but that is a reading of source, not a documented contract, and not demonstrated; **no claim rests on it**. Observed only: a SUCCESSFUL close releases the descriptor (the probe asks `fcntl` about the number afterwards and is answered `EBADF`; non-destructive) |
| any other | NOT ESTABLISHED | nothing is established |

*The row applies to an error returned by the `close(2)` call. A raise is not an error return of the call* (it can come from the
seam's before-hook, where the native close was never made and the descriptor is certainly still open, with its space), so **a
raise is "not established" on every platform**, whatever the table says. Where a failed close is established to have released
the descriptor (an errno on Linux), the backing's reservation is released with it (as before). Where it is not established (an
errno on macOS, a raise anywhere), the close is made once and never retried and the backing's reservation **stays counted, as
possibly still held, in a charged record of its own (`stHeld`) until the service ends**: the volume's reserved figure keeps the
backing's allowance and any pending extra, the record holds THE backing's control grant (**one grant, two records**: the
reporting record of the same close, which lives until the diagnostics return, carries none, so the one charge
`backingRecordBytes` covers both and the Memory suite measures them together), and the failure is reported as a labelled
cleanup failure (`close of backing N (reservation held: a failed close is not established to release)`, a log attribute
`reservation=held`, and `crReservationHeld` in the `CloseReport`) and shown in the snapshot (`snHeld`) and in the invariant
equations (the volume's figure, the control equation, the descriptor bound). A SUCCESSFUL close is the same on both platforms.
The seal releases the held grants and the volume's figure with the service. **The same close, with the same classification, ends a failed open's unwind** (round 8, item 23): a file that never registered is closed by `classifiedClose` too, and a held close of it leaves a held record of its own. The two cases are covered through the seam under
both table values, with an errno (`EIO`), a raise in the native wrapper and a raise in the seam's before-hook (where the
descriptor is asserted still open), the figures asserted: the volume's reserved figure, the control charge, the held record, the
evidence, one native close only, and a clean close beside it unchanged; and a pressure example (repeated open and failing close
with the logger held meets pressure that outlives the logger).

*Can a real close failure be induced inside our limits?* No, from platform knowledge: `close(2)` on a regular file of a local
filesystem returns an error only for `EBADF` (not our descriptor), `EINTR` (a signal; a close of a regular file does not sleep)
or an error from the filesystem's close or flush path, and neither APFS nor ext4 does write-back in close (data goes through the
cache and fails at `fsync` or unmount, not at close); the filesystems where close reports a deferred error (NFS, SMB) are not on
the qualified list, and a disk image's backing file cannot be made to fail without breaking the host volume. Sources: the Linux
`close(2)` manual page (NOTES, "Dealing with error returns from close()"), the macOS `close(2)` manual page (which documents no
post-release guarantee), and the XNU source (`close_internal_locked`, cited and not relied on). The owner accepted the limitation
("a real failing close cannot be induced on APFS (nor on ext4) inside the approved bounded fixtures") and chose option A.

**23. The classified close at every site, the charge secured first, the figure from what was observed, and the oracle** (round 8).
Round 8's two findings were the round 7 rules **not reaching a failure path that existed before them**: the conservative close
was applied by the close of a registered backing but not by a failed open's unwind, and the pending charge after a failed rollback
was the nominal extra although the growth had just observed more. The round 7 size table had been written over the success path
and had not been asked for its exits. This item is the repair and the instrument that checks the rule on every path mechanically.

*One classified close.* There are two places the service closes a descriptor: the close of a registered backing and the unwind of
an open that failed after its file existed. There is now ONE function, `classifiedClose`, and it is the only caller of `closeFile`
in the service. It makes the close once (uninterruptibly, never retried), catches an exception from it, and answers the errno, the
bounded text it raised, and whether the reservation is HELD, through the pure `classifyHeld fact err thrown` (a raise holds on every
platform; an errno holds where the platform has not established release). Both sites use it. Control: the unwind classifying a raise
like an errno fails the sweep and the matrix.

*The charge is secured first.* `execOpen` takes the backing-record control grant BEFORE anything is created or allocated
(`secureOpening`, `stOpening`: job id to grant and, once the create has returned, the descriptor the open owns). **A reader sees one
behaviour change: an open under control-account pressure is now refused BEFORE it touches the platform** (before the file is
created), where it used to be refused at the registration, after the allocation, and unwound. The grant has three exits: registered,
it becomes the entry's grant in the same transaction that publishes the backing; a clean unwind releases it; a HELD unwind moves it,
with the volume and the bytes the file may occupy, to a held record (`stHeld`, named by the descriptor, to the service's end,
labelled evidence typed like a registered backing's close failure: `BackingCloseFailed` with the errno, `BackingCloseRaised` with the
bounded text). The held bytes are the larger of the allowance asked and the HIGH-WATER of what the platform reported for the file during the open
(the observation recorder, item 24: every allocation the open read is recorded the instant it is read, so the held record counts
at least what the adapter ever told the service during the open, whichever exit the open took, and a fresh report of the descriptor
taken before the unwind's close joins it), and nothing if no reservation was attempted (the record still names the descriptor). The job's finish
releases whatever no exit consumed (never a leak), and a held close that finds no presecured record is a **defect** (`OpenChargeMissing`, thrown in the
transaction), not a silent drop: it is unreachable by construction.

*The counted figure covers what was observed.* Wherever a step that can change the file's allocation ends, by any exit, the backing's
counted figure (reserved plus pending) and `eAllocated` follow what was OBSERVED, never the nominal request. A growth whose
verification reports an allocation above the new allowance and whose rollback then fails keeps a pending charge of everything the
file is known to hold beyond the committed reservation (`pendingCovering`: the nominal extra, or the observed allocation, the one the
verification saw or a fresh report, whichever is larger, less the committed reservation), carried through a failed retry (which only
ever raises it), a held close (the held record counts reserved plus pending) and a successful retry. **A release that SUCCEEDED
but whose fresh report still shows the file above the committed reservation did not free everything:** the excess stays pending (found
by the oracle with an adapter that keeps over-reporting). **Where nothing can be observed** (an exception from the allocation itself, so
no verification ran, and every later report fails) there is no observed figure and no better bound than the request: the nominal extra
is the pending charge. That is not an upper bound of what the file holds; it is the only figure the service has for an allocation it
could not verify, and it is stated, asserted by an example, and the fit rule bounds every allocation that WAS verified.

*The oracle of physical truth* (in `invariantProblems`, run by `checkInvariants` after every step of the sweep, the matrix, the property
and the exit rows). The harness records what the adapter last REPORTED to the service for each descriptor (injected lies included) and
reads what each descriptor the adapter still holds open physically occupies, through the production adapter outside every rule.
Independently of the service's own bookkeeping: (1) every open descriptor is named by exactly ONE record (a backing, a closing record
whose native close has not returned, a running open, or a held close; a held record names a descriptor only when no live record does,
because a descriptor number can be reused by a later file), and (2) for every volume the service's counted figure (reserved plus pending
plus held) is at least the sum of what those descriptors hold. It applies when no worker is inside a step (a step in progress is the window between an
effect and the record that counts it, which the presecured charge and the opening record exist to close). **What it found:** a release
that succeeded while the file stayed above the committed reservation (round 8's control R8-B2 fails ONLY the oracle-bearing sweep), and a
held record that counted less than the adapter had last told the service (the headroom-after stage). With the repairs undone it fails in the
sweep, not only in a dedicated example (R8-O1: the unwind never holds, AND the sweep's own held-record assertions deleted: the sweep still fails).

*The sweep* crosses every native step that changes an allocation (and every other native step) with every exit and BOTH platform
facts about a failed close: 21 steps x 8 exits (success, an errno, an errno AFTER the effect, a raise in the call's wrapper, a raise in
the seam's before-hook, a raise after the effect thrown or asynchronous, a cancellation) x 2 facts = **336 cases** in round 8 (round 7: 105; round 9 added rows and a compound family: item 24). The
harness gained a before-hook raise for any operation and an errno-after-the-effect for the allocation, length and close calls, and the
rollback row's over-report is persistent (the adapter keeps over-reporting from the verification on: what it is told is what it must count).
The step x exit table:

| Step | Exit | What may physically remain | The record that counts it |
| --- | --- | --- | --- |
| create, unlink, cloexec, verify-private | any | an empty unlinked file, an open descriptor | the running open (`stOpening` names the descriptor); closed clean, or a held record of 0 bytes that names it |
| open: reserve, set length, verify, headroom after, fit | success | the payload plus the platform's overhead, at most the allowance | the backing entry (the allowance; `eAllocated` observed) |
| | an errno or a raise BEFORE the effect, a cancellation before | nothing allocated | the running open, then the unwind |
| | an errno or a raise AFTER the effect, a cancellation after, a stage refused (length, verification, headroom, fit), a registration cancelled, an exception | the allocation (at most the allowance, or the observed excess) | the unwind's classified close: released (clean) or a held record of the larger of the allowance and what was observed |
| growth: reserve, set length, verify | success | the extra payload plus overhead | the prepared growth: `eReserved = to`, the ledger plus `to - from` |
| | any failure after the effect | the extra | `giveBack`: released (what a fresh report still shows above the committed reservation stays pending) or pending covering what was observed |
| rollback, release-pending: raise length, set length | success | at most the committed reservation plus overhead | cleared; the excess, if the fresh report shows one, pending |
| | an errno or a raise before | the extra | pending, covering what was observed; a retry or the close |
| | an errno or a raise after the effect | the extra may be freed | pending (never less than what was seen) |
| close | success | nothing | released |
| | an errno, the fact established (Linux) | nothing | released |
| | an errno, the fact not established (macOS) | possibly everything | a held record (reserved plus pending) |
| | a raise (wrapper, after the effect, before-hook: the descriptor still open) | possibly everything | a held record, naming the descriptor |
| | a cancellation | the close is still made | as the exit it produces |

The rule x path table (every rule of rounds 4 to 7 against every path that ends a resource; A = applies, where; N = does not, why):

| Rule | clean close | drain | discard | failed delivery | open unwind (typed) | open unwind (exception) | growth give-back / rollback | release-pending | worker defect | worker exit |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| the classified close and the held record | A `classifiedClose` | A (the drain calls the close core) | A (discard closes through the core) | A (the same core) | **A (round 8: the unwind uses it)** | **A (the handler unwinds)** | N (no close) | N | A (the job finishes; the presecured charge is released; the handler owns the descriptor) | N (workers hold no descriptors) |
| the payload rule and the fit check | N (the held bytes are the contribution) | N | N | N | A (a fit refusal is unwound; the observed bytes are held) | A | A (payload ranges; the excess counted) | **A (the excess counted: found by the oracle)** | N | N |
| a record is charged while it lives | A (closing, reporting, held records) | A (the seal releases held grants) | A | A | **A (`stOpening`: released or moved)** | **A** | A (pending is charged on the volume) | A | A (the finish releases `stOpening`) | N |
| only evaluated values are retained | A | A | A (`disposeUndelivered`) | A | A (the held and opening records are strict; the evidence is evaluated when kept) | A | A | A | A (the defect text bounded and copied) | N |
| owned copies, by type | N | N | N | N | A (the directory and the configuration are copied at `submitOpen`) | A | N | N | N | N |
| the resolvers (one per handle type) | A (`closeBacking`) | N (internal ids) | A (`resolveTicket`) | N | N (a job id) | N | A (`submitGrowth`) | A (`submitReleasePending`) | N | N |
| the sealed phase | A (the keeper is a defect on a sealed service) | A (the seal joins the records, clears the held ones and releases their grants) | A | A | A (opens finish before the seal) | A | A (mutators refused) | A | A (`stopService`) | A (the join precedes the seal) |

**24. An observation is recorded the instant it is made** (round 9). Round 8's rule was "the counted figure covers what was observed". Round 9's
finding was the same rule with an observation that was MADE and then DROPPED: `reserveRange`'s verification had read the file's allocation and refused
(the headroom after the allocation, the length, the coverage), and handed back only the failure and the acquired flag; the open's unwind, whose own re-read
then failed, held only the allowance, and a growth passed no figure to its give-back on the same exits. The repair is one mechanism, the round 4 recorder
(item 12) applied to observations, not a wider failure value.

*The recorder.* `Seen` (`Native.hs`) is a high-water cell per EPISODE of work (an open, a growth, a release) that the CALLER owns; it only ever rises. Every place the
service reads a file's allocation from the platform on a path that can change or account it hands the figure to it THE INSTANT it is read: `seenStat` runs a
stat through `around` with `Acquires`, so the recorder runs before the after-hook can raise, and `reserveRange` (the profile's allocation-before and the
verification's), `releaseExtra`'s stat and the service's own re-reads (`observedAllocationFd`, `allocatedAfter`) all record into the caller's cell. `execOpen`,
`execGrow` and `execRelease` each own one, and EVERY exit reads it: a typed refusal after the stat, a cancellation, an exception, an after-hook raise. The held record of
an unregistered open counts `max allowance (high-water)`; a growth's give-back and a release-pending retry cover `max (nominal, high-water - committed)`. Nothing
reconstructs a figure from a returned value, and no exit passes "nothing" for a figure that was seen.

*Where the high-water lives for a registered backing* (decided). The episode's cell lives in the job and is folded into the entry at EVERY exit of the episode: a
failure exit sets the pending charge to cover the cell and raises `eAllocated` to it; a SUCCESSFUL free REPLACES `eAllocated` with the fresh report (the epoch ends: the
earlier figure is obsolete because the file was truncated). So `eAllocated` is, by construction, the high-water of the current accounting epoch, and the invariant is
`bsAllocated <= reserved + pending` for every backing (checked after every step), with the oracle's second reading below. **What a successful release whose
re-read fails assumes, and why:** if the truncation was reported successful and the fresh report cannot be read, the service counts the committed reservation
(`allocatedAfter`'s bound is the reservation it just restored). That assumes the truncation freed the extra: the platform answered success, so the file is at most the
committed reservation plus the platform's own overhead (the fit rule bounded that overhead when the file was verified), the epoch has ended, and the earlier
figures are obsolete; it does not assume anything about a release that FAILED (that keeps the pending charge over the whole high-water).

*The oracle's second reading* (the harness and `invariantProblems`). The harness tracks per file (per incarnation, so a reused descriptor number cannot confuse it) the volume
and the LARGEST allocation the adapter reported since its last successful allocation-changing call (a reserve or a set-length answered with success), lies included, and
whether the file may still hold space (not cleanly released: a close that returned success, or an errno where the platform fact is established, releases it; a raise, or an errno
where it is not established, does not). The checker asserts, per volume, that the service's counted figure is at least the sum of those figures for every file that may
still hold space (a backing, a closing record, a running open or a held record each name one). It is independent of the service's own bookkeeping and complements the first
reading (the descriptors' physical holdings, whose "last reported" figure now also resets on a successful allocation-changing call). With the recorder undone it fails in
the sweep (control R9-A1; R9-A3 and R9-A4 too).

*The sweeps.* The main sweep (item 23) runs every row under every injection, and under both close facts where the fact can change the outcome (an errno from a close). It has rows where the verification
reports MORE than the allowance (the headroom after the allocation, the fit) and every later stat fails, crossed with the close's or the rollback's exits, and the verification stat itself
with an after-hook raise. It crosses ONE injection at a time, so the COMPOUND FAMILY expresses what needs two: **114 examples, about 2 seconds**. OPEN: {a length the platform did not
establish, a coverage it did not give, the headroom after the allocation, the fit, a raise after the stat} x {the cleanup's re-read fails | succeeds} x {the cleanup close: clean | an
errno | a raise in the wrapper | a raise in the before-hook} x both facts = 80; GROWTH: the same five x {the re-read fails | succeeds} x {the rollback succeeds | fails | raises} = 30;
RELEASE-PENDING: {its own stat reports 20 MiB more} x {the set-length fails | raises} x {the re-read fails | succeeds} = 4. **The reviewer's scenario** is the open row "the headroom after
the allocation is gone; the cleanup's re-read FAILS; the close: a raise" (under either fact): a 64 MiB open observes 64 MiB + 4,096, is refused for headroom, the re-read fails and the close is
uncertain, and the held record counts **67,112,960** bytes, asserted exactly (the allowance, which was all the service kept before the repair, plus the 4,096). The failed-open examples' headroom row changed from the allowance to
that figure: the old expectation encoded the bug.

*Every value the service reads from the platform*, where it is used, and whether a later decision on any exit could need it after the reader has returned or raised:

| Read | Where | Used for | Needed after the reader returns or raises? | Now |
| --- | --- | --- | --- | --- |
| the profile's stat: device, allocation before | `reserveRange` (`profileOfSeen`) | qualification (the device), `obtained` (the bytes the file gained) | the allocation before is part of the episode's observed history | recorded in the cell (round 9; it was dropped) |
| the profile's statfs: free bytes, block size, type | `reserveRange` | the headroom precheck and re-check, the qualified list | no: decisions inside the call; the profile is returned in `Reserved` | n/a |
| `verifyPrivate`'s stat: device, links, mode, owner | `execOpen` | the volume key, the privacy checks (the allocation of a fresh empty file is 0) | the device only, which is returned | n/a |
| the verification stat: size, allocation | `reserveRange` | length, coverage, headroom after, fit, `Reserved` | YES on every refusal after it: the cleanup and the rollback account what it showed | recorded through `around`'s `Acquires` (the review's finding: it was returned only on success) |
| `releaseExtra`'s stat: size, allocation | `releaseExtra` | the decision to raise the length first; the allocation was ignored | YES: a retry whose stat shows more than the pending charge covers, then fails | recorded (round 9; it was dropped) |
| `observedAllocation`, `observedAllocationFd` | the unwind, a give-back's failure, `pendAgain` | fresh re-reads | they are the observations | recorded in the same cell |
| `allocatedAfter` | a give-back's and a release's success | `eAllocated` and the excess left pending | the success path replaces the figure (the free succeeded) | records into the cell too (harmless) |
| `nativeCloexec` | `verifyPrivate` | the exec-leak check | no | n/a |

Smaller rules that hold the same class:

* **Open.** From the moment the file exists until the one transaction that registers it, `execOpen` owns the
  descriptor on every exit; cancellation is arbitrated in the registering transaction.
* **Reservation progress is explicit.** `reserveRange` says whether the native allocation was attempted when
  it stopped; every stop after it rolls the extra back or leaves a charged pending reservation.
* **Close.** The drain check and the claim are one transaction, the wait is in the caller's boundary, the
  hand-off to the native close is masked, and a closing backing takes no new borrower.
* **Discard.** A ticket discarded while its job runs is retired when the job finishes; a discard of a
  borrowed outcome is refused (the borrower retires it).
* **Startup and shutdown.** Every started worker is stopped and joined on every exit; the admission and the
  volume figures are exactly as they were once the service has ended.

### Tests

`terrain-runtime-tests` (`Test.TerrainRuntime.Storage.*`) owns the deterministic safety cases (see
[the suites](../../docs/test_suites.md)); `terrain-storage-probe` is the optional local real-platform
qualification, which fills a disposable volume the scripts under `tools/terrain-storage/` make and refuses to
run anywhere else. The storage examples hold the class of defect, not the instance:

* **The invariants** (`Lifecycle.invariantProblems`, one pure function over `snapshotOf`, the admission's ledger
  and the descriptors the seam sees open), checked after every cell of the matrix, every case of the sweep, every
  step of the random property and mid-state in the exit and shutdown examples: a growth slot is `GRunning` iff
  exactly one live growth job exists and `GReleasing` iff exactly one live release job; an untaken
  `GrowthPrepared` outcome implies a `GPrepared` slot; the open descriptors lie between the tracked backings and
  the tracked plus the closing plus the running opens; every volume's reserved figure equals the contributions of
  its backings **and closing records**; the control charge equals the jobs' charges plus the backing and closing
  records (**reporting ones included**) plus the kept failures; no volume node at zero, at most `maxJobRecords` job records, at
  most `maxQueuedJobs` queued and no more busy volumes than workers; the staging and cache charges equal exactly the running and held reads'; the
  borrow counts equal the live borrowers; the queue, running and mutation counts equal the table's; admission
  open implies both workers alive; running jobs do not exceed workers alive; the evidence holds at most 64.
* **The lifecycle matrix** (`Lifecycle`): 6 kinds of work (open, read, write, grow, abandon, release a pending
  reservation) by 4 phases (queued behind busy workers, running held at its native call, finished and untaken,
  finished and borrowed) by 8 events (cancel, discard, take, close its backing, service shutdown, an exception
  in a cleanup step, a take whose callback raises, a take whose callback is cancelled) = **192 cells: 127 with an
  effect, 54 refusals, 11 not applicable (not run, not counted)**. `declared` is the one declaration of what
  each cell is; the cells run from it and this grid is generated from it (E effect, R refusal, - not
  applicable):

| kind / phase | Cancel | Discard | Take | Close | Shutdown | CleanupException | TakeRaises | TakeCancelled |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Open / Queued | E | E | R | - | E | E | R | R |
| Open / Running | E | E | R | - | E | E | R | R |
| Open / Done | R | E | E | - | E | E | E | E |
| Open / Borrowed | R | R | E | E | E | E | E | E |
| Read / Queued | E | E | R | E | E | - | R | R |
| Read / Running | E | E | R | E | E | - | R | R |
| Read / Done | R | E | E | E | E | - | E | E |
| Read / Borrowed | R | R | E | E | E | - | E | E |
| Write / Queued | E | E | R | E | E | - | R | R |
| Write / Running | E | E | R | E | E | - | R | R |
| Write / Done | R | E | E | E | E | - | E | E |
| Write / Borrowed | R | R | E | E | E | - | E | E |
| Grow / Queued | E | E | R | E | E | E | R | R |
| Grow / Running | E | E | R | E | E | E | R | R |
| Grow / Done | R | E | E | E | E | E | E | E |
| Grow / Borrowed | R | R | E | E | E | E | E | E |
| Abandon / Queued | E | E | R | E | E | E | R | R |
| Abandon / Running | E | E | R | E | E | E | R | R |
| Abandon / Done | R | E | E | E | E | E | E | E |
| Abandon / Borrowed | R | R | E | E | E | E | E | E |
| ReleasePending / Queued | E | E | R | E | E | E | R | R |
| ReleasePending / Running | E | E | R | E | E | E | R | R |
| ReleasePending / Done | R | E | E | E | E | E | E | E |
| ReleasePending / Borrowed | R | R | E | E | E | E | E | E |

| Event | When | Declared | What it does (and is asserted to do) |
| --- | --- | --- | --- |
| Cancel | Queued | effect | the job is withdrawn at once (CancelledBeforeDispatch; nothing queued, observed) and what its admission installed is reversed |
| Cancel | Running | effect | stop requested (CancelRequested); the job keeps running until its held call returns (observed) |
| Cancel | Done, Borrowed | refusal | CancelTooLate: the outcome stands |
| Discard | Queued | effect | withdrawn at once and retired (nothing queued, observed); the admission is reversed |
| Discard | Running | effect | marked: it keeps running until its held call returns (observed), then is disposed of |
| Discard | Done | effect | disposed of at once (an opened backing is closed, a prepared growth becomes a pending reservation) |
| Discard | Borrowed | refusal | nothing: the borrower holds the outcome and retires it |
| Take | Queued | refusal | no outcome yet: answers Nothing |
| Take | Running | refusal | no outcome yet: answers Nothing |
| Take | Done | effect | borrowed and retired; a second take answers Nothing |
| Take | Borrowed | effect | a second borrower of the same outcome (two borrows, observed) |
| Close | Open, Borrowed | effect | closes the backing the open job created: waits for the borrower (observed blocked), then closes |
| Close | Open, Done | not applicable | the created backing's handle is inside the untaken outcome: its discard and the shutdown cell close it |
| Close | Open, any other phase | not applicable | the backing does not exist yet |
| Close | other kinds, Queued | effect | the queued job is withdrawn at once (nothing queued, observed); the close waits (observed blocked) for the running work, then closes |
| Close | other kinds, Running | effect | the close waits (observed blocked) for the held call, then closes |
| Close | other kinds, Done | effect | retires the untaken outcome and closes |
| Close | other kinds, Borrowed | effect | waits for the borrower (observed blocked), then closes |
| Shutdown | Queued | effect | the queued job is withdrawn at once (observed mid-drain: nothing queued, the two busy workers still held); the drain waits (observed blocked) for them |
| Shutdown | Running | effect | the drain waits (observed blocked) for the held call; the job is still running mid-drain, not detached |
| Shutdown | Done | effect | the untaken outcome is disposed of and every backing closed: nothing is left |
| Shutdown | Borrowed | effect | the drain waits (observed blocked) for the borrower; the job is still borrowed mid-drain |
| CleanupException | Open, Grow | effect | an exception in the cleanup step (injected, observed to fire): a taken outcome carries the cleanup note; an untaken one ends the service with the labelled cleanup failure (a normal end is a failure) |
| CleanupException | Abandon, ReleasePending | effect | the release raises (injected, observed to fire): a defect: the job finishes as HostFailure, the defect is recorded, the extra stays accounted as a pending reservation |
| CleanupException | the other kinds | not applicable | the kind has no cleanup step to fail |
| TakeRaises | Queued | refusal | no outcome yet: the callback never runs |
| TakeRaises | Running | refusal | no outcome yet: the callback never runs |
| TakeRaises | Done | effect | the take's callback raises: the outcome nobody received is disposed of by the one disposal (an opened backing is closed with its report kept, a prepared growth becomes a recoverable pending reservation, the record is retired) |
| TakeRaises | Borrowed | effect | a nested take's callback raises while another borrower holds the outcome: nothing is disposed of; the borrower's delivery stands (an opened backing stays open, the growth token stays valid) |
| TakeCancelled | Queued | refusal | no outcome yet: the callback never runs |
| TakeCancelled | Running | refusal | no outcome yet: the callback never runs |
| TakeCancelled | Done | effect | the take's callback is cancelled (an exception of the asynchronous type): the outcome nobody received is disposed of by the one disposal (an opened backing is closed with its report kept, a prepared growth becomes a recoverable pending reservation, the record is retired) |
| TakeCancelled | Borrowed | effect | a nested take's callback is cancelled (an exception of the asynchronous type) while another borrower holds the outcome: nothing is disposed of; the borrower's delivery stands (an opened backing stays open, the growth token stays valid) |

  Every cell ends with the invariants holding after the work has settled and asserts what its declaration says
  (a refusal asserts the refusal; an effect asserts what it did while the work is still held and what it left
  behind: a queued growth, abandonment or pending release that was cancelled or discarded can be submitted,
  committed or released again; a discarded or failed-delivery growth is recoverable as a pending reservation; a
  closed or failed-delivery open leaves only the first backing and its one descriptor; a nested take that raises
  disposes of nothing). A shutdown cell ends the service with the phase held and observes the drain **blocked**
  (`threadStatus`, no timer) where it must wait. A cleanup-exception cell asserts that the injected fault
  **fired** (the probe's rules are all used up) and where the evidence went: for an open or a growth a taken
  outcome carries the cleanup note and an untaken one ends the service with the labelled cleanup failure (a
  normal end is a failure); for a release the exception is a defect (host failure, defect recorded, the extra
  stays accounted as pending).
* **The sweep** (`Classes`): 21 native calls at their stages by 5 injections (a typed failure, a thrown
  exception, a cancellation, and after the effect a thrown and an asynchronous-typed exception) = 105 cases, each ending with the descriptors back to the baseline, the tracked
  backings equal to the open descriptors, the reported reservation equal to the physical allocation, the
  invariants holding, every backing closed and every volume's figure zero:

| Stage | Native call | Occurrence | Set up first |
| --- | --- | --- | --- |
| open | create | 1st matching call | - |
| open | unlink | 1st matching call | - |
| open | cloexec | 1st matching call | - |
| open | stat (verify private) | 1st matching call | - |
| open | stat (profile) | 2nd matching call | - |
| open | statfs | 1st matching call | - |
| open | reserve | 1st matching call | - |
| open | set length | 1st matching call | - |
| open | stat (verify reservation) | 3rd matching call | - |
| open | close (cleanup after a failure) | 1st matching call | an injected allocation refusal |
| grow | stat (profile) | 1st matching call | - |
| grow | statfs | 1st matching call | - |
| grow | reserve | 1st matching call | - |
| grow | set length | 1st matching call | - |
| grow | stat (verify) | 2nd matching call | - |
| grow | set length (rollback after a failure) | 1st matching call | an injected over-allocation |
| release | stat | 1st matching call | - |
| release | set length | 1st matching call | - |
| read | pread | 1st matching call | - |
| write | pwrite | 1st matching call | - |
| close | close | 1st matching call | - |

  The startup rows follow: the first start refused, the second start failing, and a cancellation during the first
  start, during the second start and during the abort's join. The table of what each call acquired and who owns it
  when its after-hook raises is item 12.
* **The exit points, the charge table, the keepers and the headroom boundary** (`Lifecycle`, `Open`, `Growth`):
  the tables above, each with its examples: three exit rows with the service kept running; one example per charge
  kind with the native call held; a discarded open whose close fails, a close that receives a cancellation instead
  of its report (each with the failing close held and a cancellation pending), a close that raised and keeps its typed
  identity, a close held in its diagnostics while the drain waits, and 64 kept failures plus a counted drop; open and growth with exactly the allowance and the headroom
  after it available (admitted), one byte less headroom (refused before any native allocation), a seam that over-allocates by
  exactly the budget (admitted with allocated equal to the allowance) and by one byte more (refused and unwound), and, with the
  headroom kept after the allowance, a seam whose obtained bytes take part of it (refused).
* **Round 9** (item 24; `Lifecycle`, `Classes`, `Harness`): the main sweep (every row under every injection, both close facts where they matter), with rows where the verification over-reports and every later stat fails; the compound family of 114 examples (an open's five post-stat refusals x the re-read failing or succeeding x four close exits x both facts, a growth's five refusals x the re-read x the rollback succeeding, failing or raising, and a release-pending retry whose own stat observes more); the reviewer's scenario by name; the oracle's second reading.
* **Round 8** (item 23; `Lifecycle`, `Classes`, `Growth`): the 36 failed-open examples (six stages after the allocation: the length, the verification, the headroom after the allocation, the fit, a registration cancelled, an exception, each with a cleanup close that is an errno, a raise in the wrapper or a raise in the before-hook, under both facts: the held record, the volume's figure, the control charge kept after the outcome is taken, one native close, the typed evidence with its text); the observed-pending examples (the failed rollback, a failed retry, a held close, a retry; the unobservable case and its bound); the 336-case sweep under the oracle; the pressure refusal before any allocation.
* **The payload rule and the platform close-fact table** (item 22; `Open`, `Growth`, `Lifecycle`, `Classes`): the file's length is
  the model's usable pages; a tail page and a request whose configuration has the same allowance and a smaller overhead are
  refused before any native call with the file unchanged; both table values under an errno, a raise and a before-hook raise,
  the held record, the volume's figure and the charge asserted; the pressure example for a held close.
* **The probe's own checks** (`Classes`, "the probe's filler"): the filler ends only on out-of-space (six other
  errnos and a failing length each end it as a failure); a filler refused at once on a volume with plenty free fails
  with `ResidueTooLarge` before the action runs; a platform that would still grant one more block fails the
  precondition (`OneMoreBlockGranted`); a filler failing for another reason cannot yield a passing example and leaves no
  descriptor held; the pure verdicts are fed values (`exhaustionVerdict`, `rewriteVerdict`, `growthVerdict`: the
  observed 33,681,408-byte residue passes, new allocation fails, lost coverage fails, a consumed residue fails, a
  decrease that still covers passes, a refused growth that changed the file fails). Not routine-testable, and stated:
  that the probe examples call the verdicts at the right points (they run only on a real fixture).
* **The public boundary** (`Boundary`, item 21): the export list read from the source and checked against the function table and the
  type table; the handle sweep (14 functions x a live foreign service and an ended one, whole state compared); the configuration's
  bounds (each limit accepted, each refusal typed, an infinite list refused).
* **The retention rows** (`Memory`, `spec4`): a directory, a filesystem name and a configuration's names that are 4-to-48-byte views
  of fresh 2 MiB buffers cost the copy and not the buffer, K at once, finished-untaken and queued.
* **The memory rows** (`Memory`): the floor (settled readings, a median of batches), then every retained structure at its largest: measured standalone,
  amplified to a signal of at least `neededSignal` (the larger of 50 times the floor and one stack chunk), or in the service, against a lower bound of its own (15 percent
  of the model for the finished write reports, half of the page bytes for the transfer buffer and the finished result), every row's value established by a majority of its samples, no vacuous pass, the finished write reports held untaken against the model, run 200 times
  in one process on both hosts (the table and the method under Scheduling and accounting).
* **A reporting record is charged** (`Lifecycle`): the control account narrowed to three backing records, the log "Backing
  closed" held, repeated open, take and close until a typed `BusyNow (AccountPressure _)`, then released: the records end and the
  account returns to what the test holds.
* **The property** (`Classes`): four sequences (seeds 1 to 4) of 36 operations each over submit in every work class, cancel, discard,
  take, open, close and shutdown, the invariants checked after every step, the admission exactly zero at the end.
* **Waits are observed, not timed.** A negative ("the close has not returned") is shown by observing the waiting
  thread blocked in its transaction (`awaitBlockedInStm`), never by sampling early or by a timeout. The only
  timers in the storage examples are the two bounded polls (50 ms, at most 200) in the probe's `ProbeSpec` for
  APFS's lazy reclamation of freed space, a positive wait for a volume figure; the probe reads free space only
  through a descriptor it opened before anything was allocated, never by creating a file.

## The test seam library

`library testing` (`Hetoimasia.Terrain.Runtime.Testing`, public, for test suites only) builds a `StoragePort` with a seam of a test's
own (`storagePortWithSeam`): hooks the storage workers run immediately before and after each native call, over an adapter whose answers
a test may replace. The service, its owner and the storage backend are the production ones; an application uses `storagePort`. Only
`lua-engine-tests` depends on it (TRA-23's Lua examples inject faults and causal gates through it); this package's own suite reaches
the seam directly.

## Consumers

TRA-5 attaches the Lua request endpoint through the settlement seam. A consumer's
view adapter supplies view demand and consumes snapshots. The package owns each arena's
session-only reserved store; cross-run saves, root recovery and a public save format are
not part of it, nor are input, camera and picking implementation, GPU upload and
retirement, arena artwork, general gameplay state and `api.state`.
