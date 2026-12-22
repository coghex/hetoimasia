-- | The private work of a three-cell replacement over function ground: made from what staging answered, read back whole, and taken by the
-- candidate one output at a time. Its byte form is "Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork".
--
-- INTERNAL. The service plans these for an admitted replacement of three cells over an arena opened to accept exact corner contents, through
-- 'Hetoimasia.Terrain.Runtime.Store.Internal.Protocol.functionPlanner' and the planners beside it; every other public planner takes two cells at most.
--
-- The build is a closure's ('Private'): one at a time, begun by 'planFunction', stepped by 'planFunctionStep' until its switch, and ended by a
-- publication that changes the committed records, by 'planAbandon' or by a step the backing has no room for ('BuildExhausted'); maintenance gives
-- its pages back. The caller keeps nothing between steps: the next one is planned from the committed roots and the work they reach.
--
-- == The ground
--
-- Staging and the final comparison read the ground of the request's own tiles and no other, and no step between them reads any, so ONE CALL
-- NEEDS AT MOST 'maxReplacedCells' CHUNKS, those of the regions its tiles are in. It names one at a time ('ChunkNeeded'). The caller adds each
-- to those it was named before and gives them all to the next call, in a fresh driver: with one alone, two could be asked for in turn for ever.
-- A chunk is borrowed for the one call its environment is given to. No plan, root or stored work keeps any of it, so a caller may
-- drop them between steps and hold them again. A step that lacks one plans nothing, and the committed progress stays.
--
-- Nothing here is told the same thing twice. The store is one value: its identity, roots, readers and header cannot be another's. A work is made by
-- staging its request over that store and by nothing else, so the rules staging writes by are staging's and are not said again here, and it is what
-- its own bytes read back as. The roots keep the request and the checksum of the work as it stands ('keptOf'), which the transaction of each step
-- replaces, so stored work that is not what the last step left is 'RecordsContradict' whatever is wrong with it, the place it has come to
-- included. A page the window does not hold is asked for and is never an absence.
--
-- State, ownership and lifetime: none. Pure functions; the roots own their copy until the build ends.
module Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild
  ( FunctionWork
  , functionControl
  , functionTakes
  , functionWork
  , forgedFunctionWork
  , functionHeader
  , planFunctionBegin

    -- * The planners
  , planFunction
  , planFunctionWith
  , planFunctionStep
  , planFunctionStepWith
  ) where

import Control.Monad (guard)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.ByteString.Short (ShortByteString, toShort)
import Data.List (sortOn)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..), Column (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..), maxReplacedCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord (..), axisValue)
import Hetoimasia.Terrain.Discovery (Authority (..), Env, Header (..), ReadSet, RecordKey (..), RunBody (..), RunValue (..), candidateNext, candidateWrites, placeWritesOf, recordRun)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (BuildStep (..), Placed (..), Store, exhausting, holdingCells, pinnedRoots, prepare, settleReads, stagedOver, storeHeader, storeIdentity, storeRoots)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (le32)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (encodeKey, encodeValue, markKey, markValue, regionOfTile, treeOfKey)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree

-- | A whole private work of one store: its control record and its outputs, in the order of their keys. Only 'functionWork' and a read make one.
data FunctionWork = FunctionWork !StoreIdentity !FunctionControl ![FunctionOutput]
  deriving stock (Eq, Show)

functionControl ∷ FunctionWork → FunctionControl
functionControl (FunctionWork _ c _) = c

functionTakes ∷ FunctionWork → [FunctionOutput]
functionTakes (FunctionWork _ _ outputs) = outputs

-- | TEST-ONLY. A work of any parts in the store of another, for the suites that store what no planner would. Nothing outside them calls this.
forgedFunctionWork ∷ FunctionWork → FunctionControl → [FunctionOutput] → FunctionWork
forgedFunctionWork (FunctionWork ident _ _) = FunctionWork ident

-- | Stage a request over the store's committed records as private work: the records staging answers, and the marks of the regions the request changes a
-- cell of. Any other answer is a replacement's own ('Placed'): malformed, stale, without a change, a page it needs, a refusal. The environment is
-- the store's by its caller's contract, as every planner's is.
functionWork ∷ Bounds → Env → Store → Window → [CellReplacement] → Either Placed FunctionWork
functionWork bounds env s win asked = snd <$> functionWorkRead bounds env s win asked

