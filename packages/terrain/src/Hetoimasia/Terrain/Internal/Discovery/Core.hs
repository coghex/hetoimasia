-- | The pure discovery state machine: paired removal staging, bounded
-- discovery batches, knowledge queries and replay.
--
-- See "Hetoimasia.Terrain.Discovery" for the contract. This module holds the
-- mechanism; its types are re-exported there with their constructors withheld.
--
-- == The model in one paragraph
--
-- The compiled source gives every empty space a canonical 'Node' and the set of
-- initially exterior (known) components. A removal makes a full-air cell: its
-- run of air levels is one node. A narrowing limits a cell to a corner mask of
-- its own material: the cell's void is a node of its own, named by its level, so
-- equal adjacent masks share a storage run and keep separate voids. The six faces
-- of the edited cell plus its old void are the connections the edit introduces.
-- Those connections are an /obligation/ staged together with the edit. A discovery batch inspects them
-- one connection at a time (a /structural update/): the neighbour's component is
-- found by exact portal overlap, and the two classes are joined in a union-find
-- forest whose roots carry whether the class is known. Knowledge therefore
-- belongs to a connected class, and joining a known class to an unknown one makes
-- the whole of the unknown class known in one record, however many source
-- components, ranges or removed runs it holds. Nothing here floods sky, visits a
-- boundary tile or instantiates an empty cell.
--
-- State, ownership and lifetime: none. Every value is immutable; every function
-- is pure. The later owner holds the 'Retained' value (or the store that
-- replaces it), supplies the arena and revision authority, and publishes a
-- 'Candidate' by applying it.
module Hetoimasia.Terrain.Internal.Discovery.Core
  ( -- * Environment
    Env
  , mkEnv
  , envLimits
  , envSharedBytes
  , envConnectivity

    -- * Failures
  , Integrity (..)
  , Capacity (..)
  , Refusal (..)
  , Unresolved (..)
  , Observed (..)

    -- * Candidates
  , Candidate
  , candidateBase
  , candidateNext
  , candidateWrites
  , candidateTerrain
  , candidateKnowledge
  , candidateFrontierOnly
  , candidateReport
  , Report (..)

    -- * Staging
  , StageOutcome (..)
  , stageRemoval
  , stageRemovalTraced
  , NarrowOutcome (..)
  , stageNarrowing
  , stageNarrowingTraced
  , Halt (..)
  , Step (..)
  , stepDiscovery
  , stepDiscoveryTraced
  , ReadSet (..)

    -- * Replacing cells
  , ExchangeOutcome (..)
  , Preparation
  , Prepared (..)
  , beginReplacement
  , stepReplacement
  , stageReplacement
  , stageReplacementTraced
  , stepReplacementTraced
  , Trace (..)
  , preparationReads
  , queryContent
  , queryClass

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
  , recordProvider

    -- * Knowledge
  , VoidKnowledge (..)
  , SolidKnowledge (..)
  , CellKnowledge (..)
  , Presentation (..)
  , presentation
  , queryCell
  , queryRemoved
  , queryComponentKnown
  , BoundaryPage (..)
  , BoundaryCursor (..)
  , boundaryStart
  , queryKnownBoundary
  , queryNodeClass
  , queryComponentParts
  , ObligationState (..)
  , queryObligation
  ) where

import Control.Monad (ap)
import Data.Bits (testBit)
import qualified Data.Set as Set
import Data.Int (Int64)
import Data.IntMap.Strict (IntMap)
import Data.IntSet (IntSet)
import Data.List (nub)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing)
import Data.Word (Word64, Word8)
import Control.Monad (forM_, join, unless)
import Data.List (find, sortOn)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), ZRange, cellOccupant, cellShapeKey, cornerCell, mkZRange)
import Hetoimasia.Terrain.Changes (Replacement (..), narrowedCell)
import qualified Hetoimasia.Terrain.Internal.Changes as Ch
import Hetoimasia.Terrain.Internal.Changes (retainFinal)
import qualified Hetoimasia.Terrain.Internal.Changes as ChR
import Hetoimasia.Terrain.Internal.Cell (bottomLevel, topExclusive)
import Hetoimasia.Terrain.Changes (emptyChanges)
import Hetoimasia.Terrain.Internal.Shape (CornerMask, Side (..), cornerMaskValue, resolveCorner)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisFromInteger, axisValue, tileCoord)
import Hetoimasia.Terrain.Internal.Connectivity.Index
  ( Across (..)
  , AcrossKind (..)
  , BoundaryFace (..)
  , CellRange (..)
  , ComponentKey
  , Connectivity (..)
  , Stats (..)
  , VoidLookup (..)
  , componentBoundaryPage
  , componentRangesRetained
  , shiftSlab
  , slab
  , rangeXLo
  , rangeXHi
  , rangeYLo
  , rangeYHi
  , rangeZLo
  , rangeZHi
  , memberIndex
  , isExterior
  , lookupVoid
  )
import Hetoimasia.Terrain.Internal.Discovery.Limits
import Hetoimasia.Terrain.Internal.Discovery.Rules (allocateClasses, classRoot, pieceClassOf, pieceNodeOf, rootKnownIn)
import Hetoimasia.Terrain.Internal.Discovery.Records
import Hetoimasia.Terrain.Internal.Source (Source, sourceMaterialList)
import Hetoimasia.Terrain.Internal.Discovery.Rebuild
  ( Coarse (..)
  , Content (..)
  , Final (..)
  , FinalClass (..)
  , Member (..)
  , Overlay
  , Steps (..)
  , contentAt
  , contentOpenings
  , findDomainW
  , foldW
  , heightGain
  , mergeRanges
  , overlapArea
  , solveFinalW
  , topPieces
  )
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Opening
  ( CellOpenings
  , airOpenings
  , cellComponents
  , cellFaces
  , componentIndex
  , connectionFrom
  , portalComponent
  , componentPortals
  , connectCells
  , connectionArea
  , connectionTo
  , componentRefIndex
  , neighbourTile
  , openingArea
  , oppositeFace
  , portalFace
  , portalOpening
  , portalsOn
  , keyOpenings
  )
import Hetoimasia.Terrain.Query (cellAt)
import Hetoimasia.Terrain.Residency (ArenaId, Revision (..))

-- ---------------------------------------------------------------------------
-- Environment

-- | The immutable inputs of every operation: the validated source, the
-- connectivity compiled from that same source, and the validated limits. The
-- later owner pairs a source with its own compilation; this slice cannot check
-- that, so the pairing is the caller's contract.
data Env = Env
  { envSource ∷ !Source
  , envConn ∷ !Connectivity
  , envLimitsField ∷ !DiscoveryLimits
  , envMembers ∷ !(IntMap IntSet)
  -- ^ The ordered members of every class, built once with the environment.
  }

-- | Pair a source with its compiled connectivity and validated limits.
mkEnv ∷ DiscoveryLimits → Source → Connectivity → Env
mkEnv limits source conn = Env source conn limits (memberIndex conn)

-- | The compiled connectivity the environment pairs with its source (for the package's own
-- region-level queries).
envConnectivity ∷ Env → Connectivity
envConnectivity = envConn

-- | The environment's limits.
envLimits ∷ Env → DiscoveryLimits
envLimits = envLimitsField

-- | The accounted bytes of the shared immutable source metadata the model reads:
-- the compiled connectivity and the ordered member index built from it (32 bytes
-- a node), charged once per arena by the owner and never to a candidate.
envSharedBytes ∷ Env → Integer
envSharedBytes env = statResultBytes (cStats (envConn env)) + 32 * statNodes (cStats (envConn env))

-- ---------------------------------------------------------------------------
-- Failures

-- | A retained record or a provider answer that cannot be a legitimate state.
-- The operation refuses and the prior value stands.
data Integrity
  = -- | A forest chain longer than 'maxLinkChain'.
    ChainTooLong !Node
  | -- | A node naming a component the compiled source does not have.
    UnknownComponent !ComponentKey
  | -- | A record of the wrong kind or a malformed value under a key.
    MalformedRecord !RecordKey
  | -- | The header names an obligation the records do not hold.
    MissingObligation !Word64
  | -- | An obligation whose cell holds no edit.
    ObligationNotEdited !TileCoord
  | -- | Portals that connect where the compiled source has no component.
    ConnectionWithoutComponent !TileCoord
  | -- | The provider answered with a run that does not satisfy the floor query.
    BadFloor !Column !Int64
  | -- | A byte or size total that does not match the records.
    BadAccounting
  deriving stock (Eq, Show)

-- | The resource an operation could not fit.
data Capacity
  = CapacityReads
  | CapacityWrites
  | CapacityDeltaBytes
  | CapacityScratchBytes
  | CapacityRetainedBytes
  | CapacityObligations
  deriving stock (Eq, Ord, Show)

-- | Why an operation produced nothing. The previous value is unchanged and any
-- retained obligation is intact.
data Refusal
  = -- | A resource was too small: the resource, the figure needed and the figure
    -- available. Nothing was done and the work stays pending.
    CapacityBlocked !Capacity !Int !Int
  | -- | A revision or sequence would overflow; none wraps or is reused.
    AuthorityOverflow
  | -- | The records are not a legitimate state.
    Corrupt !Integrity
  deriving stock (Eq, Show)

-- | Why a query could not answer. A record the provider has not supplied is
-- pending data, never confirmed unknown.
data Unresolved
  = MissingRecord !RecordKey
  | Inconsistent !Integrity
  | ReadLimit !Int
  | -- | A query's output or traversal state would overflow this resource.
    QueryCapacity !Capacity
  deriving stock (Eq, Show)

-- | A query answer and the records it read from the provider.
data Observed a = Observed
  { observedValue ∷ !(Either Unresolved a)
  , observedReads ∷ !Int
  }
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- The step monad

data Stop
  = StopMissing !RecordKey
  | StopCorrupt !Integrity
  | StopCapacity !Capacity
  | -- | A sequence or revision that would wrap.
    StopOverflow

-- | A stop with what the attempt had cost when it happened: the records the
-- provider had been asked for and the peak accounted scratch. Both are read from
-- the one charging function ('charge'), so a rejected or suspended attempt shows
-- exactly what it had been charged.
data Failure = Failure !Stop !Int !Int !ReadSet !Answers

-- | What the provider ANSWERED an operation, from the records it was asked for: the records and the floor-run answers, exactly as
-- the provider gave them and never a value the operation staged (a staged write lives in the overlay, a different map). A caller
-- that keeps the provider's answers between runs of the same operation (the page-resident store, when it must drop the pages it
-- fetched) can answer a later run from them: the operation reads the same records in the same order and gets the same values.
data ReadSet = ReadSet
  { readRecords ∷ ![(RecordKey, Maybe Record)]
  , readFloors ∷ ![((Column, Int64), Maybe (Int64, Int64, RunValue))]
  }
  deriving stock (Eq, Show)

-- | The answers an operation's state has read from the provider.
readSetOf ∷ S → ReadSet
readSetOf s = ReadSet (Map.toAscList (sCache s)) (Map.toAscList (sFloor s))

noReads ∷ ReadSet
noReads = ReadSet [] []

-- | Every answer a step has been given: the records, the floor lookups and the ordered reads, as the provider gave them.
data Answers = Answers
  { ansRecords ∷ !(Map RecordKey (Maybe Record))
  , ansFloors ∷ !(Map (Column, Int64) (Maybe (Int64, Int64, RunValue)))
  , ansOrdered ∷ !(Map (Bool, RecordKey) (Maybe (RecordKey, Record)))
  , ansDerived ∷ !(Set.Set RecordKey)
  -- ^ The records of 'ansRecords' that a floor or an ordered answer gave, which no provider call returned on its own.
  }
  deriving stock (Eq, Show)

noAnswers ∷ Answers
noAnswers = Answers Map.empty Map.empty Map.empty Set.empty

answersOf ∷ S → Answers
answersOf s = Answers (sCache s) (sFloor s) (sOrdered s) (sDerived s)

-- | A state that has already been given some answers: reading one again costs nothing.
seededS ∷ Caps → Answers → S
seededS caps (Answers recs floors ordered derived) =
  let held = (Map.size recs + Map.size floors + Map.size ordered) * maxRecordBytes
   in (emptyS caps) {sCache = recs, sFloor = floors, sOrdered = ordered, sDerived = derived, sScratch = held, sPeak = held}

-- | The accounted bytes of one private working record of a preparation: the cursor's frontier entry, index entry or partial output.
workUnitBytes ∷ Int
workUnitBytes = 48

-- | The resources one operation may use, each already the smaller of the
-- validated limit and the caller's allowance.
data Caps = Caps
  { capReads ∷ !Int
  , capWrites ∷ !Int
  , capDelta ∷ !Int
  , capScratch ∷ !Int
  , capRetained ∷ !Int
  , capBase ∷ !Int
  -- ^ The accounted bytes retained before the operation, header included.
  }

-- | Scratch state of one operation: the staged writes, the records read (so a
-- repeated read costs nothing), the floor answers and the accounted resources.
-- Every figure that is a resource changes through 'charge' alone.
data S = S
  { sOverlay ∷ !(Map RecordKey (Maybe Record))
  , sCache ∷ !(Map RecordKey (Maybe Record))
  , sFloor ∷ !(Map (Column, Int64) (Maybe (Int64, Int64, RunValue)))
  , sOrdered ∷ !(Map (Bool, RecordKey) (Maybe (RecordKey, Record)))
  -- ^ The answers of the ordered reads ('fetchFloor' at @False@, 'fetchNext' at @True@).
  , sDerived ∷ !(Set.Set RecordKey)
  -- ^ The keys of 'sCache' that a floor or an ordered answer filled in, which the provider was never asked for.
  , sWorking ∷ !Int
  -- ^ The private working records a replacement's preparation has written: charged against the same write allowance, and
  -- never part of a candidate.
  , sReads ∷ !Int
  , sCost ∷ !Int
  -- ^ The accounted cost of the staged writes.
  , sScratch ∷ !Int
  -- ^ The accounted scratch now: reads, staged writes and query output.
  , sPeak ∷ !Int
  -- ^ The peak of 'sScratch'. It only rises, and only inside 'charge'.
  , sCaps ∷ !Caps
  }

emptyS ∷ Caps → S
emptyS = S Map.empty Map.empty Map.empty Map.empty Set.empty 0 0 0 0 0

-- | The accounted candidate payload so far: the header and the staged entries.
payloadNow ∷ S → Int
payloadNow s = headerBytes + sCost s

-- | The first resource the staged state overflows, if any.
overCap ∷ S → Maybe Capacity
overCap s
  | sReads s > capReads caps = Just CapacityReads
  | Map.size (sOverlay s) + sWorking s > capWrites caps = Just CapacityWrites
  | payloadNow s > capDelta caps = Just CapacityDeltaBytes
  | sScratch s > capScratch caps = Just CapacityScratchBytes
  | capBase caps + snd (settleWrites s) > capRetained caps = Just CapacityRetainedBytes
  | otherwise = Nothing
  where
    caps = sCaps s

overlayCost ∷ S → RecordKey → Maybe Record → Int
overlayCost s k = maybe (tombstoneBytes s k) (entryBytes k)

-- | Everything an operation can spend. This is the one place a resource is
-- charged: a provider read, a staged write or the output and traversal state of
-- a query each become a 'Charge', are checked against every cap before they
-- happen, and raise the peak.
data Charge
  = -- | One provider read: one read and the largest record of scratch.
    ChargeRead
  | -- | A staged write or deletion of a key.
    ChargeWrite !RecordKey !(Maybe Record)
  | -- | Bytes of query output or traversal state.
    ChargeOutput !Int
  | -- | Private working records of a preparation: that many writes.
    ChargeWorking !Int

