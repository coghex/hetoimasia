# Staged read charges design

A read the terrain service has answered waits for its host's grant. #859 measured what the
service keeps for it meanwhile: every read keeps more than it is charged. #859 closed as that
audit; its pull request (#860) was closed unmerged and its branch kept. This design says
what a waiting read must keep, what it can drop, and what it should be charged.

Design state: `ready`. The two figures are owner decisions of 2026-12-07 (D-1, D-2).

## Slices

- [x] SRC-1. Slim a staged read's waiting record — [#863]
- [x] SRC-2. Charge a read's record 384 bytes — [#864]
- [x] SRC-3. Charge a column for the runs its answer can hold — [#865]

## What was measured

`Test.TerrainRuntime.WaitingFootprint` (#859, on the kept branch
`issue-859-staged-read-waiting-footprint`), bytes kept while the grant is withheld. The charge
is the model's command record (128 + 32 per region, staging bank) plus the service's record of
the request (160, retained bank). A regional snapshot has the 160 alone.

| Read | Kept, direct / preparing host | Charged |
| --- | ---: | ---: |
| cell, 1 region | 784 / 824 | 320 |
| surface, 1 region | 800 / 840 | 320 |
| knowledge, 1 region | 664 / 704 | 320 |
| column, 1 level, 1 run | 880 / 920 | 320 |
| column, 8,192 levels, 1,024 runs, 257 regions | 125,792 / 125,832 | 8,512 |
| regional snapshot, 1 region | 384 / 424 | 160 |
| regional snapshot, 256 regions | 14,664 / 14,704 | 160 |

These figures are upper bounds. The walk counted data the record shares with records that are
charged separately: a regional snapshot's region list is also the model's hold (64 bytes a
region, staging bank), and a read's coverage maps are also the model's interests. SRC-1 sets the
boundary that leaves them out.

## What a waiting read must keep

Sizes are heap words of 8 bytes, counted from the data declarations: one header word for each
constructor and one word for each field. A strict field of one machine word is stored in its
record.

| Kept | Why | Words | Bytes |
| --- | --- | ---: | ---: |
| The request record (`Req`) | identity, endpoint, lease, client and arena: cancellation and settlement | 13 | 104 |
| The staged tag: content revision, knowledge revision and the delivery, in one constructor | coherence: an answer is offered only at the revisions it was read at | 4 | 32 |
| The prepared settlement, for a preparing host only | settlement: the arbitration runs it and nothing else | 3 | 24 |
| The command | a stale answer is computed again from it | 3 to 9 | 24 to 72 |
| The answer, apart from a column's runs | settlement | 6 to 12 | 48 to 96 |
| Each run of a column's answer | settlement | 12 | 96 |

The command is 6 words for a cell or a cell's knowledge, 5 for a surface, 9 for a column and 3
for a regional snapshot (its hold alone). The answer is 9 words for a cell, 10 for knowledge, 12
for a surface, 6 for a column before its runs, and 8 for a regional snapshot's wrapper. A run is
its list cell, the run, its range and its cell, three words each: the kernel's existing
`returnedRunBytes` (96). A material's name belongs to the arena's palette and is shared, as that
contract already says, so it is not the record's.

## What it can drop when the answer is staged

| Dropped | Bytes today | Why nothing is lost |
| --- | ---: | --- |
| The demand list with each region's coverage map | about 150 to 240 a region | It is read only while the request waits for its regions. If the answer goes stale the request is admitted again, and that path already computes the demand from the command (`demandFor`). A surface is the exception: it is admitted again with the demand its gather had found, one tile, rebuilt from the column and the level of the top its previous answer found (level 0 for a column with none). |
| A regional snapshot's list of regions | 56 a region | The snapshot names its regions and is never computed again. The settled record already drops the list. |
| The staged record's own copy of the arena, its creator basis and its second delivery form | about 90 | The request record holds the arena. A read has no creator basis. One delivery form is kept, as #842 decided for the edited read: the answer, or the prepared settlement. |

Part of what is dropped is shared with the model's hold and interests, which keep and charge
it themselves. Dropping the record's own reference makes what the record keeps exactly the table
above.

The count of regions the model charges comes from the command in constant time (1 for a cell, a
surface and a cell's knowledge; the span of a column's range), as the settled record already
takes it. Cancellation releases the model's records by request and the hold by its identity, and
reads nothing that is dropped.

## The charge rule

One rule for the service's record of a read, in the retained bank:

**128 + 128 × units + 96 × runs.**

- **Units.** Two for a cell, a surface, a cell's knowledge, a column and a regional snapshot, so
  the record is charged 384 where it is charged 160 today, from admission until its answer is
  settled. A settled record is charged as today: nothing for the four reads the model still
  charges, 160 for a regional snapshot's until it is taken. The edited read keeps #842's units: one
  for each region named and one more for a preparing host.
- **Runs.** A column only. From admission until its answer is settled the charge counts the most
  runs the answer can hold: the levels asked, at most the returned-run limit (1,024). When the
  answer is settled it counts none. It is not lowered when the answer is staged.
- The model's command record (128 + 32 per region demanded, staging bank) does not change.
- No reader credit and no bank changes.

Derivation: 96 is the kernel's bound for one answered run. 384 is three of the 128-byte units
#842 uses. Alone it covers the largest fixed record (304) with 80 bytes spare and a regional
snapshot's (256) with 128. The model's command record pays for the model's own record of the
request and is not counted towards this one. A preparing host adds 24 bytes, inside the fixed
part, so these reads need no separate charge for it. #842 needed one because the edited read's direct form stores the
answer in the record itself.

## Read by read

Bytes the slimmed record keeps, direct / preparing, against the charge of the service's record
alone. The model's command record is charged besides, unchanged.

| Read | Kept | Charge | Before |
| --- | ---: | ---: | ---: |
| cell | 256 / 280 | 384 | 160 |
| knowledge | 264 / 288 | 384 | 160 |
| surface | 272 / 304 | 384 | 160 |
| column, 1 level, 1 run | 352 / 376 | 480 = 384 + 96 | 160 |
| column, 8,192 levels, 1,024 runs, 257 regions | at most 98,560 / 98,584 | 98,688 = 384 + 98,304 | 160 |
| regional snapshot, 1 or 256 regions | 232 / 256 | 384 | 160 |

A surface keeps the level of the top its answer found, so that an answer gone stale is asked
for again with the demand its gather had found; a preparing host keeps it as one value, 8 bytes.

A regional snapshot keeps its footprint, which its charge becomes at settlement, as one value of
8 bytes for both hosts: a preparing host's prepared value need not keep the snapshot. Its staged
tag needs neither revision, since it is never computed again, so the record may come out smaller.

The measured column fixture alternates stone and air; an air run is 72 bytes, so it would keep
86,272 / 86,296.

## Decisions

### D-1. A read's record is charged 384 bytes

Owner, 2026-12-07 (option A2, figure F1). The service's record of a cell, surface, knowledge,
column or regional snapshot read is charged 384 bytes in the retained bank, two units, where it
was charged 160, from admission until its answer is settled. The edited read keeps #842's units.

It replaces the 256 chosen earlier the same day. That figure counted the model's 160 towards the
service's record, but the model's charge pays for the model's own record. Alone, 256 is up to 48
bytes less than a cell, knowledge or surface record keeps, and leaves a preparing host's regional
snapshot nothing spare.

### D-2. A column is charged 96 bytes for each level it asks, until it is settled

Owner, 2026-12-07 (figure F2, option A; then option K). A column read's record is charged 96
bytes for each level asked, at most 1,024, from admission until its answer is settled, and
nothing for them after.

K replaces the lowering to the runs answered at staging, chosen earlier the same day. A staged
answer can go stale and be read again with more runs. A read that had given bytes back would
have to wait for them, and the commands that hold them can be later ones of its own arena,
which wait for it. Every record reserves at admission and keeps its reservation so that no wait
adds to a full bank; a column now does the same.

Accepted with it: a column read of 1,024 or more levels holds 98,688 bytes from admission until
it is settled. With one arena and nothing else in the 16 MiB retained bank, 169 such reads can be
outstanding together, in flight or waiting for a grant, and the next is refused busy, as any
request the bank cannot fund is. A column of 64 levels holds 6,528, so the default 256 command
slots fill before the bank does. Before, nothing counted those bytes.

Unchanged by both: the model's command record, every reader credit and every bank. These reads
have no separate charge for a preparing host.

Not chosen: holding the reader credit until the grant, which changes the reader credit; keeping
160, which no slimmed record fits; 384 for the four reads the model also charges and 256 for a
regional snapshot, which leaves a preparing host's snapshot nothing spare. For a stale column
that had lowered its charge: letting later commands of its arena pass it, which makes a read's
answer depend on memory pressure; failing it busy, which fails an admitted read for capacity.

Not in this design: before its answer is staged, a request keeps its demand list, about 150 to
240 bytes a region against the model's 32. #859 did not measure that state.

## Delivery plan

### SRC-1. Slim a staged read's waiting record

The drops above and one delivery form. No figure changes. It brings the measuring harness from
the kept branch and sets its boundary: the record and the answer it keeps alive, leaving out
what is shared with the model's charged holds and interests and what the arena's palette holds.
Each example asserts that the record keeps no more than this design's figure for it; the
comparison with the charge stays a printed report. If a record keeps more than its figure, stop
and bring the breakdown. No open prerequisite.

### SRC-2. Charge a read's record 384 bytes

D-1. The examples for a cell, a surface, knowledge and a regional snapshot assert that the record
fits its own charge, the model's not counted, for both hosts. Depends on SRC-1. The unit is #842's, which has merged.

### SRC-3. Charge a column for the runs its answer can hold

D-2: reserve at admission, release at settlement. The column examples assert the fit at the
smallest and largest request. Depends on SRC-2.