-- | The same, with the read phase that gave it.
functionWorkRead ∷ Bounds → Env → Store → Window → [CellReplacement] → Either Placed ((Fingerprint, Window, ReadSet), FunctionWork)
functionWorkRead bounds env s win asked = do
  either (Left . PlacedBy) Right (planReading bounds ident (storeRoots s) (pinnedRoots s) win (pure ()))
  -- counted before it is walked
  if length (take (maxReplacedCells + 1) asked) == maxReplacedCells then Right () else Left PlacedInvalid
  if siExactCorners ident == AcceptExactCorners then Right () else unsupported
  ((fp, view), rs, candidate) ← stagedOver maxReplacedCells bounds env s win asked
  maybe unsupported (Right . ((fp, view, rs),)) (made candidate)
  where
    ident = storeIdentity s
    base = storeHeader s
    unsupported = Left (PlacedBy (Refused (Invalid UnsupportedRecordKind)))
    entries = sortOn replaceTile asked
    made candidate = do
      let next = candidateNext candidate
          outputs = sortOn functionOutputKey (map (uncurry OutputRecord) (candidateWrites candidate) <> map OutputMark (Set.toAscList (regionsOf entries)))
      stored ← traverse (encodeFunctionOutput (storeCells ident)) outputs
      let known = authKnowledge (hAuthority next) /= authKnowledge (hAuthority base)
      control ← encodeFunctionControl (siPalette ident) (FunctionControl (hAuthority base) entries (length outputs) (functionDigest stored) (hBytes next - hBytes base) known (firstStage outputs))
      -- what its bytes read back as, which holds nothing of the caller's
      work ← workOf ident control stored
      guard (fits base work && functionHeader base work == Just next)
      Just work

-- | The work whose entries these are: its control record's, and its outputs'.
workOf ∷ StoreIdentity → [(ByteString, ByteString)] → [(ByteString, ByteString)] → Maybe FunctionWork
workOf ident control entries = do
  guard (map fst control == functionControlKeys)
  FunctionWork ident <$> decodeFunctionControl (siPalette ident) (BS.concat (map snd control)) <*> traverse (uncurry (decodeFunctionOutput (storeCells ident))) entries

-- | The header the outputs leave, over the one the work is prepared over, and over no other.
functionHeader ∷ Header → FunctionWork → Maybe Header
functionHeader base (FunctionWork _ c outputs) = do
  guard (functionBase c == hAuthority base)
  authority ← nextAuthority (hAuthority base) True (functionKnown c)
  Just base {hAuthority = authority, hTail = hTail base + fromIntegral (length [() | OutputRecord (KeyTodo _) _ ← outputs]), hBytes = hBytes base + functionGrown c, hReplaced = True}

-- | What the roots keep of a work: the 121 bytes of its request, and the checksum of its control record as it stands. That record holds the outputs' own
-- checksum and the place the work has come to, so the two hold every part of it.
keptOf ∷ StoreIdentity → FunctionControl → Maybe ShortByteString
keptOf ident c = do
  request ← packFunctionRequest (siPalette ident) (functionRequest c)
  entries ← encodeFunctionControl (siPalette ident) c
  Just (toShort (request <> le32 (functionDigest entries)))

-- | Whether a work is one over a header, within the bounds its steps are counted from, and gives the cells it asks for.
fits ∷ Header → FunctionWork → Bool
fits base work@(FunctionWork ident c outputs) =
  siExactCorners ident == AcceptExactCorners
    && not (hRebuilt base)
    -- a record of one kind is not room for another: each cell that changes has three runs and an obligation at most
    && length runs + length changed <= placeWritesOf (length changed)
    && length [() | OutputRecord _ _ ← outputs] <= placeWritesOf (length changed)
    && length outputs == functionOutputs c
    && (functionDigest <$> traverse (encodeFunctionOutput (storeCells ident)) outputs) == Just (functionChecksum c)
    && maybe False (\next → and [recordAllowed next key record | OutputRecord key (Just record) ← outputs]) (functionHeader base work)
    && all given changed
    && case functionStage c of
      ClearingRun n → n < length runs
      _ → True
  where
    changed = changedIn (functionRequest c)
    runs = runsOf outputs
    -- the run written over a changed cell gives it the cell asked for; a cell left to the ground is not of exact corner contents, which no ground has
    given e =
      let TileCoord x y z = replaceTile e
          here = [rvBody run | OutputRecord (KeyRun col lo) (Just record) ← outputs, col == Column x y, lo <= axisValue z, Just (hi, run) ← [recordRun record], axisValue z < hi]
       in all (`holds` replaceFinal e) (if null here then [BodySource] else here)
    holds body final = case body of
      BodyAir → final == Air
      BodyExact cell → cell == final
      BodyMask mask → case final of CornerSolid _ mask' → mask == mask'; _ → False
      BodySource → case final of CornerExact _ → False; _ → True

changedIn ∷ [CellReplacement] → [CellReplacement]
changedIn = filter (\e → replaceObserved e /= replaceFinal e)

regionsOf ∷ [CellReplacement] → Set.Set RegionCoord
regionsOf = Set.fromList . map (regionOfTile . replaceTile) . changedIn