-- | Apply a charge, or name the resource it would overflow. The state is
-- returned unchanged on refusal, and the peak includes only charges made.
charge ∷ Charge → S → Either Capacity S
charge what s = case what of
  ChargeRead → settle s {sReads = sReads s + 1, sScratch = sScratch s + maxRecordBytes}
  ChargeOutput n → settle s {sScratch = sScratch s + n}
  ChargeWorking n → settle s {sWorking = sWorking s + n, sScratch = sScratch s + n * workUnitBytes}
  ChargeWrite key value →
    let old = Map.lookup key (sOverlay s)
        before = maybe 0 (overlayCost s key) old
        after = overlayCost s key value
     in settle
          s
            { sOverlay = Map.insert key value (sOverlay s)
            , sCost = sCost s - before + after
            , sScratch = sScratch s - before + after
            }
  where
    settle s' = case overCap s' of
      Just cap → Left cap
      Nothing → Right s' {sPeak = max (sPeak s') (sScratch s')}

newtype M a = M (Env → Provider → S → Either Failure (a, S))

instance Functor M where
  fmap f (M g) = M (\e p s → case g e p s of Left x → Left x; Right (a, s') → Right (f a, s'))

instance Applicative M where
  pure a = M (\_ _ s → Right (a, s))
  (<*>) = ap

instance Monad M where
  M g >>= k = M (\e p s → case g e p s of Left x → Left x; Right (a, s') → let M h = k a in h e p s')

runM ∷ M a → Env → Provider → S → Either Failure (a, S)
runM (M f) = f

askEnv ∷ M Env
askEnv = M (\e _ s → Right (e, s))

stopWith ∷ Stop → M a
stopWith x = M (\_ _ s → Left (failure x s))

failure ∷ Stop → S → Failure
failure x s = Failure x (sReads s) (sPeak s) (readSetOf s) (answersOf s)

-- | The reads and the peak scratch of the step so far, which a finishing step reports with those of its earlier steps.
stepStats ∷ M (Int, Int)
stepStats = M (\_ _ s → Right ((sReads s, sPeak s), s))

corrupt ∷ Integrity → M a
corrupt = stopWith . StopCorrupt

-- | Charge, as a step of the monad.
spend ∷ Charge → M ()
spend what = M $ \_ _ s → case charge what s of
  Left cap → Left (failure (StopCapacity cap) s)
  Right s' → Right ((), s')

-- | Read a retained record: the staged writes first, then what was already
-- read, then the provider. A distinct read is charged before the provider is
-- asked.
getRec ∷ RecordKey → M (Maybe Record)
getRec key = M $ \_ p s → case Map.lookup key (sOverlay s) of
  Just r → Right (r, s)
  Nothing → case Map.lookup key (sCache s) of
    Just r → Right (r, s)
    Nothing → case charge ChargeRead s of
      Left cap → Left (failure (StopCapacity cap) s)
      Right s1 → case fetchRecord p key of
        Found r → Right (Just r, s1 {sCache = Map.insert key (Just r) (sCache s1)})
        Absent → Right (Nothing, s1 {sCache = Map.insert key Nothing (sCache s1)})
        Unavailable k → Left (failure (StopMissing k) s1)

-- | Whether a run's payload can be one: a mask is never zero, since zero is air.
validPayload ∷ RunValue → Bool
validPayload (RunTag ReplaceAir) = True
validPayload (RunTag (ReplaceMask mask)) = cornerMaskValue mask /= 0
validPayload (RunExact cell) = case cell of
  Air → False
  CornerSolid _ mask → cornerMaskValue mask /= 0
  _ → True

-- | The record with the greatest key at or below a key, or with the least key above it: one charged read, never one answered from
-- the staged writes (a preparation reads the retained state it was begun against).
getOrdered ∷ Bool → RecordKey → M (Maybe (RecordKey, Record))
getOrdered above key = M $ \_ p s → case Map.lookup (above, key) (sOrdered s) of
  Just r → Right (r, s)
  Nothing → case charge ChargeRead s of
    Left cap → Left (failure (StopCapacity cap) s)
    Right s1 → case (if above then fetchNext p key else fetchFloor p key) of
      Found r@(k, record) →
        let new = not (Map.member k (sCache s1))
         in Right
              ( Just r
              , s1
                  { sOrdered = Map.insert (above, key) (Just r) (sOrdered s1)
                  , sCache = Map.insert k (Just record) (sCache s1)
                  , sDerived = if new then Set.insert k (sDerived s1) else sDerived s1
                  }
              )
      Absent → Right (Nothing, s1 {sOrdered = Map.insert (above, key) Nothing (sOrdered s1)})
      Unavailable k → Left (failure (StopMissing k) s1)

-- | Whether the retained state holds a replacement: only then do the membership records mean anything.
askLive ∷ M Bool
askLive = M (\_ p s → Right (providerLive p, s))

-- | The run of a column with the greatest lower end at or below a level: its
-- two ends and what it does to its levels. Floor answers ignore staged writes:
-- no operation stages a run before it has read every run it depends on.
floorRun ∷ Column → Int64 → M (Maybe (Int64, Int64, RunValue))
floorRun col z = M $ \_ p s → case Map.lookup (col, z) (sFloor s) of
  Just r → Right (r, s)
  Nothing → case charge ChargeRead s of
    Left cap → Left (failure (StopCapacity cap) s)
    Right s1 → case fetchFloorRun p col z of
      Found run@(lo, hi, payload)
        | lo <= z && lo < hi && lo >= bottomLevel && hi <= topExclusive && validPayload payload →
            Right
              ( Just run
              , s1
                  { sFloor = Map.insert (col, z) (Just run) (sFloor s1)
                  , sCache = Map.insert (KeyRun col lo) (Just (runRecord hi payload)) (sCache s1)
                  , sDerived = if Map.member (KeyRun col lo) (sCache s1) then sDerived s1 else Set.insert (KeyRun col lo) (sDerived s1)
                  }
              )
        | otherwise → Left (failure (StopCorrupt (BadFloor col z)) s1)
      Absent → Right (Nothing, s1 {sFloor = Map.insert (col, z) Nothing (sFloor s1)})
      Unavailable k → Left (failure (StopMissing k) s1)

-- | Stage a write (or a deletion), refusing it before it is staged when the
-- result would overflow a resource.
stage ∷ RecordKey → Maybe Record → M ()
stage key value = spend (ChargeWrite key value)

putRec ∷ RecordKey → Record → M ()
putRec key r = stage key (Just r)

delRec ∷ RecordKey → M ()
delRec key = stage key Nothing

-- ---------------------------------------------------------------------------
-- The forest

-- | The implicit root of a node with no record: a source component is known
-- exactly when the compiled source calls it exterior; an air run and a narrowed
-- cell's void are unknown (one reaching the top boundary is made known by its
-- own obligation).
implicitRoot ∷ Node → M Root
implicitRoot node = case node of
  SrcNode key → do
    env ← askEnv
    case isExterior (envConn env) key of
      Nothing → corrupt (UnknownComponent key)
      Just ext → pure (Root 1 ext)
  RunNode _ _ → pure (Root 1 False)
  CellNode _ _ → pure (Root 1 False)
  -- a rebuilt class always holds its root record: its absence is a record that was lost, not an unknown class
  ClassNode _ → corrupt (MalformedRecord (KeyLink node))
  -- an instance of a family that nothing has joined holds the family's default: unknown until its link says otherwise
  FamNode ident _ _ _ → do
    r ← getRec (KeyLink (ClassNode ident))
    case r of
      Just (RecFamily _ known) → pure (Root 1 known)
      _ → corrupt (MalformedRecord (KeyLink (ClassNode ident)))

-- | The root of a node's class and the root's value. Reads at most
-- 'findReadsBound' records.
findRoot ∷ Node → M (Node, Root)
findRoot start = go start (0 ∷ Int)
  where
    go node depth
      | depth > maxLinkChain = corrupt (ChainTooLong start)
      | otherwise = do
          r ← getRec (KeyLink node)
          case r of
            Nothing → (,) node <$> implicitRoot node
            Just (RecRoot root) → pure (node, root)
            Just (RecChild parent) → go parent (depth + 1)
            Just _ → corrupt (MalformedRecord (KeyLink node))

-- | The result of joining two classes.
data Joined = AlreadyJoined | Joined [Node]

-- | Join the classes of two nodes by size, the smaller beneath the larger and a
-- tie broken by node order, so the result depends on the nodes alone. The new
-- root is known when either was. The nodes of a class that became known are
-- returned.
unionNodes ∷ Node → Node → M Joined
unionNodes a b = do
  (ra, roa) <- findRoot a
  (rb, rob) <- findRoot b
  if ra == rb
    then pure AlreadyJoined
    else do
      let aWins = rootSize roa > rootSize rob || (rootSize roa == rootSize rob && ra < rb)
          (win, wr, lose, lr) = if aWins then (ra, roa, rb, rob) else (rb, rob, ra, roa)
          known = rootKnown wr || rootKnown lr
      size ← if rootSize wr > maxBound - rootSize lr then stopWith (StopCorrupt BadAccounting) else pure (rootSize wr + rootSize lr)
      putRec (KeyLink lose) (RecChild win)
      putRec (KeyLink win) (RecRoot (Root size known))
      pure (Joined ([lose | known, not (rootKnown lr)] <> [win | known, not (rootKnown wr)]))

-- | Make a node's class known (the removal reached the upper boundary).
markKnown ∷ Node → M [Node]
markKnown node = do
  (root, ro) <- findRoot node
  if rootKnown ro
    then pure []
    else do
      putRec (KeyLink root) (RecRoot ro {rootKnown = True})
      pure [root]

-- ---------------------------------------------------------------------------
-- Cells now

-- | What a tile holds now: an air run (named by its lower level), a cell limited
-- to a corner mask of its source material (the cell as it now reads), or its
-- source cell. A mask over a level whose source cell is air reads as the source
-- cell, as it does in "Hetoimasia.Terrain.Changes".
data CellNow = NowRemoved !Int64 | NowNarrowed !Cell | NowSource !Cell
-- ('NowNarrowed' holds any cell an edit made solid: a corner solid of the source material, or an exact cell.)

cellNow ∷ TileCoord → M CellNow
cellNow tile@(TileCoord x y z) = do
  env ← askEnv
  r ← floorRun (Column x y) (axisValue z)
  let source = cellAt (envSource env) emptyChanges tile
  pure $ case r of
    Just (lo, hi, payload) | axisValue z < hi → case payload of
      RunTag ReplaceAir → NowRemoved lo
      RunTag (ReplaceMask mask) → maybe (NowSource source) (\(material, _) → NowNarrowed (cornerCell material mask)) (cellOccupant source)
      RunExact cell → NowNarrowed cell
    _ → NowSource source

-- | The openings of a cell as the geometry sees it.
cellOpenings ∷ Cell → CellOpenings
cellOpenings = maybe airOpenings keyOpenings . cellShapeKey

openingsOf ∷ CellNow → CellOpenings
openingsOf (NowRemoved _) = airOpenings
openingsOf (NowNarrowed cell) = cellOpenings cell
openingsOf (NowSource cell) = cellOpenings cell

-- | Whether a tile holds solid now.
occupiedNow ∷ CellNow → Bool
occupiedNow (NowRemoved _) = False
occupiedNow (NowNarrowed _) = True
occupiedNow (NowSource cell) = isJust (cellShapeKey cell)

-- | The node of one void of a tile's current content. A narrowed cell has at
-- most one void, so it has the one node named by its own level.
nodeOf ∷ Env → TileCoord → CellNow → Int → Maybe Node
nodeOf _ (TileCoord x y _) (NowRemoved lo) index
  | index == 0 = Just (RunNode (Column x y) lo)
  | otherwise = Nothing
nodeOf _ (TileCoord x y z) now@(NowNarrowed _) index
  | index == 0 && not (null (cellComponents (openingsOf now))) = Just (CellNode (Column x y) (axisValue z))
  | otherwise = Nothing
nodeOf env tile (NowSource _) index = case lookupVoid (envConn env) tile index of
  InComponent key → Just (SrcNode key)
  _ → Nothing

-- | The class a replacement named for void @idx@ of the cells of a column at a level, when the piece that holds the level has one.
memberOfRun ∷ Column → Int → Int64 → M (Maybe Node)
memberOfRun col idx z = do
  r ← getOrdered False (KeyMember col idx z)
  pure $ case r of
    Just (KeyMember c i lo, RecMember hi node) | c == col && i == idx && lo <= z && z < hi → Just node
    _ → Nothing

-- | The greatest cut of a source component's grid at or below a coordinate of an axis.
cutBelow ∷ ComponentKey → Word8 → Int64 → M (Maybe Int64)
cutBelow key axis v = do
  r ← getOrdered False (KeyCut key axis v)
  pure $ case r of
    Just (KeyCut k a c, RecCut) | k == key && a == axis → Just c
    _ → Nothing

-- | The class a replacement named for void @idx@ of a source component's cell, when its grid has a piece there.
pieceOf ∷ ComponentKey → TileCoord → Int → M (Maybe Node)
pieceOf key (TileCoord x y z) idx = do
  cx ← cutBelow key 0 (axisValue x)
  cy ← cutBelow key 1 (axisValue y)
  cz ← cutBelow key 2 (axisValue z)
  case (cx, cy, cz) of
    (Just a, Just b, Just c) → do
      r ← getRec (KeyPiece key c b a idx)
      pure $ case r of
        Just (RecPiece node) → Just node
        _ → Nothing
    _ → pure Nothing

-- | Whether a component's grid cuts a tile as a cell of its own: a cut at the cell's lower faces, and its upper faces a cut or the end
-- of a box of the component (the grid keeps its cuts by their lower coordinate).
gridCellOf ∷ Env → ComponentKey → TileCoord → M Bool
gridCellOf env key (TileCoord x y z) = do
  lower ← and <$> mapM present [(0, axisValue x), (1, axisValue y), (2, axisValue z)]
  if not lower
    then pure False
    else and <$> mapM upper [(0, axisValue x + 1, rangeXHi), (1, axisValue y + 1, rangeYHi), (2, axisValue z + 1, rangeZHi)]
  where
    present (a, c) = isJust <$> getRec (KeyCut key a c)
    boxes = maybe [] (map fst) (componentRangesRetained (envConn env) key)
    upper (a, c, hiOf) = do
      cut ← present (a, c)
      pure (cut || any (\r → toInteger (hiOf r) == toInteger c) boxes)

-- | The node a class names at a tile: an ordinary class is its own node, and a family class (whose instances are classes of their own)
-- names the instance that holds the tile, by its coordinates on the axes of the family.
resolveFamily ∷ TileCoord → Node → M Node
resolveFamily (TileCoord x y z) node = case node of
  ClassNode ident → do
    r ← getRec (KeyLink node)
    pure $ case r of
      Just (RecFamily mask _) → FamNode ident (param mask 0 (axisValue x)) (param mask 1 (axisValue y)) (param mask 2 (axisValue z))
      _ → node
  _ → pure node
  where
    param mask a v = if testBit mask a then v else 0

-- | The node of one void of a tile's current content, resolved against the membership a replacement wrote: in a history with no
-- replacement it is 'nodeOf' and reads nothing more.
nodeOfM ∷ Env → TileCoord → CellNow → Int → M (Maybe Node)
nodeOfM env tile@(TileCoord x y z) now idx = case nodeOf env tile now idx of
  Nothing → pure Nothing
  Just dflt → do
    live ← askLive
    if not live
      then pure (Just dflt)
      else do
        found ← case (now, dflt) of
          (NowSource _, SrcNode key) → pieceOf key tile idx
          (NowRemoved _, _) → memberOfRun (Column x y) idx (axisValue z)
          (NowNarrowed _, _) → memberOfRun (Column x y) idx (axisValue z)
          _ → pure Nothing
        resolved ← maybe (pure dflt) (resolveFamily tile) found
        pure (Just resolved)

-- ---------------------------------------------------------------------------
-- The connections of an edit

-- | What inspecting one connection did.
data EdgeEffect = EdgeNone | EdgeAlready | EdgeJoined | EdgeMarked

data EdgeResult = EdgeResult
  { edgeEffect ∷ !EdgeEffect
  , edgeNewlyKnown ∷ [Node]
  }

-- | Inspect connection @slot@ (1 to 6, in 'cellFaces' order) of an edit. A face
-- joins the edited cell's void to every component of the neighbour whose portal
-- overlaps one of the cell's own portals over positive area, both read from what
-- the two cells hold now, or marks the class known when the face is the upper
-- boundary of the world and the cell is open there. An edge or point contact, the
-- X and Y limits and the lower boundary open nothing. Slot 0, the cell's own old
-- void, is joined when the edit is staged.
inspectEdge ∷ TileCoord → Int → M EdgeResult
inspectEdge tile slot = do
  env ← askEnv
  me ← cellNow tile
  case me of
    NowSource cell | null (cellComponents (cellOpenings cell)) → corrupt (ObligationNotEdited tile)
    _ → pure ()
  let ours = openingsOf me
      face = cellFaces !! (slot - 1)
  case neighbourTile face tile of
    Left _
      | face == TopFace → case [portalComponent p | p ← portalsOn TopFace ours, openingArea (portalOpening p) > 0] of
          index : _ → do
            found ← nodeOfM env tile me index
            case found of
              Nothing → corrupt (ConnectionWithoutComponent tile)
              Just node → do
                newly ← markKnown node
                pure (EdgeResult (if null newly then EdgeAlready else EdgeMarked) newly)
          [] → pure (EdgeResult EdgeNone [])
      | otherwise → pure (EdgeResult EdgeNone [])
    Right nb → do
      now ← cellNow nb
      let connections = connectCells tile ours nb (openingsOf now)
          pairs = nub [(componentRefIndex (connectionFrom c), componentRefIndex (connectionTo c)) | c ← connections]
      resolved ← mapM (\(i, j) → do a ← nodeOfM env tile me i; b ← nodeOfM env nb now j; pure (a, b)) pairs
      let nodes = [(a, b) | (Just a, Just b) ← resolved]
      if length nodes /= length pairs
        then corrupt (ConnectionWithoutComponent nb)
        else do
          results ← mapM (uncurry unionNodes) nodes
          let flips = concat [ns | Joined ns ← results]
              joined = not (null [() | Joined _ ← results])
          pure $
            if null nodes
              then EdgeResult EdgeNone []
              else if joined then EdgeResult EdgeJoined flips else EdgeResult EdgeAlready []

-- ---------------------------------------------------------------------------
-- Candidates

-- | The accounting of one candidate.
data Report = Report
  { reportUpdates ∷ !Int
  -- ^ Structural updates: connections inspected.
  , reportJoins ∷ !Int
  -- ^ Classes joined by those updates (or by merging two runs).
  , reportRetired ∷ !Int
  -- ^ Obligations finished.
  , reportReads ∷ !Int
  -- ^ Distinct records read from the provider for the updates in the candidate.
  , reportAttemptedReads ∷ !Int
  -- ^ Every provider read made, including those of an inspection that was then
  -- rejected for capacity or a missing record. Never above the read limit.
  , reportWrites ∷ !Int
  -- ^ Records written or deleted.
  , reportDeltaBytes ∷ !Int
  -- ^ Accounted bytes of the delta, header included.
  , reportScratchBytes ∷ !Int
  -- ^ Accounted scratch bytes at the peak, the request that was then rejected
  -- or suspended included.
  , reportNewlyKnown ∷ [Node]
  -- ^ Roots of the classes that became known.
  , reportPendingAfter ∷ !Word64
  -- ^ Unfinished obligations once applied.
  }
  deriving stock (Eq, Show)

