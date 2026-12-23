# hetoimasia-terrain-runtime

The scoped, transactional terrain service. It executes the pure residency model of
[`hetoimasia-terrain`](../terrain/README.md#residency-and-admission) against real owned data: one dedicated owner thread, bounded asynchronous loading
and eviction, atomic whole-cell removal, conditional corner narrowing and conditional replacement, discovery of what edits reveal, immutable borrowed
snapshots, reload of evicted regions from the arena's store, and an orderly close.

It depends on `hetoimasia-terrain`, `hetoimasia-foundation` and `hetoimasia-runtime`, and on no Lua, GLFW, graphics or game code. Its one native
dependency is [the storage backend's](#the-storage-backend-tra-21) small C shim, through which it writes and reads every arena. It has no global
registry and no universal environment: everything it borrows is injected through `Ports` (the parent session's admission, a supervision capability, a
logger, a diagnostics seam and the storage port).

Every edit that changes a cell is written to the arena's private file before its success is settled; a replayed receipt and a success that changes
nothing write nothing. The store's pure model is [the temporary store](#the-temporary-store-tra-20) and its writer is [the storage
backend](#the-storage-backend-tra-21).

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

The arenas' private files go in `directory`, on a filesystem `storage` qualifies (`mkStorageConfig`; `filesystemOf` names the one a directory is on,
and qualifies nothing). There is no default directory. The storage workers need the threaded runtime.

Each arena reserves its allowance: the service's own (`configStore`, 1 GiB by default) or one its open names (`openArenaOptions`,
`openArenaWithOptions` with `OpenOptions`). A named allowance is validated by the same store rules beside `configStore`'s other figures (at least 64
MiB, a whole number of MiB, within the configured offset limit) and is refused before admission (`RefusedInvalid`) when it can never be granted.

An application supplies `supervisedOwner runtimeControl` (module `Hetoimasia.Terrain.Runtime.Supervised`) in place of `standaloneSupervisor`, so the
owner is a required service of its supervised group. The control stays on the application thread: the owner worker captures the service and nothing
else.

Admission never blocks. A request is admitted and returns a handle, or is refused (`Refused`):

| Refusal | Meaning |
| --- | --- |
| `RefusedBusy` | temporary pressure: a bank or slot is full, or four arenas, 64 leases or eight views are in use |
| `RefusedAuthority` | forged, foreign, released or wrong-service authority |
| `RefusedInvalid` | a request that can never succeed |
| `RefusedExhausted` | an identity would wrap |
| `RefusedClosed` | the service or its parent session is closed |

A refusal creates no request, no work and no reservation. An outcome already known at admission (a duplicate name, a closed arena, an invalid
definition) is admitted as a request that is settled at once.

## The settlement seam

`Hetoimasia.Terrain.Runtime.Settlement` is the narrow, Lua-independent seam a host attaches its request endpoint to. A host supplies an `Endpoint` per
request:

| Operation | Meaning | When the service calls it |
| --- | --- | --- |
| `endpointReady` | Work is staged and could be committed | In the transaction that publishes the staged work |
| `endpointEligible` | The host's grant to commit | Read in the arbitration, on every attempt |
| `endpointPrepare` | Optional: the settlement of a staged answer, prepared. A pure function of the answer and of what the host fixed at admission, **never of state that can change before the commit** | Evaluated before the answer is staged; the arbitration then runs the prepared transaction in place of `endpointSettle` |
| `endpointSettle` | The terminal outcome | Inside the one transaction that decides the race |

A provider-ready notification is not an eligibility grant, and neither is a settlement. There is **one** winner: the success settlement is delivered
in the same transaction that applies the content change and advances the revision, and that transaction is the only place cancellation, the parent
session's admission and the arena's closure are decided against it. **Do not run an ordinary IO completion after a commit and call that atomic.**

What does not depend on the race is prepared outside every transaction, so the commit does not grow with a definition or an answer: the owner interns
an open's materials into its palette before it stages the open.

A callback that throws is a provider defect: the transaction is abandoned with nothing committed, the request ends without a second call into the
host, and the defect reaches supervision (the owner ends).

`openArenaWithOptions` takes `OpenOptions`; `openArenaWith` is it with `defaultOpenOptions`, the service's own allowance. The allowance feeds the
arena's reservation and its first store and changes nothing else of an open.

### Read-only reads for a host's composition and precheck, and two transactional forms

`inspectConfig` is a pure read and the other queries are transactions; none writes anything or changes any behaviour of the service.

* `stagedEditEffect service request` answers what the edit the request has **staged** will do at its commit, by the function the commit itself decides
  by (`editEffect`, applied to the arena as it is now). `stagedRemovalChanges` is its coarse view: `Just True` for `StagedAdvances`, `Just False` for
  the other three staged answers. A host's eligibility callback uses it to withhold an edit only for a revision the edit needs and the host cannot
  publish.

  | Answer | The commit will |
  | --- | --- |
  | `StagedAdvances` | advance the arena's revision by one: a removal of a cell, a narrowing that wins, a replacement that changes a cell (over a recipe, certified by the detour test or [sealing](#conditional-replacement); over a function, neither applies) |
  | `StagedUnchanged` | commit unchanged at the revision it finds: a removal of air, or a replacement asking for what its cells hold |
  | `StagedStale` | settle a failure that carries no revision: `stale_view` for a narrowing or replacement whose observed cells are not the cells now or an edit whose revision precondition the arena has moved past, or `IdentityConflict` for an operation identity held for another request |
  | `StagedReplay` | answer a receipted request by a retained receipt, advancing nothing |
  | `Nothing` | (no staged edit) a read, an open or an attach, a request not yet staged, settled or another service's, or a replacement whose cells are being compared again after a store publication other than a step of its own build |

* `serviceAdmitting service` answers whether the service is running and its parent session open. It is a precheck for a host that decides a permanent
  refusal before it reserves anything of its own. Every admission asks again, atomically with its own effect (`RefusedClosed`), so a service that
  closes between check and hand-off still refuses and leaves nothing behind.
* `replacementRefusalSTM service lease operation request` (`Settlement`) answers the refusal `replaceWith` would give this replacement now, or
  `Nothing` for one it would admit, whatever it would then settle as. It is admission's own decision in admission's order (the receipt table; for a
  free identity the request's validity, its obligations and a free slot; the precondition and the arena's state; the edit's cell limit, extent and
  capacity), with no identity, slot, request or reservation made. The submission decides again.
* `inspectConfig service` is a pure read of the `Config` the service was built with. A host that composes over a service asks it instead of being
  handed a configuration that might differ from the one enforced (the Lua adapter reads every limit it applies from it, and refuses a service
  configured above the caps Lua is promised).
* `retireSTM service request` and `releaseArenaLeaseSTM service lease` are `retire` and `releaseLease` as transactions (`Settlement`), for a host that
  gives a result or a lease back inside a transaction of its own. The Lua host returns a request's credit in the very transaction that takes its
  result or accounts for its work, on whichever thread does, so it retires the result there and never in a later call.

## Function arenas