runsOf ∷ [FunctionOutput] → [RecordKey]
runsOf outputs = [key | OutputRecord key@(KeyRun _ _) _ ← outputs]

firstStage ∷ [FunctionOutput] → FunctionStage
firstStage outputs = if null (runsOf outputs) then WritingOutput 0 else ClearingRun 0

-- | Every entry of a work, or 'Nothing' when one has no form that reads back, or there are more than any work has.
workEntries ∷ FunctionWork → Maybe [(ByteString, ByteString)]
workEntries (FunctionWork ident c outputs) = guard (null (drop mostOutputs outputs)) *> ((<>) <$> encodeFunctionControl (siPalette ident) c <*> traverse (encodeFunctionOutput (storeCells ident)) outputs)

-- | The outputs of the widest work: its records, and the mark of each cell's region.
mostOutputs ∷ Int
mostOutputs = placeWritesOf maxReplacedCells + maxReplacedCells

-- | The live build's work, read whole and held against what the roots keep of it and the header the build is pinned to, or the plan that asks for a
-- page of it or refuses it. 'Nothing' when no build is live.
readFunctionWork ∷ Bounds → Store → Window → Either Planned (Maybe FunctionWork)
readFunctionWork bounds s win = case rPrivate roots of
  Building kept next _ → reading stored >>= maybe contradiction (Right . Just) . whole kept (pinHeader next)
  _ → Nothing <$ reading (pure ())
  where
    ident = storeIdentity s
    roots = storeRoots s
    reading ∷ M a → Either Planned a
    reading = planReading bounds ident roots (pinnedRoots s) win
    contradiction = Left (Refused (Integrity (RecordsContradict TreeWork)))
    stored = (,) <$> entriesFrom functionWorkFrom (Just functionOutputsFrom) functionFragments <*> entriesFrom functionOutputsFrom Nothing mostOutputs
    -- one past the most there are, so that more than those is seen
    entriesFrom from to most = reverse <$> foldKeys TreeWork (Disk <$> rWork roots) False from to (most + 1) (\es k v → Right ((k, v) : es)) []
    whole kept base (control, entries) = do
      work ← workOf ident control entries
      guard (keptOf ident (functionControl work) == Just kept && fits base work)
      Just work

-- | Plan the beginning of a build from a work made over the committed header. A window that is not this version's is refused first, then a work of
-- another store, one the pages cannot hold, one made over another version, a build that is live or not yet cleaned up, and more boundary changes held
-- than leave the work its room.
planFunctionBegin ∷ Bounds → Store → FunctionWork → Window → Planned
planFunctionBegin bounds s work@(FunctionWork ident c outputs) win = case planReading bounds (storeIdentity s) roots (pinnedRoots s) win (pure ()) of
  Left refused → refused
  Right ()
    | ident /= storeIdentity s → Refused (Invalid ForeignArena)
    | otherwise → case (,) <$> workEntries work <*> keptOf ident c of
        Just (entries, kept)
          | functionBase c /= hAuthority base → Refused (Stale (StaleAuthority (functionBase c) (hAuthority base)))
          | fits base work, functionStage c == firstStage outputs → case rPrivate roots of
              Building {} → Refused (Capacity BuildActive)
              NoBuild | rHeld roots <= functionHeldCap → prepare bounds s win (Preparation (CandidateBegins kept []) [(k, Just v) | (k, v) ← entries] Nothing [])
              _ → Refused (Capacity MaintenanceDue)
        _ → unsupported
  where
    roots = storeRoots s
    base = storeHeader s
    unsupported = Refused (Invalid UnsupportedRecordKind)

-- | Plan the next step of the live build: a run output's key is cleared or an output is written, and the control record and what the roots keep of
-- it are past it, in one transaction. A work that is complete has the plan given for it. A window that is not this version's is refused before
-- either.
advancing ∷ (FunctionWork → Planned) → Bounds → Store → Window → Planned
advancing whenComplete bounds s win = case readFunctionWork bounds s win of
  Left planned → planned
  Right Nothing → NoWork
  Right (Just work@(FunctionWork ident c outputs)) →
    let taking writes marks stage = case (,) <$> encodeFunctionControl (siPalette ident) c {functionStage = stage} <*> keptOf ident c {functionStage = stage} of
          Just (entries, kept) → prepare bounds s win (Preparation (CandidateTakes (storeCells ident) writes marks (Just kept)) [(k, Just v) | (k, v) ← entries] Nothing [])
          Nothing → Refused (Invalid UnsupportedRecordKind)
        runs = runsOf outputs
     in case functionStage c of
          ClearingRun n → taking [(key, Nothing) | key ← take 1 (drop n runs)] [] (if n + 1 < length runs then ClearingRun (n + 1) else WritingOutput 0)
          WritingOutput n →
            let output = take 1 (drop n outputs)
             in taking [(key, record) | OutputRecord key record ← output] [region | OutputMark region ← output] (if n + 1 < length outputs then WritingOutput (n + 1) else FunctionComplete)
          FunctionComplete → whenComplete work