-- | A complete bounded delta: the writes, the next header and what changed. The
-- constructor is private; the only candidates are those the model stages. A
-- candidate is bound to the exact authority it read, so it applies to that
-- value only.
data Candidate = Candidate
  { cBase ∷ !Authority
  , cNext ∷ !Header
  , cWrites ∷ [(RecordKey, Maybe Record)]
  , cTerrain ∷ !Bool
  , cKnowledge ∷ !Bool
  , cReport ∷ !Report
  }
  deriving stock (Eq, Show)

-- | The authority the candidate was prepared against.
candidateBase ∷ Candidate → Authority
candidateBase = cBase

-- | The header once applied.
candidateNext ∷ Candidate → Header
candidateNext = cNext

-- | The record writes in key order; 'Nothing' deletes.
candidateWrites ∷ Candidate → [(RecordKey, Maybe Record)]
candidateWrites = cWrites

-- | Whether the candidate changes terrain (the content revision advances).
candidateTerrain ∷ Candidate → Bool
candidateTerrain = cTerrain

-- | Whether the candidate changes knowledge (the knowledge revision advances).
candidateKnowledge ∷ Candidate → Bool
candidateKnowledge = cKnowledge

-- | Whether the candidate changes neither terrain nor knowledge: frontier or
-- union maintenance that advances only the store revision.
candidateFrontierOnly ∷ Candidate → Bool
candidateFrontierOnly c = not (cTerrain c) && not (cKnowledge c)

-- | The candidate's accounting.
candidateReport ∷ Candidate → Report
candidateReport = cReport

-- | THE revision rule, stated once; every candidate takes its next authority
-- from 'nextAuthority' and nowhere else.
--
-- * __Content__ advances exactly when the candidate changes terrain: a removal
--   that changed a cell. A discovery batch never changes it.
-- * __Knowledge__ advances exactly when the candidate makes known space that was
--   not known: a class becomes known, or a cell joins a class that is known
--   (an extended or bridged run, a known old void). Retained knowledge never
--   decreases, so it advances in one direction only.
-- * __Store__ advances on every candidate: it counts frontier and maintenance
--   commits (obligation progress, unions that change no knowledge).
-- * __Invalidation.__ A reader that keyed a derived result by the knowledge
--   revision it read (a fog plan, a picked cell) is stale as soon as the retained
--   knowledge revision differs; one keyed by content is stale when terrain
--   changed. Neither can see a candidate that is not applied.
-- * __A stale holder__ of a candidate, or of an older header, is refused by
--   'applyCandidate' against the whole authority (arena and all three
--   revisions); a stale reader of knowledge gets the old, immutable value, which
--   remains correct for the authority it names and never mixes in newer state.
-- * Revision arithmetic is checked: an advance that would wrap is refused.
-- | Whether newly known space was reported.
gainsKnowledge ∷ [Node] → Bool
gainsKnowledge = not . null

nextAuthority ∷ Authority → Bool → [Node] → Either Refusal Authority
nextAuthority base terrain gained = do
  content ← if terrain then bump (authContent base) else Right (authContent base)
  knowledge ← if gainsKnowledge gained then bump (authKnowledge base) else Right (authKnowledge base)
  store ← bump (authStore base)
  pure base {authContent = content, authKnowledge = knowledge, authStore = store}

bump ∷ Revision → Either Refusal Revision
bump (Revision n)
  | n == maxBound = Left AuthorityOverflow
  | otherwise = Right (Revision (n + 1))

-- | The writes of a staged overlay, dropping any that restore what was read, and
-- the change in retained bytes.
settleWrites ∷ S → ([(RecordKey, Maybe Record)], Int)
settleWrites s = (writes, added - removed)
  where
    writes = [(k, v) | (k, v) ← Map.toAscList (sOverlay s), Map.findWithDefault Nothing k (sCache s) /= v]
    old k = Map.findWithDefault Nothing k (sCache s)
    added = sum [entryBytes k r | (k, Just r) ← writes]
    removed = sum [entryBytes k r | (k, _) ← writes, Just r ← [old k]]

-- | The accounted bytes of a deletion: charged as the largest record of its
-- kind, so a candidate's size never shrinks as more updates are staged (a
-- finished obligation costs what its last progress record did). A run is
-- deleted only after it was read, and costs the record it held: an air run's
-- value, or a mask run's.
tombstoneBytes ∷ S → RecordKey → Int
tombstoneBytes s k = keyBytes k + entryOverheadBytes + case k of
  KeyTodo _ → 40
  KeyRun _ _ → maybe 8 recordBytes (join (Map.lookup k (sCache s)))
  _ → 8

-- | The resources an operation may use: the smaller of each validated limit and
-- the caller's allowance.
capsOf ∷ DiscoveryLimits → Allowance → Header → Caps
capsOf limits allow hdr =
  Caps
    { capReads = min (limitInspectedRecords limits) (allowReads allow)
    , capWrites = min (limitDeltaRecords limits) (allowWrites allow)
    , capDelta = min (limitDeltaBytes limits) (allowDeltaBytes allow)
    , capScratch = min (limitScratchBytes limits) (allowScratchBytes allow)
    , capRetained = limitRetainedBytes limits
    , capBase = headerBytes + hBytes hdr
    }

-- | The operation a capacity figure is for.
data Work = WorkRemoval | WorkNarrowing | WorkEdge

-- | The figure a resource needs for one minimal step (a removal, a narrowing or
-- one update) and the figure available, for a typed refusal. A removal's figures
-- are those of a history without narrowed cells; one that holds them needs at
-- most the narrowing's.
capacityFigures ∷ Bool → Work → DiscoveryLimits → Caps → Capacity → (Int, Int)
capacityFigures live work limits caps cap = case cap of
  CapacityReads → (figure worstEditReads worstNarrowReads worstEdgeReads + extra liveEditReads liveEdgeReads, capReads caps)
  CapacityWrites → (figure worstEditWrites worstNarrowWrites worstEdgeWrites + extra liveEditWrites 0, capWrites caps)
  CapacityDeltaBytes → (figure (worstEditBytes + headerBytes) minimumDeltaBytes (headerBytes + worstEdgeBytes) + extra (liveEditWrites * maxRecordBytes) 0, capDelta caps)
  CapacityScratchBytes → (figure worstEditScratch worstNarrowScratch worstEdgeScratch + extra ((liveEditReads + liveEditWrites) * maxRecordBytes) (liveEdgeReads * maxRecordBytes), capScratch caps)
  CapacityRetainedBytes → (minimumRetainedBytes, capRetained caps)
  CapacityObligations → (1, limitPendingObligations limits)
  where
    -- a history that holds a replacement resolves the class of every void it names from its membership
    extra edit edge
      | not live = 0
      | otherwise = case work of
          WorkEdge → edge
          _ → edit
    figure removal narrowing edge = case work of
      WorkRemoval → removal
      WorkNarrowing → narrowing
      WorkEdge → edge

-- ---------------------------------------------------------------------------
-- Staging an edit

-- | The result of staging a removal.
data StageOutcome
  = -- | The cell is air or already removed: nothing to record, no revision.
    NoChange
  | -- | The complete paired delta: the canonical removal and the continuation
    -- that inspects every connection it introduces. Neither half applies alone.
    Staged !Candidate
  | -- | A required record has not been supplied. Nothing was staged and the
    -- previous value stands.
    EditSuspended !RecordKey
  deriving stock (Eq, Show)

-- | The result of staging a narrowing.
data NarrowOutcome
  = -- | The cell the model resolves from its own records and the target are not a
    -- narrowing: the cell is air, a side identity other than 0, a corner solid
    -- with mask 0, or the target equals its corners or sets one it does not have.
    -- Nothing was staged: no record, obligation or revision, and not a
    -- suspension.
    NarrowRefused
  | -- | The complete paired delta, as for a removal.
    NarrowStaged !Candidate
  | -- | A required record has not been supplied. Nothing was staged.
    NarrowSuspended !RecordKey
  deriving stock (Eq, Show)

-- | The shared result of staging an edit.
data EditOutcome = EditNothing | EditStaged !Candidate | EditWaits !RecordKey

-- | Stage the removal of one whole cell, ramp or narrowed cell included, together
-- with its connection obligation. Removing air or a cell already removed is
-- 'NoChange'. Merging with the air runs above and below keeps every earlier alias
-- valid: a run that loses its key is joined to the run that takes its place, in
-- the same candidate, and a narrowed cell's void is joined to the air that
-- replaces it. Every read and every staged write is checked against the limits
-- and the allowance before it is made.
stageRemoval ∷ Env → Header → Provider → Allowance → TileCoord → Either Refusal StageOutcome
stageRemoval env hdr prov allow tile = fst (stageRemovalTraced env hdr prov allow tile)

-- | 'stageRemoval' and the records the provider answered it, whatever the outcome (a suspension included: the records it
-- resolved before the one it waits for). The outcome is exactly 'stageRemoval''s.
stageRemovalTraced ∷ Env → Header → Provider → Allowance → TileCoord → (Either Refusal StageOutcome, ReadSet)
stageRemovalTraced env hdr prov allow tile = case stageEdit WorkRemoval removal env hdr prov allow tile of
  (Left refusal, rs) → (Left refusal, rs)
  (Right outcome, rs) →
    ( Right $ case outcome of
        EditNothing → NoChange
        EditStaged c → Staged c
        EditWaits k → EditSuspended k
    , rs
    )
  where
    removal cell = Air <$ cellShapeKey cell

-- | Stage the narrowing of one cell to a corner mask, together with its
-- connection obligation. Whether the pair is a narrowing is decided by
-- 'narrowedCell' on the cell the model resolves for the tile from the source and
-- its own records, never on a cell the caller supplies. A target of mask 0 makes
-- air, and then the retained runs, joins, obligation and knowledge are those of
-- the removal of the cell.
stageNarrowing ∷ Env → Header → Provider → Allowance → TileCoord → CornerMask → Either Refusal NarrowOutcome
stageNarrowing env hdr prov allow tile target = fst (stageNarrowingTraced env hdr prov allow tile target)

-- | 'stageNarrowing' and the records the provider answered it, whatever the outcome.
stageNarrowingTraced ∷ Env → Header → Provider → Allowance → TileCoord → CornerMask → (Either Refusal NarrowOutcome, ReadSet)
stageNarrowingTraced env hdr prov allow tile target = case stageEdit WorkNarrowing narrowing env hdr prov allow tile of
  (Left refusal, rs) → (Left refusal, rs)
  (Right outcome, rs) →
    ( Right $ case outcome of
        EditNothing → NarrowRefused
        EditStaged c → NarrowStaged c
        EditWaits k → NarrowSuspended k
    , rs
    )
  where
    narrowing cell = narrowedCell cell target

-- | The record of a run.
runRecord ∷ Int64 → RunValue → Record
runRecord hi (RunTag ReplaceAir) = RecRun hi
runRecord hi (RunTag (ReplaceMask mask)) = RecMaskRun hi mask
runRecord hi (RunExact cell) = RecExactRun hi cell

-- | The one edit worker. @decide@ is given the cell the tile holds now and
-- returns what the level becomes, or 'Nothing' when the edit changes nothing.
-- The level's run is rewritten from the runs it meets, so a split, a coalescing
-- and a join of the runs on either side are one computation; an air run that
-- loses its key is joined to the run that takes its place, the new cell's void is
-- joined to the void the cell held, and the frontier gains the obligation to
-- inspect the cell's faces.
stageEdit ∷ Work → (Cell → Maybe Cell) → Env → Header → Provider → Allowance → TileCoord → (Either Refusal EditOutcome, ReadSet)
stageEdit work decide env hdr prov allow tile@(TileCoord ax ay az) =
  case runM editM env prov (emptyS caps) of
    Left (Failure (StopCapacity cap) _ _ rs _) → (Left (uncurry (CapacityBlocked cap) (editFigures cap)), rs)
    Left (Failure (StopMissing k) _ _ rs _) → (Right (EditWaits k), rs)
    Left (Failure (StopCorrupt i) _ _ rs _) → (Left (Corrupt i), rs)
    Left (Failure StopOverflow _ _ rs _) → (Left AuthorityOverflow, rs)
    Right (Nothing, s) → (Right EditNothing, readSetOf s)
    Right (Just (flips, joins, fresh), s) → (finish s flips joins fresh, readSetOf s)
  where
    limits = envLimitsField env
    caps = capsOf limits allow hdr
    -- The frontier needs one more obligation than it holds.
    editFigures CapacityObligations = (fromIntegral (pendingObligations hdr) + 1, limitPendingObligations limits)
    editFigures cap = capacityFigures (providerLive prov) work limits caps cap
    col = Column ax ay
    z = axisValue az
    tailSeq = hTail hdr
    editM ∷ M (Maybe ([Node], Int, Bool))
    editM = do
      here ← floorRun col z
      let cover = case here of
            Just run@(_, hi, _) | hi > z → Just run
            _ → Nothing
          source = cellAt (envSource env) emptyChanges tile
          effective = case cover of
            Nothing → source
            Just (_, _, RunTag ReplaceAir) → Air
            Just (_, _, RunTag (ReplaceMask mask)) → maybe Air (\(material, _) → cornerCell material mask) (cellOccupant source)
            Just (_, _, RunExact exact) → exact
      case decide effective of
        Nothing → pure Nothing
        Just final → do
          live ← askLive
          let finalOpens = final == Air || not (null (cellComponents (cellOpenings final)))
              heldVoidBefore = effective == Air || not (null (cellComponents (cellOpenings effective)))
              restoredBlock = live && finalOpens && not heldVoidBefore && (case retainFinal source final of ChR.Set _ → False; _ → True)
          -- a source cell made open again where a rebuild left rock is a cell of its component's grid when the grid cuts it as a cell of
          -- its own: its void is then a piece of that component, which the whole-component readers find
          gridKey ←
            if restoredBlock
              then case lookupVoid (envConn env) tile 0 of
                InComponent key → (\ok → if ok then Just key else Nothing) <$> gridCellOf env key tile
                _ → pure Nothing
              else pure Nothing
          let -- otherwise it is kept as a run of its own, with the class and the membership a run has, instead of reading as the
              -- source component's void
              keepAsRun = restoredBlock && isNothing gridKey
              payload = case retainFinal source final of
                ChR.Set (Ch.Tagged tag) → Just (RunTag tag)
                ChR.Set (Ch.Exact exact) → Just (RunExact exact)
                _ | keepAsRun → Just (if final == Air then RunTag ReplaceAir else RunExact final)
                _ → Nothing
              isAir = final == Air
          -- A real change: the frontier must have room and the sequence must
          -- not wrap, before anything is read or staged for it.
          if pendingObligations hdr >= fromIntegral (limitPendingObligations limits)
            then stopWith (StopCapacity CapacityObligations)
            else pure ()
          if tailSeq == maxBound then stopWith StopOverflow else pure ()
          above ← if z + 1 < topExclusive then floorRun col (z + 1) else pure Nothing
          -- The run that ends at the level: the floor answer when the level is
          -- free, and one more lookup below a cell that starts its run.
          below ← case cover of
            Nothing → pure here
            Just (lo, _, _) | lo == z && z > bottomLevel → floorRun col (z - 1)
            _ → pure Nothing
          let belowRun = [run | Just run@(_, hi, _) ← [below], hi == z]
              aboveRun = [run | Just run@(lo, _, _) ← [above], lo == z + 1]
              olds = belowRun <> maybe [] pure cover <> aboveRun
              pieces =
                sortOn
                  (\(lo, _, _) → lo)
                  ( [(lo, min hi z, q) | (lo, hi, q) ← olds, lo < z]
                      <> [(z, z + 1, q) | Just q ← [payload]]
                      <> [(z + 1, hi, q) | (_, hi, q) ← olds, hi > z + 1]
                  )
              news = coalescePieces pieces
              newLos = [lo | (lo, _, _) ← news]
              runKey = case [lo | (lo, hi, _) ← news, lo <= z, z < hi] of lo : _ → lo; [] → z
          forM_ olds $ \(lo, _, _) → unless (lo `elem` newLos) (delRec (KeyRun col lo))
          forM_ news $ \run@(lo, hi, q) → unless (run `elem` olds) (putRec (KeyRun col lo) (runRecord hi q))
          putRec (KeyTodo tailSeq) (RecTodo (Todo tile 1))
          let newCell = final
              hasVoid = isAir || not (null (cellComponents (cellOpenings newCell)))
              defaultTarget = if isAir then RunNode col runKey else CellNode col z
              -- whether the cell held a void before the change: a full block (the cell of an exact run, or source rock) held none, and
              -- the void a removal makes of it joins nothing it held
              oldHasVoid = heldVoidBefore
              restored = hasVoid && isNothing payload
              absorbed = [lo | (lo, _, RunTag ReplaceAir) ← olds, lo `notElem` newLos]
          -- A source cell made open again where a rebuild left rock, and cut by the grid as a cell of its own, is a piece of its component
          -- whose class is its own from the start: whatever it joins afterwards joins that class, so the piece names the class the cell is in
          gridFresh ← case (gridKey, allocateClasses hdr 1) of
            (Just _, Nothing) → stopWith StopOverflow
            (Just _, Just a) → pure (Just a)
            _ → pure Nothing
          -- A level restored to its source air is the source component's void again, in the piece that holds the cell.
          target ←
            if restored
              then case (gridFresh, gridKey) of
                (Just (ident, _), Just key) → do
                  let node = ClassNode ident
                  putRec (KeyLink node) (RecRoot (Root 1 False))
                  putRec (KeyPiece key (axisValue az) (axisValue ay) (axisValue ax) 0) (RecPiece node)
                  pure node
                _ → case lookupVoid (envConn env) tile 0 of
                  InComponent key → do
                    piece ← if live then pieceOf key tile 0 else pure Nothing
                    maybe (pure (SrcNode key)) (resolveFamily tile) piece
                  _ → pure defaultTarget
              else pure defaultTarget
          -- An air run that lost its key joins the run that takes its place.
          -- In a history that holds a replacement, an air run may belong to a class it rebuilt, so the run the cell joins is
          -- resolved from its membership, whichever of the old runs kept its key.
          runNodes ←
            if live
              then mapM (\lo → fromMaybe (RunNode col lo) <$> memberOfRun col 0 lo) [lo | (lo, _, RunTag ReplaceAir) ← olds]
              else pure [RunNode col lo | lo ← absorbed]
          merged ←
            if isAir
              then mapM (\other → joinFlips <$> unionNodes target other) [n | n ← runNodes, n /= target]
              else pure []
          -- The new cell contains the void the cell held, so the two are one
          -- space from the start: a cell that was known stays known. A cell that
          -- was never edited held its source void; a narrowed one holds a void of
          -- its own, which an air replacement now contains.
          held ←
            if not hasVoid || (live && not oldHasVoid)
              then pure []
              else case cover of
                Nothing → case lookupVoid (envConn env) tile 0 of
                  InComponent key → do
                    piece ← if live then pieceOf key tile 0 else pure Nothing
                    node ← maybe (pure (SrcNode key)) (resolveFamily tile) piece
                    (: []) . joinFlips <$> unionNodes target node
                  _ → pure []
                Just _
                  | isAir → do
                      member ← if live then memberOfRun col 0 z else pure Nothing
                      node ← maybe (pure (CellNode col z)) (resolveFamily tile) member
                      (: []) . joinFlips <$> unionNodes target node
                  | otherwise → do
                      -- the narrowed cell's void contains the void the cell held, whose class a replacement may have rebuilt
                      member ← if live then memberOfRun col 0 z else pure Nothing
                      case member of
                        Just m → do
                          node ← resolveFamily tile m
                          (: []) . joinFlips <$> unionNodes target node
                        Nothing → pure []
          -- A piece of cells that held the level is left whole on either side of it.
          if live && not (null [() | Just _ ← [cover]])
            then do
              held' ← getOrdered False (KeyMember col 0 z)
              case held' of
                Just (KeyMember c 0 mlo, RecMember mhi node) | c == col && mlo <= z && z < mhi → do
                  delRec (KeyMember col 0 mlo)
                  if mlo < z then putRec (KeyMember col 0 mlo) (RecMember z node) else pure ()
                  if z + 1 < mhi then putRec (KeyMember col 0 (z + 1)) (RecMember mhi node) else pure ()
                _ → pure ()
            else pure ()
          -- In a history that holds a replacement a void made again where one was closed is a class of its own, never the
          -- position's name: a void that joined nothing is given a fresh identity and the membership that finds it.
          isolated ←
            if live && hasVoid && not restored
              then (\(root, ro) → root == target && rootSize ro == 1) <$> findRoot target
              else pure False
          fresh1 ← case (isolated, allocateClasses hdr 1) of
            (True, Nothing) → stopWith StopOverflow
            (True, Just a) → pure (Just a)
            _ → pure Nothing
          if isolated
            then do
              let classNode = ClassNode (maybe 0 fst fresh1)
                  (mlo, mhi) = if isAir then head' [(lo, hi) | (lo, hi, _) ← news, lo <= z, z < hi] (z, z + 1) else (z, z + 1)
              putRec (KeyLink classNode) (RecRoot (Root 1 False))
              putRec (KeyMember col 0 mlo) (RecMember mhi classNode)
            else pure ()
          let flips = concatMap fst (merged <> held)
              joins = sum (map snd (merged <> held))
          -- The cell is now empty space of its class. When that class is known
          -- the cell is new known space (and exposes new walls): a knowledge
          -- change even when no class flips, whether the cell extended a known
          -- run, bridged runs already in one known class, joined a known old void
          -- or widened a known narrowed cell's void.
          gained ←
            if not hasVoid
              then pure []
              else do
                (root, ro) ← findRoot target
                pure [root | rootKnown ro, root `notElem` flips]
          pure (Just (flips <> gained, joins, isolated || isJust gridFresh))
    head' xs d = case xs of x : _ → x; [] → d
    joinFlips AlreadyJoined = ([], 0)
    joinFlips (Joined ns) = (ns, 1)
    finish s flips joins fresh = do
      authority ← nextAuthority (hAuthority hdr) True flips
      let (writes, grown) = settleWrites s
          next =
            hdr
              { hAuthority = authority
              , hTail = tailSeq + 1
              , hBytes = hBytes hdr + grown
              , hNextClass = if fresh then maybe (hNextClass hdr) snd (allocateClasses hdr 1) else hNextClass hdr
              }
          report =
            Report
              { reportUpdates = 1
              , reportJoins = joins
              , reportRetired = 0
              , reportReads = sReads s
              , reportAttemptedReads = sReads s
              , reportWrites = Map.size (sOverlay s)
              , reportDeltaBytes = payloadNow s
              , reportScratchBytes = sPeak s
              , reportNewlyKnown = flips
              , reportPendingAfter = pendingObligations next
              }
      pure (EditStaged (Candidate (hAuthority hdr) next writes True (gainsKnowledge flips) report))