`openGeneratedArena` (with `openGeneratedArenaOptions`, and `openGeneratedArenaWith` and `openGeneratedArenaWithOptions` in the settlement seam;
`openGeneratedArenaCorners` and `openGeneratedArenaWithCorners` also say whether its edits may name [exact corner
contents](#exact-corner-contents-in-a-function-arena)) opens a named arena over a `GeneratorSpec m` of [the kernel's function
source](../terrain/README.md#function-source), with everything `openArena` has: admission, the name, the caps, the allowance, the store's file and
every refusal. It checks, in order, the first failure deciding:

1. before admission, with no function of the game: the options' allowance, and a chunk figure (`limitChunkBytes`) below `maxPackedChunkBytes`
   (`RefusedInvalid`);
2. on the caller's thread, the specification, in `withGenerated`'s own order, then its definition bytes against `configSourceLimits`
   (`definitionHeaderBytes` once and, per declared material, `materialRecordBytes` and its identifier's UTF-8 bytes);
3. at admission: closure, identity exhaustion, then a refused, throwing or oversized specification settled at once before the name is looked at; a
   valid one meets the client, the name's form, a name in use and the caps.

The open settles with the creator's owner lease and calls neither of the game's functions. The arena compiles nothing, charges the compile account
nothing, and holds its source until its retirement completes.

**Where the game runs.** Nothing of the game runs on the owner or inside a transaction.

* The chunk function runs only on the service's generation workers (`configGenerationWorkers`, 2 by default, at least one).
* The sky-level function runs there for a chunk's columns, and on the caller's thread for a read's own column (a knowledge read's own and the four
  beside it): once each, before the admitting transaction, only when the answer can depend on it (a cell inside the stated levels, a column range that
  meets them), and only for a read admission would take.
* Admission first decides the read with no level asked, in one transaction: it refuses or settles it there, or, for a read it would take, writes
  nothing; the level is then asked and the read submitted again, every check made anew (a refusal only the chunks the level asks for decide is made
  there). A read whose answer can depend on the level is never a request without it. No request exists while that call runs, and nothing waits for it.
* A column read that returns no run, starts below the lowest level and reaches into the stated levels settles `TooManyRuns` at admission and loads
  nothing.
* A worker packs one chunk or analyses one at a time, taking the oldest of either, and forces the whole result before it reports. An analysis works
  out a held chunk's pockets for the reveal chain or for the request in hand (the kernel's `groundChunk`, which calls the sky-level function and never
  the chunk function). One whose sky-level function throws ends with the failure a throwing chunk has, its text logged.

**Loads.** The service tells the model, for each region a read asks for, whether it asks for that region's chunk, as the kernel's read does
(`askedChunks`). There is at most one generation call for a chunk at a time: every job that loads the chunk takes that call's result, the chunk or the
failure. An arrived chunk stays shareable until a completion publishes it (the arena then holds it) or every job that took it has ended without
publishing it (it is discarded). A load asks the source only for the cells of its coverage not already resident and keeps resident cells as they are
(`materializeReusing`; `materializeReusingOrdinary` in an ordinary arena), so it never needs a chunk its own demand did not ask for. Its completion
reports `packedChunkBytes`. In an ordinary arena a load that reads or keeps exact corner contents fails whole before any detail of them is built and
publishes nothing, for its reservation covers ordinary cells only; in one that [may hold them](#exact-corner-contents-in-a-function-arena) it is
reserved for them. A region taken whole drops its detail and its chunk; a chunk taken alone (`admissionChunkVictims`) drops the chunk and keeps the
region's detail. A chunk needed again is generated again; nothing of a chunk is written to disk.

**Reads.** `cellAt` and `columnAt` answer what the kernel's reads answer over the arena's held chunks, with the answer types, caps and refusals they
have over a recipe. A read needs no chunk below the lowest level, at or above the highest or at or above its column's sky level, and is evaluated once
every chunk it named is held.

**Surface reads.** `surfaceAt` answers what the kernel's `highestOccupied` answers, with the answer type it has over a recipe.

* *The sky level* is asked as for any read's own column, and only when the stated lowest level is below the highest; over equal levels neither
  function is called. Before it is asked, a column outside the extent and the room for the read's record are decided, and, where the read demands the
  level under the lowest, that level outside the extent, a range limit below one and the model's decision on that one tile (its step not kept):
  whatever refuses the tile refuses every demand the level could give.
* *The whole demand is stated at admission*: that of a column read of its column from the level under the stated lowest up to the level under its sky
  level (or under the highest, if lower). It starts at the lowest level itself where the source states air below it, or where that is the lowest
  supported level. It is admitted or refused at once, as that column read's would be: `RefusedInvalid` over the range limit, the regions a query may
  name or the extent, `RefusedBusy` without room. Once admitted the read asks for no more capacity.
* *An empty demand* (no level under the lowest demanded and a sky level at the lowest) takes its command slot and its place in the arena's order,
  submits nothing to the model, whatever the caps, and settles with no cell unless a solid was placed above its sky level or in air stated below.
* *At and above the sky level*, first and for every read: the ground there is air, so a solid cell is a stored change, read from the stored changes
  alone under the read's own charge, asking the model for no region, chunk, job or room. The first read finds the column's last run; while that ends
  above the sky level, it reads at most a region's height of levels at a time from the top down, each read stepping over a gap no run covers. The
  highest solid cell there is the answer, however high it was placed (the configured extent has no part in it), and the read gives up its demand in
  one transaction.
* *The walk* then goes from the top down, one region's levels a step, each once that region's part of the demand is resident, and stops at the first
  solid cell without waiting for the regions below. It gives up the rest of its demand in one transaction, admitted again for its answer's tile alone;
  jobs no interest needs end as any such job does, a dispatched one when its call ends.
* *Below the stated lowest, over a full block,* only a stored change can differ from the named material. A walk that finds no solid cell down to the
  level under the lowest reads on down through the stored changes alone, as above the sky level, a run of removed cells crossed in one step. It
  answers the highest solid cell the stored changes leave there, giving up its demand, or no cell where none is left down to the lowest supported
  level. A walk that finds no cell answers the named material under the lowest, or no cell where the column has no such level, with the demand it
  holds.
* *Below the stated lowest, over air,* a solid cell is a stored change, as above the sky level. A read that found no solid cell down to the lowest
  level looks below it, down to the lowest supported level, as it looks above the sky level: the stored changes alone, at most a region's height a
  read, stepping over gaps, with nothing asked of the model and no part for the extent. It answers the highest solid cell there, giving up its demand,
  or no cell, with the demand it holds.
* Until it stops the read fails exactly when the model names it among a failed job's owners. A commit that supersedes it starts it over: it is
  admitted again with the whole demand of its first admission, an empty one included, and reads again from the top.

**Knowledge reads.** `knowledgeAt` answers one evaluation of the kernel's `queryCell` at one committed version, with the answer type it has over a
recipe and the revisions it was read at. Its sky levels are those of its tile's column and of the four beside it, each where it lies in the supported
coordinates, asked on the caller's thread, each once, after the refusals that need no function, only for a read admission would take, and only when
the tile, the cell above it or the cell below it lies between the stated levels. The first that throws or answers outside the stated levels settles
the read `Generator (ColumnSkyFailed column)`, naming its column.

The levels fix the read's whole demand, admitted or refused at once as a cell read's is and never changed after:

* the tile's region with the tile's cell, and its chunk where the untouched cell is read from it (`askedChunks`);
* for each cell across its six faces that is read from its chunk by its own column's level, that region's chunk alone, with no cell, whatever the tile
  is (a solid built in open sky looks across its faces). It is at most four regions and four chunks.

Demands of one region are one. A tile inside a chunk names one region and a tile at a chunk's corner four, so a service whose queries may name fewer
refuses that tile (`RefusedInvalid`). The extent bounds the tile only. The read does not wait for the reveal chain: it answers what is known at its
version, though its loads reveal as any load does. A chunk of the demand that fails to load settles the read with that chunk's failure, `ChunkThrew`
or `ChunkRefused`, naming it. An answer whose content or knowledge revision has moved before it settles is read again with the demand it has. An
analysis whose sky-level function throws settles the read `ChunkThrew` with that chunk, the text logged. An evaluation naming a chunk the demand does
not ask for is a defect of the service: the read settles `HostFailure` and the defect is recorded.

**The request in hand.** A knowledge read that asks for a chunk, an [edit](#edits-of-a-function-arena) that asked for its cells' chunks, and
each part of a [regional copy](#a-copy-of-a-function-arena)'s knowledge that reads a chunk are evaluated over analysed chunks, and at most one request
of the service holds any. A request that asks for no chunk takes no hand, and nothing that holds the slot waits for the hand.

* *Taking it.* A read takes the hand once its whole demand is in memory; a copy once every chunk of the part it is in is; an edit once it is the edit
  its arena would offer for the slot but for its ground, with every chunk it asked for held. So none waits in hand for a load.
* *The line.* Ready requests wait in one line: a waiting request keeps its place, newly ready ones are appended in admission order, and a place is
  dropped when its request stops being ready. Ready is one rule (`readyForHand`): the request needs the hand and its next step could run (not behind
  the slot or a growth, in a phase that prepares), judged as if the hand were free and the request first in line. The owner's choice, the step that
  takes the hand and the quiescence reading all decide by it. One that waits takes no turn of the owner.
* *In hand* its chunks are analysed one after another on the generation workers. A read's pinned read then runs under the gates and the line every
  pinned read has, each step given the analysed chunks and keeping none. An edit is then offered for the slot as any edit is, and plans in the slot's
  transaction. A copy, whose build is already pinned, goes on with its part's chunks, keeps those the next part reads too, and gives the hand up by
  the end of each region, to wait again at the back of the line.
* *It ends in one step* (`endReadHand`), which releases every analysed chunk: a read's at the staging of its answer, its end for whatever reason or
  its admission again; an edit's when its plan's transaction ends, published or not, and when it stops being the edit its arena would offer for any
  reason but a fresh staging (settled, cancelled, its arena paused, closed or owing maintenance, its host no longer eligible); a copy's at the end of
  each region, when its build ends, or when its next part's chunks are not all in memory. An edit staged again keeps the hand and its analysed chunks.
  While the slot runs the edit's plan and the plan holds its planner, **the hand outlives the edit's end**: the chunks stay counted and no other
  request takes the hand until that transaction ends, cancelled or not.
* *Its memory.* At most four analysed chunks (an edit's one to three, a copy its part's), one being made counted, apart from the chains' two; neither
  waits for the other's. It is a second reservation from the staging bank at construction, 16 MiB when the chunk figure is not zero: four analysed
  chunks of at most 2,601,384 bytes, at most about 383 KB of further face openings in each, about 3.42 MB to make one, and one packed chunk of 18,008
  bytes. An analysis a worker has claimed when its request ends stays counted until the worker reports, its result is dropped, and no other analysis
  for a request in hand starts before then. One place removes their records (`dropOrphanReadAnalyses`). With both reservations and the default
  retained allowance the default staging bank leaves the model 83,886,080 bytes, against a minimum of 67,086,480. `inspectLimits` has the row
  "knowledge reads' analysed chunks" for it, an edit's and a copy's included, and `inspectInvariants` checks the request in hand, the count, and that
  at most one is being made.

**Views.** `setViewDemand` is admitted as over a recipe, under the same shares, caps and refusals. A demanded region asks for its chunk exactly when
one of its levels lies between the stated lowest and highest; the caller never says which. Setting a demand calls neither function. A job created for
a view keeps no sky level: its load makes cells from the region's held chunk and the stated levels alone (the kernel's `chunkGround`). A job it shares
with a read keeps the read's checked sky level. A view's region is failed exactly when the model's `viewFailed` lists it.

**A view's load failures.** `setViewDemandTracked` is `setViewDemand` (the same transaction, admissions, refusals and `DemandReceipt`) that also gives
an opaque `ViewDemand` exactly when the model stores a nonempty description, pending regions included, and a fresh one on every such replacement,
identical input too. A description left empty by normalization and truncation withdraws the demand and gives none; a refused replacement leaves the
current demand, its handle and its failures as they were. Its one further refusal is `RefusedExhausted`, for a description the model would store after
the last handle identity was issued; a withdrawal needs no identity.

`viewLoadFailuresSTM` reads, in one transaction and without consuming anything, calling the game or asking for work, the arena incarnation the demand
is over and, for each failed region, the content revision its load had and the original `Failure` (a generator's `ChunkThrew` or `ChunkRefused` with
its reason and coordinates, a page read's `StorageFailed` with its fault). Its regions are exactly the view's `viewFailed`; **an empty map means no
failure is recorded and claims nothing about readiness.** The owner records a failure in the transaction that applies the model's `JobFailedFor`, for
exactly the views that report names, with the job's arena, region and effective revision read from the model before the report removes the job. A
dropped interest left pending, a cancellation's acknowledgement or a discarded result records nothing, and a later edit never relabels a recorded
fault. The first cause of each region is kept until the demand ends. A successful replacement through either setter, `clearViewDemand`, `closeView`,
the client's end, the arena's close (whenever the model retires it) and the service's close end the handle and drop its failures in the same
transaction; a handle read after that answers `RefusedAuthority`, or `RefusedClosed` once the service is closed, and another service's handle is
always `RefusedAuthority`. A value already read is a snapshot and grants no authority over a later demand.

**Snapshots.** `withSnapshot` works as over a recipe: it gives the loaded detail of the regions it pins, with the same charges, and keeps no chunk. A
pinned region's chunk may still be taken alone as a victim; the snapshot answers every cell it answered, and the chunk is generated again when a read
or a load needs it.

**The reveal chain.** Any load can reveal, a view's included, once its chunk is staged, by the kernel's rules for [processing a
chunk](../terrain/README.md#processing-a-chunk): where a revealed pocket of covered air opens onto a chunk above or below that is not yet processed,
the chain loads that chunk; sideways it joins only to chunks already recorded. For one edit history in which each edit's obligation drains before the
next edit is staged, the same set of successfully staged chunks gives the same knowledge in any load order, once the chain has drained with room to
work and the loads it needs have succeeded; until then answers can differ.

The arena keeps no record of which load revealed a space, so `knowledgeAt` includes what a view revealed, and the engine cannot enforce the owner's
rule for games: **game rules use only knowledge that simulation ticks produced; terrain loaded for the camera is for display only.** What the player
sees as fog is a separate later design; camera discoveries never enter simulation rules.

The owner works each function arena's reveal chain, which owes three kinds of work, each read from the arena's own state:

* the staging of a held chunk not staged since it arrived (the store's `planChunk`);
* the staging of a chunk the store records as wanted (`queryWanted`, read by a pinned query), from the held chunk if the arena holds it, whether or
  not it was staged before, and otherwise once the chain's ask has loaded it; owed until the store no longer records the want;
* the batches of an obligation queued in the store (`planDiscovery`).

A chunk that leaves memory before it was staged is owed nothing on that account, and counts only once a later arrival is staged; a want is the store's
and stays owed. Staging a chunk the store records already changes nothing, so a chunk fetched again reveals nothing in it.

The chain works one piece at a time, and each plan of it is one transaction of the session's slot, granted as discovery over a recipe is: internal
work of its arena, with the same fairness after explicit work and the same credits. A plan starts with no ground. One that needs a chunk's ground it
was not given ends with nothing planned; the chain asks for that chunk if the arena does not hold it, has it analysed on a generation worker, and
plans again with it. A batch that names a third chunk is planned again as one structural update (`limitBatchUpdates` 1 in that plan's environment; no
configured limit changes); one that needs a third chunk even so is a defect, reported. A staging whose chunk has left memory is dropped.

**Analysed chunks.** A chunk's pockets are far larger than its packed bytes, so they are made on a generation worker for the piece of chain work in
hand and held only by that piece's record: its end is their only release. The chains hold at most two, one being made counted; a piece names at
most two and waits in hand for a report while two are counted. An analysis a worker has claimed when its piece ends stays counted until the worker
reports, and its result is dropped. One place removes an analysed chunk's record (`dropOrphanAnalyses`), and only one no worker has claimed and no
plan in the slot still holds. Their memory, 8 MiB each (`analysedChunkBytes`: what the analysis of the chunk with the most pockets keeps alive beside
its packed chunk, at most 2,601,384 bytes, of which at most 2,656 are the sky levels of its columns and of those across its sides, with what making it
takes beyond that), is reserved from the staging bank at construction when the chunk figure is not zero; no bank, cap or limit moves. `inspectLimits`
has the row "analysed chunks", and `inspectInvariants` holds the count to two. A plan's pages are evaluated before its transaction is admitted, so a
run that has begun to write keeps no analysed ground. Ground is outside a transaction's memory, and no figure of the store changes for it.

**Asks.** The chain asks for a chunk with the model's `AskChunk` and releases it with `ReleaseChunkAsk`. Only the piece in hand holds asks: from when
a plan names a chunk, or it chooses a wanted chunk to stage, until the piece ends, at most three in the service, made one at a time, each once
the chunk before it is held. By the model's rules the ask is camera work, its victims are routed as a view's are, and one that does not fit is
busy and changes nothing. An ask the model drops (`reportChainDropped`), or whose job fails with the chain among the failed owners, ends the piece;
its work stays owed. `ReleaseChunkAsk` is on the service's one list of model events that may free room, so a view or request waiting for room is tried
again after it.

**Waiting and trying again.** At most one piece of chain work, the staging of one chunk or one batch, is in hand in the service. It takes its
asks, then its analysed chunks, then the slot, and waits in hand only for what is in flight: a load, an analysis, the slot's grant, its plan's
transaction. A plan the store asks to be made again, or that waits for maintenance, is planned again in hand. Anything else ends the piece in one
step: its asks and analysed chunks are released, and its plan, if one runs, is cancelled at the owner's next step. Only its own publication completes
it, and the store's answer that a held chunk's staging has nothing to do (the chunk is staged; the store's version and the knowledge revision stay).
When a piece ends, another arena with work ready goes before the same one again. A result that has arrived (a load's report, an analysis, a plan's
result, a read of the wanted chunks) is first checked against what started it (the piece and its attempt, or the store version and the place a read
started from), and nothing of one no longer current is recorded: not its page, its refusal, its pause or its pressure.

Each arena's chain tries its owed pieces in passes, in one order: the batch, the held chunks owed their staging, and the store's wanted chunks in the
store's order, read sixteen at a time.

* In a pass each piece is tried at most once. The pass keeps the store version it started at, and the oldest reader pin at its first plan a reader
  blocked. With nothing left to try, a new pass starts if the store's version or the oldest pin has moved; otherwise the chain rests until one does.
  So a failed load or analysis, or a plan refused at a limit of the store, is tried again in a later pass, and not against unchanged state.
* A chunk the piece in hand did not ask for starts the pass afresh when it arrives; one it asked for joins the current pass.
* What the pass read of the wanted chunks counts only at the store version it was read at: when the version changes, the page in memory and a read in
  flight are dropped, and the pass reads on after the last wanted chunk it tried. A commit that leaves the version as it was, as a growth does, drops
  neither.
* A pause and the storage service's pressure are gates, not refusals: a paused arena's chain does nothing, and its pass starts afresh when the pause
  ends.
* Room is waited for in one line. The first piece refused for room, by a busy ask or one dropped with no failure of its load, is the head, and the
  line keeps nothing else. While there is a head, no other piece makes an ask that would load a chunk; a piece held back from its ask is tried like
  any other of its pass. The line moves when the model, as it is, would admit the head's next ask (the held chunks at the front of its asks, then the
  first not held; a dry run whose result is dropped): the head is then tried before any other piece, whichever arena's turn it is, and its try counts
  as its arena's turn. When that try ends every arena's pass starts afresh, and the piece is the head again only if room refused it again. A head owed
  nothing any more, or whose arena pauses, closes or retires, leaves the line, and every pass starts afresh then too.
* Starting afresh tries a piece the store refused once more: one more pass for each move of the line. Every reading the owner makes to choose its work
  is a check, not a try: it takes no slot, asks nothing and commits nothing, so against unchanged state the owner comes to rest with the work still
  owed. A chain keeps the arena's held chunks owed their staging and one page of wanted chunks; nothing per wanted chunk.

A full edit file, a discovery limit and a paused arena stop its plans as they stop discovery over a recipe; nothing known is forgotten, reads,
views and loads go on, and the chain goes on when the condition ends. Closing or retiring the arena ends its chain and its piece in hand: its asks go
with its other demand (`RetireArena`), its analysed chunks are released, its plan is cancelled at the owner's next step, and a claimed analysis ends
as a claimed packing call does.

A reveal larger than the memory budget has no rule of its own: the chain waits for room and eviction is the ordinary one. If a world needs one, the
owner's direction is to drop first the chunks the chain itself loaded, those farthest from the surface under the camera before the others, and to keep
what was revealed.

**Status.** Over a function arena `statusDiscovery` is `DiscoveryIdle` exactly when the chain owes nothing: no obligation is queued, no chunk is
recorded as wanted, and every held chunk is staged. With work owed it is `DiscoveryPaused` while the arena is paused and `DiscoveryPending` otherwise.
The knowledge revision is the store's: it advances exactly when hidden space becomes known. Air that touches the sky was never hidden, so revealing it
moves nothing; hidden air joined to it does.

### Exact corner contents in a function arena

A cell can hold a material and a fill of its own at each corner (`CornerExact`, see the kernel's [exact corner
contents](../terrain/README.md#exact-corner-contents)). Every native read of a function arena whose store takes them carries such a cell whole:
`cellAt`, `columnAt`, `surfaceAt`, `snapshotCell`, `regionTerrain`, `regionChanges` and `regionCell`. None answers one of its materials in its place,
runs join only where the whole cells are equal, and a cell whose material or fill alone changed moves no opening and nothing that is known.

An arena takes such cells only with both of these, which are kept apart:

* **The permission is the arena's**, its store's identity (`siExactCorners`), given by the open alone: `openGeneratedArenaCorners` for a direct caller
  and `openGeneratedArenaWithCorners` for a host take `AcceptExactCorners` or `RefuseExactCorners` beside the `OpenOptions`. Every other open refuses,
  and no open of a recipe can ask. It holds for the arena's incarnation and every lease on it; `exactCornersSTM svc lease` answers it for any live
  lease, with no request and no reservation.
* **The funding is the service's** (`configFundExactCorners`, off by default), fixed and checked when the service is built, and permits nothing by
  itself. An ordinary arena of a funded service is charged as in any other and may ask for and edit as much. What the service sets aside for explicit
  requests is larger, so the room its arenas share for views and holds is smaller. An open that asks for the permission where nothing is funded is
  refused whole, `RefusedInvalid`, and holds nothing.

A working configuration is the default one, funded, which admits [three such cells](#three-cells-of-a-function-arena) in three regions with their
chunks:

```haskell
withTerrainService defaultConfig {configFundExactCorners = True} ports $ \svc → do
  Right client ← registerClient svc
  Right opened ← openGeneratedArenaCorners svc client "main" generator AcceptExactCorners defaultOpenOptions
  Right lease  ← await svc opened
```

It costs every arena of the service 9,079,296 bytes of the default staging bank, set aside for explicit requests instead of shared by views and holds:
fewer camera loads at once.

| | Accepting arena | Any other |
| --- | --- | --- |
| An observed or final cell of a replacement | taken; a material the generator does not declare, at any corner, is `RefusedInvalid` | `RefusedInvalid`, before any reservation |
| The same under an identity already held | compared whole, every material and fill; one the arena cannot hold is a different request | a different request: `IdentityConflict` |
| `replacementRefusalSTM` | what admission answers | what admission answers |
| The observed cell of a narrowing | taken; the corners the target keeps keep their materials and fills | `RefusedInvalid`, before any reservation |
| The same, naming a material the generator does not declare | admitted, and settles `StaleView`: no cell of the arena is that one | `RefusedInvalid` |
| A whole-cell removal | leaves air and names no cell | the same |

A cell is held in its canonical form: four full corners of one material are that material's block, and a cell topped up to it keeps no detail. Lua
scripts read, replace and narrow such cells too (see [exact corner contents](../lua-engine/README.md#exact-corner-contents) in the Lua contract).

Each figure is reserved before its read is admitted or its job dispatched. Exact contents are held as four shared names and one word of fills, so a
cell takes 48 bytes where an ordinary solid takes 24. At the default limits, in bytes:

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
aside. A region of an extent 1, 2, 3, 4, 5 or 7 levels high can hold more with exact corner contents than its ordinary worst, so a funded service sets
aside the larger of the two for it; no extent is refused for that. How many cells one edit may write is worked out for each kind of arena apart
(`limitEditCells`, `limitExactEditCells`, and with their chunks `limitEditChunkCells`, `limitExactEditChunkCells`): under small limits an arena that
may hold exact corner contents may be held to one, and a pair is then `RefusedInvalid` (`EditTooLarge`) whole. With queries of one region and regions
of the full extent, the last chunk figure that admits its pair is 122,084 bytes.

A region is charged the most its detail has held. A load that joins segments may shrink them; in such an arena what it gives back is credited to the
region, as an edit's is, and later growth spends the credit first (`chargeEdit`), so the charge never passes the region's maximum.

A column read is answered from its packed runs, folded over the ground the arena holds, and builds no overlay. A page, a run or a copied part that is
malformed is a defect or an unavailable part, never an ordinary cell, air or the source's.

### Edits of a function arena

Through a function arena's lease `removeAt`, `removeWith`, `narrowAt`, `narrowWith`, `replaceAt` and `replaceWith` are admitted, staged, ordered,
decided and answered as over a recipe arena, with every refusal and outcome decided at or before admission a recipe arena's, in its order, and these
differences:

* **Its chunk.** An edit's demand is its cells', and each cell asks for its region's chunk exactly when its tile lies between the stated levels,
  whatever its column's sky level: a cell of open sky between them asks too, and a tile below the lowest or at or above the highest asks for none.
  Cells of one region ask for one chunk. The asks go to the model at admission and wherever the edit is admitted again, and the whole demand is
  admitted or refused at once; an edit that asks and writes more cells than the limits hold with their chunks (`limitEditChunkCells`, three under the
  default configuration) is `RefusedInvalid` and creates nothing.
* **A replacement's final materials** are checked against those the generator declares.
* **No function of the game** runs for an edit anywhere but on the generation workers: it never asks a sky level on its caller's thread.
* **Its staging** is from the stored changes it read and the chunks the arena holds, by the kernel's removal, narrowing and replacement over function
  ground, read with the stated levels alone. Over a function arena no replacement seals and no closure is built. A read that lacks a chunk the edit's
  interest keeps is the service's defect: the edit settles `Failed (HostFailure …)` and the defect is recorded.
* **Its plan.** An edit that asked for chunks takes the [hand](#function-arenas) and plans over them analysed, in `mkFunctionEnvWithSkies` with no
  level named; one that asked for none takes no hand and plans over the same environment with no chunk. A plan of one or two cells that names a chunk
  it was not given is the service's defect, as above, and nothing is published ([three cells](#three-cells-of-a-function-arena) differ). An analysis
  that fails settles the edit `Failed (Generator …)` with the failure (a sky-level function that throws there is `ChunkThrew` of the chunk's region)
  and ends the hand.
* **Its commit** is a recipe arena's: the answer, the revision and the stored change of each cell in one decision, one content revision if any cell
  changes and none if none does, with its receipt in the same transaction. The chunks it asked for are held at the commit; the commit ends the
  committing edit's interest in them and no other, and they stay held and charged until nothing keeps them. The obligation the commit queues is the
  [reveal chain's](#function-arenas). No plan or query over a function arena uses an environment that can call the game.

A later read answers what the kernel answers over the stored changes and the ground, and an edited region whose detail or chunk left memory loads
again and reads the same, also a region that needs no chunk and holds placed cells. Only the edited cells' changes are stored, so `editedIn` names no
region an edit did not. A cell replaced by its generated cell is kept as no change, and its region stays an edited region. `requestRegionSnapshot`
copies whole regions of the edited ground ([a copy of a function arena](#a-copy-of-a-function-arena)).

#### Three cells of a function arena

An arena opened to accept [exact corner contents](#exact-corner-contents-in-a-function-arena) also takes a replacement of three cells, in up to three
regions, by the same `replaceAt` and `replaceWith` and with the same answers, receipts and guarantees. A recipe arena, and one that was not opened so,
refuse it whole. The default configuration with `configFundExactCorners = True` is a working profile: three cells, each with a chunk of its own.

`inspectReplacementCeilingsSTM svc lease` answers what the running limits hold (`ReplacementCeilings`): the most cells of any replacement through the
lease, and the most of one with a cell that asks for a chunk. Admission and `replacementRefusalSTM` refuse by the same figures. They are two at most
for any other arena, for limits whose explicit reserve holds no more, and where `configRetainedBytes` is under 2,296 bytes (a table, a record and a
third entry's 56, which no wait could make room for).

A fresh request of three cells meets its refusals in this order, so it is never told to try again when it never could succeed. One or two cells keep
the order under [Conditional replacement](#conditional-replacement).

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

* **It is built in private steps.** One that changes a cell commits through [a build of its own](#private-work-for-three-cells-of-function-ground), a
  transaction a step. No reader, revision or receipt shows a step; the last one is the commit, one decision like any other edit's. One that changes
  nothing settles without a build.
* **Its chunks** are held and charged from admission until it settles or is withdrawn, whatever pressure the bank is under. Another request that asked
  for one of them keeps it when this one ends.
* **It holds the hand twice at most a build**: to begin, and for the comparison and switch. It gives it back in between, and never waits for it with a
  transaction open. The step that needs ground ends by naming a chunk; the build stays, and the step is planned again in a fresh driver with every
  chunk the request asked for. A chunk the request did not ask for is the service's defect, as for one cell. A request whose cells all lie outside the
  stated levels asks for no chunk, and commits without the hand. Either way the resident detail of its regions is patched from the final cells over
  the segments resident there, never from ground.
* **Discovery passes it once.** A reveal-chain batch may end its build, or lift the held boundary changes above what a build may begin over (102; the
  request has them folded and begins). From that batch on the arena's discovery waits until the request has ended, as long as its host is eligible and
  the first request in the arena's order, this one or another, does not wait for a reader's release.
* **An arena whose revisions have run out** settles an admitted edit that would change it, of any width, `Superseded`, also while it waits for
  maintenance. An edit already stale is `StaleView` first, and one that changes nothing still succeeds. Three cells end so earlier, as a closure's
  build does: a private step always leaves as many revisions as the arena's allowance has pages.
* **Another request first in the arena's order** ends the build of one whose host withholds it. The withheld one is told nothing then: it is staged
  again from the records as they are, begins again if the other changed no content, and settles `StaleView` if it did.
* **A step the backing cannot hold** settles it as a closure's does: `storage_full` with the figures and the pause, or `AtCapacity` for a discovery
  limit. It is not begun again by itself. The build it leaves belongs to nobody, and the owner ends it before anything else of the arena takes the
  slot, as it ends the build of a cancelled request.

`editedIn`, leases, `arenaStatus`, `growArena`, `retryArena` and close work as for a recipe. A native attach, by name or from a lease, reaches either
kind.

## State, owner, thread and lifetime

All mutable state is one record behind one `TVar`. Admission, cancellation, release and closure run as transactions on the caller's thread and write
only **bookkeeping**: the request table, leases, names, views and the accounting model. The owner thread is the **sole writer of arena contents**: the
resident detail, the palette, the arena's store, the content revision and the residency generation. Snapshots are the only way another thread reads
contents, and they are immutable values.

| State | Owner and writers | Readers | Bound | Commit point and retirement |
| --- | --- | --- | --- | --- |
| Arena contents: resident detail, palette, the store (committed roots, reader pins, the active transaction, conditions, growth state), its backing, revisions, generation | The owner thread alone | Any thread through STM or a snapshot | Resident bank (256 MiB); the store's pages in the arena's allowance | Committed roots and revisions change only in the publication decision (and an open's first root at its adoption); every other write of the store is checked to keep them; the owner discards resident detail when the model commits a victim |
| The session's one mutating transaction (`stateSlot`) and the pinned reads (`stateGathers`) | The owner | Inspection | One transaction per session; the configured readers per arena | The slot's edit-bank credits are reserved at its grant and released by its decision, or by its abort once its job has drained; a read's pin and credit go in the transaction that removes it |
| The line of reads (`stateReadLine`: the place of each pinned read found unable to start, and the next place) | The owner, in the transactions that decide (`nextWork`, with the work it chooses, and alone only before it waits); a start or a dispatch that finds a read waiting gives it its place, and one that starts it gives the place up; port and closing transactions that end an arena's chain or start a pass afresh drop a chain's read (`leaveLine`) | Inspection | One number for each waiting read, so bounded by the requests, loads and arenas the service already limits; nothing reserved or charged | A place goes when its read starts or is no longer wanted |
| Compile account | The owner | Inspection | Every other arena's per-arena bound plus one compilation's peak | An open's peak is charged before its first quantum; an arena keeps its share until its retirement completes |
| Accounting model (`Model`) | Port transactions (admission, cancel, release, close, holds, views) and the owner (job events, victims, commit) | The owner and inspection | Its three banks and three slots | Every credit is derived from the model's records, so none is freed twice |
| Receipt table (`arenaReceipts`): each slot an operation identity, its exact request and, once settled, its receipt | The port reserves a slot when it admits a fresh identity, releases it when the request ends without a commit, and frees it at an acknowledgment; the committing transaction (the publication decision, or the arbitration of an unchanged success) settles it | Admission (replay, conflict), acknowledgment, inspection | Eight slots of 256 accounted bytes, 2,048 an arena in the retained bank, charged when the arena's open is admitted; 56 more beside the table while a slot holds a request of three entries, so 2,496 at most | A settled slot stays through the request's retirement, later edits and eviction until acknowledged or the arena closes, which empties the table and returns its charge. The exact request lives only in the slot, its cells held by the arena's stable palette index and never by the material's name |
| Request table (`Req`) | The port inserts; whoever finds a request in the table removes and settles it | The owner, the port | 256 accepted commands (model) | Removed in the transaction that settles it; a settled read stays until its result is taken |
| Staged work (answer, prepared edit or a replacement's verdict), tagged with incarnation and revision | The owner | The commit transaction | One per request | Published only if the arena still has the tagged revision; otherwise recomputed, never relabeled |
| Leases, clients, names | The port | The port, the owner | 64 leases, four arenas | Released by `releaseLease`, `endClient`, arena closure or service closure; names freed at arena closure or when a pending open ends |
| View demands, and each one's tracked demand (`viewTracked`: an identity, the arena incarnation and each failed region's revision and original `Failure`) | The port installs and drops; the owner adds a failure in the transaction that applies the model's `JobFailedFor`, for the views it names | The owner; `viewLoadFailuresSTM`; inspection | Eight views, latest-value descriptions; one tracked demand per view, at most one entry per region of its stored description. An entry's text is the service's own message, never an exception's. Nothing reserved or charged | Cleared by `closeView`, `endClient`, arena or service closure; a tracked demand also by a successful replacement through either setter and by `clearViewDemand` |
| Snapshot holds and the borrower count | The port acquires and releases | The owner (for closure) | `specHoldRegions` per hold | Released on every exit of `withSnapshot`; closure waits for the count to reach zero |
| Regional snapshot borrows (`stateRegional`): a copied hold, a retained-bank charge and a borrower each | The port admits, takes and releases; the owner settles (the charge becomes the footprint) and releases a borrow orphaned by its build | Inspection; the owner (closure) | `specHoldRegions` regions each; the retained bank | Released exactly once, by whoever owns it then (see [Regional snapshots](#regional-snapshots)); closure waits for the borrower count |
| Edited-region reads (`CEdited`): a command slot, the request's record and a reader pin | The port admits and settles; the owner reads | Inspection | `specHoldRegions` regions each; no bank beyond the request's record (see [Edited regions](#edited-regions)) | Settled with the version it read; the pin and its credit are released on every exit |
| Regional deliveries (`stateDelivering`): the requests whose copies the owner is turning into a snapshot | The owner, from the transaction that ends the build to the end of the delivery | Whatever ends the request (it leaves the borrow to the owner) | One per regional build | Emptied when the owner ends; an orphaned borrow is released at the delivery's end |
| Victim queue | The port appends (from admission decisions); the owner drains | The owner | Bounded by the banks | The owner discards the detail and then reports the release |
| Defect record | Any thread that detects one | Inspection | The latest 16 | Kept for the life of the service |
| A function arena's chunks (`GenChunks`): those it holds and those a call made that no completion has published | The owner (a completion publishes, a victim drops, a job's end discards); a generation worker writes an arrival; the transaction that lets go of a call after the close | The owner; inspection (`inspectInvariants` checks the held chunks are those the model charges) | The resident bank's chunk charges; an arrival is paid by the chunk reservations of the jobs that took it | A held chunk until its region or chunk is a victim or the arena retires; an arrival until it is published or its last taker ends |
| A function arena's reveal chain (`stateChains`: the chunks owed their staging, the count of wanted chunks the store holds, and the pass), the piece in hand (`statePiece`: its target, asks, named chunks and ground) and the line's head (`stateLineHead`) | The owner; any transaction that applies a model event (`applyEvent`: a report that drops the piece's ask or fails its load) or ends the arena (`endChainOf`, `leaveLine`) | The owner; inspection | One chain per function arena; one piece in the service, at most three asks | Ends with the arena; its piece's asks go with `RetireArena` |
| Analyses (`stateAnalyses`) and the analysed chunks (the piece in hand's ground) | The chain creates one; a worker claims it and reports it, or its guard lets it go; the piece's end releases them | The owner, the workers, inspection | At most two in the service, 8 MiB each reserved from staging | Released when the piece ends, the arena closes or the service closes; a claimed one when its worker reports |
| The request in hand (`stateReadHand`: its request, chunks, attempt and ground, the only holder of its analysed chunks), its analyses (`stateReadAnalyses`) and the line for it (`stateHandLine`) | The owner takes the hand, writes the places and asks for each analysis; a worker claims and reports one, or its guard lets it go; any transaction that ends the request, admits a read again, ends an edit's plan, finds an edit no longer offered or ends a copy's build ends the hand (`endReadHand`); a copy's build passes it from one part of a region to the next (`followCopySTM`) | The owner, the workers, inspection | One request in the service; at most four analyses (an edit one to three), one being made at a time; 16 MiB reserved from staging | See [Function arenas](#function-arenas); a claimed analysis when its worker reports |
| Generation calls (`stateCalls`), takers (`stateTakers`) and each job's kept sky level (one word of the model's job record) | The owner's dispatch creates a call; a worker claims it and lets go by its report or its guard; the owner gives its result to the jobs that wait; the closing transaction removes every unclaimed call | The owner, the workers, inspection | One call per region; claimed calls at most the workers; jobs as the model bounds them | A call ends when its result is taken or the close removes it; a claimed one stays until its worker lets go; a job's sky level ends with the job |
| Running-work record (`RunningWork`: every accepted load job as granted and as its coverage must hold it, the preparation, each borrow's regions, each view description's regions) | The owner and the port transactions that admit the work, each in the transaction of the model event it mirrors | Inspection only (`inspectCensusSTM`); **no production decision reads it** | What the model bounds plus one preparation | Each entry ends with the work it describes; the owner's terminal step empties the owner's |

The owner runs bounded quanta: one dispatched load job, one staged computation or one commit at a time. Waiting for a host's eligibility, a load or a
caller is a wait in the owner's selection transaction for state that changes; it never blocks inside a quantum, so closure and other eligible work are
always serviced. No Lua callback, synchronous cross-VM call, native-window work or arbitrary client IO runs on the owner, and it never receives the
runtime control.

## Removal, the commit point and ordering

A removal is staged, then committed:

1. **Admit** (port): validate authority, the incarnation and revision of an optional content precondition, and that no revision could pass its last
   value; the model reserves the request's command, result and control credits and its demand for the cell, all or nothing. Nothing of the transaction
   is reserved yet.
2. **Read** (owner): pin one committed version of the arena's store and read the runs of the cell's column through the backend.
3. **Stage** (owner, pure): remove the whole cell (a slope included) from those runs, or narrow it, and prove the cell's resident segment can be
   rebuilt. Nothing is published. The staged work is tagged with the incarnation and revision it was read at, and the host is told it is ready. (If
   that notification fails, nothing is staged: it is a provider defect.)
4. **Write** (owner): once the host is eligible the session's one mutating transaction is granted to it, reserving the worst transaction's edit-bank
   credits. It plans the removal and its connection obligation against the committed root, the store claims its pages, and the backend writes them to
   the arena's file. A transaction that ends without publishing aborts with no write, once its job has returned.
5. **Decide** (owner, one transaction, `Internal.Publish.decide`): read the parent session's admission, the arena's identity, version and active
   transaction, the request's presence (a cancellation removes it) and the currency of its staging, the host's eligibility and a supplied content
   precondition. If every check holds, publish the next committed root with its checked revisions, patch the resident segment holding the cell over
   the residency *as it is now* (that one cell changes; nothing is re-derived from the runs the removal read), record `RemovalCommitted` with nothing
   retained, delete the request, admit again at the new revision every reader that lost its work to the commit, release the transaction's credits and
   the slot, and deliver the success settlement last. Any failure before the host callback leaves nothing written; a failing callback abandons the
   whole transaction. Discovery batches, reclamation and growth publish through the same decision.

**The record a request is charged for.** Every record the service itself holds for a request is charged in the retained bank **from admission** to
take, discard or cancellation:

| Record | Accounted bytes |
| --- | --- |
| A removal's or narrowing's, pending, then its settled result (a no-op's included); a pending open's or attach's | 160 (`resultRecordBytes`) |
| A replacement's, its replay's and its identity conflict's (so that what the bank admits to commit it also admits to replay) | 192 |
| A cell, surface, knowledge or regional snapshot read's, until it settles | 384 (`readRecordBytes`) |
| A column read's, until it settles | 384 + 96 × N, or 384 + 120 × N in an arena that [may hold exact corner contents](#exact-corner-contents-in-a-function-arena) (`columnRecordBytes`); N is the levels its range asks for, at most `limitReturnedRuns` (below zero counting as zero): 98,688 at the default 1,024 |
| A settled regional snapshot's, which keeps only its hold, until taken or released | 160 |
| An edited-region read's | see [Edited regions](#edited-regions) |

* A read's record is charged whatever it waits for (its regions, its job, its host's grant, or a stale answer read again) and is never lowered before
  it settles, so a column never asks the bank for more after it is admitted.
* **An edit's record keeps no demand in any state**: the regions a waiting edit needs resident, with their chunks, are made from its command and its
  arena's ground each time they are asked for, and one whose demand cannot be made is not ready. A settled edit's record keeps nothing of its command
  either.
* A settled result the model no longer records, and a pending open or attach, also hold a command slot. Admission of any of them is busy once the
  slots are full or the bank cannot hold one more record; a snapshot cannot take space promised to a pending request, nor the reverse.
* A read's record stays charged by the model itself (128 accounted bytes and 32 for each region it demands). A settled, untaken read keeps nothing of
  its command or demand, so that its record fits that charge: only the count of regions demanded, or, of a regional snapshot, only its hold.
* While its answer waits for its host's grant, a read's record keeps its command (a regional snapshot's names no region, only its hold), the content
  and knowledge revisions the answer was read at (none for a regional snapshot, which is never computed again) and **one** form of its delivery: the
  answer for a host that settles directly, or the prepared settlement for one that prepares (`endpointPrepare`), never both. A preparing host's
  surface keeps beside it the level of the top its answer found, and a regional snapshot its footprint, evaluated when it was staged, which its charge
  becomes at settlement. It keeps no demand: the regions it is charged for are counted from its command.
* In a recipe arena a stale surface read is admitted again for the tile its answer found; in a [function arena](#function-arenas) the owner discards
  the narrowed demand, restores the original range and starts the walk again from the top.
* **What an edit is charged for its records is a figure for admission**, fixed by its kind and its regions, not a reading of the heap. It is the
  retained record of the table above, a command record of 128 + 32 × R and interests of 64 × R, R being the regions it writes in: 384 bytes for a
  removal or a narrowing, and for a replacement 416 in one region, 512 in two and 608 in three. Under it a waiting edit is held twice: by the service
  (its request, its command and what was staged) and by the accounting model (its request with the edit's demand, and its interest in each region).
  **Together they keep more than the charge.** Measured, in bytes, with each cell of a replacement in a column of its own:

  | Edit | Charged | Admitted | Staged | Cancelled, its preparation running | Map nodes and keys, on top |
  | --- | --- | --- | --- | --- | --- |
  | Removal | 384 | 568 | 680 | 568 | 192 |
  | Narrowing | 384 | 600 | 712 | 600 | 192 |
  | Replacement, 1 cell | 416 | 520 | 640 | 584 | 192 |
  | 2 cells in 1 region | 416 | 640 | 760 | 744 | 192 |
  | 2 cells in 2 regions | 512 | 760 | 880 | 864 | 240 |
  | 3 cells in 1 region | 416 | 760 | 880 | 904 | 192 |
  | 3 cells in 2 regions | 512 | 880 | 1,000 | 1,024 | 240 |
  | 3 cells in 3 regions | 608 | 1,000 | 1,120 | 1,144 | 288 |

  * The two records are 104 to 536 bytes over the charge. With 256 accepted commands, the default, each at the largest row and its map nodes and keys
    counted, that is about 0.2 MiB, beside a staging bank of 128 MiB.
  * An edit whose resident growth waits for evictions keeps 136 bytes more for each victim it awaits. No figure above counts them.
  * A replacement's packed request and operation identity are its receipt slot's, which the table is charged for, and are not counted. One cancelled
    while its preparation runs has given the slot back and keeps them until the owner's safe point: 64, 104 or 144 bytes for one, two or three cells,
    counted in its column. Of three cells, its entries also stay charged 56 bytes until then, which the charged column leaves out. An edit cancelled
    with no preparation running leaves nothing in either record.
  * Not counted, because another charge pays for them: the regions' own records, load jobs, and what the preparation decodes and builds.
  * These are readings of these cases, not a bound on others.
* The registered clients are bounded too (`configMaxClients`, 256).

**What each edit answers.** Removing air is a no-op: `changed = false` and the unchanged revision. A removal whose staged revision was superseded is
recomputed against the current revision and committed in order; it is not rejected. A supplied content precondition (the incarnation plus the
committed revision a displayed view was built from) that differs from the arena's current state answers `stale_view`, even for a cell already air,
with nothing changed.

A narrowing (`narrowAt`, `narrowWith`) is staged, decided and answered as a removal is, with a removal's authority (any live lease of the arena,
creator or attached), pressure, lifecycle and storage outcomes. It names the tile, the cell the caller observed (a corner solid of a nonzero mask) and
the corners to keep, a strict subset of the observed ones. The result keeps the observed material, or, of [exact corner
contents](#exact-corner-contents-in-a-function-arena), each kept corner's own material and fill, and is air for no corner.

* A pair that is no narrowing (air, a corner solid of mask 0, a target that equals or adds a corner), or that observes exact corner contents in an
  arena not opened to accept them, is `RefusedInvalid` before anything is admitted.
* A cell that is not the observed one when the narrowing's turn comes, after every earlier edit of the arena has committed (a repeated request, a
  changed or removed cell, another material, mask or fill, a material the arena does not hold), and a precondition that does not hold settle
  `stale_view` with nothing changed. A narrowing whose precondition the arena has moved past settles before anything of it is read, planned or
  written.
* An unrelated edit that overtakes the staging makes the owner compute the narrowing again: without a revision precondition it still succeeds if the
  observed cell is there.
* A narrowing that wins always changes the cell, and its answer is a removal's with `changed = True`.

**Ordering of edits.** Among the eligible commands of one arena the owner commits in admission order. A command that is not yet eligible does not hold
up the others; one that is eligible but not yet staged holds up the later ones. The same ordered trace of eligible commands therefore yields the same
terrain, results and content revisions however loads and evictions interleave. The session's one mutating transaction follows the same order: a
removal takes it only after every earlier eligible data request of its arena, and while it holds it nothing of its arena admitted after it is
prepared, so a granted removal is decided after no further preparation and waits at most for the storage jobs already queued ahead of its own (eight
descriptors). Pending opens and attaches order among themselves the same way. An attach is decided in its own commit against the names that have
settled, so a pending open is invisible to it.

**When a pinned read may start.** While the slot is free and its next transaction is granted now, or waits only for credits that pinned reads in
flight hold, no new pinned read starts; for any other refusal reads go on. No pinned read starts while the storage queue is full.

**Waiting reads start first come, first served, in every arena.** A pinned read of any kind (a request's read, a retry's probe, a snapshot's build, a
load's read at its dispatch or later, a reveal chain's read of its wanted chunks) that the owner finds unable to start, for want of a reader pin of
its arena, the pin's credit, room in the storage queue, while every read is held, or behind an older read that can start now, takes a place at the
back of one line (`stateReadLine`) and keeps it until it starts or is no longer wanted. Of the reads that can start now, the one with the oldest place
starts first, and a read with no place starts only when no read with a place can; a read that cannot start now holds back none that can. So a freed
pin goes to the read of its arena that has waited longest, and freed credit or queue room to the read that has waited longest in any arena with a pin
to spare. A regional copy's build of a function arena finds no pin to spare where its start would leave every pin of the arena with such a build, so
one pin stays free for other reads (`pinToSpare`); it holds that pin back from none of them, and while every read is held the line keeps its order.
The loads not yet dispatched share one place, since the model's round-robin and aging say which load is next. No kind of read goes before another, so
no read waits for ever while others start.

**Temporary pressure from the storage service never settles a request or ends the owner**: the refused caller keeps its place (a request stays
waiting, a load keeps its job, a growth or retry waits again, an open keeps its compiled result), and no new storage work starts until what the
storage service and the edit bank hold has changed.

**Internal work** (discovery, reclamation) takes one grant in every `internalTurn` (3) explicit grants while an explicit removal waits, and its turns
rotate over each arena's reclamation and discovery, starting after the one granted last. Maintenance another transaction needs first goes ahead of
every choice, and so does the maintenance that makes [room for the next edit](#ordered-lookups). Reads of other arenas, loads and borrowed snapshots
continue while a write is outstanding.

**A [sealing replacement](#conditional-replacement)** takes the writer one transaction at a time: each step of its closure build, and the switch, is
an explicit grant, with its host's eligibility read for each, so discovery and reclamation keep their turns between steps. While eligible, a later
edit of its arena waits for it; while its host withholds eligibility it holds up no other command. A discovery batch of its arena that publishes
between two steps ends the build, and the request is compared again and prepared from the current records; from then the arena's discovery waits while
that request's next build is live and its host eligible, so discovery has the writer again no later than the end of that build.

## Edit receipts

A committed operation's receipt outlives the request that produced it, so a lost reply stays recoverable until the caller acknowledges the operation.
Each arena owns one table of `receiptSlots` (8) slots; a slot holds an operation identity, the exact request and the receipt (incarnation, committed
content revision, changed flag). The vocabulary is `Hetoimasia.Terrain.Runtime.Receipt`; the table is private.

* An `OperationId` is an integer from 1 to 9,223,372,036,854,775,807, so it round-trips through a Lua integer; other values cannot be built.
* A `ReceiptRequest` is the incarnation and content revision observed and one to three entries at distinct positions, each with its observed and final
  cell; [an arena must take three](#three-cells-of-a-function-arena). Entry order is ignored. The lease and the host endpoint are no part of it.
* For a free identity, a corner solid of mask 0, a cell of a material the source does not declare at any corner, or [exact corner
  contents](#exact-corner-contents-in-a-function-arena) in an arena not opened to accept them, observed or final, is `RefusedInvalid`. For a held
  identity the identity is checked first, on the request as given, and such a request is a different one, an `IdentityConflict`.
* A slot keeps each cell as one word of the arena's palette indices and fills, so two requests that differ in one corner's fill differ.

| Condition | Outcome |
| --- | --- |
| Fresh identity, a free slot | A slot is reserved at admission; the commit that settles the request writes the receipt in the same transaction |
| A settled identity with the same request | The original receipt, whatever the content is now and with the table full, from an ordinary request whose outcome the table fixed at admission: it takes a command slot and a record, settles in the owner's arbitration (its host's eligibility, a cancellation before delivery, a failed callback as a provider defect) and is taken like any result |
| An identity held for a different request, settled or not | `IdentityConflict`, settled the same way, nothing changed |
| An identity whose identical request is still in flight | `RefusedBusy BusyReceipts`; a retry replays its receipt, or finds the identity fresh if that request failed |
| Fresh identity, no free slot | `RefusedBusy BusyReceipts`, nothing reserved; retryable after an acknowledgment |
| Cancellation, a stale comparison, lease release, client end, arena or service closure, the parent session's end, a storage pause that settles the request | The reservation is released with the request, at the safe point at the latest; no receipt exists |
| Request retirement, regional eviction, later edits | The receipt is kept |

`acknowledgeReceipt` takes a lease and an identity and acts on the table of the arena incarnation that lease names. Any live lease of the arena may
acknowledge any identity of its table. A lease of another service or one that was released is `RefusedAuthority` and frees nothing; a lease whose
arena closed finds `ArenaGone`. A retained receipt is freed (`Acknowledged`) and its identity is fresh; an identity the table does not hold, including
one already acknowledged, changes nothing (`NotRetained`); a reservation that has not settled is never freed (`NotSettled`), so no request commits
without its receipt.

The table is charged whole in the retained bank when the open that creates its arena is admitted, and returned when the arena closes. An arena is
created only where the bank funds its table and 160 bytes beside every table, or 192, a replacement record's, while any table holds a receipt or a
reservation (otherwise `RefusedBusy BusyRetained`), and no later fresh identity of one or two entries can fail for table memory, only for a free slot.
A request of three takes 56 bytes more with its slot, and returns them when the slot is free again: at its acknowledgment, at the safe point of a
request that ended without a commit, or with the arena. `inspectLimits` counts the tables and those 56 bytes.

## Conditional replacement

`replaceAt` (`replaceWith` for a host) takes any live lease of the arena, an `OperationId` and a `ReceiptRequest`, and changes each entry's cell from
the observed one to the final one, which may add solid. It is staged, ordered, decided and answered under a removal's lifecycle, pressure and storage
rules, with every cell in one decision: one content revision if any cell changes (none, with `replacedChanged = False`, if the request asks for what
they hold), one resident patch per region, the discovery the changes start, the receipt and the success settlement. `ReplaceAnswer` is the operation,
the incarnation, the committed content revision and the changed flag. The cells may lie in as many regions, whose demand is admitted all or nothing.
Each cell whose shape changes needs one pending obligation under the discovery limits (`configDiscovery`): a request with more shape changes than the
limit holds is `RefusedInvalid` (`EditTooLarge`) at admission, and one that changes no shape needs none.

| Checked, in this order | Outcome if it fails |
| --- | --- |
| The receipt table | Replay, `IdentityConflict` or `RefusedBusy BusyReceipts` as under [Edit receipts](#edit-receipts) |
| The request is well formed, for a free identity | `RefusedInvalid`, nothing retained |
| A receipt slot is free | `RefusedBusy BusyReceipts`, nothing reserved |
| The incarnation, the content revision and every observed cell | `StaleView`, nothing changed |
| In a recipe arena only: the [detour test](../terrain/README.md#replacing-cells), when a cell adds solid | Not a failure: a request it does not certify seals, below |

`StaleView` releases the reservation, so the identity is fresh again, and changes no cell, knowledge, revision or receipt. A request that only adds
void always passes the detour test. The outcome is decided on the arena as at settlement: a replacement whose revision the arena has moved past gives
back its reservations and reads nothing more (a read in progress is cancelled, and a storage pause does not end it), is staged again and settles
`StaleView` when its host grants it; a publication that leaves the content revision alone (discovery, reclamation) also has it compared and checked
again, and it commits once. A limits profile whose explicit reserve cannot hold two cells ([validated limits](../terrain/README.md#validated-limits))
refuses a two-cell replacement.

**Sealing** (a recipe arena only). A replacement the detour test does not certify, of one entry or two, commits once the store has [built its
closure](#preparing-a-closure), which may take several transactions. A step of the build is private: no cell, revision, knowledge, receipt or
settlement shows it, and the request stays reserved (a second submission is `RefusedBusy BusyReceipts`, an acknowledgment `NotSettled`). The switch is
the commit, one decision like any other edit's: it installs the candidate, patches each changed cell, advances the content revision once (the
knowledge revision if the candidate's differs), settles the receipt and delivers the success. It consumes the pending obligations inside the rebuilt
domain and keeps the rest. Until then:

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

A build ends with its request. The owner ends one that no request wants before anything else of the arena takes the slot, and gives its pages back
wherever the pause rules let reclamation run, and otherwise after `retryArena`, or with the arena. A request that waits for what an earlier build
left, or for a reader of the pages a switch replaced, settles nothing; internal work and other arenas go on. `MaySeal` stays in the vocabulary and is
no longer produced.

**Application recovery.** Choose one operation identity per logical operation and, before asking, record under it the cells (observed and final) and
what the operation is worth. On success record the credit under the identity, then acknowledge. If the reply is lost, ask again with the same identity
and request: the original receipt answers, whatever has changed since. The store and the receipt table end with the arena, and the engine keeps no
journal across sessions: to rebuild, replay the application's own log against the new incarnation, naming its incarnation and revision with the logged
cells, and credit an identity only if it is not credited already. A failed comparison earns nothing.

## Offload and reload

Resident detail is a cache; the authority is the immutable source plus the arena's store, so an evicted region is reconstructed identically across
repeated cycles, buried edits, authored gaps and deep shafts included, without materializing the cells between. A commit retains nothing in RAM: its
region is a cache again at once. A load job pins one committed version and reads the runs of every column it touches over the region's loadable
extent, not only its cells (what it makes resident merges with the column's resident segments there, which are rebuilt with it); its scratch charges
what those columns can hold, 816 bytes a column at 32 levels (a 24-byte run for each level and the column's entry). A page that does not arrive keeps
its read pending; one that arrives damaged is `storage_integrity`; neither is ever replaced with source, air or fog.

**What a pinned read reads.** Only the levels it needs, from the run at or below their floor (the store reader's `RangeFloor`), never a column's whole
history:

| Read | Levels |
| --- | --- |
| Cell | its level |
| Removal | its level and the two beside it (the runs it coalesces with) |
| Replacement | around each of its cells, the nine columns of the detour test from the level below to two above |
| Column | its range |
| Surface (recipe) | one window at a time, below |

A recipe arena's surface reads first the topmost level alone, whose floor lookup finds the column's last run (every level above that run's end and
above the source's top is air), then windows down from the higher of the two, the first 32 levels deep (`limitRangeLevels` when smaller), each twice
as deep as the last and at most `limitRangeLevels`. While a window holds no occupied cell the next ends at the next level that can be occupied below
it: the source's highest occupied cell below it, or the end of the nearest run below it (the read keeps that run, one more a window), or the start of
a run that reaches into it from below. It keeps nothing of the window above. A window is read only at the content revision its predecessor was read
at: a version committed between two windows starts the read over from its first read. Its reads grow with the runs and the source's occupied cells it
meets, never with the width of an empty gap. A run can hold a solid in source air, above the source's top included, so neither the source nor "a
change only removes" bounds the column.

**What it keeps, and its charge.** A read keeps at most what its levels can hold, a run for each (replacement runs are disjoint and adjacent runs may
differ in value): it never cuts an answer short, and keeping more is a defect.

* Every gather but a load's holds the runs it has read as 24 bytes each (two ends and a payload word), in chunks of packed bytes (at most 64 runs of
  one column each), never as boxed runs; consumers read them by folds that each decode afresh. A step holds at most one decoded record and one group
  of 64 waiting, charged at 57,344 bytes in flight.
* The reader's pin credit (112 pages, 480,256 bytes for what is kept) is held until the delivery ends, so it covers the gather and what is delivered
  from it: for a cell read the packed runs, the packed overlay built from them (16 bytes an air run, 24 another, 32 a column and one fixed overhead:
  [the packed form](../terrain/README.md)) and the answer (an edit's read builds instead the map form its preparation rewrites); for a column read the
  packed runs and the answer, at most `limitReturnedRuns` coalesced runs of 96 bytes (`returnedRunBytes`), with 2,048 bytes for what the fold holds
  beside them; for a surface the packed runs alone. The B-tree nodes a reader call parses are not part of the reader credit.
* A load's gather keeps no runs, only the packed overlay it writes as it reads, in arrays allocated at its first step in the job's scratch for the
  most its ranges can hold (32 bytes a column and 24 a run); a step reads at most 64 records. It pins the credit less its step in flight (98 pages).
* A gather's window pins only what the credit leaves beside its runs, so the two never pass the one credit. Construction refuses (`ConfigQueryKeep`)
  query limits under which a surface's read would leave fewer than the 43 pages one read step needs (at most two landings, each a root-to-leaf path
  and the path of the neighbouring subtree on each side, the root shared), or a column read would hold more than the credit through its delivery,
  charged at the whole of `limitReturnedRuns`. `limitRangeLevels` is at most 9,631; at the default 8,192, `limitReturnedRuns` is at most 2,868.
* Each cell a staged edit writes reserves 576 bytes of staging (the decoded segment 128, its rebuilt copy 68, the overlay 216, the settlement's
  record), and a two-cell replacement twice that; construction checks the parts of one and of two cells against it (`ConfigRemovalStaging`). The
  overlay ends with the preparation: a staged edit keeps its verdict alone.

**`arenaStatus`** answers the arena's storage (ready, or paused with its cause), its reserved, used, pending-reclaim and pending-reserved bytes,
discovery (idle, pending with its items, or paused) and the content and knowledge revisions. While an arena is paused its reads continue where their
pages validate. Reclamation continues under a pause for capacity or I/O, never for integrity; internal work whose own I/O failure paused the arena
waits for `retryArena` to clear it.

**`growArena`** (creator only) commits a larger cap through the publication decision, releasing any extra a failed growth left pending first, and
clears only `storage_full`. An extra that a growth or release could not give back has one owner, the backend's pending reservation: every end of a
growth or release run sets the arena's growth state from it (releasing those bytes, or idle), and `statusPendingReservedBytes` counts it once (the
backend's pending figure, plus the extra a growth still executing holds and has not committed).

**`retryArena`** (creator only) releases a pending extra under the slot and re-tests the evidence each condition recorded (every failing operation and
page, each once, at most 8):

* A page whose read failed or read back invalid is read again, validated. A page whose write failed is written again by a probe-only transaction under
  the slot, which writes a known pattern, reads it back while it still holds the page and is then abandoned, never published (a page committed since
  was written after the failure and needs no probe).
* A condition clears only at the retry's own publication decision, while what it was prepared on still holds: any failure recorded meanwhile, a repeat
  on a page already recorded included, makes its certification stale and it is prepared again on the record as it then is (a growth's or a release's
  preparation is made stale only by a failure that adds evidence, so a stream of repeat failures cannot keep it from its turn). A retry that is
  cancelled, not eligible or whose settlement fails clears nothing.
* The probe's own failure is decided as any transaction's (pressure waits, a defect ends the owner, a closure ends it, a failure of another cause
  pauses for that cause).
* A condition whose evidence passed the bound, or holds a failure with no page, cannot be re-tested: the retry answers it remaining and
  `retriedUntilClosed`, and the arena then stays paused, readable, until it is closed. Capacity clears when the next transaction fits beside the
  protected reserve.

A growth or retry is prepared against the arena's allowance and growth state: it is not prepared while the slot runs a growth or release of its arena,
and what it staged is prepared again if either moves before its grant, so equal, larger and smaller are decided against the allowance it is answered
at.

## Snapshots

`withSnapshot` takes a borrow (`AcquireHold`, which charges one staging record per region and protects the regions from eviction) and builds an
immutable `Snapshot` whose resident detail is restricted to exactly the held regions. Each outstanding snapshot is charged the payload and metadata
bytes of its restricted detail, conservatively per snapshot, in the retained bank (`configRetainedBytes`, 16 MiB by default), which is carved out of
the configured staging bank; the accounting model is built without it. A borrow beyond the bank is refused `RefusedBusy BusyRetained`, and the charge
returns when the borrow is released, on every exit. It is coherent through later edits, eviction and the arena's closure until released, and grants no
authority: it cannot make a request or publish. Unknown detail is distinct from air (`NotHeld`, `Unloaded`, `Known`).

### Regional snapshots

`requestRegionSnapshot svc lease regions` (`regionsWith` on the settlement seam) asks for an immutable terrain-and-knowledge copy of at most
`specHoldRegions` whole regions (16 × 16 × 32), resident or not. It is admitted at once or refused, creating nothing:

| Condition | Refusal |
| --- | --- |
| An empty set, a duplicate region, a region of unsupported coordinates, more than `specHoldRegions` regions, or any set under a configured extent smaller than a region | `RefusedInvalid` |
| The retained bank cannot fund the request's record (384), checked first | `RefusedBusy (BusyModel (BankFull StagingBank …))` |
| It cannot make its reservation beside that record | `RefusedBusy BusyRetained` |
| Authority and closure | the usual refusals |

**The value** (`RegionSnapshot`, abstract, accessors only): the arena incarnation; the content and knowledge revisions of the one committed version it
was read from; the residency generation read in the transaction that pinned that version; its ground (`regionSnapshotGround`), which is the
incarnation's immutable recipe (`RegionRecipe`, shared, never copied) or, of a function arena, the ground held by the copy's own chunks (`RegionHeld`,
see [below](#a-copy-of-a-function-arena)); and for each held region two parts, each `PartReady` or `PartUnavailable` (`PartNotHeld` for a region not
held):

* terrain (`regionTerrain`): the replacement runs of its 256 columns, clipped to its 32 levels, each air, a nonzero corner mask of the source's own
  cell, or one exact cell (`Retained`). A run is two ends and a tag byte, and for an exact cell the three bytes of the arena's palette (tag 16; six
  bytes a run at the most, one run for each level at the most), or for exact corner contents their four lanes in eight bytes, high byte first (tag 17,
  eleven bytes). A run that only names a void changes no cell and is not copied. The palette is the incarnation's own, shared. With the source the
  runs answer every cell, as `cellAt` does at the copy's content revision (`regionCell`), and `regionChanges` gives them as packed `Changes`. **A
  native consumer that inspects the runs must handle every kind** (an air run is a removed cell, a mask run a narrowed one, an exact run a placed or
  replaced one), or read cells through `regionCell`;
* knowledge (`regionKnowledge`): what is known of every cell (`queryCell`, as `knowledgeAt` answers at the copy's knowledge revision) as compressed
  column runs; a uniform region is one class of one run.

`regionCell` and `regionCellKnowledge` answer one cell. Both parts are packed, so what a copy holds grows with a region's intervals and knowledge
runs, never with its cells. `regionSnapshotFootprint` counts every heap object of the copy without the shared source: a 128-byte record and, per
region, a 200-byte entry and each part's short byte string, 32 bytes and the payload rounded to a word. A copy holds no store reader, pin, page or
window, and grants no authority.

**The build** (owner) is a pinned read like any other: the gather table, a reader pin and its credit, the per-arena reader cap, the fairness kind, the
storage-queue and grant-yield rules.

* It keeps ONE pin for the whole build; the revisions and generation it is labelled with are taken in the transaction that pins it. A version
  committed during the build is wholly excluded, the copy is never recomputed, and staleness is the consumer's to judge.
* Region by region, each from a fresh window on that pin, it reads the runs of the region's 256 columns and of the 64 beside it over its levels and
  one beyond each end, plans with the discovery package's region query, evaluates `queryCell` at the plan's tiles and assembles the runs; only the
  requested regions are copied. The window has one owner at a time, so a build never holds more pages than a reader may pin. A region's copy is
  evaluated in full at the region's end: between regions a build keeps its packed copies alone.
* A quantum is at most 16 steps (a ranged read or an evaluation) and ends at any wait and at the end of a region.
* A page that has not arrived keeps the request pending. One that fails or reads back invalid makes unavailable every part that needed it, is recorded
  as any failed read's pause (`storage_io`, `storage_integrity`) and is never read again by the build; parts established without it stay usable, and
  the request still settles with the copy. Pressure keeps the build and starts the interrupted read again once it has changed.
* A copy discovers nothing, materializes nothing and changes no residency, recency or revision.

**Its charge**, from admission: a command slot and the request's record (384 while pending, 160 once settled and not taken); a copied hold in the
model (`Copied`: hold records on the camera's share of staging; no residency, protection or recency); and, in the retained bank, a reservation of the
most the result can hold (`regionSnapshotReservation`: the snapshot's header, `worstRegionBytes` a region and one region's build scratch,
`buildScratchBytes`). A region at its worst is 66,832 bytes: its 200-byte entry, a terrain part of 256 columns of `2 + 6 × 32` bytes and a knowledge
part of 256 classes of 32 runs with the column map. The scratch is 3,333,120 bytes: 320 columns of 34 levels, a gathered run a level at
`gatheredRunBytes` (256) with the column's entry, the plan's pieces (256 classes of 34 at 16) and the evaluated tiles (8,192 at 48). In the settlement
transaction the charge becomes the copy's footprint, kept until the release. The borrow counts among the borrowers service closure waits for.
`inspectRegionalSTM` reports each borrow's reservation and footprint apart.

| State of the borrow | Its owner | Released by |
| --- | --- | --- |
| Pending: admitted, building, delivered or staged | its request | the request's end (cancellation, lease release, client end, arena or service closure): at once, or, while its build has a read in flight or the owner is turning its copies into the snapshot, at the owner's safe point (the build drained, the delivery ended); the outcome is decided at once |
| Settled, not taken | the service | `retire`, the client's end, the arena's or the service's closure (a holder's `releaseRegionBorrow` takes and releases it) |
| Taken (`await`, `takeSTM`, `withRegionSnapshot`) | the holder | `releaseRegionBorrow` or the scope's exit, only: no retirement, client end or closure releases it, and its arena stays retiring until then |

**The take** moves the borrow in the transaction that checks the request still owns it: `takeSTM` answers `Taken` (the borrow is the caller's) or
`TakeReleased` (nothing handed over: the request is not settled, or was taken, retired or released with its lease, client, arena or the service).
`await` and `withRegionSnapshot` take in the transaction that reads the settlement; a regional result given up before it was taken answers
`Cancelled`, and its released borrow is never returned. **A host that settles through the seam uses a regional answer only on `Taken`.**
`borrowHeldSTM` answers, read-only, whether the service still holds a borrow charged to a request: pending, staged or untaken, or orphaned until the
owner's safe point. A host reads it to prove its work on the request over, because the request's own record can be gone while its charge is not. A
release is idempotent (`releaseRegionalSTM`).

#### A copy of a function arena

`requestRegionSnapshot` and `regionsWith` serve an arena whose ground is a function as they do a recipe arena: the same checks in the same order, one
pinned version, the same two parts a region, the same borrow. What differs:

* **Limits that can never serve one.** Under a query limit of fewer than four regions (`specQueryRegions`), or an edit bank of fewer than two reader
  pins an arena (`ebsReadersPerArena`), every copy of a function arena is `RefusedInvalid`, decided from the configuration with the region set's
  validity, before any busy refusal; nothing is created and the generator is not called.
* **The ground.** The copy holds the packed chunk of each copied region that has a level between the stated ones: the very chunk the arena held,
  shared, never packed again. `regionSnapshotGround` answers `RegionHeld` with the kernel's `HeldGround` over those chunks, which `cellAt` reads with
  the region's `regionChanges`; `regionCell` does the same. A chunk the arena lets go of stays alive in the copy. No read of a copy calls the chunk
  function or the sky-level function, and neither runs for a copy on its caller's thread or the owner's.
* **The asks.** The build asks for chunks with an explicit query, one part of one region at a time, at most four chunks and no cell: the region's own,
  and for its knowledge, in eight corner parts, those across the faces a part's cells can lie on. An ask ends with its part, or with the build. What
  it loads is explicit work, reveals as any load does, and may stay in memory afterwards, also after a copy that failed or was cancelled. An ask
  refused for room holds nothing and is made again when room is freed; a copy is never refused or failed for it.
* **Knowledge** is one evaluation a tile over the part's analysed chunks, in [the hand](#function-arenas). It is planned by runs: each column is planned
  once, in the first part that holds the chunks beside it, and its tile on the region's lowest or highest level is evaluated in the part that holds
  the chunk below or above. The build reads the edits of the 64 columns beside the region first, after the region's own, as a recipe's does; a page
  that fails there makes the region's knowledge unavailable, also where no evaluation would have read that page.
* **The pin.** A build keeps its one pin while it waits for chunks, for the hand and for room, with the labels of the version it pinned. It takes the
  pin only where one pin of the arena is left that no such build holds. There is one exception to the held pin (`copyMove`): a build lets go exactly
  when its ask was refused for room, its own arena owes maintenance before any other work of the slot, and the store version it pinned is older than
  the committed one, for its pin could then hold up the maintenance, and the maintenance the work that holds the room. It gives up the pin, what it
  copied, its ask and the hand in one transaction, and its request is an ordinary read waiting to start from the beginning, in its turn in the line of
  reads, whether the maintenance has published, is pending or is held up by a pause. The copy carries the version and labels of its last start. A
  build pinned at the committed version holds no page back, so it waits for room with its pin.
* **Its charge** is the recipe form's with the chunks: the reservation (`generatedRegionSnapshotReservation`) is a 144-byte record, for each region
  the 66,832 bytes above (107,792 in an arena that may hold exact corner contents, each of the 8,192 runs at eleven bytes), the largest packed chunk
  and the 80 bytes that hold one in the copy, and one region's build scratch. The footprint counts each chunk's accounted bytes and those 80. The
  generator's own value is the incarnation's, shared, and not counted. Under the default 16 MiB, beside one idle open arena, the largest copy admitted
  is 158 regions.
* **Failure.** A chunk the generator refuses, or a game function that throws for it, settles the copy `Failed (Generator (ChunkRefused …))` or `Failed
  (Generator (ChunkThrew …))`, and what the request owned returns: its slot, hold, reservation, pin, ask and analysed chunks. A cancellation is
  decided at once; a claimed call or analysis ends when its worker reports. A page that fails makes parts unavailable, as above, also where it fails
  the load of another request that was bringing the copy's chunk: the copy asks for the chunk again, in a load that reads no page, and its own reads
  decide what is unavailable. An evaluation that names a chunk its part did not ask for is a defect of the service: the copy settles `HostFailure` and
  the defect is recorded.

### Edited regions

`editedIn svc lease regions` (`editedWith` on the settlement seam) asks, for each of at most `specHoldRegions` whole regions (16 × 16 × 32), whether
an explicit edit has changed a cell of it since the arena opened, and answers an `EditedAnswer`: the arena incarnation, the content revision of the
one committed version it was read from (`editedContent`) and one yes or no for each region named, in the order named (`editedRegions`,
`regionEdited`). It does not decide support: whether ground stands, edited or not, is the game's rule.

* **What yes means.** A region answers yes once a removal, a narrowing, a placement or a replacement has changed a cell of it, and stays yes for the
  arena's session, also after every changed cell is restored to its source cell. Discovery, joins and splits of runs, a closure's re-stored runs,
  folds, spills and reclamation change no answer.
* **The mark.** The answer is the region's mark, a record of the links tree (see [the indexes](#the-indexes)) that an explicit edit writes once, in
  its own transaction, for the region of each cell it changes, and that nothing deletes. A sealing replacement prepares its marks in its private
  candidate, so its switch publishes them and writes no page; a build that is abandoned or overtaken publishes none. A reader pinned at a version
  reads that version's marks.
* **Residency is not asked.** The answer is one point lookup of the region's mark, the same for a region that is resident, was evicted or was never
  loaded. The read demands nothing of the model, loads no region, discovers nothing, changes no residency, recency or revision, and reads no run.
* **Admission** is the regional snapshot's, for its set: `RefusedInvalid` for the same sets, and the usual authority and closure refusals. It takes a
  command slot and the request's record, charged 128 bytes and 128 for each region it names (256 bytes and 128 for each region when its host prepares
  its settlement, `endpointPrepare`), until the answer is taken, or, once cancelled, until its read has drained; no hold, reservation or retained-bank
  charge for copied content. It adds no limit of its own.
* **The read** is a pinned read on one reader pin: for each region in turn one lookup of its mark (`startEditedBuild`), down one path of the links
  tree. Its work follows the regions named, never the edits the arena holds elsewhere. A quantum ends at a wait and at the end of a region; a page
  that has not arrived keeps the request pending, and temporary pressure keeps the read to start again once it has changed.
* **Failure.** A page that fails or reads back invalid fails the request with the storage failure and pauses the arena for its cause. **It is never
  answered no.**
* **Settlement.** The answer is labelled with the version it read and is never recomputed; a version committed during the read is wholly excluded, and
  staleness is the consumer's to judge. The request's record keeps one form of the delivery until its host takes it, the answer or the settlement
  prepared outside every transaction before the host is told it is ready, never both. The region count the record is charged for is the read's own, so
  no transaction walks the answer. The request is removed with its result, like any read's. A preparing host's value keeps alive the boxed answer the
  engine handed it, which the further 128 bytes cover; the host's callback and its own state are the host's.

## Closure and shutdown

Closure order: close admission first, withdraw demand, settle or cancel pending requests at bounded safe points, retire outstanding work, join the
owner, and release the stores only after the borrowers finish.

* **The parent session's admission dominates every gate.** It is read at admission, inside the commit arbitration and wherever the service settles a
  request with an outcome it decided: once it closes, no such outcome is delivered, the owner closes the service, and the close settles every accepted
  request with one terminal outcome.
* **Effect and record are not separated by an asynchronous exception.** The owner's loop runs masked; only its deliberate wait for work is
  interruptible. Each storage effect (a job submitted, cancelled or taken, a backing opened or closed) and its record in the owner's state are made
  with no interruptible point between them, so an owner that ends has recorded every job it started; while its slot's run holds a job in flight the
  slot and its credit stay reserved.
* **Generation workers** start after the owner, through the `Supervisor` in `Ports` with the owner's policy, and the service is constructed only once
  each has acknowledged; a worker that exits before then fails the construction, which closes the service and stops and joins the owner and the
  workers started. Each registers a guard in its scoped startup that runs on every exit: in one transaction it closes the service as `closeService`
  does and lets go of the call it had claimed. The closing transaction, whoever runs it, removes every unclaimed call and ends its jobs; a call is
  created or claimed only while the service admits, its parent session included. A claimed call runs to its end, never interrupted, and the jobs
  waiting for it keep their credits until its worker lets go, which ends them. A job ends in the model in the transaction that ends its call
  (acknowledged when cancelling; failed, with nothing stored, when a read the owner withdraws only at its safe point still keeps it running). The end
  of the scope waits for the workers with no deadline, as for the owner and borrowers, and not for a caller's sky-level call.
* **An attach through a creator lease** (`attachArenaFrom`, `attachArenaFromWith`) gives the requesting client its own lease on the arena incarnation
  the source names, with no name to resolve. The source must be a live owner lease of the same service, checked when the request is admitted and again
  where the lease is issued. The new lease is never an owner lease, whichever client asks: releasing it never closes the arena, and growth and retry
  through it are refused. It counts against the lease bank as any attach does, and a declined or cancelled request leaves no reservation and no lease.
  `creatorLeaseSTM` answers whether a lease is now a live creator lease.
* **Releasing a lease** cancels the requests made through it. Releasing the creator's final owner lease, or ending the creator, closes the arena even
  if attached leases remain: other clients' requests settle `arena_closed` and their leases answer `arena_closed` until released. Replacement is close
  plus a fresh incarnation.
* **The scope.** `withTerrainService` builds the service in a `withResource` scope whose release is non-blocking bookkeeping (close admission, settle
  what is pending). The drain is in the protected boundary around the body, outside that release: it waits for **both** proofs, the owner worker's own
  terminal acknowledgement (`OwnerControl`'s `awaitOwnerEnd`, so nothing of the owner, its logging included, still runs) and no outstanding borrower,
  with no deadline, detach or timeout. The owner's start, the body and the drain are one masked region (the start's own wait is interruptible, and the
  foundation's start itself drains a worker it could not acknowledge), so there is no window between a started owner and the drain that joins it. Any
  exception delivered while the drain waits is remembered with its context, not obeyed, and delivered after the drain; the body's own failure, with
  its context, is the one that propagates. The owner's cleanup is installed before its first fallible step and, whatever ended the owner, retires
  every in-flight account at its terminal safe point: each cancelling load is acknowledged and each committed victim's release is finished, so no
  reservation outlives it (a hold still outstanding keeps only its own arena retiring until released).
* **Reporting is per defect**: a defect the owner is about to throw is marked reported, and every other unreported one is attached to it. A defect
  recorded where nothing could throw (a host settlement callback that failed inside a closing transaction) never hides: every settlement is still
  attempted, and then it reaches supervision as the owner's failure when it would have returned, or attached to its failure as cleanup evidence
  (`composeCleanup`) when it had already failed.
* **Diagnostics never decide.** A defect is thrown with a failing logger's failure attached as cleanup evidence, never replaced by it; a logger that
  fails on a routine record is itself recorded as a defect and the work goes on.
* **Nothing ready is starved by work that cannot progress.** The chooser offers a piece of work only when its step would change something: a commit's
  arbitration and the chooser ask one question (`commitWaits`), so an older open whose host is not eligible holds a younger one back without either
  being chosen in vain. An arena whose removal needs maintenance first (its loose list or its retirement backlog past its bound) offers only its
  reclaim, ahead of every fairness choice, and its other removals and discovery wait until that reclaim publishes; a reclaim that finds nothing to do
  while so marked is a defect.
* **The fairness rule.** Staging, commits, retries, load dispatches, the backed steps (opens, pinned reads, the slot's transaction, grants and file
  closes) and the reveal chains' own steps (those that take no slot and start no read) take turns whenever two or more are ready: each ready kind gets
  one quantum in every six, whatever the others are being fed (`stateTurn` hands the next choice to the kind after the one that just ran), so a
  continuous stream of new, cancelled or replaced reads cannot starve an eligible commit or a queued load. A retry pass is run only when it can matter
  (a registered view has pending demand, or a request waits to be admitted again); a freed credit alone does not make one. Within commits, and for the
  slot, the per-arena admission order holds, and waiting pinned reads start first come, first served (see
  [ordering](#removal-the-commit-point-and-ordering)); ready pinned reads are stepped in turn; the model's round-robin and aging choose among loads.
* **The retained-bank reservation.** Every request reserves its record in the retained bank when it is admitted (sizes under
  [ordering](#removal-the-commit-point-and-ordering)), because every request can come to hold a record the model does not charge (a result not yet
  taken, a wait to be admitted again). The reservation is kept through such a transition, so a wait never adds to a full bank; only a settled read,
  whose record the model still charges, holds none.
* **Readmission.** When a commit supersedes a pending request's revision it is admitted to the model again. Temporary pressure keeps the request
  waiting, charged (a command slot and a retained record) until it is readmitted or ends; a permanent refusal (its demand left the configured extent,
  its arena ended) ends it at once with a typed failure (`Superseded`, or `ArenaClosed`). Nothing waits on a refusal that will not clear.
* **R1: credits are released only at the owner's safe point.** A request's model record owns its command slot, staging and growth credits, and the
  arena's retirement gives back everything its requests hold. They are released through one function, `withdrawRecord` (`retireArenaRecord` for an
  arena), and a release never touches credits that running work still uses. The owner runs a preparation (`running`, which records `stateRunning`)
  with the request's captured values; while it runs, a cancellation, lease release, client end or closure ends the request for its holder at once, but
  the request becomes a **ghost**: the table forgets it, the model keeps its record, and the service keeps its reserved record, so no admission can
  spend them. The safe point (`safePointSTM`, run when the preparation ends, however it ends, and again by the owner's terminal step) is the only
  other code that issues those events: it withdraws the ghosts, then retires the arenas whose retirement waited. Releases that cannot overlap a
  preparation (victims, job acknowledgements, holds, camera demand) run on the owner thread or touch no request's credits.
* **R2: a capacity refusal is never terminal.** A `Busy` refusal leaves the item pending, reconsidered whenever capacity is returned: admission
  returns it to the caller and creates nothing; a read superseded by a commit and refused on readmission, and a camera demand the model cannot yet
  admit, are reconsidered by the retry pass; a grant that does not fit waits for the cache reads in flight hold. Only refusals that can never clear
  (the arena is gone, the demand left the extent) end an item.
* **Every release path** steps the model through one function that says which events may have returned credits (`freesCapacity`); what waits for
  capacity is retried after each, so a release can never be a missed wake-up.
* **The owner returns** only when the service is closed, no borrower is outstanding, nothing is left to settle and it has been asked to stop
  (`OwnerControl`, returned by the `Supervisor`): a supervised service that returned on its own would be an unexpected exit, so a parent session that
  closes first leaves the owner waiting for the stop request.
* A settlement callback that fails during closure is recorded as a defect and does not stop the remaining requests from being settled.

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
| A replacement in a recipe arena that adds solid where it could sever a way through | Not a failure: it [seals](#conditional-replacement) |
| A removal, narrowing or replacement whose published change would not fit what is left of a discovery limit (pending obligations, retained bytes) | `AtCapacity` (settled) naming the resource: nothing changed, its credits and receipt reservation released, no pause. The service never retries it; the caller may submit the edit again. It counts as an explicit grant of the writer. Internal work that does not fit stays pending until the committed version moves |
| Column range over 8,192 levels (refused in constant time, before any region is enumerated), a name that is empty or over 256 characters, a borrow naming more regions than a hold may, coordinates outside the extent | `RefusedInvalid` before admission |
| A regional snapshot or an edited-regions read naming no region, a region twice, a region of unsupported coordinates or more regions than a hold may | `RefusedInvalid` before admission |
| A page an edited-regions read needs fails or reads back invalid | The request fails with the storage failure and the arena pauses for the cause; never a region answered no |
| A page a regional snapshot's build needs fails or reads back invalid | The parts that needed it `PartUnavailable` (never air, fog or the source), the arena paused for the cause as for any read, the snapshot settled; other regions unaffected |
| Forged, foreign, released or wrong-service authority | `RefusedAuthority` before admission |
| Bank, slot, arena, lease or view cap | `RefusedBusy`, nothing created |
| An identity, or a content, knowledge or store revision, that would wrap | `RefusedExhausted` before admission; an edit admitted before that settles `Superseded`; internal work whose next commit would wrap stops |
| The arena's allowance cannot take the next transaction beside the protected reserve; a page write or read fails; a page reads back invalid | `storage_full` / `storage_io` / `storage_integrity`: the arena pauses for that cause, its uncommitted removals settle with it and new ones at once while it holds, its committed terrain stays readable, other arenas continue. Growth clears only `storage_full`; `retryArena` clears what it verified; no failed removal is ever repeated |
| An open on an unqualified filesystem; a reservation that fails; a source past a compile bound | `storage_unsupported` / `reservation_failed` / `source_complexity` (settled), nothing published, the name released |
| A smaller growth | `storage_size_not_increased`; an equal one succeeds unchanged |
| Over a function arena: a specification `withGenerated` refuses, or one that throws while the open makes it; a chunk `packChunk` refuses; a function that throws while a chunk is packed; a read's own column's sky level outside the stated levels or throwing | `Generator` (settled) with `SpecificationRefused`, `SpecificationThrew`, `ChunkRefused region failure`, `ChunkThrew region` or `ColumnSkyFailed column`. The model decides which requests of a failed job settle; every credit returns, nothing of the chunk is held, nothing reads as air, the arena is not paused, and a later job gets a new call. An asynchronous exception propagates in the thread it reached instead. The exception's text goes to the log |
| An open over a generator when the chunk figure is below `maxPackedChunkBytes`; a regional copy of a function arena under [limits that can never serve one](#a-copy-of-a-function-arena) | `RefusedInvalid` before admission, nothing created |
| Preparation failure (unexpected) | `HostFailure` (settled); the previous state is kept |
| Accounting defect after valid admission | `HostFailure`, a recorded `AccountingDefect`, and the owner ends |
| Provider defect: a settlement, readiness or eligibility callback that throws | A recorded `ProviderDefect`, nothing committed or staged, every request settled once, and the owner ends |

An accounting defect or a provider defect ends the owner, which surfaces through supervision; it is never reported as busy and never as air.
Diagnostics carry bounded arena, request and revision context, never a per-cell stream.

## Bounds

The banks are those of the residency model (`defaultLimits`: 256 MiB resident, 128 MiB CPU staging, 128 load jobs, 256 queued commands; its edit bank
charges only a pending removal's record). The service adds four arenas, 64 arena leases, eight views and a snapshot backing bank carved from the
staging bank (see [Snapshots](#snapshots)), and uses the source (256 KiB, 8,192 authored runs) and query (1,024 runs, 8,192 levels) limits of
`hetoimasia-terrain`. All are configurable through `Config` within the model's minimum-budget rule.

* **The store's edit bank** (48 MiB cache, 8 MiB staging, 8 MiB control) is validated at construction to hold the worst transaction beside every
  configured reader pin and one read's result page and transfer buffer, so some read is always funded, and its control account the store's minimum
  beside the storage service's own records at their most (every job record at its largest, one per backing up to the arena cap, every kept failure:
  `maxRecordControlBytes`) and the 557,056 bytes held for parsed B-tree nodes. Every call that parses them runs on the owner's thread, which holds
  that one reservation, so no reader's credit includes them.
* **A closed arena** does not count in the storage cap; its record is held only until its file is closed. A held close (a failed close where it is not
  established to release the descriptor) keeps its record to the service's end and is not bounded: if held closes take the room, the next transaction
  that can never be funded, or a submission refused with nothing in flight, is a recorded defect, never a wait.
* **The compile account** is every other arena's per-arena bound (16 MiB of connectivity plus 32 bytes per node: 18 MiB) plus one compilation's 48 MiB
  peak, 102 MiB for four arenas, and a configuration it cannot hold is refused. A source past the bound is `source_complexity`. The compile account
  and the source it compiles are **frozen legacy**: they gain no feature, are unsupported, and are kept so that existing content runs.
* **The chunk figure** (`limitChunkBytes`, `maxPackedChunkBytes` by default) is given to the model, so its minimum budgets include it. A configuration
  whose staging after the retained allowance and the analysed chunks' reservations (two of `analysedChunkBytes` for the chains and 16 MiB for the
  request in hand, when the chunk figure is not zero) is below that minimum fails construction. A chunk figure of zero serves recipe arenas and
  refuses an open over a generator.

### Every limit counts every state that holds the resource

A limit is checked against what is held, in every state, until the release has actually completed. Each service-wide limit is computed by one
function, and `inspectLimits` (the `LimitRow` list) sets each count beside an independent enumeration of the entities holding the resource;
`inspectInvariants` requires the two to agree and the count never to exceed the limit.

| Limit | States counted | Function |
| --- | --- | --- |
| Arenas (four) | live arenas; pending opens (admitted, not settled); **retiring** arenas (closed, an outstanding snapshot or an unfinished release keeps them in the model) until the model reports their retirement complete | `arenaUse` |
| Arena leases (64) | every lease record, live or revoked, until it is released; pending opens and attaches | `leasesInUse` |
| Views (eight) | open views, until closed or their client ends | `Map.size stateViews` |
| Clients (256) | registered clients, until `endClient` | `Map.size stateClients` |
| Command slots | the model's accepted commands; untaken results; pending opens and attaches; pending regional snapshots; reads and removals waiting to be admitted again; every ghost | `slotsHeldHere` with the model |
| Retained bank | outstanding snapshots' backing; regional snapshots' reservations, then footprints, to their release; one result record per request, from admission to take, including ghosts; each receipt table, from the admission of its arena's open to the arena's closure | `retainedBankUse` |
| Resident, edit and staging banks, holds, jobs | the residency model's own accounting, whose records (live or retiring arenas, ghosts, running preparations) stay charged until released at the owner's safe point | the model's `chargeCheck` and invariants |

Identities (clients, leases, requests, the admission sequence, arenas, views, holds) and content revisions are checked 64-bit counters; the residency
generation saturates. The last value is never issued, and an admission that would need it is refused before any work (`RefusedExhausted`); a
replacement whose final cells are all its observed ones needs no further content revision.

## Invariants, traced from admission to release

`inspectInvariants` checks the structural rules: the model's own invariants and charge rules, the two-way agreement between the request table and the
model's records, lease and name consistency, no arena both live and retiring, the borrower count against the model's holds, every tracked view
demand's failed regions and arena against the model's view (a demand whose arena has closed, or whose view the model no longer holds, keeps nothing),
and every service-wide limit's count against the entities that hold it.

| Item | Admitted by | Held in | Released by |
| --- | --- | --- | --- |
| Reservation (command slot, record, interest, staging and growth credits) | `SubmitQuery` / `SubmitRemoval` / `SubmitReplacement` in the admission transaction | The model's request record | `Withdraw` on settlement, cancellation, closure or a read being taken; `RemovalCommitted` or `ReplacementCommitted` at a commit |
| Transaction (the slot and its edit-bank credits; the store's claim) | The grant; the store's admission of its plan | `stateSlot`, the store's active transaction | The decision, or an abort once its job has returned |
| Pinned read (a pin and its credit) | A gather's start | `stateGathers`, the store's pin | The transaction that removes the gather, once its read has returned |
| Pending open (arena slot, lease slot, name claim) | `admit` | The request table and the name map | Commit (becomes an arena, a lease and a live name) or termination (cancel, client end, closure, session end) |
| Arena and lease | The open commit | `stateArenas`, `stateLeases`, the client record | `releaseLease`, `endClient`, `closeArena`, `closeService` |
| Queued command | `admit` | `stateRequests` (Waiting, then Staged) | Settled by commit or termination in one transaction; a read stays Done until taken |
| Staged edit | The owner's staging transaction | The request's `Staged` phase, tagged with incarnation and revision | Commit, or recomputed when superseded, or terminated by cancellation or closure |
| Load job | `Dispatch` | The model's job record and slot | `JobCompleted` (published or discarded), `JobFailed`, or `JobAcknowledged` after its interests are gone |
| Victim | An admission's eviction set | The victim queue and the model | The owner discards the detail, then `VictimReleased` |
| Snapshot hold | `AcquireHold` | The model's hold, the borrower count and the snapshot backing ledger | `ReleaseHold` on every exit of `withSnapshot`; closure waits for zero |
| Regional borrow (copied hold, reservation then footprint, borrower) | `SubRegions` in the admission transaction | The model's copied hold, `stateRegional`, the borrower count | `releaseRegionalSTM`, by the owner of the moment (see [Regional snapshots](#regional-snapshots)); closure waits for zero |
| Tracked view demand (identity and failures) | `setViewDemandTracked` storing a description | The view's registration (`viewTracked`) | The next successful replacement through either setter, `clearViewDemand`, `closeView`, `endClient`, `closeArena`, `closeService`, each in its own transaction |
| Defect | Detection | The bounded defect record | Never; read by inspection |

## Tests

`hetoimasia-terrain-runtime:terrain-runtime-tests` is the non-optional CPU group `test.terrain-runtime`:

```sh
cabal test --project-file cabal.project.cpu hetoimasia-terrain-runtime:terrain-runtime-tests --test-show-details=direct
```

* The store's long families run at bounded representatives, the pure ones in parallel, and a large fixture is built by the first example that reads
  it. The rule, the time budget and the optional full-depth probe (`hetoimasia-terrain-runtime:terrain-runtime-full-depth-tests`, group
  `test.terrain-runtime-full-depth`) are in [the classification policy](../../docs/test_classification.md#the-suites-budget-and-its-parallel-group).
* The suite is built `-threaded`. A new example joins the parallel group (`Test.TerrainRuntime.Parallel`) only if it touches no file, thread, clock,
  runtime statistic or shared mutable state. Every other example runs on one capability, in place; those whose guarantee depends on concurrency run
  once more, last, on two (`Test.TerrainRuntime.Concurrent` declares which, with the reasons; [the
  pass](../../docs/test_classification.md#the-multi-capability-pass)). An example that checks a settled value, a refusal or a delivered footprint is
  not run again.
* **No example stands on a recipe**: every ground of the suite is stated by a function, and one example opens a recipe arena only to have it refuse
  three cells. What only the frozen recipe has (a sealing replacement, a closure's build, the compile's bound and account, the validation of a recipe
  at an open) has no example.
* A **gate** is an `MVar` the owner blocks on at a named point (`Probe`), so an example decides which side of a race wins by what it does; no example
  sleeps. Every thread an example starts is owned through `Test.Support.Owned`, and every wait is bounded (`Test.Support.Bounded`). Expected cell
  values come from an independent model that shares no code with the library.
* The accounting rule the suite holds the model to: **nothing is ever under-charged**. The model must charge at least what the service holds, for
  every bank, slot and arena in every state, and exactly only where an exact charge is stated (a request's record, a removal's reservations, the slots
  and holds). `Test.TerrainRuntime.Usage` states what each bank and slot must hold from the service's own data (`inspectCensusSTM`: resident detail,
  requests and ghosts, outstanding snapshots and the running-work record), never from the accounting model's fields. The amounts it holds a running
  job, a preparation, a borrow and a view to are worked out from the coverage and the data layer's own sizes; `Test.TerrainRuntime.Oracle` pins the
  literal amounts and the controls that must fail.
* Every inspection type (`Census`, `ArenaCensus`, `RequestCensus`, `RunningWork`, `JobWork`, `PreparationWork`) is abstract with read-only accessors
  that are functions, never field labels, and carries no authority, handle or snapshot. Reading one takes no hold, interest or reservation and changes
  no residency, recency or scheduling. `Test.TerrainRuntime.Opacity` holds external clients to the abstractions: an attempt to name or forge an
  authority, snapshot, service or inspection value, to rewrite one with record-update syntax or to import a private module must be refused for the
  specific diagnostic that names the cause.

## The temporary store (TRA-20)

The store is the **pure model** of the arena's disk backing: the private page format, the copy-on-write indexes over it, the allocator and retirement
work, staged transaction planning, pinned readers, reclamation, the allowance and its growth, and the edit bank's storage-aware admission. It performs
**no file I/O, starts no thread, runs no STM and reads no clock**. The service drives it (one owner thread, the storage backend's workers).

| Surface | What it is |
| --- | --- |
| `Hetoimasia.Terrain.Runtime.Store` | the narrow public interface: configuration, windows, `Store`, planning, the transaction, readers, growth, feasibility |
| `Hetoimasia.Terrain.Runtime.Store.Admission` | the edit bank's division and its all-or-nothing, backed-only-eviction credits; every cache entry is charged at least a page (`minCacheEntryBytes`) and every grant at least 128 bytes in each account it draws on (`minGrantBytes`) |
| private library `store` (`store/`) | the codec, trees, allocator, planner, state machine and the edit bank's admission (`Store.Internal.Admission`); visible to no client |
| `Hetoimasia.Terrain.Runtime.Storage` | the storage backend's narrow public interface: the service, opaque handles, jobs, outcomes and typed failures |
| private library `storage` (`storage/`) | the backend's native shim, file layer, volume qualification and service; visible to no client |

A client holds a `Store` value, plans through a `Window` (a bounded set of validated page buffers for one store and one version), writes the pages a
`Plan` names, and reports outcomes:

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

**The caller protocol is a requirement on every consumer.** The window is the only state the caller carries from one call to the next, so the retry
for a window that outgrew its bounds is the caller's, through the window:

* When a plan answers `Refused (Capacity (WindowExceeded _ _ | WindowBytesExceeded _ _ | ProbesExceeded _ _))`, the caller builds a fresh window for
  the same version, `reduceWork old fresh` (the work the plan may take on, `windowWork`, halves: the pages one maintenance transaction frees, the
  writes of one discovery batch), and plans again. **A caller that retries the same window or restarts at the full work gets the same answer for
  ever.**
* A planner never does less than its **atomic unit**, whatever the limit (`windowWorkAtLeast`): one page of maintenance (`maintenanceUnitPages`), and
  the three writes of one connection inspection (`discoveryUnitWrites`, the kernel's `worstEdgeWrites`). The unit's window fits inside an explicit
  edit's (`discoveryUnitWindowPages` within `removalWindowPages`), so from every starting limit from 1 to 64 the retry ends in at most six steps with
  the work done, and never in `Invalid`, `Integrity` or `Stale`.
* A standalone removal is one atomic edit and reads no work limit: a window it outgrows is a hard capacity result, bounded by `removalWindowPages`.
* Every other capacity result is handled inside the call (`TxnPagesExceeded`, `TxnRamExceeded`, `ListTooLarge`, `OverlayExceeded`,
  `BookkeepingExceeded`: discovery halves its writes and maintenance its chunk), or waits for a reader's release and maintenance (`DiskFull`,
  `RetirementBacklog`: the `BlockedByReader` result names the reader), or is the typed refusal of a store beyond its format (`TreeTooTall`).

**A function source's chunks.** `planChunk env store window region` plans what the kernel's `stageChunk` stages for the chunk: one candidate in one
transaction, the chunk's processed record and what goes with it (its want dropped, its obligation), at most three record writes. It changes no cell,
writes no region mark and keeps the content revision. A chunk with nothing to record (`ChunkUnchanged`: solid rock nobody asked for, or open air) is
`NoWork`. A chunk over a recipe environment is `Refused (Invalid ChunkOverRecipe)`. `planDiscovery` over a function source plans the kernel's batch,
its unit at most the same three writes; both stay inside the bounds of a unit of discovery (`discoveryUnitWindowPages`, `discoveryUnitPagesWritten`,
`minimumDiscoveryUnitRam`).

A plan that needs a chunk the environment does not supply, the chunk itself or a processed neighbour whose ground a comparison reads, answers
`ChunkNeeded region`: nothing is planned, and the store and the window are unchanged. Planned again with the chunk supplied, the plan gives what it
gives from the start. The protocol driver stops with it (`Stuck (ChunkUnsupplied region)`): the slot's transaction ends a reveal chain's plan with
`NeedsChunk region`, and the chain plans again with the chunk; the build of [three cells of function ground](#three-cells-the-chunks-it-needs) is the
second caller that may end with it. For any other planner it is a defect. The queries (`queryChunk`, `queryWanted`, `queryCell`, ...) read the records
through the window's provider: exact lookup and next-after-key answer as the model does, across the boundaries between kinds.

**The loose list has a caller rule too.** A page a plan replaces in the allocator or retirement trees returns to the root set's loose list, capped at
`looseCap` (1,024). A list above its soft cap (`looseSoftCap`, 512) makes the next maintenance transaction a *spill*, which only inserts up to
`maxSpillPages` (8) loose pages into the allocator tree (each proven unreachable and unowned), strictly lowers the list, and runs even when no
retirement entry is left to reclaim (`NoWork` is answered only once the list is at the soft cap) and while a reader holds the oldest entry. A
transaction of one page that frees pages adds at most `looseGrowthUnit` to a list at the soft cap or below, and an ordinary plan adds none while the
list holds what the plan claims, so neither reaches the cap on a valid store. The whole list is validated at every plan and every maintenance
transaction before any piece is used: every page inside the used space and none listed twice. A plan that nevertheless answers `Capacity
(LooseExceeded _ _)` is shrunk like any other batch, and at the smallest unit the caller runs maintenance and plans again; maintenance is never
refused for it.

**Every consumer of the planner must also handle `Checkpoint`.** A plan about to overwrite or free a page first proves that nobody but the allocator
owns it ([ownership](#ownership-what-no-persisted-record-is-trusted-for)); a plan that frees pages also verifies the last 64 pages its entry consumed
are gone from the index.

* A plan whose window would outgrow its bound while proving answers `Checkpoint facts`: build a fresh window of the same version with
  `windowCheckpoint facts old` (it drops the pages and probes, keeps the facts, the work limit and the trust) and plan again; the plan does not repeat
  a proof it carries a fact for.
* The `Facts` are opaque and carry the state they were proven against (the store, the version, the committed roots and the pinned roots with their
  versions): a window trusts them only for exactly that state, so a reader acquired in between or a commit costs a proof again and never skips one it
  should have made.
* A checkpoint always carries a new fact (a window that cannot hold the plan's edit and ONE step is the typed `WindowExceeded`), so a transaction
  takes at most `maxCheckpoints`.
* A lookup of an edit that concludes an absence, a floor or a ceiling reads the chains of the two neighbouring subtrees and memoises each (at most
  `maxMemoBytes` held), so a checkpoint carries the memo instead of the pages.
* What a plan holds of facts is ONE ledger, the window's and its own, each counted once (`factBytesOf`): every way a plan ends is charged from it, and
  the memo budget is checked where a memo is recorded, as the shrinkable `TxnRamExceeded`. A checkpoint hands on the memos the plan made or used and
  releases the rest, and a smaller reclamation chunk starts without the larger one's memos.
* What a window holds at once is the edit and one step: `workOneWindowPages` for a unit of one page and `removalWindowPages` for a standalone removal.
  Both rest on `maxLevel` and `maxReaders` alone and stay under `maxWindowBytes / windowPageBytes` (382 pages) for every height 1 to 8 and every
  number of pinned readers, given two checks the store makes: a non-root page below a quarter of a payload is refused when a plan descends to it
  (`UnderFull`), and a root set retiring more than `maxRetiredPages` pages is refused at every plan.

**The read phase of an edit and of a discovery step is a checkpoint phase too.** The records a plan has read are facts it carries through
`Checkpoint`, as it carries its proofs: the provider answers from them first. Until then every page of every read stays in the window. A read phase
ends in a `Checkpoint` of everything read so far when it needs a page the window cannot take (every promised bound holds one whole read, at most `2 *
height` pages), and once more when it ends holding more than `readResiduePages` read pages, so that the edit starts from an empty window; a checkpoint
with no new fact is the typed window result. So the read phase holds at most the bound it runs under, and the edit phase the edit's formula plus
`readResiduePages`, which is what the worst explicit edit leaves of the byte limit beside its `removalWorstProbes` probes. The facts are for the
retries of ONE plan, and a window of another version drops them. They are held packed and charged in the plan as a retained continuation (what is held
plus 128 bytes an entry, at most 304 a fact, 60,496 for an edit's 199 reads and 40,128 for a discovery unit's 132, under `maxReadFactBytes`; past it
the shrinkable `TxnRamExceeded`).

| Plan | Reads at most | Writes at most |
| --- | --- | --- |
| Removal | `worstEditReads` (197) and its region's mark | 7 and the count of its region |
| Narrowing | `worstNarrowReads` (198) and its region's mark | 8 and one |
| Replacement of one or two cells | `worstPlaceReads` (196) and two marks | 8 and the counts of its two regions |
| Any explicit edit | `maxEditReads` (199) | `maxEditWrites` (10), `minimumRemovalPages` (240) pages |
| One discovery inspection | `worstEdgeReads` (132) | 3, `discoveryUnitPagesWritten` (121) pages |

The read-only queries (`queryCell`, `queryObligation`, ...) are not plans and make no at-once claim: the kernel bounds each by its own read limits,
and the window a query reads through is the caller's.

### The page format

A page is exactly **4,096 bytes** and immutable once written. Header fields are little-endian; keys inside entries are order-preserving big-endian (a
signed number has its sign bit flipped) so that the byte order of a key is its logical order.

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

Leaf entries are `keyLen(1) valueLen(1) key value` (key 8 to 64 bytes, value at most 72, `maxValueBytes`; 15 bytes an entry at least and 138 at most,
`maxEntryBytes`, so a leaf's 4,052-byte payload holds 29 entries of the largest size). Internal entries are `keyLen(1) key childPage(8) childCrc(4)`
(at most 77 bytes, so at most 52 children a page; a 24-byte key leaves room for 109), the key being the least key the child may hold; the size of an
internal entry is defined once, `innerKeyBytes` in `Page.hs`, and every sizing decision uses it. A list is the eight-byte version of the retirement
entry that names it, then a strictly increasing run of eight-byte page numbers (at most 505). The records of each tree:

| Tree | Key | Value |
| --- | --- | --- |
| runs | column x(8) y(8), lower level(8): 24 | upper level(8), a tag naming what the run does to its levels, the tag's payload and, when the levels keep a void the key does not imply, that void's node key; at most 69 bytes. Tag `0` air (9 bytes), `1` and a mask(1), 1 to 15 (10), `2` and the palette's packed cell(3): one exact solid, `3` nothing, the run only names the void, `4` and four corner lanes(8): exact corner contents, below, in a store that takes them |
| links | `0` tile(24) and three optional parameters `present(1) coord(8)` (52), `1` column(16) level(8) (25) for an air run's void, `2` column(16) level(8) (25) for a narrowed cell's void, `3` revision(8) tile(24) for a void born by a replacement, or `4` revision(8) tile(24) known(1) for a class a closure made, or `5` region(24) level(1) y(1) x(1) for a pocket of a function source's chunk, named by its region and its first cell; `6` region(24) for a chunk recorded as processed, `7` region(24) for a chunk wanted; every key padded with zeros to 52 | a node: `0` size(8) known(1), or `1` parent node key; over a function source, a root or child that names a next or carries an ask: `2` size(8) known(1) ask(1) next (11 to 44), or `3` parent ask(1) next (27 to 68); the names in these two forms are unpadded (25 bytes a run or cell node, 28 a pocket, 33 a born node), a next may be absent and an ask (1 up, 2 down) is carried only by a pocket; a link with no next and no ask is the plain `0` or `1`. A processed chunk: the faces its pockets open on(1), below 64; a wanted chunk: `0` |
| todo | sequence(8) | tile(24) done(1), `done` at most 6; 0 is an obligation a closure finished (25 bytes). A function source's: `1` region(24) faces(1) left(1) at(2), a chunk obligation, faces never 0 (29); an obligation holding owed members, its first unpadded: `2` tile(24) done(1) first, an edit's (51 to 59), `3` and the chunk obligation's 28 bytes then first (54 to 62), or `4` first, finished (26 to 34) |
| free | start page(8) | length(8), at least 1 |
| order | a boundary: kind and axis(1) coordinate(8) | the number of records that name it(8), at least 1 |
| order | `0x08` a group of area shapes(3) and five zeros, or `0x09` an area's place in the order by neighbourhood (61) | a count(8); the area's upper end(24) |
| order | `0x10` an area's lower end(24) | its upper end(24) and the class that fills it(33) |
| pending | a boundary, as above | the change(4) of its count that the order does not hold yet |
| work | a private record of a closure under construction, a page it made or a page it replaced (9 to 54) | the record's own bytes; four zeros for a page or a record's removal |
| work | the private work of [three cells of function ground](#private-work-for-three-cells-of-function-ground), in a store that takes exact corner contents: `11` part(8), one of 3; `12` tree(1) and the key of an output (10 to 54) | 64 bytes of its control record; an output's value after a `1`, four zeros for a removal, or `1` alone for a region's mark (1 to 70) |
| retire | `0x00` and the version that replaced the pages(8), or `0xFF` and a retired page number(8): both 9 bytes | list page(8) count(2) done(2), `done` below `count`; or the version of the entry that owns the page(8) |

**The key table** (the suite's `Keys` example prints it from the encoders). The kinds of a tree never share a first byte or a length, and a region's
mark is the last key of the links tree.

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

Over the full range of the 64-bit version and page number the retirement tree's two kinds are disjoint, and each is ordered by its number.

**What a decode checks, in order**, before anything uses the page:

1. the buffer length (short and oversized are refused before they are read), the checksum, magic, version, kind, tree, arena, source and the page's
   own number (a page read from the wrong place is refused), the reserved bytes;
2. the level against the kind (an internal page claims 1 to 7, so a malformed or cyclic structure cannot loop), the count and payload end against the
   bytes available, every entry's lengths against the bounds before it is sliced, that the entries end exactly at the stated end and the padding is
   zero, strictly increasing keys, every child or list reference inside the page space and never the page itself;
3. **an internal page's separators as keys of the tree it indexes** (a separator no decoder accepts would make a descent skip records that exist and
   answer that they are absent);
4. the structure of each leaf entry, a well-formed key and value of the tree's own category: coordinates in range, `lo < hi` inside the level limits
   (a link's run-node level too, in a key and in a parent value), a class size of at least 1, runs of one column disjoint and, when they touch, of
   different values, the cell they make and the void they name together, and free extents already coalesced.

Malformed values are: a zero, larger or unknown mask or tag; an exact cell that is not a canonical solid of a material the arena's palette assigns;
exact corner contents the store does not take or that break their rules below; and a node key that does not decode. A run that names a node covers one
level unless it is air, and a run that only names a node names one. Touching runs of one value that name no void, or touching air runs that name one
void, are uncoalesced and refused.

A **valid checksum never rescues a malformed page**. A refusal is an explicit `PageError`; it is never an empty index, absent history, air or the
pristine source.

A page is checked alone; the records a read returns are checked as well against the header of the version it reads and beside their neighbours. A run
that is an exact cell, only names a void or names a node, and a void born by a replacement, exist only once the header records a replacement, and a
void is born no later than that version's content revision. The boundary between the leaf a run lies in and the leaf before it is read with it, and
the run after the one a read returns, which may start the following leaf, is checked with it too, without loading another page. Runs of one column
that overlap, or touch inside a region as one run left unjoined (two air runs that name one void, or, in a history before any replacement, any two air
runs), are an integrity result at that read (`ReadCorrupt`), never a cell or the source.

Page numbers convert to file offsets only through `pageFileOffset` and `rangeFileEnd`, which check the page space, the allowance and the native signed
offset limit with no wrapping. This is an internal session format: not a game-save schema, not `Show`/`Read`, never read by another run.

### The indexes

The pages hold every record kind an edit or a closure stages: an air run (`RecRun`), a run limited to a corner mask (`RecMaskRun`) and any other run
(`RecRunWith`: one exact solid cell, exact corner contents where the store takes them, or only the void its levels keep, with the node of the void
when the key does not imply it), and the voids of air runs, of narrowed cells (`CellNode`), of source components and of voids born by a replacement
(`BornNode`, named by the content revision of the edit that opened it and its cell).

* **The palette** gives an exact cell its index: it is part of the store's identity, interned from the immutable source when the arena opens and never
  changed, so a decoder checks every index against it.
* **What is refused before anything is encoded**, as `UnsupportedRecordKind`, with nothing written: a candidate that holds an exact cell of a material
  the palette does not assign, or air as an exact cell; and any record the reader would refuse in the version the delta leads to (`recordAllowed`: a
  void born after that version's content revision, a replacement-only run before the history records a replacement, a rebuilt node, an area, a name a
  closure gave or a finished obligation in a history that holds no [closure](../terrain/README.md#closures)). A value that reached the codec anyway
  encodes as a reserved value that reads back as malformed, never as another record. A deletion leaves nothing to hold. No explicit edit writes an
  area, a name a closure gave or a finished obligation.
* A mask is resolved against the source material of the level it is asked at, so a run of one mask can cover levels of different materials. Adjacent
  runs of different values are legal and a level can be a run of its own; touching runs with the same cell and the same void never exist, and a run
  may cross the boundaries of regions. A floor lookup answers the run with its value.

**Exact corner contents.** A cell whose corners differ in material or fill, or are partial, is held as a run of tag `4`: after the upper end, one
big-endian 64-bit word of four 16-bit lanes, north-west in the least significant, then north-east, south-east and south-west, then the void it names,
if any. A lane is zero for a corner that is not raised; for a raised one its low 12 bits are the material's index (1 to 4,095) and its high 4 the fill
(0 full, 1 to 15 partial). The widest is 69 bytes, so with its 24-byte key and the two lengths 95, and 42 fit in a leaf. A fill with no index, an
index the palette does not assign, a word that raises no corner and a cell of one material full at each corner it raises (which is tag `2`, so a cell
has one form) are malformed. Runs that differ in one fill alone are different runs, and touching runs of equal contents that name no void are one run
left unjoined. No history only a recipe has holds one (`recordAllowed`): not one with a closure, nor under a compiled component's or a closure's void.

Whether a store takes them is its owner's to say, in the store's identity (`siExactCorners`), and nothing derives it: not the palette, not what a
history lacks. The codec takes the cells it may read and write from that identity (`storeCells`), for a write, a page, a restored window, a
checkpoint's packed answers and a pinned reader alike, so in a store that refuses them a write is refused as `UnsupportedRecordKind` and the same
bytes are a malformed value. **It is for a function source's store only.** A closure's private records, and what it publishes, go by the refusing form
whatever the store takes (`ordinaryCells`): a control record or an output that holds such contents is refused as `UnsupportedRecordKind` before it is
planned (`storableWork`), and its bytes are never read as a deletion. Every read of the live side (a gather, a load, a query, a regional build)
[carries them](#exact-corner-contents-in-a-function-arena).

**A function source's records**: a chunk recorded as processed (`RecProcessed`), a chunk wanted (`RecWanted`), a processed chunk's obligation
(`RecChunkTodo`), a link that names the next member of its class's ring or carries an ask (`RecLink`), and an obligation that holds a list of members
owed a visit (`RecOwed`). The processed and wanted chunks are keys of the links tree after every node's and before a region's mark, so the
next-after-key lookup crosses from one kind to the next as the model's key order does. The decoder refuses as malformed an unknown tag, a name of the
wrong kind, a pocket name the kernel refuses, leftover bytes, a new-form link with no next and no ask, an ask on a key that is not a pocket, and a
name of open sky.

**A region's mark** says that an explicit edit has changed a cell of the region (16 × 16 columns × 32 levels, by floor division). It is one record of
the links tree: the key is the tag `0xFF`, the region's three biased 64-bit coordinates and zeros to 52 bytes, and the value is empty. It is not a
`RecordKey`: it is the store's own, never returned by a traversal and never part of a candidate's logical byte total; ranged reads and a closure's
reads of the links tree stop before it. A region's coordinates must name supported tiles, and a value or a key of another shape is a malformed page.
An explicit edit's transaction reads the mark of the region of each cell its candidate changes and writes it when it is absent; a sealing replacement
writes its marks into its private candidate at its first step. No other transaction writes or deletes one.

**`planReplacement`** plans the replacement of one or two observed cells (`maxPlannedCells`; more is `PlacedInvalid`, over a function source too) by
their exact final cells as one candidate, in one transaction, so one committed version carries the pair and no pinned reader sees half of it. It
resolves both entries against one committed version, decides the local detour test and answers `PlacedMaySeal` for a matched request that adds solid
and fails it: nothing was planned, no page was claimed, and the answer is distinct from `NoWork` (a request that changes no cell), from `PlacedStale`
and `PlacedInvalid`, and from every capacity, window, page and integrity result of the ordinary plans, which it shares. The certificate's buffers,
3,968 bytes (`certificateScratchBytes`), are a term of the scratch of every plan's charge.

**`planNarrowing`** plans one corner-mask narrowing with its obligation as one candidate: the run holding the cell is split, or the cell joins the
neighbour that carries its payload (across a leaf boundary too), and the void the cell held is joined to the new one. A pair that is not a narrowing
is `NoWork`.

Every explicit edit fits, for every tree height 1 to 8 and every number of pinned readers: 240 pages written of 256, and a window need of 1,635,136
bytes within the 1,638,400 the window may hold.

**The trees.** Eight B+trees share one generic implementation over the page window: the three record categories (`KeyRun`, `KeyLink`, `KeyTodo`), the
**free** tree of free page extents (coalesced), the **retire** tree of retirement work, the **order** and **pending** trees of [ordered
lookups](#ordered-lookups) and the **work** tree of a [closure under construction](#preparing-a-closure).

* A page a tree needs and does not have is the **pending** result (`Pending page`), never an empty answer; a page that contradicts its place (a wrong
  tree, a wrong level, a key outside its parent's separators) is an integrity failure.
* Updates copy the changed path into an overlay and never touch a committed page. A write that changes nothing (the same value, a deletion of an
  absent key) copies no page.
* A node that falls under a quarter of a payload after a deletion is repacked with a neighbour (both checked against their separators first; merged,
  or split evenly), so every non-root node is at least a quarter full; an insertion that overflows splits by bytes. The minimum fill is checked
  whenever a page is reached from its parent, decoded or still in the hot cache after it was read as a root.
* Insertion and deletion leave through ONE exit (`exitNode` for every node, `exitRoot` for the root): a node that fits is rewritten, an emptied one is
  dropped, a node that holds more than a payload is split into two halves (a deletion's too, when its repack installs a longer separator in the
  parent; trees of one key length, below, never meet that), a root that splits adds a level and a root left with one child gives it back (the collapse
  walks down one level at a time, checking each child's level and separator bounds, so a malformed or cyclic subtree is refused, never followed).
* A tree is at most **8 levels** (0 to 7); a plan that would need more is refused with a typed `TreeTooTall`, never truncated. Every allowance below
  36 GiB can never reach it. One update costs at most `2 * 8 + 1 = 17` new pages at that height.
* **The bounds of a window and of a plan** (`workOneWindowPages`, `removalWindowPages`, `maxRetireInternals`, `looseGrowthUnit`) **assume a deletion
  never splits a node.** That holds because every tree an explicit edit or a reclamation writes has ONE key length (the links tree's keys are padded
  to 52 bytes, the retirement tree's are all 9). `Rebalance` is a tripwire test per tree; **a key size that makes it false must re-derive the
  bounds.**

### Ordered lookups

`fetchArea`, `fetchNext` and `fetchBound` are answered from the pinned version's own trees: found, absent, or unavailable with the lookup that waits,
whose missing page `missingAt` and `readerMissing` name. One the window cannot supply is never absent. A read that fills its window, a plan's or a
reader's, keeps the answers it was given and drops the pages, so the window must hold one lookup and not all of them. A lookup of an area that fills
the window is the exception: what is kept is how far it got, and it goes on from there.

| Lookup | Answered from |
| --- | --- |
| `fetchArea tile` | the order tree: areas are indexed by neighbourhood, so a lookup meets the area shapes near its tile |
| `fetchNext after` | the record trees, which hold the record kinds in the order of their keys |
| `fetchBound` | the order tree's count of the records that name each boundary, with the changes the pending tree holds |

Only the frozen recipe's grid searches the boundary counts (a closure, and the boundary of a known component). The counts and their checks stay until
the recipe's code is removed; whether they go is decided then.

An edit changes the boundaries its records name. The changes are held in the pending tree, one leaf of at most 270 (`maxPendingEntries`), so an edit
writes one page for them; the leaf is under the versioned root and a reader pins it with the rest, so every version answers exactly.

| Bound, from one record write changing at most 14 boundaries | Changes |
| --- | --- |
| The largest edit, `maxEditWrites` writes | 140 |
| Held when an edit is admitted (`pendingSoftCap`) | 130 |
| Folded by one maintenance transaction | at least 8 |

After each commit the arena's owner runs maintenance until no more than `pendingSoftCap` are held (`upkeepOwed`), at most 18 transactions, before it
plans another edit, so an edit commits in one transaction and is never refused for them. A fold the retirement backlog has no room for waits for a
reclamation, as an edit does. A batch larger than an edit folds what is held itself. `UpkeepExceeded` is the answer to a caller that plans an edit
without the room.

### Preparing a closure

`planClosure` answers as `planReplacement` does, except that a request which may seal begins a build. `planBuildStep` plans the build's next step from
the committed roots and the build's own records alone: the caller keeps nothing between steps, and a build whose builder was dropped goes on from its
last committed step. Each step is an ordinary transaction under the ordinary limits. The last one switches the committed root to the complete
candidate, and writes no page. A complete closure's runs are stored in two passes: the runs its output replaces are deleted, then the output is
written, so the pages of every step decode. Readers see the committed version until then and their pinned one after. The build's records are decoded
through `Hetoimasia.Terrain.Discovery.Stored` and served as a `WorkProvider`, under the trust rule of the terrain contract's "Missing data and
replay". The service prepares a [sealing replacement](#conditional-replacement) this way and no other.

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
| A step that stores a complete closure's output, or switches to it, with fewer reads allowed than `publicationReads` (66: its 64 outputs, the control record and the gains) | a capacity refusal with both figures before the step begins. No accepted limits allow fewer |
| Too little backing for a step of the smallest unit | `BuildExhausted`: the plan ends the build, the records and their obligations stand, and maintenance gives the build's pages back; if that plan does not fit its limits, its own refusal |
| Records read together that contradict each other, a header that miscounts its finished obligations, or a candidate's that miscounts its bytes | an `Integrity` refusal, before anything is staged |
| A build whose stored request is not the one it began with (the roots keep that one), or whose candidate does not hold the cells it asks for | an `Integrity` refusal at the switch: the committed version stands |
| A stored number outside the range its writer produces (`Internal.Ranges`, through which every stored number is read), a boundary count that would leave its range, or a run of exact air in any record (a request may ask for air) | an integrity failure: nothing is added, written or answered |

The records of a build are the owner's: no reader, lookup or replay reads them. A page the candidate made and a base page it replaced are each listed
in the work tree, which every proof that a page is free consults.

### Private work for three cells of function ground

The planner, the format and the bounds of a three-cell replacement over function ground (`FunctionBuild`, `FunctionWork`), internal to the store; the
service plans it for [a replacement of three cells](#three-cells-of-a-function-arena). Every other public planner takes two cells at most.

#### Three cells: planning a build

| Planner (`FunctionBuild`, `Model`) | Driver (`Internal.Protocol`) | What it plans |
| --- | --- | --- |
| `planFunction` | `functionPlanner` | the beginning: the request is staged over the committed records, and one that changes a cell begins a build |
| `planFunctionStep` | `functionBuildPlanner` | the next output, or, once all are taken, the comparison and the switch |
| `planFunctionRoom` | `functionRoomPlanner` | the maintenance a waiting request needs, down to 102 held boundary changes (`functionHeldCap`) |
| `planAbandon`, `planMaintenance` | `abandonPlanner`, `maintenancePlanner` | a closure's: the end without the candidate, and the pages given back |

The states are a [closure's](#preparing-a-closure) (`rPrivate`), with its exclusions: one build at a time, of either kind. The caller keeps nothing
between steps; a build whose caller was dropped goes on from its last committed step.

`planFunction` answers in this order, and an answer above hides every one below it:

1. a window of another store or version, or past its bounds: its refusal;
2. a request of another number of cells than three: `PlacedInvalid`;
3. a store that does not take exact corner contents: `UnsupportedRecordKind`;
4. what staging answers: `PlacedInvalid` for any other malformed request, `PlacedStale`, `NoWork` for a request that changes nothing, a page
   (`Pending`), a chunk (`ChunkNeeded`), or its refusal;
5. `BuildActive` while a build is live;
6. `MaintenanceDue` while an ended build's pages wait, or more than 102 boundary changes are held.

**Room to begin.** Other maintenance leaves up to 130 held changes, which an edit may add to and this work may not. Whoever holds a waiting request
plans `planFunctionRoom` until `functionReady`, and begins next, before any other edit. Each of its folds lowers what is held. A fold the retirement
backlog has no room for reclaims first, and answers `BlockedByReader` when a reader holds the oldest entry. While a build is live nothing folds.

**The comparison before the switch.** The candidate becomes the committed version only if all of these hold, and anything else is `RecordsContradict`:

* the stored work is the roots' request and the last step's control record (below), and is complete;
* the header the candidate is pinned to is the committed one but for the store revision, which steps and maintenance move;
* the work is all the request makes and no more: the request is staged again over the committed records and has to give the same outputs, the same
  change in retained bytes and the same change of knowledge (only this finds a run, an obligation or a mark left out of the work with its counts and
  checksums in order);
* every output is in the candidate byte for byte: a record, the absence of one it removes, a region's mark;
* each of the three cells, read from the candidate, is the cell the request asks for. A cell the request leaves to the ground is compared with the
  ground;
* the header is the one the outputs leave over the pinned base, and counts the obligations and bytes the candidate holds.

The switch publishes the record roots, the marks and the header in one transaction. The content revision advances once, and the knowledge revision
only if staging said so.

#### Three cells: the chunks it needs

Staging and the comparison read the ground of the request's own three tiles and no other. The steps between read none. **One planning call needs at
most three chunks**, one for the region of each tile. A call names one it lacks at a time (`ChunkNeeded region`; the driver stops with
`ChunkUnsupplied`), plans nothing, and leaves the last committed step as it is.

* **All together.** The caller keeps the regions named so far and gives the next call the chunks of all of them, in a fresh driver. **A caller that
  gave only the last one named could be asked for two in turn for ever.** The service gives every chunk its request asked for at once.
* **Borrowed for one call.** No plan, root or stored work keeps a chunk or anything read from one, so a caller may let them go between steps. An
  analysed chunk is held, and charged, by the service until the transaction it was given to has ended, and is released then, also when the build ends
  any other way. The packed chunks stay with the request.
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

**Overtaken: was the content changed?** `BuildEnded` alone does not say. `contentSince authority store` does: given the authority the beginning
published (`effAuthority`), it answers `ContentSame` when no cell has changed since, so that the same request may be begun again over the newer
records and keeps what discovery added, or `ContentChanged` when an edit was committed, *whichever cells it changed*. **The store compares the three
cells and not the content revision**, as it does for a pair, so a request begun again after `ContentChanged` whose own cells stand would be taken; to
refuse it is its caller's duty.

**`BuildExhausted` is a final answer to its request.** The caller does not begin the request again by itself: a full arena would begin and discard for
ever. A step that is refused for another limit than room (`Capacity`) has changed nothing, and its caller ends the build with `planAbandon`. A step
that would leave too few versions to end a build and clean up after it is refused (`RevisionArithmetic`), and the end itself is not.

#### Three cells: the stored work

**Format.** The work is in the work tree, under keys no closure's record has. Integers are big-endian, a coordinate with its sign bit flipped.

| Record | Key | Value |
| --- | --- | --- |
| control, in 3 parts of 64 bytes | `11` part(8) | the base's authority(32), the request(121), the cells it changes(1), its outputs(1), their CRC32C(4, little-endian), the change in retained bytes(8), whether knowledge changes(1), the stage(1) and the place in it(1); 22 zeros |
| output | `12` tree(1) and the record's own key | `1` and the record's value; four zeros: the record is removed; for a region's mark, `1` alone |

The request is a count, 3, and for each tile in tile order its coordinates(24), the observed cell(8) and the final one(8). A cell is four lanes, each
an index into the arena's palette and the fill less one, all zeros for air. The stage is `0`, clearing runs, `1`, writing outputs, or `2`, complete.
The outputs are the records staging answered, at most 12, and the mark of each region a cell changes in, at most 3.

**What ties it together:**

* making, beginning and taking are given the store as one value: its identity, roots, readers and header. Work carries the identity of the store it
  was made over, and no other store begins it (`ForeignArena`);
* work is made by staging the request over that store (`functionWork`) and by nothing else: the constructor is not exported, and what is made is what
  its own bytes read back as;
* the roots keep the request, byte for byte, and after it the checksum of the control record as it stands, which holds the outputs' checksum, the
  change in retained bytes, whether knowledge changes and the place the work has come to. The transaction of each step replaces the checksum with the
  record, so stored work that is not what the last step left is refused, with every checksum of its own in order. A closure's copy is never replaced;
* each page checks its records alone: ranges, padding, palette, a key with its value and its tree, and no recipe's void named in a key or a value;
* where it is made, begun and read before every step: at most three runs and four records for each cell that changes; the count and checksum of the
  outputs; records the history can hold; and the exact cells against the request.

Stored work that disagrees is `RecordsContradict`; work the pages cannot hold is `UnsupportedRecordKind` where it would begin; a page that is not held
is asked for. A window of another store or version, or past its bounds, is refused before anything else. **One pair is the caller's to keep**: the
environment is the one of the store's source, as for every planner. Nothing in an environment says which store it is of.

**Units.** These parts cannot be split, at trees of eight levels with sixteen readers. The limits are 256 pages and 4,784,128 bytes; the pages are all
a transaction writes, the allocator's included (68 at most). There is no metadata page to add: the root set is kept in memory and no plan writes it.
`the joint edit's bounds` recomputes these figures.

| Unit | What must be in one transaction | Pages written, at most | RAM, at most |
| --- | --- | --- | --- |
| begin | the control record's 3 values and all 15 outputs (one leaf of 4,052 bytes: 2,115 at the widest); the facts of 297 reads | 68 | 3,294,672 |
| take one output | the output (17 pages) and the held boundary changes (1); the control record; a mark for each of the 18 pages made and the 16 replaced | 86 | 3,377,464 |
| compare and switch | nothing is written: the root's request, the control record, the outputs and the three cells of the candidate are read; the request is staged again, so the facts of 297 reads | 0 | 2,681,216 |
| abandon | nothing is written | 0 | 2,590,928 |
| reclaim | one page given back, with its mark | 68 | 3,193,504 |

Each component of a charge has its own cap (`chargeFor`), and each unit is under every one. Scratch, pins and root are charged at their caps for every
unit. A beginning's continuation and a switch's hold the facts of 297 reads, where an edit's ceiling is 199; a take's keys are its 39 writes.

| Bytes | begin | take | switch | abandon | reclaim | Cap |
| --- | --- | --- | --- | --- | --- | --- |
| I/O buffers | 291,584 | 368,768 | 0 | 0 | 291,584 | 1,097,728 |
| decoded copies | 2,190,464 | 2,272,616 | 1,880,112 | 1,880,112 | 2,190,464 | 3,048,496 |
| keys | 11,520 | 24,960 | 0 | 0 | 640 | 122,880 |
| continuation | 104,624 | 14,640 | 104,624 | 14,336 | 14,336 | 1,062,912 |
| scratch; page pins; root and control | 617,344; 8,192; 70,944 | the same | the same | the same | the same | the same |

* **Steps.** At most 24: the 9 run outputs' keys are cleared first and the 15 outputs are written after, so the pages between two steps hold only runs
  of the base or only runs of the result, and always decode.
* **The work tree** holds at most 24 x (18 + 16) marks of 15 bytes, the outputs and the control record: 14,355 bytes, which is 14 leaves at the least
  fill (1,013 bytes) and a root. A mark is for a page of a record tree, made or replaced. The work tree's own pages, and the allocator's, are never
  marked: no reader and no candidate reaches them, so one that is replaced is loose at once.
* **Memos.** A step's are at most 22,704 bytes of `maxMemoBytes` (23,600).
* **Window.** A take holds at most 99 pages of 382, the comparison 169 (724,672 of 1,638,400 bytes). A beginning, or a switch, whose window fills
  while it stages hands on the records it read (`Checkpoint`) and plans the same.
* **Boundary changes** are not outputs. They are derived from an output and the record it replaces when it is taken, and held in the candidate's leaf
  in the same transaction. Twelve record writes change at most 168 of the 270 the leaf holds, so the work begins only over 102 held or fewer
  (`functionHeldCap`), and no step folds.
* **The root's copy of the request**, with the checksum of the work, is charged to every plan at 160 bytes (`requestBytes`); the minimum edit needs
  4,782,304 bytes, 1,824 below the limit. The root record is part of one worst transaction's control, which the control account holds once for the
  whole bank and not for each arena: the copy raises the bank's need by 32 bytes, and a store's `controlBytes` by the same 32.

**Storage of the whole work.** Until the switch it holds at most 533 pages more than the store did: 24 steps of 18, the work tree's 15 and one step's
claim, 86. The base's pages it replaces, at most 384, stay until the switch, and maintenance then gives them back one by one from their marks, once no
reader is at a version that reaches them; they never enter the retirement tree or its backlog. The smallest arena (64 MiB) has 16,128 pages after its
default overhead, and the 2,048 of the protected reserve leave 14,080 for ordinary work; an overhead stated larger may leave as few as 325. A work
begins only when 324 pages are free beside the reserve, as an edit does, and each step claims what it writes. A step the free pages cannot hold is the
typed `DiskFull` and ends the build (`BuildExhausted`), with a plan that writes no page. What gives pages back may use the reserve.

### Page states, ownership and accounting

Every page below the high-water mark is in exactly one state:

| State | Meaning | Reachable by |
| --- | --- | --- |
| live | in a committed tree, a closure's candidate or a retirement list | the committed roots; a candidate's, the owner alone |
| retired | replaced by a commit, listed in a retirement entry | readers pinned before the commit |
| free | a free extent of the allocator tree | nobody |
| loose | an owner-private bookkeeping page, kept in the root set for the next plan | nobody |

Pages at or above the high-water mark, below the usable page count, are the untouched tail: free, taken by raising the mark with no allocator record.
The identity `hw = live + retired + free + loose` holds after every commit. **Used** bytes are live, retired, loose and staged pages plus the
overhead; **free reserved extents are not used bytes**; **pending reclaim** (the retired pages) is a subset of used and never extra free capacity; a
page reached by several roots is one page; each reader and control record has its own accounted cost (`controlBytes`).

A reader pins the **record** trees only; the allocator and retirement trees are the owner's, read only while planning against the committed roots. A
bookkeeping page a commit replaced is therefore unreachable, and the next plan may take it at once, which is what stops reclamation from retiring its
own metadata forever. **Record pages a commit replaced are never loose**: they go to a retirement entry and wait for the readers.

### Transactions

At most **one** mutating transaction is active. A plan takes `d + 1 + 68` pages from the supply (loose pages first, then free extents lowest first,
then the untouched tail), writes the pages it needs and returns the rest as loose pages, so the allocator's own updates never overwrite a committed
page. A loose page or free extent outside the used page space, a free extent overlapping the one before it, or any page that would be handed out twice
is corruption (an `Integrity` refusal), never an allocation.

| One plan | At most |
| --- | --- |
| Pages written, index, allocator and retirement pages included | 256 (1 MiB) |
| RAM reserved (`txnRamLimit`) | 4,784,128 bytes |
| The window's validated page buffers (`maxWindowBytes`) | 1,638,400 bytes (382 pages) |
| Structural updates of a discovery batch (one connection inspected, at most one pair of classes joined, and the obligation's progress) | 64 |

A batch keeps its continuation in the obligation records; when a tighter bound stops it earlier, it is planned again with fewer writes, never
truncated.

| RAM item | Sub-budget of the 64 MiB edit bank |
| --- | --- |
| encoded I/O buffers, keys, scratch | staging (8 MiB, 4 MiB protected for a foreground mutation) |
| the window's page buffers and the plan's new pages (held packed) | caches (48 MiB), pinned while the plan runs |
| page-pin records, root and control records, retained continuation | control and frontier (8 MiB) |

*What the RAM figure counts* is the memory a plan really holds: the window keeps the validated 4 KiB buffer of each page it read and parses entries
only while a node is visited; the new pages a plan builds are held **packed**, except for the last eight nodes the plan read or wrote; a plan is
charged 17 parsed nodes at 32,768 bytes each, and the pages it writes at 4,288 bytes a page. The discovery header is charged at its fixed 128-byte
record size, so a history of any size plans like an empty one. A plan whose window or new pages would hold more is refused (`WindowBytesExceeded`,
`OverlayExceeded`) with nothing changed. Every kind of plan takes its charge from ONE function, `chargeFor`, which refuses it (`TxnRamExceeded`, with
the plan's total, which may be under the limit) when its total is past `txnRamLimit` or any component is past the worst case the admission is sized
for; that worst case holds at most three record writes for each of the 64 updates of a batch (192). A plan forces each output buffer and page number
before the next page is built, so no parsed page outlives the plan.

A removal and its minimum connection obligation are **one** candidate, and so are a discovery batch's knowledge, exposed-boundary records and
remaining obligations: the plan applies every write of the candidate or none. A plan names its base (the store, the committed version and the
authority); an `admit` of a plan whose base is no longer the committed root is `StalePlan`, never relabelled. A transaction's token carries its store,
so an outcome for another store's transaction with the same serial changes nothing. Revision arithmetic is checked (`RevisionArithmetic`,
`VersionArithmetic`); a candidate that changes no page and no header is `NoWork`.

```text
plan -> admit -> ( dispatchWrite -> completeWrite )* -> publish
                    |                                    ^
                    cancel (a request)                   | only when every page is Written
                    abort (after the writes have drained)
```

`admit` stages the plan's pages (unreachable from the committed roots, claimed by this transaction alone). The owner reports each page's outcome
(`WriteDone`, `WriteFailed`). A transaction is `Eligible` only when every page completed and none is in flight; **an I/O completion is not
publication**. A cancellation is a request: it is recorded and releases nothing. `abortTransaction` releases the claims once no write is in flight and
**needs no write**: the committed roots were never changed. After `publish` the new roots are authoritative; duplicate, stale and foreign outcomes and
a late cancellation change nothing. A successful write here means the OS accepted it, **not an `fsync` or power-loss durability**.

### Readers and reclamation

`acquireReader` pins the record trees of one committed version (at most 16 per store, each with an accounted record). Writes, publication and
reclamation cannot change its answers. A commit retires only the record pages it replaced, in one retirement entry keyed by its version; an entry is
reclaimable once the oldest pinned version is at least that version (`BlockedByReader` otherwise). A token of a released reader, of another store or
of another incarnation reads nothing (`ReadStale`).

`planMaintenance` first checks that every page it frees is a retired one: inside the used space, a record-tree page and not the page a committed tree
**or any pinned reader's tree** still reaches on the path of its first key (`RetiredPageLive` for a retirement entry naming a live root, a shared live
subtree, a bookkeeping page, a list page or a page a reader still pins; `MalformedRetirement` for a list whose stamped version is not its entry's),
and that none is already free, loose or claimed by its own supply (`DoubleFree`). It then frees an entry's pages incrementally (at most 64 per
transaction, fewer when a bound is tighter), is a maintenance transaction and **may spend the protected reserve**.

### Ownership: what no persisted record is trusted for

The store decides which pages are live, free, pinned or reclaimable from records it wrote itself, and any of them can be re-sealed with a valid
checksum and name the wrong page. It therefore trusts none of them to say a page is *safe to overwrite*. **One proof**, at the one place a page is
overwritten or freed, asks every owner a page can have:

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

* **A probe, not a page.** A plan that is about to write a page below the used space, or to free one, asks for all of them at once with
  `PendingProbes`; the owner reads each and calls `addProbe`, which keeps only a classification: *nothing a store could read* (it does not decode as a
  page of this store at that number), a tree page with the first key it holds, or a retirement list with the version it is stamped with. A probe is
  accounted at `probeBytes` (256), a window may hold at most 512 (`ProbesExceeded` past that), and it costs no window page.
* **The retired-page index.** Every retired page is also recorded in the retirement tree under `0xFF` and its page number, valued with the version of
  the entry that owns it; the entries sort before them. A commit indexes every page it replaced (a page already indexed is `DoubleFree`); reclamation
  frees a page only if the index holds it under that entry's version (`RetiredIndexMismatch`) and removes it as it frees it. An entry is finished only
  when none of the pages its progress field says were already reclaimed is still indexed *under this entry or an older one*: a reclaimed page may have
  been reused and retired again under a newer version, which is history, not corruption, and an index record under the entry's own version means the
  page was skipped (`RetiredIndexMismatch`). An ordinary plan that would take the retired pages past `maxRetiredPages` (16,384) is refused with
  `RetirementBacklog` until a reader releases and maintenance reclaims; a maintenance transaction never adds to it.
* **The used space bounds every reference.** A tree root, a child reference or a retirement list at or past the high-water mark is refused by every
  descent, plan or read (through a reader's own used space for a pinned read) with `BadReference`.
* **A pointer names a version of its child.** Every internal entry records the checksum its child page carries, and a node loaded through a parent is
  refused (`ChildChecksum`) when its page carries another, so a stale page that is valid in itself cannot stand in for the page a pointer meant. A new
  page's entries get the checksums of the children encoded before it. The **root record anchors the chain**: it carries the checksum each tree root's
  page must carry (a window holds them, a transaction publishes those of the roots it wrote, a reader's pin records those of its version). Every
  window a store hands out carries the trust of the root record or the pin, a plan's window also that of every pinned reader's roots. A root with no
  recorded checksum **fails closed** (`RootChecksumMissing`); only the test-only `windowUnchecked`, which the facade does not export, reads a root no
  record names. The residual, out of the model, is a *consistent* re-seal of the root record together with what it names, or of a whole path of pages
  together with the record above it, which no local check can tell from a different true history.
* **An absence is concluded only from checked separators.** Before a lookup that finds nothing, a floor, a ceiling, the start of a ranged scan or the
  unreachability of a page is concluded, the neighbouring subtrees of the landing node are loaded through their own separators (`validateLanding`), so
  a separator moved to another valid key surfaces as an integrity failure, never as an absent record; a key below the first separator descends into
  the first child. A conclusion reads the landing path (at most 8 pages) and, for each side, the extreme leaf of the nearest sibling subtree (at most
  7 pages each); they count as read steps and against the window, and a plan that cannot afford them is refused with the typed window result.
* **No decoded buffer outlives its decode unaccounted.** A window keeps its own copy of the 4 KiB buffer it is given (a caller's buffer may be a slice
  of a much larger read) and a probe a copy of its key, never a slice of the page; a hot or new node is either a parsed view of a window page or
  packed into a buffer of its own; a plan's output pages, keys and records are built fresh or decoded into values.

What stops a forged record at each site:

| Site (record trusted) | Guard |
| --- | --- |
| loose list (root set) | the whole list validated at every plan and maintenance transaction (length, inside the used space, distinct); the pages taken or spilled also not a free extent, and the proof above |
| free extents (allocator tree) | extent inside the used space, ordered, disjoint; the proof above, for a plan and for maintenance. A garbage page is overwritten, not refused |
| retirement entry version | the list's stamp must equal it; the freed pages are indexed under it; and unreachable from every pinned tree |
| retirement entry list page, count, done | list inside the used space, a list page, the stamped version and the counted length |
| retirement list pages | inside the used space, record pages only, indexed under the entry, unreachable from committed and pinned roots, not already free, loose or claimed |
| the retired-page index | a commit refuses to index a page twice; reclamation refuses a page the index does not hold under its entry |
| a child pointer (which version of the child it means) | the child's checksum is compared when the node is loaded (`ChildChecksum`); a cached node is used only for the checksum its pointer records |
| tree roots and every child reference | used-space bound in every descent; tree, level, bounds |
| a reader's pinned roots | pinned used space, proof against pinned trees |
| counters (live, retired, free, loose list) | the identity `hw = live + retired + free + loose` and the empty-tree implications are checked at every plan and maintenance transaction (`CorruptCounters`, whatever the sign). A counter forged consistently (a transfer between two) can change only capacity and reporting (`freePool`, the retired backlog bound, the usage report), never which page is overwritten |

### The allowance

`mkStoreConfig` validates the per-arena allowance (default **1 GiB**, at least **64 MiB**, a multiple of **1 MiB**, inside the native signed
file-offset limit, binary units) and a stated overhead (default 1/256 of it, at least 1 MiB), which counts as used. **8 MiB inside the allowance is
protected** for allocator and reclamation progress: an ordinary transaction (an edit or a discovery batch) is admitted only if the free pool beside
its worst-case claim (324 pages) leaves the reserve intact, and that claim is reserved before any work, so a refusal (`DiskFull`) precedes any change
and leaves the prior contents and every discovery obligation intact. The owner maps it to `storage_full` and the pause. `minimumRemovalFeasible` shows
the supported minimum edit (10 record writes at the tallest height, the upkeep page, a list page and the bookkeeping reserve: 240 pages, 4,782,304
bytes of RAM) fits any accepted configuration in an empty workspace; if a configuration could not hold it, the counterexample is returned for a design
decision and no budget is relaxed.

*Growth* is a conservative, serialised, accounted proposal:

| Step | Rule |
| --- | --- |
| `proposeGrowth` | pure; the size rules are checked first and alone, before any provider work: equal size is `GrowthNoOp`, an idempotent success; a well-formed smaller size is `GrowthNotIncreased` whatever overhead the configuration carries, since a replacement configuration is built only for an increase (`storage_size_not_increased`); a malformed, misaligned, too small or out-of-range size is `GrowthInvalid` |
| `beginGrowth` | refused while a transaction is active |
| `growthReserved` | records the extra reservation as pending, not spendable |
| `commitGrowth` | enlarges the allowance only after that and clears **only** the capacity pause |

A failure before commitment keeps the old allowance and records, and an extra reservation it had obtained stays accounted until its release is
reported (a failed release keeps it, and another growth is refused until it is released). Nothing grows or deletes history by itself, and an integrity
or I/O pause is not cleared by a larger allowance.

### Memory is measured, not reasoned

Every constant that says how many bytes something retains is checked by the suite's `Memory` examples against what the LARGEST valid instance of
what it stands for really retains: a row measures every variant of its type (each constructor; each optional field populated and not; each list at
its cap; numbers near 2^62, so no small `Int` box is shared), asserts that every variant is within its accounted figure, and asserts that the variant
it names as the largest is the largest measured. No field is an unbounded integer: every coordinate, level and counter is 64 bits and range-checked by
the codec (`axisFromInteger`).

The method: force the inputs, build the structure from them, force it all the way down, and walk it after a major collection. The walk counts every
closure reachable from the structure, each once; the same walk of the structure of no elements is subtracted, and the rest divided by the number of
elements. An input the structure keeps, such as a page buffer, is counted whole, and nothing else in the process is counted. A structure that still
holds an unevaluated closure is refused. The hot-node row alone leaves something out: the window's page buffers its nodes share, which `ramDecodedCopies`
charges. Only the range read is judged by the live heap of the process, because it is sampled while it runs. A margin is accounted over every maximum;
the thin ones are named in the table.

| Constant | Largest valid instance | Measured B | Accounted B |
| --- | --- | --- | --- |
| `windowPageBytes` | a 4,096-byte validated buffer, whatever the page says | 4,265 | 4,288, **thin** |
| `probeBytes` | the longest first key, 52 bytes (the bound a page could carry, 64, is measured too) | 176 | 256 |
| `recordFactBytes` | the link after a link, with the widest link; each variant against its OWN charge (its question's length, its answer's length and 128) | 296 | 304 |
| `factBytes` | the constructor with the most fields, `FactOutOf` | 72 | 80 |
| `pageListCellBytes` | a cons cell and a boxed number | 40 | 48 |
| `pageSetElemBytes` | a set node, the boxed number and the pointers (an edit's replaced pages are a set) | 56 | 64 |
| `rootRecordBytes` | every root present, the header at its largest, every checksum, a live build with its request, the loose list at its cap | 42,506 | 49,824 (512 + 160 + 1,024 cells) |
| `readerRecordBytes` | every record root pinned with its checksum, and the pinned version's header | 353 | 640 |
| `writeRetainedBytes` | a source-node key and child, each with all three optional coordinates, held three times at once | 560 | 640 |
| `hotNodeBytes` | the densest valid page of any tree: 270 changes in a leaf of the pending tree | 30,339 | 32,768 |
| `pageStateEntryBytes` | every state is nullary | 64 | 80 |
| `overlayNodeBytes` | an internal page with the shortest separators (`minKeyBytes`, 8), which packs to 4,232 bytes | 4,478 (for its own 4,552) | payload + 320; the worst 4,564, **thin** |
| `writtenPageBytes` | a plan's page list holds a cons cell, a tuple, a page number and a pinned buffer around each 4,096 bytes | 4,245 | 4,288, **thin** |
| a `Facts` value (`factsRetainedBytes`; `fingerprintBytes` 9,216) | 3,449 reads and 1,088 proof facts, one fingerprint of a live build with 16 readers | 1,081,800 | 1,144,752 |
| `typedReadBytes` | a floor answer that found one level of an exact cell naming a source node | 665 | 768 |
| `headerBytes` | an authority and three counters, all at their largest | 113 | 128 |

LEDGER terms of the charge have no heap structure behind them and are not measured: `ramPagePins` (16 a window page), the continuation's base (1,024 +
8 a window page), the 4,096-byte scratch, and the descriptor records of the admission.

* **The overlay's worst scales with the pages written**: `overlayWorstFor written = written x overlayPageWorstBytes`, sound because every overlay page
  is a written page. `overlayPageWorstBytes` is one definition (`overlayNodeBytes maxPackedPayloadBytes`), from which the budgets and the worst charge
  are derived.
* **`Facts` cross the API PACKED** (`factsOf`), so nothing typed leaves the planner; `factsRetainedBytes` counts what the caller keeps between a
  `Checkpoint` and `windowCheckpoint`, and the ceiling on the reads a plan carries is checked against it.
* **The read phase in flight** holds the kernel's typed read set, which its read allowance is what bounds: `maxTypedReads` (1,420) is derived to fill
  a plan's `txnRamLimit` exactly from the typed reads, a full window (1,638,400), the ownership probes (131,072), the packed facts at their ceiling
  (`maxReadFactBytes`, 1,048,576), the proof facts a replayed read phase carries (110,640), the writes staging has accumulated (122,880) and the fixed
  records with the nodes a lookup holds parsed (641,312). It is one cap for every store. Both planners pass it as the read allowance (`bdMaxReads`),
  so a discovery batch that would read more ENDS EARLY as progress with the inspections it completed. It is never a refusal: the cap is above what an
  edit reads and what one inspection reads. The kernel's own scratch figure (`worstEdgeScratch` and its kin) is an accounting limit of that package
  and not a structure counted here.
* A window holds **382 pages** at `maxWindowBytes`; `readResiduePages` is **1**, and the promised edit bound is **367** pages. The sum of every
  component's worst case, **6,028,496** bytes, is an ACCOUNT bound, above the limit of one transaction; the one gate is `chargeFor`. The minimum edit
  needs **4,782,304** bytes and a discovery unit **3,704,068** of 4,784,128.

### Edit-bank admission

`Hetoimasia.Terrain.Runtime.Store.Admission` divides the 64 MiB edit bank into 48 MiB caches, 8 MiB staging (4 MiB protected for a foreground
mutation) and 8 MiB control, shared across arenas, and validates that a worst-case foreground transaction could always be funded. **The worst case is
the charge builder, not a copy of it**: the accounts are sized from `worstTransactionCharge`, which is `ramFor`, the builder a real plan is charged
by, applied to worst-case arguments (`worstChargeWith`); the minimum removal and the smallest unit of discovery are the same function at their own
arguments. The component-wise worst total is a bound for the accounts and not for one plan, which `chargeFor` holds to `txnRamLimit`.

`reserve` funds all the credits of a request or none. A cached copy is `Backed` (a copy of a written page) or `RamOnly` (the only copy: a staged page
whose write has not completed, or a baseline authoritative record); eviction releases only backed, unpinned copies, least recently used first, and
`dropEntry` refuses a `RamOnly` one, so eviction never deletes authoritative history or pending discovery. Camera work cannot take the protected
staging or hold a control record, so a foreground mutation's credits are protected from camera reads or reclaimable by evicting backed copies, and no
request waits in a circle. The failure classes stay apart: temporary pressure (`RefusedBusy`), a request that can never fit (`RefusedInvalid`), disk
exhaustion, integrity failure, a plan to redo and a pause an explicit recovery clears (`classifyPlan`, `classifyAdmit`). The residency model's own
edit bank charges only a pending removal's record; its `RetainedEditsExhausted` outcome is an accounting defect if it ever occurs.

### Ownership of the store's state

| State | Owner and writers | Readers | Lifetime |
| --- | --- | --- | --- |
| the committed roots, counters, loose pages and header | the terrain owner alone, only through `publish` of an admitted plan | planning and readers (as copies) | the arena's incarnation |
| the staged claim and its buffers | the one active transaction | the owner | `admit` to `publish` or `abortTransaction` after the writes drain |
| reader pins | the owner (`acquireReader`, `releaseReader`) | the reader's token | until released; an arena close drains them before the file closes |
| a window | the caller of one plan or read | that plan or read | one store and one version; a window of another arena, source or version is refused by every read and plan, and never carried across a publication |
| the edit-bank occupancy | the owner | the owner | the service |

No result of this model is proof of physical preallocation, durable writes, live settlement or crash recovery.

## The storage backend (TRA-21)

`Hetoimasia.Terrain.Runtime.Storage` performs the effects the pure store above describes: one private, reserved, unlinked temporary file per arena
incarnation, bounded asynchronous page I/O on two workers, and checked growth. It **publishes nothing**: no outcome changes a root, a revision or a
request's result. The terrain owner holds the one current `Store`, hands the backend the pages a transaction staged (`stageWrite`), reports each
page's outcome to the model (`writeOutcomes`) and alone decides publication or abort. **A successful write is the operating system accepting it, never
an `fsync`**: nothing here claims durability or crash recovery.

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

The storage location is an explicit input (`osDirectory`): the backend uses no implicit current directory and has no default. The terrain service
takes it at construction (`storagePort`). `filesystemOf` names the filesystem a directory is on as the backend itself reads it, and qualifies nothing;
it profiles a private file it creates there, whose unlink and close are attempted on every exit (a profiling failure stays primary, each cleanup
failure is retained beside it). Space and support are asked of the opened descriptor (`fstat`, `fstatfs`), never of a path.

### State, owner, thread and lifetime

All service state is one record behind one `TVar` (the changes of the queue and the private files' names have a counter each beside it), with the
shared edit-bank `Admission` the caller injects: a submission, a dispatch, a completion, a cancellation and a close are each one transaction on them,
so no credit is taken or released twice. A waiting worker reads neither the record nor a job, which a blocked transaction would keep alive: it waits
for a change of the queue and, only while a queued read is unfunded, for admission that funds it.

| State | Owner and writers | Bound | Release |
| --- | --- | --- | --- |
| The descriptor of a backing | The backing entry, from the open job's success to `closeBacking`; only a worker touches it | One per arena (four) | Closed once, by `closeBacking`, after its jobs and borrowers have retired; the entry MOVES into a closing record that keeps every charge until the native close has returned. A failed close is reported, never retried |
| The file | The backing; unlinked at creation, so it lives until the last close | Its length is the PAYLOAD (the model's usable pages) and what it occupies never exceeds the ALLOWANCE | Reclaimed by the filesystem after the last close |
| A job record (queued, running or finished) | `submit*` creates and charges it; the workers complete it; `withOutcome`, `discardTicket` or the close retires it | 8 queued, 2 running, 32 records in all | Credits released at retirement |
| A read's transfer buffer and result | Charged at dispatch (staging for the buffer, the cache for the result copy); the service owns the bytes until retired | One page to 1 MiB per running read | Staging at the end of the transfer; the cache at retirement |
| A write's pages | The transaction (already accounted); the job only references them | 256 pages, 1 MiB | With the transaction; the finished job keeps none |
| The volume's reservation coordination | The service; one holder at a time per volume | One per volume | Released on every exit of a reservation |
| A prepared growth and a pending reservation | The backing entry | One each | Committed or abandoned by the owner; the pending record until a retry or the close |
| A closing record (`stClosingRecs`) | The service, from the claim of a backing until its close and the close's diagnostics have ended | One per backing being closed, charged the backing's grant (`backingRecordBytes`) for as long as it lives | `endClosing`; shutdown joins it |
| A running open's presecured charge (`stOpening`) | `execOpen`, from before anything is created to its registration or unwind; it names the descriptor the open owns | One per running open, at most the two workers | Registered, it becomes the entry's grant in the same transaction; a clean unwind releases it; a held unwind moves it to the held record; the job's finish releases whatever no exit consumed |
| A held close (`stHeld`) | The one classified close (`classifiedClose`): a backing, or an open that failed after its file existed, whose failed close is not established to have released the descriptor | One per such backing or open, holding the one grant; it names the descriptor | Counted on the volume's figure and charged until the SERVICE ENDS; the seal releases both |
| A kept failure (a cleanup nobody received, or a close that failed) | The service's evidence | At most 64, charged `keptEntryBytes` (2,048) each; more are counted | Composed into the scope's failure at the end, its charge released in the seal transaction |

**Handles are opaque, and checked against their service in ONE place** (`resolveBacking`, `lookBacking`, `resolveTicket`, `ownsPrepared`). Every
service numbers its backings and jobs from 1, so a handle of another service, or of one that has ended, names nothing here, in every function that
takes one, queries included. A `Backing` names no descriptor, so a closed, foreign or reused handle is refused before any I/O; a late, duplicated or
cancelled outcome cannot target a replacement arena.

**A worker's exit is one thing.** The cooperative stop its token carries is the only normal way a worker leaves; every other way out of its loop (a
cancellation, a defect, a remembered cancellation delivered after a finished job, one that reaches a log included) runs the one `stopService` first:
admission closes, queued work settles as cancelled, running work is asked to stop, the reason is recorded, and then the exception propagates with its
context. What the loop cannot see is the worker's guard's, registered in its scoped startup before it is acknowledged and released on every exit after
that: it closes admission that is still open, keeping the first reason recorded, or "a storage worker ended" when none was; where admission is already
closed it changes nothing, the reason included. A failure before the guard is registered is construction failure, which the start's rollback owns.
Admission never stays open over a worker that is gone, and running jobs never outnumber the workers alive.

The worker's loop is masked with **no unmasked region** around the dispatch: a wait for work can still be cancelled, and a transaction that committed
(the job is running) is always followed by `runJob`.

**Cancellation is an ownership protocol.** A cancel before dispatch withdraws the job at once (`CancelledBeforeDispatch`). A cancel of a running job
(`CancelRequested`) releases nothing: the job stops at its next safe point (before the next page), and its buffer, record and descriptor use stay
charged and held until the native call has returned. A cancel after completion (`CancelTooLate`) changes nothing: the outcome stands. Closing waits,
with no deadline, no detach and no timeout, for the running calls and the borrowers of that backing, in the caller's protected boundary and not in an
uninterruptibly masked release; an interruption delivered while it waits is remembered and delivered afterwards. The close itself is one bounded,
uninterruptible native call; a hook that blocks inside it holds a cancellation until it returns.

### Foreign calls

Every call is `safe`: a call may block in the kernel, and a `safe` call releases its capability so the terrain owner and the other worker keep
running. None is `unsafe` (even an `fstat` on a network filesystem is not guaranteed to be quick) and none is `interruptible` (an asynchronous
exception never interrupts a call in progress, and a descriptor is never closed under one). This needs the threaded runtime; the service refuses to
start without it (`NotThreaded`).

### The reservation, and what is proved

**The payload rule** (`payloadOf` and `budgetOf` in `Service.hs`):

```
payload(allowance, overhead) = ((allowance - overhead) div page) x page      -- the model's cfgUsablePages x page
budget(allowance, overhead)  = allowance - payload                           -- what the allowance leaves for the platform's overhead
the file's length            = payload;   what it occupies = payload + the platform's overhead <= allowance, always
```

`reserveRange` obtains a real native reservation and then proves it:

1. the filesystem the descriptor is on is on the configuration's list (`defaultQualified`: `apfs` and `ext4`, **the only two that are qualified**,
   though a caller may supply another list); a filesystem outside the configured list is `storage_unsupported` even if the native call would succeed,
   and tmpfs, ramfs, network and copy-on-write configurations are not qualified;
2. the free space the unprivileged process sees leaves at least 256 MiB after the ALLOWANCE the request is for (`f_bavail`, never root-reserved
   blocks), under the volume's coordination, which is held from this check through the last one here, so two arenas cannot spend the same observed
   headroom;
3. the native allocation of the payload, `F_PREALLOCATE` with `F_ALLOCATEALL` on macOS and `fallocate` mode 0 on Linux (**never `posix_fallocate`,
   never a write loop**), whose own count of allocated bytes must equal the request;
4. the checked file length;
5. the filesystem's own report of allocated bytes covers the whole length, so a sparse file of the right length fails;
6. the headroom again, with the bytes the file actually gained, its allocated bytes after minus before (`InsufficientHeadroom`, with the available,
   obtained and required bytes).

The service then checks that the allocation, the platform's overhead included, does not exceed the allowance (`OverheadExceedsModel`, with the
overhead obtained and the budget). So where both fail, the answer is the headroom's.

Any failure refuses the open or the growth, and the service gives the space back. **A give-back that fails leaves the extra pending, and an unwind
whose close is held keeps the reservation**, each still charged (below).

| Where a size is used | Figure |
| --- | --- |
| The request to the platform | the PAYLOAD; for a growth the extra payload `[payload(from), payload(to))`. A short allocation is refused |
| Headroom, precheck | the ALLOWANCE the request is for (a growth: `to - from`) |
| Headroom, after the allocation | the bytes the file gained, overhead included |
| Length established | `fstat` size equals the payload, else `LengthMismatch` |
| The volume's reserved figure | the ALLOWANCE (a growth: the new one from its preparation on, before its cap commits), plus any pending extra: never less than any allocation the service has verified; a held close keeps counting |
| A release, a give-back, a rollback | the request frees the payload range `[payload(from), payload(to))`; the volume's figure leaves by `to - from` allowance units, **except that whatever a fresh report still shows above the committed reservation stays PENDING**; a release that FAILS keeps pending the larger of the nominal `to - from` and what was observed beyond the committed reservation, by the reservation's verification or a fresh report, whichever is larger |
| A read or a write of a page | the model's usable pages (`pageFileOffset`) AND the backing's own payload; a request whose configuration reaches past the BACKING's payload is refused before any native call (`PayloadBeyondBacking`), whatever overhead the caller's configuration names |

`Reservation` reports `rsLength` (the payload), `rsAllocated` (what the platform reports occupied) and `rsOverhead` (their difference).
`bvReservedBytes` of a backing's view is the ALLOWANCE reserved for it (the committed one, or the prepared one while a growth is prepared), not the
file's length.

| Platform | Filesystem | Reservation | Rewrite inside the reservation, volume exhausted | Release |
| --- | --- | --- | --- | --- |
| macOS 26 (arm64) | APFS, 3 GiB disk image | allocated equals the payload (overhead 0) at 64 MiB, 256 MiB and 1 GiB | consumes none of the volume's space | preallocation beyond the end of the file is released only by raising the length and shortening it; the last close reclaims the space, possibly not at once |
| Linux 6.8 (aarch64) | ext4, 3 GiB loop image | the same at 64 MiB and 256 MiB; 4,096 bytes over at 1 GiB (an extent block, inside the budget) | the same | one block of ext4 bookkeeping stays accounted after a release, inside the allowance; the space returns at the last close |

**The qualification is a probe, not a claim of universal support**; the records, the commands and the run identifiers are in [the
evidence](../../docs/evidence/terrain/tra21/README.md). The probe measures each claim: "exhausted" is the platform's own out-of-space result
(`ENOSPC`): the filler reserves in halving chunks until it is the answer for a single block, any other error fails the probe, a length that cannot be
established included, and one more single block must then be refused the same way; "the rewrite needs no new allocation" is the backing's allocated
bytes not growing and still covering the allowance (a decrease that still covers it passes), with the volume's available bytes down by no more than 4
MiB; "growth is refused" is the refusal plus the file's length and allocation unchanged. The residue available after exhaustion is asserted below 64
MiB, which bounds the refused growth only: APFS reports some 32 MiB available that it refuses to allocate, observed and not explained, and no claim
rests on the cause.

### Failures

Expected failures are values (`StorageFailure`, `failureCode`):

| Code | Meaning |
| --- | --- |
| `storage_unsupported` | an unqualified filesystem, or a native allocation the platform answers as unsupported (`NativeUnsupported StepAllocate errno`; an error from the length or a release is never "unsupported") |
| `reservation_failed` | a reservation that did not prove itself |
| `storage_io` | a transfer or setup error with its operation, page, file offset and bytes moved |
| `storage_integrity` | a page that decoded with a failure, or a file that ended inside an expected page: never absent history, empty terrain or regenerated source |
| `invalid_request`, `busy`, a closed or foreign handle | refusals made before any work |
| `host_failure` | a defect (an exception that is not a storage result): it is recorded, completes its job as a host failure, stops the service and ends the worker, which supervision sees |

A transfer advances the checked offset and the buffer by what was moved; an interrupted call is retried without repeating moved bytes, at most 64
times in a row; a write that makes no progress is `storage_io`; a read that reaches the end of the file inside a page is `storage_integrity`. Nothing
is retried automatically after a failure, and a successful scratch write or a larger allowance does not clear an integrity failure.

### Scheduling and accounting

Explicit work precedes camera prefetch; maintenance (accepted work and reclamation) is served after at most three explicit jobs while it waits, camera
after at most seven jobs of the other classes. There is one mutating job (a transaction's write or a growth step) in the session at a time; reads
proceed beside it. Camera reads cannot take the protected 4 MiB of staging. A refusal creates nothing. The model's 8 MiB protected allocator allowance
stays inside the allowance.

**A job whose dispatch would need an eviction is not dispatched**: the copies it would evict belong to the terrain owner's caches, so the service
never takes that choice. The job stays queued, `ServiceView.svWaitingForCache` counts such jobs, and **the owner must drop (release) backed, unpinned
cached copies when it is greater than zero**; the job runs the next time the dispatch fits, and nothing else is signalled or retried.

**The volume ledger** (`svReserved`, per volume): a backing contributes its reserved allowance (the prepared one while a growth is prepared) plus any
extra still pending (`backingContribution`). The open adds it, a prepared growth adds its extra, an abandon or a successful release subtracts the
extra **after its set-length has returned**, and a close subtracts the backing's contribution **after its native close has returned**. Once every
backing is closed, and no close is held, every volume's figure is zero and its node is gone.

Everything the service holds is charged at what it holds, through one gate each:

| Held thing | Charged to, and when | Figure |
| --- | --- | --- |
| A job record, per ticket | control, from submission to retirement (`admitJob`, `jobCharge`) | `jobRecordBytes` 4,096 |
| A write's report | control, at admission, with the record | `writeEntryBytes` 112 a staged page and `writeFailureBytes` 512 for the one failure: 33,280 with the record at 256 pages |
| A read's transfer buffer while it runs | staging (camera work the unprotected share only), at dispatch (`dispatchNext`) | `transferBufferBytes n` |
| A read's result until it is taken or discarded | cache, pinned, at dispatch (buffer and result are two copies at the moment of completion) | `resultPageBytes` 4,864 a page |
| A backing's record, its closing record, a running open's presecured charge, a held close | control, one grant that moves with the thing | `backingRecordBytes` 4,096 |
| A kept failure | control, while kept | `keptEntryBytes` 2,048 |
| A write's pages | nothing: the transaction's own, referenced and never copied, and dropped when the job finishes (`scrubWork`) | n/a |

**How the memory rows are measured** (`Test.TerrainRuntime.Storage.Memory`; every figure is held against the live heap, never reasoned from an encoded
size):

* A reading is valid only when the last collection the runtime reports was a major one; one that is not is discarded and retaken, and the discards are
  counted and printed. A reading is then SETTLED: valid readings are taken until two consecutive ones agree within 1,024 bytes, at most 60 attempts; a
  heap that does not settle fails the example with its readings. A transient that lives for one collection is excluded; one that lasts longer disturbs
  one sample.
* A sample is a per-instance figure with its own settled readings (for a row in the service, its own service). A row's value is established by a
  majority of its samples: three after a discarded warm-up run, then one at a time up to seven, agreeing within a stack chunk (40,000 bytes in total)
  or a quarter of the signal, whichever is larger. The value is the MEDIAN of all the samples taken (the upper middle for an even count). A row fails
  as UNSTABLE only when seven samples have no agreeing majority. One bad sample never fails a row and never moves its figure. The samples, how many
  were needed and how many agreed are printed.
* **The floor** is measured once at the start of the group from settled readings: seven batches of 20 pairs with nothing between them and seven with a
  change that leaves nothing behind; each batch gives its maximum, each series its median, and the floor is the larger. The largest single difference
  is printed beside it.
* **A standalone row is held against the noise floor**: it is built N at a time with N raised (up to 60,000) until its signal is at least
  `neededSignal`, the larger of 50 times the floor and 40,000 bytes. A signal below it fails. It rebuilds what the service holds per element with the
  service's constructors (the container's node, the queue element, the admission's entry for the grant), and the built value is held live across the
  second reading through a cell.
* **A row read in the service is not held against `neededSignal`, and has a lower bound of its own**, because it holds a fixed number of instances and
  a high floor would fail it whatever the service retains: for the finished write reports (24 real reports held **untaken**, all-written and
  first-page-failed, the test's own pages and log of native calls dropped before the second reading) at most the charge and within 15 percent of the
  standalone row, both ways; for the held transfer buffer and the finished 256-page result half of the page bytes an instance holds (`holdsItsPages`);
  for the retention rows `smallestCopiedByteString` (64). **The measured floor still decides how far the samples of every measured row may disagree**
  (the signal is taken as at least 50 times the floor).
* No row passes vacuously: a measured value of zero or below fails. The majority rule is shown on values at a quiet and a high fixed floor
  (`quietFloor` 16, `noisyFloor` 12,368: the same samples agree at the high one that are UNSTABLE at 16), so those examples do not depend on the floor
  the process measured.
* The retention rows (a directory, a filesystem name, the names of a configuration, each a small view of a 2 MiB buffer) are bounded per instance by
  the record's charge; with the copy undone the service retains megabytes an instance.
* A service-level reading with no lower bound of its own (queued records, one backing, a running write) is printed as an observation and never
  asserted. A reading in the service is taken with the workers idle: a worker that has just committed an outcome still holds the job's pages for a
  moment.

### Growth

`submitGrowth` executes a growth the model proposed, against the committed allowance. Sizes are validated here again (the minimum, the 1 MiB grid, the
native offset limit) before any native work. An **equal size is an idempotent no-op** (`GrowthNoChange`: nothing reserved, nothing changed); a smaller
size is refused. It reserves the extra range under the same proof and answers a `PreparedGrowth`, which carries the service's identity and a fresh
identity of this preparation, so a token of another service, or of an earlier, abandoned or committed preparation, is refused. A prepared growth is
**not spendable**: a request naming the larger allowance is refused until the owner commits the model's growth and then `commitBackingGrowth`. Old
contents and the old allowance are authoritative throughout. `growConfig` keeps the configuration's overhead, and the backing sizes every growth from
the overhead it was opened with.

Every event is one transaction on the backing's growth slot (the comment on `GrowthSlot` in `Service.hs` is the source of this table):

| State | submit growth | prepare finishes | cancel | commit p | abandon p | release finishes / fails | close |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `GIdle` | to `GRunning`, in the admission's transaction | n/a | n/a | refused | refused | n/a | closes |
| `GRunning` | refused (busy) | one transaction checks cancellation: published as `GPrepared`, or cancelled: the extra is released (a failed release leaves a charged pending record) and the slot is idle | the job stops at its next safe point and the same arbitration decides | refused | refused | n/a | waits for the job |
| `GPrepared p` | refused (busy) | n/a | n/a | the token must match: `GIdle` and the cap rises | to `GReleasing`, in the admission's transaction: the commit authority is gone from then on | n/a | released with the file |
| `GReleasing` | refused (busy) | n/a | not applicable | refused | refused | `GIdle`; a failed release is `GIdle` with the extra pending and charged | waits for the job |

A queued growth, abandonment or pending release that leaves the queue goes through the one withdrawal, which reverses what its admission installed. An
undelivered `GrowthPrepared` outcome that is discarded, or whose delivery failed, becomes a pending reservation. A **pending reservation** is charged
on the volume and blocks another growth until `submitReleasePending` succeeds or the close releases it with the file.

### Ownership at every instant, exceptions included

Each exit of a thing the service holds has **one mechanism that owns it**.

* **One withdrawal for a queued job** (`withdrawQueued`, `undoAdmission`), whatever sends it away (`cancelTicket`, `discardTicket`, the closing of
  admission, the close of its backing). One transaction dequeues it, reverses what admission of that kind installed (a growth gives its slot back,
  `GRunning` to `GIdle`; an abandonment returns to `GPrepared` with its token valid; a pending release returns to pending) and settles the job as
  cancelled.
* **One disposal for an outcome nobody received** (`disposeUndelivered`, total over every `Outcome` constructor): a discard, the close of the backing
  a job names, the shutdown sweep and a failed delivery all call it. `Opened` closes the backing it created; `GrowthPrepared` becomes a pending
  reservation, the volume figure unchanged; `Failed` and `Cancelled` keep their cleanup notes as evidence; `Pages` releases the cache charge; the
  others own nothing.
* **A delivery has three ends.** *Delivered*: a `withOutcome` callback returned normally, the caller owns what the outcome carries, the record is
  retired. *Failed*: the callback raised or was cancelled and no borrower received it: it goes through the one disposal, so **a failed delivery of an
  `Opened` closes the backing**, since nobody can name it. *Undelivered*: the discard. A nested take that raises while another borrower holds the
  outcome disposes of nothing. A cancellation delivered after the callback returned counts as a failed delivery.
* **An effect is owned before its after-hook runs.** A native effect runs through ONE function, `around seam op owns act`: the before-hook, the
  effect, the recorder of what the effect obtained, and only then the after-hook. `Owns a = NothingAcquired | Acquires (a → IO ())` makes every site
  say what it acquires; at a site that acquires, the effect and its recorder run together under `mask_` inside `around`, whatever the caller's mask; a
  site that acquires nothing runs its effect in the caller's. The hooks run outside the mask.
* **An observation is recorded the instant it is made.** `Seen` (`Native.hs`) is a high-water cell per episode of work (an open, a growth, a release)
  that the caller owns; it only rises. Every place that reads a file's allocation on a path that can change or account it records the figure there
  before anything can raise, and EVERY exit of the episode reads it.
* **A diagnostic is never an exit.** Every log call goes through `quietly`: a synchronous exception from a logger is dropped, an asynchronous one is
  returned to the caller, which finishes its bookkeeping and delivers it after. No log runs on a caller's thread outside a tracked record.
* **The service retains only evaluated values** (`forceOutcome`, `scrubWork`, `forceSpine`): a retained thunk keeps what it was built from, uncharged.
  `finishJob` stores an outcome only after a total walk of it, every list to its end and each element; a finished job drops its work to its shape; a
  pending figure and the evidence's spine are forced where they are stored; the stop reason and the defect are bounded, evaluated copies.
* **The service retains its own copies of what it is handed** (a `ByteString` is a view of a possibly much larger buffer): an open's directory is
  copied at `submitOpen`, a filesystem name in `profileOf`, a configuration's qualified names in `mkStorageConfig` after every check passed. A write's
  page list is the exception by contract: the owner's, shared, and dropped when the job finishes. Each page of a read's result is its own 4 KiB
  allocation, not a view of the transfer buffer; a write's report keeps page numbers and outcomes only.
* **Every catch keeps its context**: a caught exception is rethrown with it, composed with cleanup failures (`composeCleanup`), or, if asynchronous
  and delivered in a protected wait, remembered (the first wins) and delivered after it; any other exception in such a wait is rethrown. Two
  deliberate conversions: a release that raised in `giveBack` is a release that failed (a pending reservation and a cleanup note, errno -1), and a
  failed read of Linux's mount table is an unnamed filesystem, which is never qualified.

**A charge ends when what it pays for is gone**, never before the native call that frees the thing has returned (`Lifecycle.chargeRow`, total over
`ChargeKind`):

| Charge | What it pays for | The one release site |
| --- | --- | --- |
| JobRecord | the job's record (and a write's report metadata) | `retireJob`, after the outcome is taken or disposed of |
| DispatchStaging | a read's transfer buffer | `finishJob`, when the job ends |
| ResultBytes | a finished read's result copy (cache, pinned) | `retireJob` |
| BackingRecord | a backing's entry, descriptor and file | `endClosing`, after the native close and the close's diagnostics |
| VolumeReserved | the ALLOWANCE reserved for the backing and any pending extra on the volume | `finishClosing` (a close that is not held), the seal (a held close), `execRelease` (a release) |
| PendingReservation | an extra range a failed release left allocated | `execRelease` on success, `finishClosing` |
| GrowthExtra | an abandoned or failed growth's extra range | `execRelease` and `giveBack` on success |

**Every cleanup step runs independently**, whatever the step before it did; an exception from a step is a cleanup failure of that step and never an
exit that skips the next:

| Scope | Steps |
| --- | --- |
| `execOpen` unwind | unlink retry; a fresh report of the descriptor's allocation (once a reservation was attempted); the one classified close, recorded as attempted before it is made; the settlement of the presecured charge |
| `giveBack` (a growth that did not publish), `execRelease` | the release of the extra range; one that failed leaves the extra pending and charged. One that raised in `execRelease` is recorded pending first, then propagates with its context: the job is a `HostFailure`, a defect that stops the service |
| `closeBackingCore`, masked end to end | the claim (the entry moves whole into the closing record, `CrNative`); the one native close; `finishClosing`, ONE transaction (subtract the volume reservation, or for a HELD close keep it and move the grant to the held record; KEEP a failing close; mark the record `CrReporting`, which carries the grant); the diagnostics; `endClosing`, ONE transaction releasing the grant and deleting the record |
| `drainService` | closing admission; stopping the workers; joining them; closing every backing; joining the closing records; disposing of every record; the seal; composing the evidence |
| start sequence | stop every started worker; join every started worker; the primary failure propagates |

An exception out of an open or a growth is rethrown composed with its cleanup failures. The cleanup evidence of an open or a growth that is taken is
in its outcome; that of one nobody takes ends the service's scope with the labelled failure.

**The open.** From the moment the file exists until the one transaction that registers it, `execOpen` owns the descriptor on every exit; cancellation
is arbitrated in the registering transaction. It takes the backing-record grant BEFORE anything is created (`secureOpening`), so **an open under
control-account pressure is refused before it touches the platform**; the job's finish releases a grant no exit consumed. `reserveRange` says whether
the native allocation was attempted when it stopped; every stop after it rolls the extra back or leaves a charged pending reservation.

**The close.** The drain check and the claim are one transaction, the wait is in the caller's boundary, the hand-off to the native close is masked,
and a closing backing takes no new borrower. `classifiedClose` is the only caller of `closeFile` in the service, for a registered backing and for a
failed open alike: it closes once, uninterruptibly, **never retried** (nor is an `EINTR`), and says whether the reservation is HELD:

| | The error is returned by `close(2)` | The close raised (the seam's hooks included) |
| --- | --- | --- |
| Linux | released: the kernel always frees the descriptor early in the close (`close(2)` NOTES; `CloseReleasesOnFailure`) | held |
| macOS, any other | held: no documented guarantee (`CloseNotEstablished`). XNU's source is read to release it first; no claim rests on it | held |

A held close keeps the volume's reserved figure (a registered backing: reserved plus pending; an unregistered open: the larger of the allowance asked
and the high-water observed, nothing if no reservation was attempted) and the backing's one control grant in `stHeld` until the service ends, and is
reported as a labelled cleanup failure, a log attribute `reservation=held`, `crReservationHeld` in the `CloseReport` and `snHeld` in the snapshot. The
reporting record of the same close then carries no grant. A held close that finds no presecured record is a defect (`OpenChargeMissing`). A real
failure of `close` cannot be induced on APFS or ext4 inside the approved fixtures, so **the macOS close-error ownership is not qualified**, by the
owner's decision.

**A failed close always ends the service's scope with its typed failure** (`BackingCloseFailed backing errno`, or `BackingCloseRaised backing text`,
the text bounded by `maxHostFailureChars`), whoever asked for the close: the service keeps it inside `finishClosing`, and the `CloseReport` a caller
receives is a **copy** (with the exception's whole text; the service keeps the bounded one). `keepEvidence` is the one keeper of every cleanup note
and failed close, each evaluated when it is kept; it holds at most 64, **counts** one that does not fit or whose charge is refused, and reports the
count at the end as one more labelled failure.

**The counted figure covers what was observed, never the nominal request.** Wherever a step that can change the file's allocation ends, by any exit,
the backing's counted figure (reserved plus pending) and `eAllocated` follow the episode's high-water:

* A failed rollback or release keeps pending everything the file is known to hold beyond the committed reservation (`pendingCovering`: the larger of
  the nominal extra and the observed excess), through a failed retry (which only raises it), a held close and a successful retry. A release that
  SUCCEEDED but whose fresh report still shows the file above the committed reservation leaves the excess pending.
* `eAllocated` is the high-water of the current accounting epoch: a failure raises it, a successful free REPLACES it with the fresh report.
  `eAllocated <= reserved + pending` holds for every backing.
* A successful release whose re-read fails counts the committed reservation: that assumes the truncation the platform reported freed the extra, and
  assumes nothing about a release that failed.
* **Where nothing can be observed** (an exception from the allocation itself, and every later report fails) the nominal extra is the pending charge.
  That is not an upper bound of what the file holds; it is the only figure the service has.
* A lost result (a raise after the effect) can leave the service counting more than the file holds, and never less than it observed; an explicit
  release recovers it.

**The lexical final owner.** `withStorageService` starts the two workers in the caller's group, runs the body, and in its protected final step closes
admission, stops and joins the workers, closes every backing, joins the closes in flight, disposes of every record and rethrows the body's failure
with its context, composed with the drain's evidence; nothing outlives it. A cancellation that arrives during the drain is remembered (the first wins)
and delivered only when the whole drain has finished. Every started worker is stopped and joined on every exit, and the shared admission and the
volume figures are then exactly what they were before the scope. Neither resource collection of [`docs/resources.md`](../../docs/resources.md) can own
a backing's descriptor: both refuse a second thread and never wait for a borrowed member, and this backend needs two workers inside native calls on
one descriptor and a close that **waits** for them.

**The service seals** (`Phase = Running | Closing | Stopped | Sealed`). The last transaction of the drain waits for every closing record to end, reads
the kept failures, releases their charges and the held closes', clears them and sets `Sealed`; `closeAdmission` keeps a sealed service sealed. After
it nothing can commit to the service or charge it, and a later call leaves the snapshot unchanged and the ledger at zero: `submitOpen` is
`ServiceStopped`; every function on a backing finds it closed; a ticket names nothing; `keepEvidence` is a defect (`SealedMutation`). No borrow
release or `finishDelivery` can run after the drain, which waits for the borrowers. The service cannot end, nor its logger be used after its scope,
while a close is in its diagnostics.

**Every container is bounded and charged:**

| Container | Bounded by |
| --- | --- |
| jobs | `maxJobRecords` (32) and the control account |
| queue | `maxQueuedJobs` (8); the ids of live jobs, paid inside the job's record |
| backings, closing records (native and reporting), held closes | the control account, one grant each; a held logger therefore meets pressure (`BusyNow (AccountPressure _)`) |
| evidence | `maxKept` (64), drops counted |
| the volume ledger | one node per volume with a contribution, paid inside `backingRecordBytes`; the node leaves the map at zero |
| busy volumes | one per worker (2); no charge |
| the counters; the stop reason and the latest defect | one machine word each; one bounded, evaluated text each: constants of the service |
| the configuration's qualified names | `maxQualifiedNames` (16) names of 1 to `maxQualifiedNameBytes` (32) bytes of printable non-space ASCII: at most 512 bytes, a constant of the service with no charge a name |

A thread held by a hook, a sink or a callback is covered by a record charged while it is held: the running job, the native or reporting closing
record, or the borrow's count on the job and the entry. A caller waiting to claim a backing is a blocked retry with no record or charge of its own.

**The public functions.** Every submission, `commitBackingGrowth` and `cancelTicket` is one STM transaction; every query is an STM read or pure and
answers copies. No function has an unmasked point between an effect and its record: `withOutcome` and `withUse` commit and release their borrow masked
and run the body unmasked, and `discardTicket` and `closeBacking` are masked end to end.

| Export | Arguments and what validates each | Stopped or sealed; foreign |
| --- | --- | --- |
| `withStorage` | config, the shared admission, a worker group, a logger; the threaded runtime is checked | a refusal to start is `StartFailure` |
| `mkStorageConfig` | the qualified list (walked at most one name past the limit) and the headroom (at least `minHeadroomBytes`, 256 MiB) | pure; `HeadroomBelowMinimum` (first), `TooManyQualifiedNames`, `QualifiedNameEmpty`, `QualifiedNameTooLong`, `QualifiedNameNotPrintable` |
| `stageWrite` | a store and its active transaction | pure; a typed `WriteRefusal` |
| `submitOpen` | the directory (non-empty, at most `maxDirectoryBytes`, no NUL), a store identity, a configuration | `ServiceStopped` |
| `submitRead` | a backing handle (service identity, then id, then phase), a configuration (against the committed allowance), a first page and a count (1 to 256, inside the file) | `ServiceStopped` or `BackingClosed`; `ForeignHandle` |
| `submitWrite` | a backing handle, a staged write (the identity equals the backing's, at most 256 pages, each exactly one page, inside the file, each named once) | the same; a foreign handle is `ForeignHandle` even when the store identity also mismatches |
| `submitGrowth` | a backing handle, a base (the committed allowance) and a target (larger, 1 MiB grid, minimum, offset limit) | the same |
| `submitAbandon`, `commitBackingGrowth` | a backing handle, a growth token (this service's, the current preparation) | `BackingClosed`; a foreign handle or token `ForeignHandle` |
| `submitReleasePending` | a backing handle | `BackingClosed`; `ForeignHandle` |
| `awaitTicket`, `pollTicket` | a ticket (service identity, then id) | a ticket that names no job here (taken, discarded or foreign) is finished at once |
| `withOutcome` | a ticket, a body run over an evaluated outcome. A take while another borrows is a second borrower of the same outcome; one after the outcome is retired answers `Nothing` | `Nothing` (not finished, taken, discarded or foreign); the callback never runs |
| `discardTicket` | a ticket. A queued job is withdrawn and retired at once; discarded while its job runs, it is retired when the job finishes; a borrowed outcome is not discarded (the borrower retires it) | no effect |
| `cancelTicket` | a ticket | `CancelUnknown` |
| `withUse` | a backing handle, an action, run under a borrow | `BackingClosed`; `ForeignHandle`; the action never runs |
| `closeBacking` | a backing handle | a report that closed nothing, with no native call |
| `backingView` | a backing handle | `Nothing` |
| `serviceView` | none | the counts of that state |
| `backingIdentity`, the prepared-growth accessors, `stagedPages`, `stagedTxn`, `writeOutcomes` (a fresh list), `failureCode` (a stable code), the constants | read nothing of any service | pure |

### Tests

`terrain-runtime-tests` (`Test.TerrainRuntime.Storage.*`) owns the deterministic safety cases (see [the suites](../../docs/test_suites.md));
`terrain-storage-probe` is the optional local real-platform qualification, which fills a disposable volume the scripts under `tools/terrain-storage/`
make and **refuses to run anywhere else**.

* **The invariants** (`Lifecycle.invariantProblems`, one pure function over `snapshotOf`, the admission's ledger and the descriptors the seam sees
  open) are checked after every cell of the lifecycle matrix (`Lifecycle`: 6 kinds of work by 4 phases by 8 events, declared once in `declared`),
  every case of the sweeps and every step of the random property (`Classes`). Among them: a growth slot is `GRunning` or `GReleasing` iff exactly one
  live job of that kind exists; an untaken `GrowthPrepared` implies a `GPrepared` slot; the staging and cache charges equal exactly the running and
  held reads'; the borrow counts equal the live borrowers; the queue, running and mutation counts equal the table's; every volume's reserved figure
  equals the contributions of its backings, closing records and held closes; the control charge equals the records'; admission open implies both
  workers alive, and running jobs never exceed the workers alive.
* **The oracle of physical truth** (in the same function) holds the service's figures against the adapter, independently of the service's own
  bookkeeping: every open descriptor is named by exactly one record (a held record names one only when no live record does, since a descriptor number
  can be reused), and for every volume the counted figure is at least what those descriptors physically hold, and at least the sum, over every file
  not cleanly released, of the largest allocation the adapter reported since that file's last successful allocation-changing call. It applies only
  when no worker is inside a step, and files are tracked by incarnation, not by descriptor number.
* The sweeps inject every native step that changes an allocation with every exit, under both platform facts about a failed close. A new native call,
  export, charge kind or work kind needs its row: the suite reads the module's export list from its source (`Boundary`) and the tables are total over
  their types.
* **Waits are observed, not timed**: a negative ("the close has not returned") is shown by observing the waiting thread blocked in its transaction
  (`awaitBlockedInStm`), never by a timeout. The only timers are the probe's two bounded polls (50 ms, at most 200) for APFS's lazy reclamation. The
  probe reads free space only through a descriptor it opened before anything was allocated.

## The test seam library

`library testing` (`Hetoimasia.Terrain.Runtime.Testing`, public, for test suites only) builds a `StoragePort` with a seam of a test's own
(`storagePortWithSeam`): hooks the storage workers run immediately before and after each native call, over an adapter whose answers a test may
replace. The service, its owner and the storage backend are the production ones; **an application uses `storagePort`**. Only `lua-engine-tests`
depends on it; this package's own suite reaches the seam directly.

## Consumers

The Lua request endpoint attaches through the settlement seam. A consumer's view adapter supplies view demand and consumes snapshots. The package owns
each arena's session-only reserved store; cross-run saves, root recovery and a public save format are not part of it, nor are input, camera and
picking implementation, GPU upload and retirement, arena artwork, general gameplay state and `api.state`.