-- | Plan the beginning of the replacement of three observed cells of function ground. The request is staged over the committed records first, so
-- every answer that needs no build is given whatever build there is: malformed, stale, without a change, a page or a chunk it waits for, a
-- refusal. One that changes a cell begins a build, or waits for the one that is live ('BuildActive') or for maintenance ('MaintenanceDue',
-- which 'Hetoimasia.Terrain.Runtime.Store.Internal.Model.planFunctionRoom' ends).
planFunction ∷ Env → Store → Window → [CellReplacement] → Placed
planFunction = planFunctionWith standardBounds

-- | 'planFunction' under given bounds.
planFunctionWith ∷ Bounds → Env → Store → Window → [CellReplacement] → Placed
planFunctionWith bounds env s win asked = case functionWorkRead bounds env s win asked of
  Left answer → answer
  Right ((fp, view, rs), work) → PlacedBy (settleReads bounds fp view rs (planFunctionBegin bounds s work view))

-- | Plan the next step of the live build: an output, or, once the candidate has them all, the switch to it. One the backing has no room for ends the
-- build ('BuildExhausted'), and that is the final answer to its request: whoever began it does not begin it again by itself, or a full arena would
-- begin and discard for ever. A window that is not this version's is refused before the build is looked at, and 'BuildEnded' answers any other.
planFunctionStep ∷ Env → Store → Window → BuildStep
planFunctionStep = planFunctionStepWith standardBounds

-- | 'planFunctionStep' under given bounds.
planFunctionStepWith ∷ Bounds → Env → Store → Window → BuildStep
planFunctionStepWith bounds env s win = case rPrivate (storeRoots s) of
  Building {} → exhausting bounds s win (advancing (planFunctionSwitch bounds env s win) bounds s win)
  -- a window that is not this version's says nothing of its build
  _ → either BuildBy (const BuildEnded) (planReading bounds (storeIdentity s) (storeRoots s) (pinnedRoots s) win (pure ()))

-- | Plan the switch to the candidate of a work that is complete, once the work is all the request makes and the candidate is what the work says.
--
-- The work's own checks hold each thing it lists and cannot miss one it does not, so the request is staged again: the records it was staged over
-- are the committed ones still, and staging gives the same outputs, change in retained bytes and change of knowledge, or the work is not the
-- request's. Then every output is held against the record or the mark the candidate has under its key, and each of the three cells, one left to
-- the ground included, against the cell the candidate gives. The header is the one the outputs leave. A window that fills hands on what staging
-- read, as the beginning's does.
planFunctionSwitch ∷ Bounds → Env → Store → Window → FunctionWork → Planned
planFunctionSwitch bounds env s win work@(FunctionWork ident c outputs) = case rPrivate roots of
  Building _ next _
    | sameBase (pinHeader next), Just hdr ← functionHeader (pinHeader next) work → case functionWorkRead bounds env s win (functionRequest c) of
        Right ((fp, view, rs), FunctionWork _ staged outputs')
          | outputs' == outputs && staged {functionBase = functionBase c, functionStage = functionStage c} == c → settleReads bounds fp view rs (compared next hdr)
        -- a page or a chunk staging waits for, facts it hands on, or its refusal; that the request changes nothing is no answer to a build
        Left (PlacedBy planned) | planned /= NoWork → planned
        _ → contradiction
  _ → contradiction
  where
    roots = storeRoots s
    cells = storeCells ident
    contradiction = Refused (Integrity (RecordsContradict TreeWork))
    compared next hdr = case planReading bounds ident roots (pinnedRoots s) win (traverse (held next) outputs) of
      Left planned → planned
      Right each
        | and each → holdingCells id bounds env s win next hdr (functionRequest c) (planSwitch bounds ident roots (pinnedRoots s) next (functionGrown c) hdr win)
        | otherwise → contradiction
    -- steps and maintenance move the store revision alone
    sameBase pinned = pinned {hAuthority = (hAuthority pinned) {authStore = authStore (hAuthority now)}} == now
      where
        now = storeHeader s
    -- whether the candidate holds an output
    held next = \case
      OutputMark region → (== Just markValue) <$> lookupKey TreeLinks (Disk <$> pinRootOf TreeLinks next) (markKey region)
      OutputRecord key record →
        let tree = treeOfKey key
         in (== (encodeValue cells <$> record)) <$> lookupKey tree (Disk <$> pinRootOf tree next) (encodeKey key)