-- | Merge each run with the next when they touch and carry the same payload. The
-- input is ascending and disjoint.
coalescePieces ∷ [(Int64, Int64, RunValue)] → [(Int64, Int64, RunValue)]
coalescePieces ((a, b, p) : (c, d, q) : rest)
  | b == c && p == q = coalescePieces ((a, d, p) : rest)
coalescePieces (piece : rest) = piece : coalescePieces rest
coalescePieces [] = []

-- ---------------------------------------------------------------------------
-- Discovery batches

-- | Why a batch stopped.
data Halt
  = -- | It performed the batch limit of structural updates; more may remain.
    HaltBatchFull
  | -- | No unfinished obligation remains.
    HaltDrained
  | -- | The next inspection needs a record the provider has not supplied.
    HaltSuspended !RecordKey
  | -- | The next inspection would overflow the resource; the work stays pending.
    HaltCapacity !Capacity
  deriving stock (Eq, Show)

-- | The result of a discovery batch.
data Step
  = -- | There is no unfinished obligation.
    Idle
  | -- | At least one structural update, with why the batch stopped.
    Progress !Candidate !Halt
  | -- | Not even one update could be made: the first inspection needs a record
    -- the provider has not supplied. The obligation is intact.
    Stalled !RecordKey
  deriving stock (Eq, Show)

data Acc = Acc
  { accS ∷ !S
  , accHeader ∷ !Header
  , accUpdates ∷ !Int
  , accJoins ∷ !Int
  , accRetired ∷ !Int
  , accKnown ∷ [Node]
  , accAttempted ∷ !Int
  -- ^ Provider reads made, including those of an inspection that was then
  -- rejected.
  , accPeak ∷ !Int
  -- ^ Peak accounted scratch, including that of a rejected inspection.
  }

-- | Run one discovery batch: at most the validated batch limit of structural
-- updates, each the inspection of one connection of the oldest unfinished
-- obligation. Every read and staged write is checked before it is made, so the
-- batch stops early, with the work intact, when the allowance is tighter or a
-- record is missing; a batch that cannot make even one update because of
-- capacity is refused with the resource. Every connection is inspected exactly
-- once; the obligation record carries the progress.
stepDiscovery ∷ Env → Header → Provider → Allowance → Either Refusal Step
stepDiscovery env hdr prov allow = fst (stepDiscoveryTraced env hdr prov allow)

