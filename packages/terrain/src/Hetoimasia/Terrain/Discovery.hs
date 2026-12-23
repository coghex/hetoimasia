-- | Compressed knowledge and resumable discovery over source plus replacements: the
-- pure model behind underground fog of war (TRA-19).
--
-- The model decides and records; it performs nothing. It has no I/O, thread,
-- clock, mutable registry, Lua, graphics or game dependency. A later store
-- (TRA-20) encodes its records, and a later terrain owner (TRA-22) holds the
-- committed value, supplies the arena and revision authority and publishes
-- candidates; neither exists here.
--
-- = Three separate meanings
--
-- * /Terrain/ is what a cell holds: the immutable "Hetoimasia.Terrain.Source"
--   plus the replacements this model retains: removed cells, cells narrowed
--   to a corner mask and the exact cells a replacement places. A removal and a
--   narrowing only enlarge empty space (clearing corner bits never raises a
--   surface), so a source component stays a connected subset of the larger space
--   after them. A replacement can add solid. 'stageReplacement' accepts it only
--   when a local detour test shows the space it touches stays connected, and
--   otherwise answers 'MaySeal'; the separate entry of a closure ('beginClosure')
--   then works the space out again from the terrain.
--
-- * /Residency/ ("Hetoimasia.Terrain.Residency", "Hetoimasia.Terrain.Resident")
--   is which detail is materialized. Loading, eviction, camera motion and cutaway
--   changes never grant knowledge, and knowledge never pins detail.
--
-- * /Knowledge/ is what the player has discovered. It belongs to a connected
--   class of empty space (see below) and is retained by compressed identity.
--   Known /solid/ and known /void/ are separate facts: the solid face of a ramp
--   is known when it is exposed to known empty space, the empty space above the
--   ramp only when its own class is known ('CellKnowledge', 'presentation').
--   Generic fog is presentation only and never changes occupancy, a logical
--   query or connectivity.
--
-- = Initial knowledge
--
-- The initial known set is exactly the compiled source's exterior
-- classification ("Hetoimasia.Terrain.Connectivity".'Hetoimasia.Terrain.Connectivity.isExterior'):
-- components connected through positive-area openings to the upper Z boundary.
-- It is computed from the compiled source without flooding sky, preloading an
-- exterior cave or using a fixed Z threshold. Every other component starts
-- unknown, and a sealed space stays unknown whatever is queried, resident or
-- raw-edited.
--
-- = Over a function source
--
-- 'mkFunctionEnv' builds the environment over a function source
-- ("Hetoimasia.Terrain.Generated") without calling its functions. Ground is the caller's: the
-- packed chunks it supplies ('withChunk'), each with its pockets ("Hetoimasia.Terrain.Pockets")
-- worked out once when it is wrapped ('groundChunk'). A cell the stated levels and its column's
-- sky level settle needs no chunk, nor does one an air run or an exact run fixes; any other read
-- of a chunk not supplied suspends the operation naming it ('LookupChunk'), stages nothing, and a
-- batch that meets one returns no candidate ('Stalled'). The chunks read are traced
-- ('readChunks'), and they are not provider reads: no figure charges them.
-- 'mkFunctionEnvWithSkies' is the same environment taking no sky level from the source, so that no operation over it calls the
-- sky-level function: a column's level is one given, or one a supplied chunk keeps ('groundChunk' keeps those of its own columns
-- and of the columns across its sides), and an operation that reads a tile between the stated levels whose column has neither
-- suspends naming the tile's chunk. 'queryCell' needs the levels of the tile's column and the four beside it.
--
-- The void of an untouched cell is open sky ('SkyNode') or its chunk's pocket ('PocketNode').
-- Open sky is known, has no record and is never joined: a class that meets it is made known.
-- A pocket with no record is known exactly when it touches the sky. A connection to covered
-- ground joins that cell's pocket, and pockets are joined to each other only by the edits that
-- reach them, so a dig into a cave discovers the pocket on its side of a chunk face alone. A
-- replacement is never 'MaySeal' and no closure is begun; the voids it leaves keep their nodes,
-- and a void it leaves in the sky stays open sky: a run that names no node at an untouched open-sky
-- position reads as open sky, so the void is known at once and nothing records the sky. Such a void
-- stays open sky, and known, even once placed solid boxes it in. There is no compiled component: the
-- whole-component readers answer 'UnknownComponent'. A region is planned cell by cell with no chunk ('planRegionKnowledgeOf'), or by
-- runs, every column on its own, from the chunks supplied ('planRegionColumns').
-- A record may name a pocket; replay checks the name's shape ('pocketNameValid').
--
-- Where the source states air below its lowest level ('Hetoimasia.Terrain.Generated.BelowAir'), that air is one space of the
-- whole world, held as a pocket whose name is reserved. It is unknown with no record (known where the lowest level is the
-- highest), and no chunk is read, wanted or asked for below the lowest level. Every void there is that space, however an edit
-- made it. An edit meets it by its obligation, and untouched ground by that of the chunk that holds the lowest level: open sky
-- there makes it known, and a pocket that opens downward there is joined to it or made known with it. Blocks that close part of
-- it off do not split it.
--
-- = Processing a chunk
--
-- 'stageChunk' processes one chunk of a function source, staged like an edit, and changes no terrain. A chunk is recorded as
-- processed ('KeyProcessed', with the faces its pockets open on) exactly when one of its pockets has an opening on a face, its
-- open sky meets the space below the lowest level, or it was wanted; any other chunk stores nothing. Its obligation, in the
-- queue edits use, compares each face it shares with a chunk processed before it where both open, joining hidden pockets that
-- connect across it and making known a hidden one that meets a known one (known space is never joined), and then settles each
-- of its pockets that opens onto an unprocessed chunk above or below: a known one makes that chunk wanted ('KeyWanted'), and a
-- hidden one remembers the ask in its link record ('Ring'). Only the untouched ground's pocket answers decide which pockets
-- connect. 'queryChunk' and 'queryWanted' read those records.
--
-- Over a function source each link record of a hidden class names the next of its class, so a class's records form one ring
-- ('RecLink'). The obligation whose step makes a class known puts its ring on a list of members owed a visit ('RecOwed'), and
-- stays queued until the list is empty; a visit writes the wants its member remembered and takes it off the list. The package
-- README states the contract.
--
-- = The forest
--
-- A node is a source component ('SrcNode'), a run of air levels of one column
-- ('RunNode') or the void of one narrowed cell ('CellNode', named by its own level,
-- so equal adjacent masks share a storage run and keep separate voids). Joining two classes records a child pointer and rewrites
-- the larger class's root, which holds the class size and whether it is known.
-- A class is known when it holds an exterior component or has been joined to
-- known space, so joining a known class to an unknown one makes every member of
-- the unknown class known in one record: a source range, a family of parameters
-- joined by an earlier removal, many removed runs. A range of repeated
-- components is never enumerated and uninvolved members of a family are never
-- merged because their bounds overlap; only the components a removal's faces
-- actually reach are joined. Union by size bounds a chain by 'maxLinkChain'.
--
-- Air runs keep their identity across edits: a run whose lower end moves, or
-- two runs a new removal bridges, are joined to the run that takes their place
-- in the same candidate, so no alias is left naming a vanished run. A narrowed
-- cell keeps its node through every later edit of the cell, and an air
-- replacement of it joins that void.
--
-- = Replacing observed cells
--
-- 'stageReplacement' gives observed cells their exact final cells in one candidate: up to three over a function source, one or
-- two over a recipe. All are resolved against one base, in any input order. A malformed request is refused from the
-- request alone ('PlaceInvalid'), an observed cell that differs from the cell the records resolve is
-- 'PlaceStale', a request whose final cells equal the resolved ones is 'PlaceUnchanged' (no
-- candidate, obligation or revision), and only a matched request that changes a cell and adds solid
-- is put to the detour test, over a recipe alone. A record the provider has not supplied suspends the request.
--
-- /Exact corner contents./ Over a function source an observed or a final cell may hold them ('CornerExact'), and so may the
-- runs the records keep: an observation matches only the same material and fill at every corner. A change of material or fill
-- alone advances content once, keeps the void with its node and its knowledge, and makes no obligation, since the shape is the
-- same. Over a recipe such a request is malformed, a run holding them is refused as malformed wherever it is read, and a
-- closure's private records are refused with them.
--
-- /The detour test./ In the union of the clipped 3 x 3 x 3 neighbourhoods of the changed cells, the
-- voids before and after are flooded, joining two across a face only over positive area. Every old
-- component that keeps positive volume in the final terrain must keep all of it in one final
-- component, which reaches the sky when the old one did. The sky is the upper boundary of the
-- world alone, and separate openings never join through it. A source edit that only adds void is
-- not tested. The test is conservative: a detour outside the window is not seen.
--
-- /Identity./ A void that survives keeps the node it had, so knowledge survives with it. A void
-- with no old void to keep starts unknown under a fresh node named by the new content revision
-- and its cell ('BornNode'), and a full solid has no void. Knowledge advances once, when positive
-- volume is newly known. The retained 'RunValue' of a level names its node only when its key does
-- not imply it. From the first replacement ('hReplaced') every void that no edit has a node for is
-- named by its birth, so a void opened again where one died never reads the old void's record.
--
-- /Cost./ At most three run records and one obligation are written for each changed cell, and nothing
-- is joined: the faces of a changed cell are inspected later, against the cells then current, and an
-- obligation whose cell has since been restored or filled simply finishes.
--
-- = Closures
--
-- 'beginClosure' answers exactly as 'stageReplacement' does for every request of one or two cells that entry does not
-- answer 'MaySeal', and writes no private record; more cells are malformed to it, whatever the ground. For a 'MaySeal' request it starts a preparation
-- that 'stepClosure' continues, one allowance at a time, until one candidate is complete
-- ("Hetoimasia.Terrain.Internal.Discovery.Closure"); 'stageClosure' runs it whole. Between steps
-- everything is in private records served by key ('WorkProvider'), which no query, plan, operation
-- or replay of the base reads. A dropped preparation leaves the base as it was.
--
-- The candidate rebuilds the changed cells and every old void they or the neighbours they connect
-- to belong to. Its classes are the connected voids of the final terrain there; each is new, known
-- exactly when it reaches the sky or shares positive volume with old known void, so discovery is
-- complete there at publication. Obligations of rebuilt cells are finished; others are kept.
-- Knowledge advances once when a known class holds void that was not known.
--
-- A history that holds a closure ('hRebuilt') resolves a tile no run covers through the area that
-- holds it ('fetchArea') before its source component. There one rule bounds the forest: no chain is
-- longer than 'maxClosureChain', and a root counts at least 2^hops of each chain beneath it and no
-- more members than its class has records. Replay keeps it, every join does by construction, and a
-- closure over a history whose surviving links break it is refused.
-- So removal, narrowing, certified replacement and discovery keep their figures in every closure
-- history that is accepted: each void they name costs at most that one lookup and 63 records of a
-- chain and its root.
--
-- There the whole-component readers answer from the current terrain: 'queryComponentParts' gives
-- the classes of the cells of the component whose void still shares volume with the source's,
-- 'queryComponentKnown' holds when there is at least one and all are known, and
-- 'queryKnownBoundary' pages the faces of the known ones, split wherever what lies across differs,
-- from a position counted in grid boxes. They read every record. A region of such a history is
-- planned by 'planRegionKnowledgeCells', cell by cell. A history with no closure keeps the
-- component's one class and the compiled boundary.
--
-- = Removal and its obligation
--
-- 'stageRemoval' produces one complete candidate delta: the canonical removal
-- and a retained /obligation/ naming the cell. Neither half applies alone (the
-- candidate is one value). The obligation holds the connections the removal
-- introduces: the cell's own old void and its six faces, where the full-air cell
-- meets a neighbour's portals over positive area (shared with
-- "Hetoimasia.Terrain.Opening"; edge and point contact never connects) and the
-- upper boundary of the world. Removing air or an already removed cell is
-- 'NoChange': no history, no obligation, no revision. 'stageNarrowing' stages the
-- same paired candidate for a cell limited to a corner mask: validity is decided
-- by the narrowing transition on the cell this model resolves from its own records
-- ('NarrowRefused' stages nothing), the new void is joined to the void the cell
-- held, and the faces are resolved against what both cells hold when each is
-- inspected, so edits made before earlier obligations drain stay sound. A target
-- of mask 0 is a removal. The existing
-- "Hetoimasia.Terrain.Changes" functions are unchanged and their result is not
-- this model's authority; 'retainedRemovals' converts the other way, as air runs
-- alone, for the consumers that read every interval as air, and
-- 'retainedReplacements' reads every run in the tagged form of the overlay.
--
-- A raw removal inside a sealed unknown space records its connections and joins
-- its own classes but joins no known class, so it reveals nothing. A later
-- opening from known space joins the whole modified class and discovers it.
--
-- = Discovery batches
--
-- 'stepDiscovery' inspects connections of the oldest unfinished obligation, one
-- /structural update/ per connection: one neighbour found by exact geometry, at
-- most one pair of classes joined, and the obligation's progress. It performs at
-- most the validated 'limitBatchUpdates' (1 to 64) updates and returns a
-- candidate with the continuation implicit in the obligation record. Every
-- connection is inspected once and against the state at inspection time, so a
-- connection adjacent to an already known or already expanded region is joined,
-- a known class reached through two fronts is joined once, and reaching sky ends
-- only the outward branch: no obligation is dropped because another front found
-- an exit. An obligation is /unseen/ before its first connection, /pending/
-- while partly inspected and /expanded/ (deleted) when finished; none of the
-- three is the same as the knowledge of the class it touches, and an unfinished
-- obligation inside a known class is still inspected.
--
-- Completion means no unfinished obligation: the connected space and its exposed
-- boundary are then known by identity, with no cell, boundary tile or resident
-- detail enumerated or required.
--
-- = Exposed boundary knowledge
--
-- It is derived, not copied per chunk. 'queryCell' resolves a tile's solid
-- knowledge from exact contact geometry (a known void whose portal lies over the
-- tile's solid face section by positive area, the tile's own known void, or the
-- sky above the top level), and 'queryKnownBoundary' gives a known component's
-- compressed boundary faces one bounded page at a time: a page scans at most
-- 'limitBoundaryFaces' boxes of the component's class and returns at most as many
-- faces, with the position of the next page, and its accounted bytes are charged
-- before it is built. A chunk reloaded later resolves the same answer from the
-- retained records alone, with no per-chunk marker.
--
-- = Regions
--
-- 'planRegionKnowledge' and 'assembleRegionKnowledge' give what 'queryCell'
-- answers for every cell of one region as compressed column runs, evaluating
-- 'queryCell' only where the answer can vary (see
-- "Hetoimasia.Terrain.Internal.Discovery.Region"): a pure, read-only addition
-- that changes no semantics, record or obligation.
--
-- = Records, windows and missing data
--
-- All retained state is plain data in "Records"-style keys: removed runs, forest
-- links and roots, and obligations, plus a small resident 'Header' (authority,
-- the oldest and next obligation sequence, accounted bytes). An operation reads
-- through a 'Provider', a bounded window, never the whole history. A record the
-- provider has not supplied suspends the operation with its obligation intact
-- ('EditSuspended', 'Stalled', 'HaltSuspended', 'MissingRecord'); it is never read
-- as absent, as air, as newly forgotten fog or as proof that no connection
-- exists. A confirmed 'Absent' record is a different fact. The model never
-- regenerates pristine source state in place of a record it was not given.
--
-- = Authority and publication
--
-- A candidate names the 'Authority' it read: the arena incarnation (an
-- 'Hetoimasia.Terrain.Residency.ArenaId') and the content, knowledge and store
-- revisions. __The revision rule__ is stated once: content advances exactly when a
-- candidate changes terrain (an applied removal); knowledge advances exactly when a
-- candidate makes known space that was not known (a class becomes known, or a cell
-- joins a known class: an extended or bridged run, a known old void), and never
-- decreases; store advances on every candidate (obligation progress and unions that
-- change no knowledge). A reader that keyed a derived result by the knowledge
-- revision is stale as soon as the retained revision differs, one keyed by content
-- when terrain changed; a stale reader keeps the old immutable value, correct for the
-- authority it names, and a stale holder of a candidate is refused. 'applyCandidate' accepts it only against exactly that authority, so
-- a candidate from a closed incarnation, or one made stale by an applied
-- candidate (a frontier-only one included), is refused and applied nowhere. A
-- candidate says whether it changes terrain (content revision), knowledge
-- (knowledge revision) or neither (frontier or union maintenance, store
-- revision only). Revision and sequence arithmetic is checked and refuses on
-- overflow. Staging is not publication: values are immutable, a discarded
-- candidate leaks nothing, and atomic publication, file writes and cancellation
-- belong to TRA-20 to TRA-22. Retention here is session semantics, not a save
-- or crash-recovery promise.
--
-- = Limits and accounting
--
-- 'DiscoveryLimits' are validated: a figure outside its range, or too small for
-- one minimal progress step, is refused by field and never clamped. An
-- 'Allowance' can only tighten them per call. Every resource is charged through one
-- function (a provider read, a staged write and the output of a query page are each
-- a charge), checked against every cap before the work happens, and the reported peak
-- is read from the same state, so a rejected or suspended attempt reports what it had
-- been charged. Costs are conservative accounted
-- bytes and counts (a model counter proves neither final encoded pages nor
-- process RSS): keys, aliases, boundary-free obligations, container overhead and
-- scratch are charged; the shared compiled source is charged once, to the arena
-- ('envSharedBytes'), never to a candidate. A step that cannot fit is refused
-- with the resource and leaves the prior value and every obligation intact;
-- pending capacity never reads as completion. The integration envelope is P-15's
-- 64 MiB edit bank (48 MiB record caches, 8 MiB staging, 8 MiB control), at most
-- 4 MiB of RAM and 1 MiB of encoded pages per later store transaction, and at
-- most 64 structural updates per batch; the model can stop below 64 when its
-- allowance is tighter, and exact page charges and bank enforcement are later
-- slices.
module Hetoimasia.Terrain.Discovery
  ( -- * Limits
    DiscoverySpec (..)
  , LimitField (..)
  , LimitError (..)
  , DiscoveryLimits
  , mkDiscoveryLimits
  , defaultDiscoveryLimits
  , limitBatchUpdates
  , limitInspectedRecords
  , limitDeltaRecords
  , limitDeltaBytes
  , limitScratchBytes
  , limitPendingObligations
  , limitRetainedBytes
  , limitBoundaryFaces
  , Allowance (..)
  , allowanceOf
  , maxBatchUpdates

    -- * Worst-case costs
  , maxLinkChain
  , maxClosureChain
  , controlRecordBytes
  , worstEdgeReads
  , worstEdgeWrites
  , worstEditReads
  , worstEditWrites
  , worstNarrowReads
  , worstNarrowWrites
  , placeCellReads
  , worstPlaceReads
  , worstPlaceWrites
  , certificateScratchBytes
  , worstPlaceScratch
  , placeReadsOf
  , placeWritesOf
  , placeDeltaBytesOf
  , placeScratchOf
  , maxRecordBytes
  , headerBytes
  , minimumDeltaBytes
  , minimumScratchBytes
  , minimumRetainedBytes
  , minimumBoundaryFaces
  , boundaryFaceBytes
  , traversalBytes
  , boundaryPageBytes
  , boundaryQueryScratch

    -- * The environment
  , Env
  , mkEnv
  , envLimits
  , envSharedBytes

    -- * Over a function source
  , mkFunctionEnv
  , mkFunctionEnvWithSkies
  , GroundChunk
  , groundChunk
  , groundChunkPockets
  , Ground
  , noGround
  , withChunk
  , groundRegions

    -- * Records
  , Node (..)
  , pocketNameValid
  , Area (..)
  , Boundary (..)
  , RunBody (..)
  , RunValue (..)
  , plainRun
  , plainFloor
  , runRetained
  , bodyRetained
  , validRun
  , touchingRunsJoin
  , runRecord
  , recordRun
  , RecordKey (..)
  , Record (..)
  , Root (..)
  , Link (..)
  , Ring (..)
  , noRing
  , askUp
  , askDown
  , linkOf
  , linkRecord
  , Own (..)
  , obligationOf
  , Todo (..)
  , edgeCount
  , ChunkTodo (..)
  , chunkTodoPlausible
  , Authority (..)
  , Header (..)
  , pendingObligations
  , Lookup (..)
  , Fetch (..)
  , Provider (..)
  , recordProvider
  , entryBytes

    -- * Failures
  , Integrity (..)
  , Capacity (..)
  , Refusal (..)
  , Unresolved (..)
  , Observed (..)

    -- * Staging
  , Candidate
  , candidateBase
  , candidateNext
  , candidateWrites
  , candidateTerrain
  , candidateKnowledge
  , candidateFrontierOnly
  , candidateReport
  , candidateEdited
  , Report (..)
  , StageOutcome (..)
  , stageRemoval
  , stageRemovalTraced
  , NarrowOutcome (..)
  , stageNarrowing
  , stageNarrowingTraced
  , PlaceOutcome (..)
  , stageReplacement
  , stageReplacementTraced
  , replacementSeals
  , ChunkOutcome (..)
  , stageChunk
  , stageChunkTraced
  , Halt (..)
  , Step (..)
  , stepDiscovery
  , stepDiscoveryTraced
  , ReadSet (..)

    -- * Closures
  , ClosureOutcome (..)
  , ClosureStep (..)
  , ClosureMissing (..)
  , ClosureUnfinished (..)
  , closureOpen
  , ClosureTaken
  , takenAfter
  , takenWrites
  , closureOutput
  , closureCandidate
  , beginClosure
  , beginClosureTraced
  , stepClosure
  , stepClosureTraced
  , stepClosureWithin
  , stageClosure
  , sealingEdited
  , WorkKey (..)
  , WorkRecord
  , recordBounds
  , WorkFetch (..)
  , WorkLookup (..)
  , WorkProvider (..)
  , WorkWrite
  , Backing
  , emptyBacking
  , applyWork
  , backingProvider
  , workBytes
  , workWriteBytes

    -- * Retained state
  , Retained
  , newRetained
  , retainedHeader
  , retainedRecords
  , retainedProvider
  , retainedBytes
  , retainedRemovals
  , retainedReplacements
  , retainedExactRuns
  , retainedFromRecords
  , ApplyError (..)
  , applyCandidate

    -- * Knowledge
  , VoidKnowledge (..)
  , SolidKnowledge (..)
  , CellKnowledge (..)
  , Presentation (..)
  , presentation
  , queryCell
  , queryRemoved
  , queryResolvedCell
  , queryComponentKnown
  , queryComponentParts
  , BoundaryPage (..)
  , BoundaryCursor
  , boundaryStart
  , queryKnownBoundary
  , queryNodeClass
  , queryCellClass
  , ObligationState (..)
  , queryObligation
  , ChunkState (..)
  , queryChunk
  , WantedPage (..)
  , queryWanted

    -- * Regions
  , regionColumns
  , regionHaloColumns
  , regionReadLevels
  , KnowledgePlan
  , planRegionKnowledge
  , planRegionKnowledgeOf
  , planRegionKnowledgeCells
  , ColumnPieces
  , planRegionColumns
  , columnTiles
  , planOfColumns
  , planRegion
  , planTiles
  , planClasses
  , planPieces
  , planPerLevelTiles
  , RegionKnowledge
  , assembleRegionKnowledge
  , mkRegionKnowledge
  , regionKnowledgeRegion
  , regionKnowledgeClasses
  , regionKnowledgeColumns
  , regionKnowledgeAt
  , regionKnowledgeColumn
  , regionKnowledgeUniform
  ) where

import Hetoimasia.Terrain.Internal.Discovery.Closure
import Hetoimasia.Terrain.Internal.Discovery.Core
import Hetoimasia.Terrain.Internal.Discovery.Grid (recordBounds)
import Hetoimasia.Terrain.Internal.Discovery.Work
  ( Backing
  , WorkFetch (..)
  , WorkLookup (..)
  , WorkKey (..)
  , WorkProvider (..)
  , WorkRecord
  , WorkWrite
  , applyWork
  , backingProvider
  , emptyBacking
  , workBytes
  , workWriteBytes
  )
import Hetoimasia.Terrain.Internal.Discovery.Limits
import Hetoimasia.Terrain.Internal.Discovery.Records
import Hetoimasia.Terrain.Internal.Discovery.Region