-- | 'stepDiscovery' and the records the provider answered it. For 'Progress', the records of the inspections the batch
-- completed (what its candidate was computed from); for 'Stalled', those the first inspection resolved before the one it waits
-- for; empty otherwise. The outcome is exactly 'stepDiscovery''s.
stepDiscoveryTraced ∷ Env → Header → Provider → Allowance → (Either Refusal Step, ReadSet)
stepDiscoveryTraced env hdr0 prov allow
  | pendingObligations hdr0 == 0 = (Right Idle, noReads)
  | otherwise = loop (Acc (emptyS caps) hdr0 0 0 0 [] 0 0)
  where
    limits = envLimitsField env
    caps = capsOf limits allow hdr0
    batch = limitBatchUpdates limits
    loop acc
      | accUpdates acc >= batch = conclude acc HaltBatchFull noReads
      | pendingObligations (accHeader acc) == 0 = conclude acc HaltDrained noReads
      | otherwise = case runM (inspectHead (accHeader acc)) env prov (accS acc) of
          Left (Failure (StopMissing k) n peak rs _) → conclude (attempt n peak acc) (HaltSuspended k) rs
          Left (Failure (StopCapacity cap) n peak _ _) → conclude (attempt n peak acc) (HaltCapacity cap) noReads
          Left (Failure (StopCorrupt i) _ _ _ _) → (Left (Corrupt i), noReads)
          Left (Failure StopOverflow _ _ _ _) → (Left AuthorityOverflow, noReads)
          Right ((nextHeader, retired, result), s') →
            loop
              acc
                { accS = s'
                , accHeader = nextHeader
                , accUpdates = accUpdates acc + 1
                , accJoins = accJoins acc + (case edgeEffect result of EdgeJoined → 1; _ → 0)
                , accRetired = accRetired acc + (if retired then 1 else 0)
                , accKnown = accKnown acc <> edgeNewlyKnown result
                , accAttempted = sReads s'
                , accPeak = max (accPeak acc) (sPeak s')
                }
    attempt n peak acc = acc {accAttempted = max n (accAttempted acc), accPeak = max peak (accPeak acc)}
    conclude acc halt failed
      | accUpdates acc == 0 = case halt of
          HaltSuspended k → (Right (Stalled k), failed)
          HaltCapacity cap → (Left (uncurry (CapacityBlocked cap) (capacityFigures (providerLive prov) WorkEdge limits caps cap)), noReads)
          _ → (Right Idle, noReads)
      | otherwise = (build acc halt, readSetOf (accS acc))
    build acc halt = do
      let s = accS acc
          (writes, grown) = settleWrites s
          knowledgeChanged = gainsKnowledge (accKnown acc)
          base = hAuthority hdr0
      authority ← nextAuthority base False (accKnown acc)
      let next =
            (accHeader acc)
              { hAuthority = authority
              , hBytes = hBytes hdr0 + grown
              }
          report =
            Report
              { reportUpdates = accUpdates acc
              , reportJoins = accJoins acc
              , reportRetired = accRetired acc
              , reportReads = sReads s
              , reportAttemptedReads = max (sReads s) (accAttempted acc)
              , reportWrites = Map.size (sOverlay s)
              , reportDeltaBytes = payloadNow s
              , reportScratchBytes = max (sPeak s) (accPeak acc)
              , reportNewlyKnown = accKnown acc
              , reportPendingAfter = pendingObligations next
              }
      Right (Progress (Candidate base next writes False knowledgeChanged report) halt)

-- | Inspect the next connection of the oldest obligation and advance or retire
-- it. Returns the header once that update is staged.
inspectHead ∷ Header → M (Header, Bool, EdgeResult)
inspectHead hdr = do
  let seqNo = hHead hdr
  r ← getRec (KeyTodo seqNo)
  case r of
    -- an obligation a replacement consumed keeps its sequence, so a number once issued names the same work or its end: it only
    -- waits for the head to reach it
    Just (RecTodo (Todo _ 0)) → do
      delRec (KeyTodo seqNo)
      -- passing a marker is not finishing an obligation: its work was reported when the replacement consumed it
      pure (hdr {hHead = seqNo + 1, hDone = hDone hdr - 1}, False, EdgeResult EdgeNone [])
    Just (RecTodo (Todo tile done)) | done >= 1 && done < edgeCount → do
      result ← inspectEdge tile (fromIntegral done)
      if done + 1 == edgeCount
        then do
          delRec (KeyTodo seqNo)
          pure (hdr {hHead = seqNo + 1}, True, result)
        else do
          putRec (KeyTodo seqNo) (RecTodo (Todo tile (done + 1)))
          pure (hdr, False, result)
    Nothing → corrupt (MissingObligation seqNo)
    Just _ → corrupt (MalformedRecord (KeyTodo seqNo))

-- ---------------------------------------------------------------------------
-- Retained state

-- | The header and every retained record, as a complete logical value. It is the
-- full-history reference the tests replay; a later store replaces the map with
-- pages and serves the same 'Provider'. The constructor is private.
data Retained = Retained
  { rHeader ∷ !Header
  , rRecords ∷ !(Map RecordKey Record)
  }
  deriving stock (Eq, Show)

-- | A fresh arena incarnation: no removal, no union, no obligation, revisions
-- zero.
newRetained ∷ ArenaId → Retained
newRetained arena =
  Retained (Header (Authority arena (Revision 0) (Revision 0) (Revision 0)) 0 0 0 0 0) Map.empty

-- | The control header.
retainedHeader ∷ Retained → Header
retainedHeader = rHeader

-- | Every retained record in key order.
retainedRecords ∷ Retained → [(RecordKey, Record)]
retainedRecords = Map.toAscList . rRecords

-- | The provider that serves every retained record.
retainedProvider ∷ Retained → Provider
retainedProvider r = recordProvider (rHeader r) (rRecords r)

-- | The accounted bytes of the header and the records.
retainedBytes ∷ Retained → Int
retainedBytes r = headerBytes + hBytes (rHeader r)

-- | The end and payload of a run record.
runPayload ∷ Record → Maybe (Int64, RunValue)
runPayload (RecRun hi) = Just (hi, RunTag ReplaceAir)
runPayload (RecMaskRun hi mask) = Just (hi, RunTag (ReplaceMask mask))
runPayload (RecExactRun hi cell) = Just (hi, RunExact cell)
runPayload _ = Nothing

-- | A provider over a map of records: exact lookups and a floor lookup over
-- the runs of a column. Whether the history holds a replacement is the header's, never the records': a history whose last rebuilt
-- class was closed again holds no membership record and is still live.
recordProvider ∷ Header → Map RecordKey Record → Provider
recordProvider hdr m =
  Provider
    { fetchRecord = \k → maybe Absent Found (Map.lookup k m)
    , fetchFloorRun = \col z → case Map.lookupLE (KeyRun col z) m of
        Just (KeyRun c lo, record) | c == col, Just (hi, payload) ← runPayload record → Found (lo, hi, payload)
        _ → Absent
    , fetchFloor = \k → maybe Absent Found (Map.lookupLE k m)
    , fetchNext = \k → maybe Absent Found (Map.lookupGT k m)
    , providerLive = hNextClass hdr /= 0
    }

-- | The retained air runs as validated intervals, for the existing removal-based
-- consumers ('Hetoimasia.Terrain.Changes.changesFromIntervals'). A run that
-- limits its levels to a corner mask is not removed and is in none of them: a
-- consumer reading these intervals reads every one as air.
retainedRemovals ∷ Retained → [(Column, ZRange)]
retainedRemovals r =
  [ (col, range)
  | (KeyRun col lo, RecRun hi) ← Map.toAscList (rRecords r)
  , Right range ← [mkZRange (toInteger lo) (toInteger hi)]
  ]

-- | Every retained run, air or mask, in ascending order of column and level: the
-- tagged form of "Hetoimasia.Terrain.Changes".
retainedReplacements ∷ Retained → [(Column, ZRange, Replacement)]
retainedReplacements r =
  [ (col, range, tag)
  | (KeyRun col lo, record) ← Map.toAscList (rRecords r)
  , Just (hi, RunTag tag) ← [runPayload record]
  , Right range ← [mkZRange (toInteger lo) (toInteger hi)]
  ]

-- | Every retained exact run in ascending order of column and level: the cell every level of the run holds, whatever the
-- source holds there ('Hetoimasia.Terrain.Changes.exactRuns').
retainedExactRuns ∷ Retained → [(Column, ZRange, Cell)]
retainedExactRuns r =
  [ (col, range, cell)
  | (KeyRun col lo, RecExactRun hi cell) ← Map.toAscList (rRecords r)
  , Right range ← [mkZRange (toInteger lo) (toInteger hi)]
  ]

-- | Why a candidate was not applied. The retained value is unchanged.
data ApplyError
  = -- | The candidate was prepared for another arena incarnation.
    WrongArena !ArenaId !ArenaId
  | -- | The candidate was prepared against a different authority than the
    -- retained value now has: it is stale.
    StaleBase !Authority !Authority
  deriving stock (Eq, Show)

-- | Apply a candidate if and only if it was prepared against exactly the
-- retained value's incarnation and revisions. A rejected candidate leaks
-- nothing. Applying one candidate stales every other candidate prepared from the
-- same base, including a frontier-only one.
applyCandidate ∷ Candidate → Retained → Either ApplyError Retained
applyCandidate c (Retained h records)
  | authArena (cBase c) /= authArena (hAuthority h) = Left (WrongArena (authArena (cBase c)) (authArena (hAuthority h)))
  | cBase c /= hAuthority h = Left (StaleBase (cBase c) (hAuthority h))
  | otherwise = Right (Retained (cNext c) (foldl' write records (cWrites c)))
  where
    write m (k, Just v) = Map.insert k v m
    write m (k, Nothing) = Map.delete k m

-- | Rebuild a retained value from a header and records, checking that they are
-- a legitimate state: kinds match their keys, runs are disjoint and no two that
-- touch carry the same payload, forest chains are short and end at a stored root, obligations are
-- exactly the sequences the header names and the byte total matches.
retainedFromRecords ∷ Header → [(RecordKey, Record)] → Either Integrity Retained
retainedFromRecords h entries = do
  let m = Map.fromList entries
  mapM_ kindOk (Map.toList m)
  runsOk m
  mapM_ (chainOk m) [k | (KeyLink k, RecChild _) ← Map.toList m]
  classesOk m
  membersOk m
  todosOk m
  if hBytes h /= sum [entryBytes k r | (k, r) ← Map.toList m] then Left BadAccounting else pure ()
  pure (Retained h m)
  where
    kindOk (k, r) = case (k, r) of
      (KeyRun _ lo, RecRun hi) | lo >= bottomLevel && lo < hi && hi <= topExclusive → Right ()
      (KeyRun _ lo, RecMaskRun hi mask) | lo >= bottomLevel && lo < hi && hi <= topExclusive && cornerMaskValue mask /= 0 → Right ()
      (KeyLink _, RecRoot (Root size _)) | size >= 1 → Right ()
      (KeyLink node, RecChild parent) | parent /= node → Right ()
      (KeyRun _ lo, RecExactRun hi cell) | lo >= bottomLevel && lo < hi && hi <= topExclusive && validPayload (RunExact cell) → Right ()
      (KeyTodo _, RecTodo (Todo _ done)) | done < edgeCount → Right ()
      (KeyMember _ _ lo, RecMember hi (ClassNode _)) | lo >= bottomLevel && lo < hi && hi <= topExclusive → Right ()
      -- a run that replaced a cell of a source component keeps the component's own space as its class
      (KeyMember _ _ lo, RecMember hi (SrcNode _)) | lo >= bottomLevel && lo < hi && hi <= topExclusive → Right ()
      (KeyCut _ axis _, RecCut) | axis < 3 → Right ()
      -- a source cell has one void (index 0): a piece names no other
      (KeyPiece _ _ _ _ idx, RecPiece (ClassNode _)) | idx == 0 → Right ()
      (KeyLink (ClassNode _), RecFamily mask _) | mask >= 1 && mask <= 7 → Right ()
      _ → Left (MalformedRecord k)
    -- a rebuilt class is a node the header has allocated, whose chain ends at a stored root; with no class allocated there is
    -- no class and no membership at all
    classRefs m =
      Set.toList . Set.fromList $
        [c | (KeyLink (ClassNode c), _) ← Map.toList m]
          <> [c | (KeyLink (FamNode c _ _ _), _) ← Map.toList m]
          <> [c | (_, RecChild (ClassNode c)) ← Map.toList m]
          <> [c | (_, RecChild (FamNode c _ _ _)) ← Map.toList m]
          <> [c | (_, RecMember _ (ClassNode c)) ← Map.toList m]
          <> [c | (_, RecPiece (ClassNode c)) ← Map.toList m]
    classesOk m =
      case [c | c ← classRefs m, c >= hNextClass h] of
        c : _ → Left (MalformedRecord (KeyLink (ClassNode c)))
        [] → mapM_ (\c → chainOk m (ClassNode c)) (classRefs m)
    -- membership: pieces of a run never overlap and a piece of a component's grid lies on cuts of that grid
    membersOk m =
      let members = [(col, i, lo, hi) | (KeyMember col i lo, RecMember hi _) ← Map.toAscList m]
          overlap = [KeyMember c2 i2 l2 | ((c1, i1, _, h1), (c2, i2, l2, _)) ← zip members (drop 1 members), c1 == c2 && i1 == i2 && l2 < h1]
          offGrid = [k | (k@(KeyPiece key z y x _), _) ← Map.toList m, not (all (\(a, c) → Map.member (KeyCut key a c) m) [(0, x), (1, y), (2, z)])]
          -- a member lies over cells of a run of its column (a void is index 0 there), so replay cannot name a class for a position
          -- that holds no void
          -- and only over cells of a run that holds a void: an exact full block holds none
          runsOf col = [(lo, hi) | (KeyRun c lo, record) ← Map.toAscList m, c == col, Just (hi, payload) ← [runPayload record], holdsVoid payload]
          holdsVoid payload = case payload of
            RunTag ReplaceAir → True
            RunTag (ReplaceMask mask) → any (\k → not (null (cellComponents (keyOpenings k)))) (resolveCorner mask)
            RunExact cell → cell == Air || not (null (cellComponents (cellOpenings cell)))
          covered col a b = go a (runsOf col)
            where
              go cur rs
                | cur >= b = True
                | otherwise = case [hi | (lo, hi) ← rs, lo <= cur, cur < hi] of
                    hi : _ → go hi rs
                    [] → False
          orphan = [KeyMember col i lo | (col, i, lo, hi) ← members, i /= 0 || not (covered col lo hi)]
       in case overlap <> offGrid <> orphan of
            k : _ → Left (MalformedRecord k)
            [] → Right ()
    runsOk m =
      let runs = [(col, lo, hi, payload) | (KeyRun col lo, record) ← Map.toAscList m, Just (hi, payload) ← [runPayload record]]
          bad = [KeyRun c2 l2 | ((c1, _, h1, p1), (c2, l2, _, p2)) ← zip runs (drop 1 runs), c1 == c2, l2 < h1 || (l2 == h1 && p1 == p2)]
       in case bad of
            (k : _) → Left (MalformedRecord k)
            [] → Right ()
    chainOk m node = go node (0 ∷ Int)
      where
        go cur depth
          | depth > maxLinkChain = Left (ChainTooLong node)
          | otherwise = case Map.lookup (KeyLink cur) m of
              Just (RecRoot _) → Right ()
              -- a family template names its instances: a member may name it (the point reader resolves the instance), but a chain
              -- of joins never ends in one, which the point reader refuses
              Just (RecFamily _ _) | depth == 0 → Right ()
              Just (RecChild parent) → go parent (depth + 1)
              Nothing | FamNode c _ _ _ ← cur, Just (RecFamily _ _) ← Map.lookup (KeyLink (ClassNode c)) m → Right ()
              _ → Left (MalformedRecord (KeyLink cur))
    todosOk m =
      let present = [s | (KeyTodo s, _) ← Map.toAscList m]
          expected = if hTail h == hHead h then [] else [hHead h .. hTail h - 1]
          markers = fromIntegral (length [() | (KeyTodo _, RecTodo (Todo _ 0)) ← Map.toAscList m]) ∷ Word64
       in if hTail h < hHead h || present /= expected || markers /= hDone h || hDone h > hTail h - hHead h
            then Left (MissingObligation (hHead h))
            else Right ()

-- ---------------------------------------------------------------------------
-- Queries

runQuery ∷ Env → Provider → M a → Observed a
runQuery env prov m = case runM m env prov (emptyS caps) of
  Right (a, s) → Observed (Right a) (sReads s)
  Left (Failure (StopMissing k) n _ _ _) → Observed (Left (MissingRecord k)) n
  Left (Failure (StopCorrupt i) n _ _ _) → Observed (Left (Inconsistent i)) n
  Left (Failure (StopCapacity CapacityReads) n _ _ _) → Observed (Left (ReadLimit (capReads caps))) n
  Left (Failure (StopCapacity cap) n _ _ _) → Observed (Left (QueryCapacity cap)) n
  Left (Failure StopOverflow n _ _ _) → Observed (Left (Inconsistent BadAccounting)) n
  where
    limits = envLimitsField env
    caps =
      Caps
        { capReads = limitInspectedRecords limits
        , capWrites = limitDeltaRecords limits
        , capDelta = limitDeltaBytes limits
        , capScratch = limitScratchBytes limits
        , capRetained = limitRetainedBytes limits
        , capBase = 0
        }

-- | Whether a node's class is known.
nodeKnown ∷ Node → M Bool
nodeKnown node = rootKnown . snd <$> findRoot node

-- | The surviving parts of a source component, by the class of each, in the order of their lowest cell: empty for a component
-- that no replacement touched (it is its own one part, by the node of its key) and for one with no cell left. A part is named by
-- the root of its class, so two parts that the model has joined are one.
componentParts ∷ ComponentKey → M [Node]
componentParts key = do
  live ← askLive
  if not live
    then pure []
    else do
      first ← getOrdered True (KeyPiece key minBound minBound minBound (negate 1))
      go first []
  where
    go r acc = case r of
      Just (k@(KeyPiece key' pz py px _), RecPiece node) | key' == key → do
        -- a family names the instance that holds the cell
        named ← case tileCoord (toInteger px) (toInteger py) (toInteger pz) of
          Right t → resolveFamily t node
          Left _ → pure node
        (root, _) ← findRoot named
        next' ← getOrdered True k
        go next' (if root `elem` acc then acc else acc <> [root])
      _ → pure acc

-- | Whether a source component has any membership record: the replacement cut or rebuilt it.
componentTouched ∷ ComponentKey → M Bool
componentTouched key = do
  live ← askLive
  if not live
    then pure False
    else do
      r ← getOrdered True (KeyCut key 0 minBound)
      pure (case r of Just (KeyCut key' _ _, _) | key' == key → True; _ → False)

-- | The root of a node's class, for comparing classes. A source component that a replacement cut has several: its answer is the
-- class of its first part (the one with the lowest cell), and a component with none left answers its own node.
queryNodeClass ∷ Env → Provider → Node → Observed Node
queryNodeClass env prov node = runQuery env prov $ case node of
  SrcNode key → do
    touched ← componentTouched key
    if touched
      then do
        parts ← componentParts key
        case parts of
          p : _ → pure p
          [] → pure node
      else fst <$> findRoot node
  _ → fst <$> findRoot node

-- | The classes of the parts of a source component, in the order of their lowest cell; the component's own class when no
-- replacement touched it, none when it has no cell left.
queryComponentParts ∷ Env → Provider → ComponentKey → Observed [Node]
queryComponentParts env prov key = runQuery env prov $ do
  touched ← componentTouched key
  if touched
    then componentParts key
    else (\(r, _) → [r]) <$> findRoot (SrcNode key)

-- | Whether a tile is currently air by removal. A narrowed cell still holds solid
-- and is not removed.
queryRemoved ∷ Env → Provider → TileCoord → Observed Bool
queryRemoved env prov tile = runQuery env prov $ do
  now ← cellNow tile
  pure $ case now of NowRemoved _ → True; _ → False

-- | Whether a source component's class is known. A component of the compiled
-- source is known exactly when its class holds an exterior component or has
-- been joined to known space.
queryComponentKnown ∷ Env → Provider → ComponentKey → Observed Bool
queryComponentKnown env prov key = runQuery env prov $ do
  touched ← componentTouched key
  if touched
    then do
      parts ← componentParts key
      known ← mapM nodeKnown parts
      pure (not (null known) && and known)
    else nodeKnown (SrcNode key)

-- | Where a page of a boundary starts: the identity of a box of an untouched component, or the lowest cell of a piece of a component a
-- replacement cut or rebuilt (its z, y and x).
data BoundaryCursor
  = BoundaryBox !Int
  | BoundaryPiece !Int64 !Int64 !Int64
  deriving stock (Eq, Ord, Show)

-- | The start of a component's boundary.
boundaryStart ∷ BoundaryCursor
boundaryStart = BoundaryBox 0

-- | One page of a known component's compressed boundary. The description is
-- paged so that neither the traversal nor the output is unbounded: a page holds
-- whole boxes of the component's class (or, once a replacement has cut or rebuilt the component, whole pieces of its grid):
-- at most 'limitBoundaryFaces' of them are scanned and as many faces returned (a page may hold fewer, or none, when
-- the ones it scans lie inside the class), and 'pageNext' is where the next page begins.
data BoundaryPage = BoundaryPage
  { pageFaces ∷ [BoundaryFace]
  , pageNext ∷ !(Maybe BoundaryCursor)
  -- ^ Where the next page resumes.
  , pageVisited ∷ !Int
  -- ^ The member entries this page visited. Never above the limit: resuming
  -- seeks in an ordered set and walks nothing before the page.
  }
  deriving stock (Eq, Show)

-- | The compressed exposed boundary of a source component, when the component is known, one bounded page at a time from a cursor
-- (start at 'boundaryStart'; each page names where the next resumes): at most six faces per box of the class, each a rectangle of
-- cells with what lies across, never an enumeration of exposed tiles. Once a replacement has cut or rebuilt the component, the
-- description is of the pieces of its grid that are known now, each by its own faces: a face lies against what the cell across its
-- first tile holds (the grid is cut at every changed cell, so that cell speaks for the face except where it borders another
-- component's box), and a face between two cells of one class is none. The page's accounted bytes are charged
-- through the same function as every read and write, before the page is built; a
-- limit too small for a page is refused ('QueryCapacity'). The whole description is the pages in order.
queryKnownBoundary ∷ Env → Provider → ComponentKey → BoundaryCursor → Observed (Maybe BoundaryPage)
queryKnownBoundary env prov key from = runQuery env prov $ do
  touched ← componentTouched key
  let limit = limitBoundaryFaces (envLimitsField env)
  if touched
    then do
      spend (ChargeOutput (boundaryPageBytes limit))
      Just <$> touchedBoundaryPage env key from limit
    else do
      known ← nodeKnown (SrcNode key)
      if not known
        then pure Nothing
        else do
          spend (ChargeOutput (boundaryPageBytes limit))
          let start = case from of BoundaryBox n → max 0 n; BoundaryPiece {} → 0
          case componentBoundaryPage (envConn env) (envMembers env) key start limit of
            Nothing → corrupt (UnknownComponent key)
            Just (faces, next, visited) → pure (Just (BoundaryPage faces (BoundaryBox <$> next) visited))

-- | A page of the faces of the known pieces of a touched component's grid, from the piece at a cursor.
touchedBoundaryPage ∷ Env → ComponentKey → BoundaryCursor → Int → M BoundaryPage
touchedBoundaryPage env key from limit = do
  let startKey = case from of
        BoundaryPiece z y x → KeyPiece key z y x (negate 1)
        BoundaryBox _ → KeyPiece key minBound minBound minBound (negate 1)
  first ← getOrdered True startKey
  go first [] (0 ∷ Int) (0 ∷ Int)
  where
    boxes = maybe [] (map fst) (componentRangesRetained (envConn env) key)
    go r acc count visited = case r of
      Just (k@(KeyPiece key' pz py px _), RecPiece node) | key' == key →
        if visited >= limit
          then pure (BoundaryPage (concat (reverse acc)) (Just (BoundaryPiece pz py px)) visited)
          else do
            faces ← pieceFaces pz py px node
            let total = count + length faces
            if total > limit && count > 0
              then pure (BoundaryPage (concat (reverse acc)) (Just (BoundaryPiece pz py px)) visited)
              else do
                next' ← getOrdered True k
                go next' (faces : acc) total (visited + 1)
      _ → pure (BoundaryPage (concat (reverse acc)) Nothing visited)
    -- the faces of one piece of the grid, when its class is known: the piece is the cell range from its lowest cell to the next cut of
    -- the grid on each axis, or the end of its box
    pieceFaces pz py px node = case tileCoord (toInteger px) (toInteger py) (toInteger pz) of
      Left _ → pure []
      Right tile → do
        named ← resolveFamily tile node
        known ← nodeKnown named
        if not known
          then pure []
          else do
            (root, _) ← findRoot named
            let at = (toInteger px, toInteger py, toInteger pz)
                containing = [b | b ← boxes, within at b]
            case containing of
              [] → pure []
              b : _ → do
                hx ← upper 0 (toInteger px) (rangeXHi b)
                hy ← upper 1 (toInteger py) (rangeYHi b)
                hz ← upper 2 (toInteger pz) (rangeZHi b)
                let cells = CellRange (toInteger px) hx (toInteger py) hy (toInteger pz) hz
                catMaybes <$> mapM (face root cells) [(axis, high) | axis ← [0, 1, 2 ∷ Int], high ← [False, True]]
    within (x, y, z) b = rangeXLo b <= x && x < rangeXHi b && rangeYLo b <= y && y < rangeYHi b && rangeZLo b <= z && z < rangeZHi b
    -- the end of the piece's cell on an axis: the next cut above its lowest coordinate, or the end of its box
    upper axis lo boxHi = do
      r ← getOrdered True (KeyCut key axis (fromInteger lo))
      pure $ case r of
        Just (KeyCut k a c, RecCut) | k == key && a == axis → min boxHi (toInteger c)
        _ → boxHi
    face root cells (axis, high) =
      let layer = slab axis high cells
          shifted = shiftSlab axis (if high then 1 else -1) layer
          kind = case (axis, high) of
            (0, True) → WallFace East
            (0, False) → WallFace West
            (1, True) → WallFace South
            (1, False) → WallFace North
            (_, True) → TopFace
            (_, False) → BottomFace
          (lo, hi) = case axis of
            0 → (rangeXLo cells, rangeXHi cells)
            1 → (rangeYLo cells, rangeYHi cells)
            _ → (rangeZLo cells, rangeZHi cells)
          limitHit = if high then hi >= 2 ^ (62 ∷ Int) else lo <= negate (2 ^ (62 ∷ Int))
          across = (rangeXLo shifted, rangeYLo shifted, rangeZLo shifted)
       in if limitHit
            then pure (Just (BoundaryFace layer kind AcrossLimit))
            else case (\(x, y, z) → tileCoord x y z) across of
              Left _ → pure (Just (BoundaryFace layer kind AcrossLimit))
              Right t → do
                now ← cellNow t
                found ← nodeOfM env t now 0
                case found of
                  Nothing → pure (Just (BoundaryFace layer kind (AcrossTiles shifted AcrossSolid)))
                  Just n → do
                    (other, _) ← findRoot n
                    pure (if other == root then Nothing else Just (BoundaryFace layer kind (AcrossTiles shifted AcrossOtherVoid)))

-- | What is known of the empty space of a tile.
data VoidKnowledge
  = -- | The tile has no empty space (a full block).
    NoVoidHere
  | VoidKnown
  | VoidUnknown
  deriving stock (Eq, Show)

-- | What is known of the solid of a tile.
data SolidKnowledge
  = -- | The tile holds no solid (air or removed).
    NoSolid
  | SolidKnown
  | SolidUnknown
  deriving stock (Eq, Show)

-- | The two separate facts about a tile. Known solid and known void never imply
-- each other across components: a ramp seen from the side is a known solid over
-- an unknown void.
data CellKnowledge = CellKnowledge
  { cellSolid ∷ !SolidKnowledge
  , cellVoid ∷ !VoidKnowledge
  }
  deriving stock (Eq, Show)

-- | How a tile is presented, as a function of what is known.
data Presentation
  = -- | Neither the solid nor the void is known (generic fog).
    FullyUnknown
  | -- | The solid is known and the void is not (a visible ramp over an unknown
    -- void).
    KnownSolidUnknownVoid
  | -- | Everything the tile holds is known.
    Ordinary
  deriving stock (Eq, Show)

-- | The presentation of a tile's knowledge.
presentation ∷ CellKnowledge → Presentation
presentation (CellKnowledge solid void) = case (solid, void) of
  (SolidKnown, VoidUnknown) → KnownSolidUnknownVoid
  (SolidUnknown, VoidUnknown) → FullyUnknown
  (SolidUnknown, NoVoidHere) → FullyUnknown
  (NoSolid, VoidUnknown) → FullyUnknown
  _ → Ordinary

-- | What is known of a tile, from the source, the retained replacements and the
-- retained knowledge alone. Residency, materialization and camera motion are
-- not inputs. A required record the provider has not supplied is
-- 'MissingRecord', never unknown.
queryCell ∷ Env → Provider → TileCoord → Observed CellKnowledge
queryCell env prov tile = runQuery env prov $ do
  now ← cellNow tile
  voidKnown ← knownVoid env tile now
  if occupiedNow now
    then do
      solid ← solidKnown env tile now (voidKnown == VoidKnown)
      pure (CellKnowledge (if solid then SolidKnown else SolidUnknown) voidKnown)
    else pure (CellKnowledge NoSolid voidKnown)

knownVoid ∷ Env → TileCoord → CellNow → M VoidKnowledge
knownVoid env tile now = do
  found ← nodeOfM env tile now 0
  case found of
    Nothing → pure NoVoidHere
    Just node → (\k → if k then VoidKnown else VoidUnknown) <$> nodeKnown node

-- | Whether a solid tile is exposed, over positive area, to known empty space:
-- its own void when that is known (the surface of a ramp faces it), a known
-- neighbour whose portal lies over the tile's solid face section, or the sky
-- above the top level.
solidKnown ∷ Env → TileCoord → CellNow → Bool → M Bool
solidKnown env tile now ownKnown
  | ownKnown = pure True
  | otherwise = anyM exposedOn cellFaces
  where
    ours = openingsOf now
    exposedOn face = case neighbourTile face tile of
      Left _
        | face == TopFace → pure (sum [openingArea (portalOpening p) | p ← portalsOn TopFace ours] < 1)
        | otherwise → pure False
      Right nb → do
        other ← cellNow nb
        let theirs = openingsOf other
            connections = connectCells tile ours nb theirs
        anyM
          ( \comp → do
              let index = componentIndex comp
                  total = sum [openingArea (portalOpening p) | p ← componentPortals comp, portalFace p == oppositeFace face]
                  joined = sum [connectionArea c | c ← connections, componentRefIndex (connectionTo c) == index]
              if total - joined > 0
                then do
                  found ← nodeOfM env nb other index
                  case found of
                    Just node → nodeKnown node
                    Nothing → pure False
                else pure False
          )
          (cellComponents theirs)

anyM ∷ (a → M Bool) → [a] → M Bool
anyM _ [] = pure False
anyM f (x : xs) = do
  r ← f x
  if r then pure True else anyM f xs

-- | The state of one removal's obligation, separate from whether any class it
-- touches is known.
data ObligationState
  = -- | Allocated, with no connection inspected yet.
    Unseen
  | -- | Partly inspected; the remaining connections stay queued.
    Pending
  | -- | Every connection inspected and the record retired.
    Expanded
  deriving stock (Eq, Show)

-- | The state of the obligation with a sequence number, or 'Nothing' for one
-- not yet allocated. A sequence below the header's oldest unfinished one is
-- expanded; one inside the window is read from its record.
queryObligation ∷ Env → Header → Provider → Word64 → Observed (Maybe ObligationState)
queryObligation env hdr prov seqNo
  | seqNo < hHead hdr = Observed (Right (Just Expanded)) 0
  | seqNo >= hTail hdr = Observed (Right Nothing) 0
  | otherwise = runQuery env prov $ do
      r ← getRec (KeyTodo seqNo)
      case r of
        Just (RecTodo (Todo _ done))
          | done == 0 → pure (Just Expanded)
          | done == 1 → pure (Just Unseen)
          | otherwise → pure (Just Pending)
        Nothing → corrupt (MissingObligation seqNo)
        Just _ → corrupt (MalformedRecord (KeyTodo seqNo))

-- ---------------------------------------------------------------------------
-- Replacing cells
--
-- A replacement gives one or two cells their exact final cells together. When it adds solid it can cut the space it fills into
-- several, and which cells stay joined only the final terrain says, so the model works the classes out again from the terrain
-- ("Hetoimasia.Terrain.Internal.Discovery.Rebuild") instead of undoing joins. That can be a lot of work for a small edit (the
-- space around a filled cell can be the whole sky), so it is prepared in /private steps/ of a bounded allowance each, and only
-- a complete preparation yields a candidate.
--
-- A 'Preparation' is plain data: the base it was begun against, the cells, a phase and what the phases so far gathered. A step
-- reads the retained state only through the provider, charges every read and every working record before it is made, and
-- stops, with the completed prefix kept in the value it returns, when the allowance is spent; a step that cannot make even its
-- first primitive is a typed refusal that names what it needed and what it had. A record the provider has not supplied suspends
-- the preparation, never decides it. The working records of a preparation and the candidate it ends with are not limited by one
-- allowance; each step's reads, working writes and scratch are.

-- | What the preparation is doing.
data Phase
  = -- | Resolving the cell each entry holds now, from the model's own records: the next entry.
    PhResolve !Int
  | -- | Reading every run of the overlay: the last key read.
    PhScanRuns !(Maybe RecordKey)
  | -- | Reading every membership record: the last key read.
    PhScanMembers !(Maybe RecordKey)
  | -- | Working the domain and the final partition out of what was read, a paid unit at a time.
    PhSolve
  | -- | Reading what the old classes of the final cells knew.
    PhKnow
  | -- | Reading every link of the forest: the last key read.
    PhScanLinks !(Maybe RecordKey)
  | -- | Reading the unfinished obligations: the next sequence.
    PhTodos !Word64
  | -- | Making the candidate, a paid unit at a time.
    PhAssemble
  deriving stock (Eq, Show)

-- | A walk over paid work that has not yet been done: the work is done, one paid unit at a time, only as it is advanced. Two cursors are
-- equal and show alike, because the work they hold is a function of the preparation they belong to.
newtype Cursor a = Cursor (Steps a)

instance Show (Cursor a) where
  show _ = "<cursor>"

instance Eq (Cursor a) where
  _ == _ = True

-- | A cell whose old knowledge a preparation reads.
data KnowTarget = KnowUnchanged !TileCoord !Int | KnowChanged !TileCoord
  deriving stock (Eq, Show)

-- | A replacement in progress.
data Preparation = Preparation
  { prHeader ∷ !Header
  , prEntries ∷ ![(TileCoord, Cell)]
  -- ^ The final cells, in tile order.
  , prPhase ∷ !Phase
  , prCurrent ∷ ![(TileCoord, Cell)]
  -- ^ The cells the entries hold now, as far as they are resolved.
  , prOverlay ∷ !Overlay
  , prMembers ∷ !(Map RecordKey Record)
  , prSolve ∷ !(Maybe (Cursor Solved))
  , prSolved ∷ !(Maybe Solved)
  , prKnowQueue ∷ ![KnowTarget]
  , prKnown ∷ !(Map (TileCoord, Int) Bool)
  , prChangedOld ∷ !(Map TileCoord [(Int, Bool)])
  , prAllLinks ∷ !(Map RecordKey Record)
  , prTodos ∷ ![(Word64, Todo)]
  -- ^ The unfinished obligations read so far, newest first.
  , prAssemble ∷ !(Maybe (Cursor (Either Refusal Candidate)))
  , prAnswers ∷ !Answers
  -- ^ The answers the primitive in flight had been given when its step ended: it goes on from them, a read at a time.
  , prReads ∷ !Int
  -- ^ The records the provider answered, over every step so far.
  , prAttempts ∷ !Int
  -- ^ The records the provider was asked for, answered or not: a record it had not supplied, asked for again on resumption, counts each time.
  , prPeak ∷ !Int
  -- ^ The greatest scratch any step of the preparation reached.
  , prBacking ∷ !Int
  -- ^ The private working records the preparation has written to its backing (units of 'workUnitBytes'). They are charged as writes of
  -- the step that wrote them and held in the backing, not in the scratch of any later step; the backing is reserved from the store's
  -- capacity until the preparation commits or is dropped.
  }
  deriving stock (Eq, Show)

-- | What the pure work found.
data Solved = Solved
  { slChanged ∷ ![(TileCoord, Cell, Cell)]
  -- ^ The cells that change: tile, the cell it holds now, the cell it is to hold.
  , slFinalOverlay ∷ !Overlay
  , slSources ∷ ![ComponentKey]
  , slSrcPairs ∷ !(Set.Set (ComponentKey, Maybe Word64))
  , slOldRanges ∷ ![(Column, Int64, Int64)]
  -- ^ The levels of the old overlay that lie in the domain: a whole air run, or the levels of a run of cells that the walk reached.
  , slDomainRuns ∷ !(Map Column [(Int64, Int64)])
  , slFinal ∷ !Final
  }
  deriving stock (Eq, Show)

-- | The outcome of a replacement.
data ExchangeOutcome
  = -- | The request is malformed: nothing was read.
    ExchangeInvalid
  | -- | Every final cell is the cell the tile holds: nothing to record, no revision.
    ExchangeUnchanged
  | -- | The complete candidate.
    ExchangeStaged !Candidate
  | -- | A required record has not been supplied. Nothing was staged.
    ExchangeSuspended !RecordKey
  deriving stock (Eq, Show)

-- | What a step of a preparation did.
data Prepared
  = PreparedInvalid
  | PreparedUnchanged
  | -- | The allowance was spent; the preparation goes on from here.
    PreparedProgress !Preparation
  | PreparedStaged !Candidate
  | -- | The next record has not been supplied; the preparation waits for it, and holds what it had.
    PreparedSuspended !RecordKey !Preparation
  deriving stock (Eq, Show)

-- | The answers the provider gave over one or more steps, as the model was given them: the exact records, the floor lookups of runs and
-- the ordered reads (the record at or below a key, or the first above it), the completed prefix of a step that ended early included.
data Trace = Trace
  { traceRecords ∷ ![(RecordKey, Maybe Record)]
  , traceFloors ∷ ![((Column, Int64), Maybe (Int64, Int64, RunValue))]
  , traceOrdered ∷ ![((Bool, RecordKey), Maybe (RecordKey, Record))]
  }
  deriving stock (Eq, Show)

instance Semigroup Trace where
  Trace a b c <> Trace a' b' c' = Trace (a <> a') (b <> b') (c <> c')

instance Monoid Trace where
  mempty = Trace [] [] []

traceOf ∷ Answers → Trace
traceOf (Answers r f o d) = Trace [(k, v) | (k, v) ← Map.toAscList r, not (Set.member k d)] (Map.toAscList f) (Map.toAscList o)

-- | Begin a replacement of one or two cells. The entries are a set, resolved in tile order; a request with no entry, with more
-- than two, with one tile twice, with a corner solid of mask 0 or with a material the source does not declare is 'PreparedInvalid'
-- before any record is read.
beginReplacement ∷ Env → Header → [(TileCoord, Cell)] → Prepared
beginReplacement env hdr entries = case canonical of
  Nothing → PreparedInvalid
  Just es → PreparedProgress (Preparation hdr es (PhResolve 0) [] Map.empty Map.empty Nothing Nothing [] Map.empty Map.empty Map.empty [] Nothing noAnswers 0 0 0 0)
  where
    source = envSource env
    key (TileCoord x y z) = (axisValue z, axisValue y, axisValue x)
    -- the source's own identifier of a material, so a retained cell never holds a caller's copy; nothing for one it does not declare
    own cell = case cell of
      Air → Just Air
      Solid material shape → (`Solid` shape) <$> declared material
      CornerSolid material mask → if cornerMaskValue mask /= 0 then (`CornerSolid` mask) <$> declared material else Nothing
    declared material = find (== material) (sourceMaterialList source)
    -- one entry or two, decided from the first three list cells, so a long or endless request is refused without being traversed
    canonical = case entries of
      [(t, c)] → (\c' → [(t, c')]) <$> own c
      [(t1, c1), (t2, c2)]
        | t1 /= t2 → do
            c1' ← own c1
            c2' ← own c2
            pure (sortOn (key . fst) [(t1, c1'), (t2, c2')])
      _ → Nothing

-- | Run a replacement to its end with the same allowance for every step: the candidate, or why there is none. A step that
-- cannot make its first primitive is the refusal; a record the provider has not supplied is a suspension.
stageReplacement ∷ Env → Header → Provider → Allowance → [(TileCoord, Cell)] → Either Refusal ExchangeOutcome
stageReplacement env hdr prov allow entries = fst (stageReplacementTraced env hdr prov allow entries)

-- | 'stageReplacement' and every answer the provider gave it, over every step.
stageReplacementTraced ∷ Env → Header → Provider → Allowance → [(TileCoord, Cell)] → (Either Refusal ExchangeOutcome, Trace)
stageReplacementTraced env hdr prov allow entries = case beginReplacement env hdr entries of
  PreparedProgress p → go p mempty
  _ → (Right ExchangeInvalid, mempty)
  where
    go p acc = case stepReplacementTraced env hdr prov allow p of
      (Left refusal, t) → (Left refusal, acc <> t)
      (Right PreparedInvalid, t) → (Right ExchangeInvalid, acc <> t)
      (Right PreparedUnchanged, t) → (Right ExchangeUnchanged, acc <> t)
      (Right (PreparedStaged c), t) → (Right (ExchangeStaged c), acc <> t)
      (Right (PreparedSuspended k _), t) → (Right (ExchangeSuspended k), acc <> t)
      (Right (PreparedProgress p'), t) → go p' (acc <> t)

-- | The records the provider was asked for, over every step so far.
preparationReads ∷ Preparation → Int
preparationReads = prReads

-- | What a primitive needs of a resource, and what the step had, for the typed refusal of a step that cannot make its first one.
primitiveFigures ∷ DiscoveryLimits → Caps → Preparation → Capacity → (Int, Int)
primitiveFigures limits caps prep cap = case cap of
  CapacityReads → (1, capReads caps)
  CapacityWrites → (nextUnit prep, capWrites caps)
  -- what the next primitive needs on top of what the preparation already holds: the answers and the private working records it carries
  CapacityScratchBytes →
    let Answers recs floors ordered _ = prAnswers prep
        held = (Map.size recs + Map.size floors + Map.size ordered) * maxRecordBytes
     in (held + max maxRecordBytes (nextUnit prep * workUnitBytes), capScratch caps)
  CapacityDeltaBytes → (headerBytes, capDelta caps)
  CapacityRetainedBytes → (minimumRetainedBytes, capRetained caps)
  CapacityObligations → (1, limitPendingObligations limits)

-- | The working records the next unit of a preparation costs, when it is a paid unit.
nextUnit ∷ Preparation → Int
nextUnit prep = case (prPhase prep, prSolve prep, prAssemble prep) of
  (PhSolve, Just (Cursor (Pay n _)), _) → n
  (PhAssemble, _, Just (Cursor (Pay n _))) → n
  _ → 1

-- | One step of a replacement: as many primitives as the allowance allows.
stepReplacement ∷ Env → Header → Provider → Allowance → Preparation → Either Refusal Prepared
stepReplacement env hdr prov allow prep = fst (stepReplacementTraced env hdr prov allow prep)

-- | 'stepReplacement' and the answers the provider gave it, those of the prefix it completed and those of the primitive it was in
-- the middle of when the allowance ended or a record was missing.
stepReplacementTraced ∷ Env → Header → Provider → Allowance → Preparation → (Either Refusal Prepared, Trace)
stepReplacementTraced env hdr prov allow prep0
  | hAuthority hdr /= hAuthority (prHeader prep0) || hBytes hdr /= hBytes (prHeader prep0) || hNextClass hdr /= hNextClass (prHeader prep0) = (Left (Corrupt BadAccounting), mempty)
  | otherwise = loop prep0 (seededS caps (prAnswers prep0)) (prAnswers prep0) 0 mempty
  where
    limits = envLimitsField env
    caps = capsOf limits allow hdr
    backingBytes p = prBacking p * workUnitBytes
    count (Answers a b c _) = Map.size a + Map.size b + Map.size c
    -- what a finished primitive leaves behind: its answers are no longer held, and the next primitive starts with none
    released st = st {sCache = Map.empty, sFloor = Map.empty, sOrdered = Map.empty, sDerived = Set.empty, sScratch = sWorking st * workUnitBytes}
    -- what the provider gave in this step: the answers a primitive carried over from an earlier step were counted there
    given (Answers a b c d) (Answers a' b' c' _) = traceOf (Answers (Map.difference a a') (Map.difference b b') (Map.difference c c') d)
    loop prep s seed n tr = case runM (advance env prep) env prov s of
      Right (Left outcome, s') → (outcome, tr <> given (answersOf s') seed)
      Right (Right prep', s')
        -- the working records the primitive wrote go to the private backing, which is reserved from the store's capacity: a backing that
        -- no longer fits is the store-capacity refusal, and nothing is published
        | backingBytes prep'' + capBase caps > capRetained caps ->
            (Left (CapacityBlocked CapacityRetainedBytes (backingBytes prep'' + capBase caps) (capRetained caps)), tr <> given (answersOf s') seed)
        | otherwise → loop prep'' (released s') noAnswers (n + 1 ∷ Int) (tr <> given (answersOf s') seed)
        where
          prep'' = prep' {prBacking = prBacking prep' + (sWorking s' - sWorking s)}
      Left (Failure (StopMissing k) r pk _ ans) → (Right (PreparedSuspended k prep {prAnswers = ans, prReads = prReads prep0 + r - 1, prAttempts = prAttempts prep0 + r, prPeak = max (prPeak prep0) pk}), tr <> given ans seed)
      Left (Failure (StopCapacity cap) r pk _ ans)
        -- a step that completed no primitive and gained no answer could not make its first: the refusal names what that needed
        | n == 0 && count ans <= count (prAnswers prep0) → (Left (uncurry (CapacityBlocked cap) (primitiveFigures limits caps prep cap)), tr)
        | otherwise → (Right (PreparedProgress prep {prAnswers = ans, prReads = prReads prep0 + r, prAttempts = prAttempts prep0 + r, prPeak = max (prPeak prep0) pk}), tr <> given ans seed)
      Left (Failure (StopCorrupt i) _ _ _ _) → (Left (Corrupt i), tr)
      Left (Failure StopOverflow _ _ _ _) → (Left AuthorityOverflow, tr)

-- | The outcome of one primitive: the next preparation, or the end of the work.
type Primitive = M (Either (Either Refusal Prepared) Preparation)

continueWith ∷ Preparation → Primitive
continueWith = pure . Right

finishWith ∷ Prepared → Primitive
finishWith = pure . Left . Right

-- | The cell a tile holds now.
currentCell ∷ CellNow → Cell
currentCell now = case now of
  NowRemoved _ → Air
  NowNarrowed cell → cell
  NowSource cell → cell

-- | Pay for the next unit of a cursor and take it: the cursor after it, or the result when it is done.
advanceCursor ∷ Cursor a → M (Either a (Cursor a))
advanceCursor (Cursor w) = case w of
  Done a → pure (Left a)
  Pay n rest → do
    spend (ChargeWorking n)
    -- the unit is done here, once it is paid for
    pure (Right (Cursor rest))

-- | One primitive of a preparation.
advance ∷ Env → Preparation → Primitive
advance env prep = case prPhase prep of
  PhResolve i
    | i >= length (prEntries prep) →
        let changed = [(t, old, new) | ((t, new), (_, old)) ← zip (prEntries prep) (prCurrent prep), old /= new]
         in if null changed then finishWith PreparedUnchanged else continueWith prep {prPhase = PhScanRuns Nothing}
    | otherwise → do
        let (tile, _) = prEntries prep !! i
        now ← cellNow tile
        continueWith prep {prCurrent = prCurrent prep <> [(tile, currentCell now)], prPhase = PhResolve (i + 1)}
  PhScanRuns cursor → do
    r ← getOrdered True (fromMaybe (KeyRun minColumn minBound) cursor)
    case r of
      Just (k@(KeyRun col lo), record) | Just (hi, v) ← runPayload record → do
        spend (ChargeWorking 1)
        continueWith prep {prOverlay = Map.insertWith Map.union col (Map.singleton lo (hi, v)) (prOverlay prep), prPhase = PhScanRuns (Just k)}
      _ → continueWith prep {prPhase = PhScanLinks cursor}
  PhScanLinks cursor → do
    r ← getOrdered True (fromMaybe (KeyRun minColumn minBound) cursor)
    case r of
      Just (k@(KeyLink _), record) → do
        spend (ChargeWorking 1)
        continueWith prep {prAllLinks = Map.insert k record (prAllLinks prep), prPhase = PhScanLinks (Just k)}
      _ → continueWith prep {prPhase = PhScanMembers Nothing}
  PhScanMembers cursor → do
    r ← getOrdered True (fromMaybe (KeyTodo maxBound) cursor)
    case r of
      Just (k, record) | isMembership k → do
        spend (ChargeWorking 1)
        continueWith prep {prMembers = Map.insert k record (prMembers prep), prPhase = PhScanMembers (Just k)}
      _ → continueWith prep {prPhase = PhSolve, prSolve = Just (Cursor (solveW env prep))}
  PhSolve → case prSolve prep of
    Nothing → corrupt BadAccounting
    Just cur → do
      next' ← advanceCursor cur
      case next' of
        Right cur' → continueWith prep {prSolve = Just cur'}
        Left solved →
          continueWith
            prep
              { prSolve = Nothing
              , prSolved = Just solved
              , prKnowQueue = knowTargets solved
              , prPhase = PhKnow
              }
  PhKnow → case (prSolved prep, prKnowQueue prep) of
    (Nothing, _) → corrupt BadAccounting
    (Just _, []) → continueWith prep {prPhase = PhTodos (hHead (prHeader prep))}
    (Just _, KnowUnchanged tile idx : rest) → do
      now ← cellNow tile
      found ← nodeOfM env tile now idx
      known ← maybe (pure False) nodeKnown found
      spend (ChargeWorking 1)
      continueWith prep {prKnown = Map.insert (tile, idx) known (prKnown prep), prKnowQueue = rest}
    (Just _, KnowChanged tile : rest) → do
      now ← cellNow tile
      olds ← mapM (\j → do found ← nodeOfM env tile now j; known ← maybe (pure False) nodeKnown found; pure (j, known)) [0 .. length (cellComponents (openingsOf now)) - 1]
      spend (ChargeWorking 1)
      continueWith prep {prChangedOld = Map.insert tile olds (prChangedOld prep), prKnowQueue = rest}
  PhTodos sq
    | sq >= hTail (prHeader prep) → continueWith prep {prPhase = PhAssemble, prTodos = reverse (prTodos prep), prAssemble = (\s → Cursor (assembleW env prep {prTodos = reverse (prTodos prep)} s)) <$> prSolved prep}
    | otherwise → do
        r ← getRec (KeyTodo sq)
        case r of
          Just (RecTodo todo) → do
            spend (ChargeWorking 1)
            continueWith prep {prTodos = (sq, todo) : prTodos prep, prPhase = PhTodos (sq + 1)}
          Nothing → corrupt (MissingObligation sq)
          Just _ → corrupt (MalformedRecord (KeyTodo sq))
  PhAssemble → case prAssemble prep of
    Nothing → corrupt BadAccounting
    Just cur → do
      next' ← advanceCursor cur
      case next' of
        Right cur' → continueWith prep {prAssemble = Just cur'}
        Left (Left refusal) → pure (Left (Left refusal))
        Left (Right candidate) → do
          -- the finishing step's own reads and peak scratch join those of the steps before it
          (stepReads, stepPeak) ← stepStats
          let r = cReport candidate
          finishWith
            ( PreparedStaged
                candidate
                  { cReport =
                      r
                        { reportReads = prReads prep + stepReads
                        , reportAttemptedReads = prAttempts prep + stepReads
                        , reportScratchBytes = max (prPeak prep) stepPeak
                        }
                  }
            )
  where
    isMembership k = case k of
      KeyMember _ _ _ → True
      KeyCut _ _ _ → True
      KeyPiece _ _ _ _ _ → True
      _ → False
    minColumn = Column minAxis minAxis
    minAxis = either (error "axis") id (axisFromInteger (negate (2 ^ (62 ∷ Int))))

-- | The cells whose old knowledge the final classes need: one tile of every piece, and the cells that changed.
knowTargets ∷ Solved → [KnowTarget]
knowTargets solved =
  [KnowUnchanged t i | fc ← fClasses (slFinal solved), (t, i) ← fcCells fc, not (Set.member t changedSet)]
    <> [KnowChanged t | (t, _, _) ← slChanged solved]
  where
    changedSet = Set.fromList [t | (t, _, _) ← slChanged solved]

-- | The membership records that lie in the domain: every piece and cut of its source components and every member of its runs.
dissolvedMembers ∷ Solved → Preparation → Map RecordKey Record
dissolvedMembers solved prep = Map.filterWithKey inDomain (prMembers prep)
  where
    pairs = slSrcPairs solved
    runRanges = rangesByColumn (slOldRanges solved)
    inDomain k record = case k of
      KeyPiece key _ _ _ _ → case record of
        RecPiece node → Set.member (key, classRoot (prAllLinks prep) node) pairs
        _ → False
      -- a member that holds any level of the domain gives it up (what it holds beside the domain it keeps, see 'memberRemainders')
      KeyMember col _ lo → case record of
        RecMember hi _ → any (\(a, b) → lo < b && a < hi) (Map.findWithDefault [] col runRanges)
        _ → False
      -- the grid of a component is dissolved with its last piece: while a piece outside the domain survives, its cuts stay
      KeyCut key _ _ → Set.member key fully
      _ → False
    pieceKeys = Map.fromListWith (<>) [(key, [classRoot (prAllLinks prep) node]) | (KeyPiece key _ _ _ _, RecPiece node) ← Map.toList (prMembers prep)]
    fully = Set.fromList [key | (key, cs) ← Map.toList pieceKeys, all (\c → Set.member (key, c) pairs) cs]

-- | The ranges of levels of each column.
rangesByColumn ∷ [(Column, Int64, Int64)] → Map Column [(Int64, Int64)]
rangesByColumn rs = Map.fromListWith (<>) [(col, [(lo, hi)]) | (col, lo, hi) ← rs]

-- | The pieces of the members the domain holds only in part: the levels of such a member beside the domain, which keep the member's class.
memberRemainders ∷ Solved → Preparation → Map RecordKey Record → [(RecordKey, Maybe Record)]
memberRemainders solved _ dissolved =
  [ (KeyMember col i lo', Just (RecMember hi' node))
  | (KeyMember col i lo, RecMember hi node) ← Map.toList dissolved
  , (lo', hi') ← subtractRanges lo hi (sortOn fst (Map.findWithDefault [] col runRanges))
  ]
  where
    runRanges = rangesByColumn (slOldRanges solved)

-- | What is left of @[lo, hi)@ once the ascending ranges are taken out of it.
subtractRanges ∷ Int64 → Int64 → [(Int64, Int64)] → [(Int64, Int64)]
subtractRanges lo hi rs = case rs of
  _ | lo >= hi → []
  [] → [(lo, hi)]
  (a, b) : rest
    | b <= lo → subtractRanges lo hi rest
    | a >= hi → [(lo, hi)]
    | otherwise → [(lo, a) | lo < a] <> subtractRanges (max lo b) hi rest

-- | The pure work of a preparation, as paid work: the domain in the old geometry, the final overlay and the final partition.
solveW ∷ Env → Preparation → Steps Solved
solveW env prep = do
  _ ← foldW (const 1) (\_ _ → ()) () changed
  domain ← findDomainW pieceClass zCutsOf source conn oldOverlay finalOverlay tiles
  let pairs = Set.fromList [(k, c) | CoarseSource k c ← Set.toAscList domain]
      srcKeys = Set.toAscList (Set.map fst pairs)
      -- a whole air run, or the levels of a run of cells that the walk reached: the levels of a run of cells are voids of their own
      oldRanges =
        mergeRanges
          ( [(c, l, h) | CoarseRun c l ← Set.toAscList domain, Just (h, RunTag ReplaceAir) ← [Map.lookup c oldOverlay >>= Map.lookup l]]
              <> [(c, z, z + 1) | CoarseLevel c z ← Set.toAscList domain]
          )
      oldCuts = Map.fromListWith (<>) [(key, [(a, toInteger c)]) | (KeyCut key a c, _) ← Map.toList (prMembers prep), Set.member key (Set.fromList srcKeys)]
  let runRanges = rangesByColumn oldRanges
      inRuns (TileCoord x y z) = any (\(l, h) → axisValue z >= l && axisValue z < h) (Map.findWithDefault [] (Column x y) runRanges)
      srcKeySet = Set.fromList srcKeys
      levelsInDomain = [t | t ← knowledgeLevels, inRuns t] <> [t | (key, t) ← familyExceptions, Set.member key srcKeySet]
  final ← solveFinalW pieceClass source conn finalOverlay pairs oldRanges oldCuts tiles levelsInDomain
  pure
    Solved
      { slChanged = changed
      , slFinalOverlay = finalOverlay
      , slSources = srcKeys
      , slSrcPairs = pairs
      , slOldRanges = oldRanges
      , slDomainRuns = fDomainRuns final
      , slFinal = final
      }
  where
    source = envSource env
    conn = envConn env
    changed = [(t, old, new) | ((t, new), (_, old)) ← zip (prEntries prep) (prCurrent prep), old /= new]
    -- a change of material alone leaves the void of the cell exactly as it was: no space, class or knowledge is affected by it
    tiles = [t | (t, old, new) ← changed, cellShapeKey old /= cellShapeKey new]
    oldOverlay = prOverlay prep
    finalOverlay = foldl' (\ov (t, _, new) → overlayAssign source ov t new) oldOverlay changed
    pieceClass = pieceClassOf (prAllLinks prep) (prMembers prep)
    -- the z cuts of a component's grid inside an interval, by seeking into the scanned membership
    zCutsOf key s e = go s
      where
        go from = case Map.lookupGT (KeyCut key 2 from) (prMembers prep) of
          Just (KeyCut k 2 c, _) | k == key && c < e → c : go c
          _ → []
    -- the levels of an old run that are known on their own (a run's levels are separate voids, each with a knowledge of its own): the
    -- grid is cut at them, so a representative of a part never speaks for a level it differs from
    links = prAllLinks prep
    members = prMembers prep
    knowledgeLevels =
      [ t
      | (KeyLink node@(CellNode (Column x y) z), _) ← Map.toList links
      , rootKnownIn links node
      , Just t ← [tileCoordOf x y z]
      ]
        -- the ends of every member a replacement named in a run: a class that differs from the one beside it differs in what it knows
        <> [ t
           | (KeyMember (Column x y) _ lo, RecMember hi _) ← Map.toList members
           , z ← [lo, hi - 1]
           , Just t ← [tileCoordOf x y z]
           ]
        -- the instances of a rebuilt family along a run that hold a link of their own: each differs from the family in what it knows
        <> [ t
           | (KeyMember (Column x y) _ lo, RecMember hi (ClassNode c)) ← Map.toList members
           , testBit (familyMask c) 2
           , (_, _, zi) ← Map.findWithDefault [] c familyInstances
           , zi >= lo
           , zi < hi
           , Just t ← [tileCoordOf x y zi]
           ]
    familyMask c = case Map.lookup (KeyLink (ClassNode c)) links of
      Just (RecFamily m _) → m
      _ → 0 ∷ Word8
    familyInstances = Map.fromListWith (<>) [(c, [(xi, yi, zi)]) | (KeyLink (FamNode c xi yi zi), _) ← Map.toList links]
    -- the same for the pieces of a source component's grid: the cell that holds the instance on the axes the family spans, the piece's own
    -- coordinates on the others
    familyExceptions =
      [ (key, t)
      | (KeyPiece key pz py px _, RecPiece (ClassNode c)) ← Map.toList members
      , let m = familyMask c
      , m /= 0
      , (xi, yi, zi) ← Map.findWithDefault [] c familyInstances
      , let pick a inst low = if testBit m a then inst else low
            x' = pick 0 xi px
            y' = pick 1 yi py
            z' = pick 2 zi pz
      , x' >= px
      , y' >= py
      , z' >= pz
      , Just t ← [either (const Nothing) Just (tileCoord (toInteger x') (toInteger y') (toInteger z'))]
      ]
    tileCoordOf x y z = either (const Nothing) Just (tileCoord (toInteger (axisValue x)) (toInteger (axisValue y)) (toInteger z))

-- | Give one level the final cell, by the retention rule, splitting and coalescing the runs it sits in.
overlayAssign ∷ Source → Overlay → TileCoord → Cell → Overlay
overlayAssign source ov tile@(TileCoord x y z) final =
  if Map.null merged then Map.delete col ov else Map.insert col merged ov
  where
    col = Column x y
    level = axisValue z
    runs = Map.findWithDefault Map.empty col ov
    value = case retainFinal (cellAt source emptyChanges tile) final of
      ChR.Set (Ch.Tagged t) → Just (RunTag t)
      ChR.Set (Ch.Exact c) → Just (RunExact c)
      _ → Nothing
    pieces =
      concat
        [ if lo <= level && level < hi then [(lo, level, v) | lo < level] <> [(level + 1, hi, v) | level + 1 < hi] else [(lo, hi, v)]
        | (lo, (hi, v)) ← Map.toAscList runs
        ]
        <> [(level, level + 1, v) | Just v ← [value]]
    merged = Map.fromList [(lo, (hi, v)) | (lo, hi, v) ← coalescePieces (sortOn (\(lo, _, _) → lo) pieces)]

-- | One unit of the writes of a class: its link, or one of its members.
data ClassUnit = ClassLinkUnit !Node !FinalClass !Bool | ClassMemberUnit !Node !Member

-- | The candidate of a finished preparation, as paid work: every class, member and write is a unit.
assembleW ∷ Env → Preparation → Solved → Steps (Either Refusal Candidate)
assembleW env prep solved = do
  let hdr = prHeader prep
      limits = envLimitsField env
      classes = fClasses (slFinal solved)
      nClasses = length classes
      source = envSource env
      fOverlay = slFinalOverlay solved
  case allocateClasses hdr (fromIntegral nClasses) of
    Nothing → pure (Left AuthorityOverflow)
    Just (firstClass, ident') → do
      let finalOpenings t = contentOpenings (contentAt source fOverlay t)
          oldCellAt t = case [old | (t', old, _) ← slChanged solved, t' == t] of o : _ → o; [] → Air
          finalCellAt t = case [new | (t', _, new) ← slChanged solved, t' == t] of n : _ → n; [] → Air
          oldOpeningsAt t = maybe airOpenings keyOpenings (cellShapeKey (oldCellAt t))
          overlapKnown t i =
            or
              [ overlapArea (topPieces (finalOpenings t) i) (topPieces (oldOpeningsAt t) j) > 0
              | (j, True) ← Map.findWithDefault [] t (prChangedOld prep)
              ]
          cellKnown (t, i) = case Map.lookup (t, i) (prKnown prep) of
            Just k → k
            Nothing → overlapKnown t i
          cellGain t i = case Map.lookup (t, i) (prKnown prep) of
            Just wasKnown → not wasKnown
            Nothing →
              let oldKnown = or [k | (_, k) ← Map.findWithDefault [] t (prChangedOld prep)]
               in heightGain (cellShapeKey (oldCellAt t)) oldKnown (cellShapeKey (finalCellAt t))
      -- what each class knows and whether it gained: a unit for each class and each of its cells
      base ← foldW (const 1) (\m (k, fc) → Map.insert k (fcSky fc, False) m) Map.empty (zip [0 ∷ Int ..] classes)
      perCell ← foldW (const 1) (\m (k, cell@(t, i)) → Map.adjust (\(kn, g) → (kn || cellKnown cell, g || cellGain t i)) k m) base [(k, cell) | (k, fc) ← zip [0 ∷ Int ..] classes, cell ← fcCells fc]
      let known = [(kn, kn && g) | (_, (kn, g)) ← Map.toAscList perCell]
          gained = any snd known
          classNode k = ClassNode (firstClass + fromIntegral k)
      -- the writes: the run rewrite, what is dissolved, the new classes with their members and cuts, the obligations
      let changedCols = Set.toList (Set.fromList [Column x y | (TileCoord x y _, _, _) ← slChanged solved])
          runUnits =
            [ (KeyRun col lo, Nothing)
            | col ← changedCols
            , (lo, _) ← Map.toAscList (Map.findWithDefault Map.empty col (prOverlay prep))
            , not (Map.member lo (Map.findWithDefault Map.empty col fOverlay))
            ]
              <> [ (KeyRun col lo, Just (runRecord hi v))
                 | col ← changedCols
                 , (lo, (hi, v)) ← Map.toAscList (Map.findWithDefault Map.empty col fOverlay)
                 , Map.lookup lo (Map.findWithDefault Map.empty col (prOverlay prep)) /= Just (hi, v)
                 ]
          dissolved = dissolvedMembers solved prep
          remainders = memberRemainders solved prep dissolved
          deadUnits = [(k, Nothing) | k ← Map.keys dissolved] <> remainders
          cutUnits = [(KeyCut key (fromIntegral a) (fromInteger c), Just RecCut) | (key, cs) ← Map.toList (fCuts (slFinal solved)), (a, c) ← cs]
          classUnits = zip3 [0 ∷ Int ..] classes known
          settledSource t cell = case cellComponents (maybe airOpenings keyOpenings (cellShapeKey cell)) of
            [] → True
            comps → or [Set.member (key, pieceClassOf (prAllLinks prep) (prMembers prep) key t j) (slSrcPairs solved) | j ← [0 .. length comps - 1], InComponent key ← [lookupVoid (envConn env) t j]]
          consumed (_, Todo _ d) | d == 0 = True
          -- an obligation is finished by the rebuild exactly when its cell lies in the rebuilt domain: a level of a run of cells that the
          -- walk did not reach keeps its own unfinished work
          consumed (_, Todo t _) = case contentAt source fOverlay t of
            ContentSource cell → settledSource t cell
            _ → case t of
              TileCoord x y z → any (\(lo, hi) → axisValue z >= lo && axisValue z < hi) (Map.findWithDefault [] (Column x y) (slDomainRuns solved))
          todos = prTodos prep
          todoMap = Map.fromList todos
          leading = length (takeWhile consumed todos)
          todoUnits =
            [(KeyTodo sq, Nothing) | (sq, _) ← take leading todos]
              <> [(KeyTodo sq, Just (RecTodo (Todo t 0))) | td@(sq, Todo t _) ← drop leading todos, consumed td]
          put m (k, v) = Map.insert k v m
      -- the links of every node whose chain ends in a space the domain dissolves: its source components' roots, the runs it holds, the
      -- classes its membership named (and their family instances)
      let srcRoots = Set.fromList [k | (k, Nothing) ← Set.toList (slSrcPairs solved)]
          -- a class is dissolved with its last member: a family that keeps levels beside the domain stays
          kept = Set.fromList [c | (_, Just (RecMember _ n)) ← remainders, Just c ← [classRoot (prAllLinks prep) n]]
          classIds = Set.fromList [c | n ← [n' | RecMember _ n' ← Map.elems dissolved] <> [n' | RecPiece n' ← Map.elems dissolved], Just c ← [classRoot (prAllLinks prep) n], not (Set.member c kept)]
          runRanges = rangesByColumn (slOldRanges solved)
          inRun col lo = any (\(a, b) → lo >= a && lo < b) (Map.findWithDefault [] col runRanges)
          deadRoot node = case node of
            SrcNode k → Set.member k srcRoots
            RunNode col lo → inRun col lo
            CellNode col lo → inRun col lo
            ClassNode c → Set.member c classIds
            FamNode c _ _ _ → Set.member c classIds
          isDead node = go (maxLinkChain + 1) node
            where
              go n x
                | deadRoot x = True
                | n <= 0 = False
                | otherwise = case Map.lookup (KeyLink x) (prAllLinks prep) of
                    Just (RecChild q) → go (n - 1) q
                    _ → False
          deadLinks = foldW (const 1) (\acc (k, _) → case k of KeyLink node | isDead node → (k, Nothing) : acc; _ → acc) [] (Map.toAscList (prAllLinks prep))
      deadList ← deadLinks
      -- a change of material alone keeps the void of a cell: the class it was in follows it across the change between the source's cell
      -- and a run of the retained overlay
      let oldOverlay = prOverlay prep
          voidy cell = cellShapeKey cell /= Nothing
          sameVoid = [(t, old, new) | (t, old, new) ← slChanged solved, voidy new, cellShapeKey old == cellShapeKey new]
          isSrc ov t = case contentAt source ov t of ContentSource _ → True; _ → False
          -- levels that returned to the source: the members that held them give them up in one operation, however many of a member's
          -- levels the request restores
          restoredLevels =
            Map.fromListWith
              (<>)
              [ (col, [lvl])
              | (t@(TileCoord x y z), _, _) ← sameVoid
              , not (isSrc oldOverlay t)
              , isSrc fOverlay t
              , let col = Column x y
                    lvl = axisValue z
              ]
          memberCuts =
            concat
              [ case Map.lookupLE (KeyMember col 0 first) (prMembers prep) of
                  Just (KeyMember c 0 mlo, RecMember mhi node) | c == col && mlo <= first && first < mhi →
                    let inside = [l | l ← lvls, l >= mlo, l < mhi]
                        keep = subtractRanges mlo mhi [(l, l + 1) | l ← inside]
                     in [(KeyMember col 0 mlo, Nothing)] <> [(KeyMember col 0 lo, Just (RecMember hi node)) | (lo, hi) ← keep]
                  _ → []
              | (col, lvls0) ← Map.toList restoredLevels
              , let lvls = Set.toAscList (Set.fromList lvls0)
              , first ← membersFirst col lvls
              ]
          -- the first restored level of each member the levels fall in (a member is named once however many levels it gives up)
          membersFirst col lvls = go lvls (minBound ∷ Int64)
            where
              go [] _ = []
              go (l : rest) seenTo
                | l < seenTo = go rest seenTo
                | otherwise = case Map.lookupLE (KeyMember col 0 l) (prMembers prep) of
                    Just (KeyMember c 0 mlo, RecMember mhi _) | c == col && mlo <= l && l < mhi → l : go rest mhi
                    _ → go rest seenTo
          -- the source's cells that became runs of another material keep the class the cell had: adjacent levels of one class are one member
          memberAdds =
            coalesceAdds
              [ (Column x y, axisValue z, node)
              | (t@(TileCoord x y z), _, _) ← sameVoid
              , isSrc oldOverlay t
              , not (isSrc fOverlay t)
              , InComponent key ← [lookupVoid (envConn env) t 0]
              , let node = fromMaybe (SrcNode key) (pieceNodeOf (prMembers prep) key t 0)
              ]
          coalesceAdds xs = [(KeyMember c 0 lo, Just (RecMember hi n)) | (c, lo, hi, n) ← joined (sortOn (\(c, l, _) → (c, l)) xs)]
          joined ((c, l, n) : rest) = let (hi, rest') = extend c (l + 1) n rest in (c, l, hi, n) : joined rest'
          joined [] = []
          extend c hi n ((c2, l2, n2) : r) | c2 == c && l2 == hi && n2 == n = extend c (hi + 1) n r
          extend _ hi _ r = (hi, r)
      w1 ← foldW (const 1) put Map.empty (runUnits <> deadUnits <> deadList <> cutUnits <> todoUnits <> memberAdds <> memberCuts)
      w2a ← foldW (const 1) (\m unit → classWrite m unit) w1 (concat [ClassLinkUnit (classNode k) fc kn : [ClassMemberUnit (classNode k) member | member ← fcMembers fc] | (k, fc, (kn, _)) ← classUnits])
      -- a cut the final grid added to a component that keeps pieces of other classes divides the cells those pieces name: each
      -- piece the cut crosses is named again at the lowest cell of every part, so a tile is found in its piece whichever cut it lies by
      -- the cuts and the boxes of the touched components are indexed once, and each piece names its own subdivisions as units of work
      let oldCutIx = Map.fromListWith Set.union [((k', a'), Set.singleton c) | (KeyCut k' a' c, RecCut) ← Map.toList (prMembers prep)]
          finalCutIx = Map.fromListWith Set.union [((key', a'), Set.singleton c) | (key', cs) ← Map.toList (fCuts (slFinal solved)), (a', c) ← cs]
          newCutIx = Map.mapWithKey (\ka fs → fs `Set.difference` Set.map toInteger (Map.findWithDefault Set.empty ka oldCutIx)) finalCutIx
          touchedKeys = Set.fromList [key | (key, _) ← Set.toList (slSrcPairs solved)]
          boxIx = Map.fromList [(key, maybe [] (map fst) (componentRangesRetained (envConn env) key)) | key ← Set.toList touchedKeys]
          retainedPieces = [(k, node) | (k@(KeyPiece key _ _ _ _), RecPiece node) ← Map.toAscList (prMembers prep), Set.member key touchedKeys, not (Map.member k dissolved)]
          -- the end of the grid cell that starts at a coordinate: the next old cut above it, or the end of the box
          hiOf key a c boxHi = case Set.lookupGT (fromInteger c) (Map.findWithDefault Set.empty (key, a) oldCutIx) of
            Just n → min boxHi (toInteger n)
            Nothing → boxHi
          starts key a c hi = c : Set.toAscList (fst (Set.split hi (snd (Set.split c (Map.findWithDefault Set.empty (key, a) newCutIx)))))
          subPieces (KeyPiece key pz py px i, node) =
            let at = (toInteger px, toInteger py, toInteger pz)
                containing = [r | r ← Map.findWithDefault [] key boxIx, rangeXLo r <= toInteger px, toInteger px < rangeXHi r, rangeYLo r <= toInteger py, toInteger py < rangeYHi r, rangeZLo r <= toInteger pz, toInteger pz < rangeZHi r]
             in case containing of
                  r : _ →
                    let (x0, y0, z0) = at
                        xs = starts key 0 x0 (hiOf key 0 x0 (rangeXHi r))
                        ys = starts key 1 y0 (hiOf key 1 y0 (rangeYHi r))
                        zs = starts key 2 z0 (hiOf key 2 z0 (rangeZHi r))
                     in [ (KeyPiece key (fromInteger zz) (fromInteger yy) (fromInteger xx) i, Just (RecPiece node))
                        | zz ← zs
                        , yy ← ys
                        , xx ← xs
                        , (xx, yy, zz) /= at
                        ]
                  [] → []
          subPieces _ = []
          -- a unit for the look at each piece and one for each subdivision it makes, so a step never holds more than one of them
          subUnits = concat [Nothing : map Just (subPieces piece) | piece ← retainedPieces]
      w2 ← foldW (const 1) (\m unit → maybe m (put m) unit) w2a subUnits
      -- the writes that change something, and what they add to the retained bytes
      let oldRecord k = case k of
            KeyRun col lo → Map.lookup col (prOverlay prep) >>= Map.lookup lo >>= \(hi, v) → Just (runRecord hi v)
            KeyTodo sq → RecTodo <$> Map.lookup sq todoMap
            KeyLink _ → Map.lookup k (prAllLinks prep)
            _ → Map.lookup k (prMembers prep)
      (writes, added, removed) ← foldW (const 1) (\(ws, a, r) (k, v) → if oldRecord k == v then (ws, a, r) else ((k, v) : ws, a + maybe 0 (entryBytes k) v, r + maybe 0 (entryBytes k) (oldRecord k))) ([], 0, 0) (Map.toAscList w2)
      let grown = added - removed
          -- a deletion travels in the candidate as the record it removes: the payload counts it apart from the retained bytes it frees
          deleted = sum [entryBytes k r | (k, Nothing) ← writes, Just r ← [oldRecord k]]
      case nextAuthority (hAuthority hdr) True (if gained then [classNode k | (k, (_, g)) ← zip [0 ∷ Int ..] known, g] <> [ClassNode 0] else []) of
        Left refusal → pure (Left refusal)
        Right authority
          | headerBytes + hBytes hdr + grown > limitRetainedBytes limits → pure (Left (CapacityBlocked CapacityRetainedBytes (headerBytes + hBytes hdr + grown) (limitRetainedBytes limits)))
          | otherwise → do
              let existingLeading = length [() | (_, Todo _ 0) ← take leading todos]
                  newMarkers = length [() | td@(_, Todo _ d) ← drop leading todos, d /= 0, consumed td]
                  done' = hDone hdr - fromIntegral existingLeading + fromIntegral newMarkers
                  next' = hdr {hAuthority = authority, hHead = hHead hdr + fromIntegral leading, hBytes = hBytes hdr + grown, hNextClass = ident', hDone = done'}
                  report =
                    Report
                      { reportUpdates = nClasses
                      , reportJoins = 0
                      , reportRetired = length [() | td@(_, Todo _ d) ← todos, d /= 0, consumed td]
                      , reportReads = 0
                      , reportAttemptedReads = 0
                      , reportWrites = length writes
                      , reportDeltaBytes = headerBytes + added + deleted
                      , reportScratchBytes = 0
                      , reportNewlyKnown = if gained then [classNode k | (k, (_, g)) ← zip [0 ∷ Int ..] known, g] else []
                      , reportPendingAfter = pendingObligations next'
                      }
              pure (Right (Candidate (hAuthority hdr) next' (reverse writes) True gained report))
  where
    classWrite m unit = case unit of
      ClassLinkUnit node fc kn →
        let link =
              if fcFamily fc /= 0
                then RecFamily (fcFamily fc) kn
                else RecRoot (Root (fromIntegral (max 1 (fcSize fc))) kn)
         in Map.insert (KeyLink node) (Just link) m
      ClassMemberUnit node member → foldl' (\acc (k, v) → Map.insert k v acc) m (memberWrite node member)
    memberWrite node member = case member of
      MemberPiece key (x, y, z) i → [(KeyPiece key (fromInteger z) (fromInteger y) (fromInteger x) i, Just (RecPiece node))]
      MemberRun col lo hi i → [(KeyMember col i lo, Just (RecMember hi node))]

-- | What a tile holds now, as the cell the model resolves it to: the cell an observation of it would name.
queryContent ∷ Env → Provider → TileCoord → Observed Cell
queryContent env prov tile = runQuery env prov (currentCell <$> cellNow tile)

-- | The class of void @idx@ of a tile, by the node that is its root: two voids are one class exactly when their classes are
-- equal. A tile with no such void has none.
queryClass ∷ Env → Provider → TileCoord → Int → Observed (Maybe Node)
queryClass env prov tile idx = runQuery env prov $ do
  now ← cellNow tile
  found ← nodeOfM env tile now idx
  case found of
    Nothing → pure Nothing
    Just node → Just . fst <$> findRoot node
