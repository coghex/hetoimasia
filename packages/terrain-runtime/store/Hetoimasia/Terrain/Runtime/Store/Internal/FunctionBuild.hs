-- | The private work of a three-cell replacement over function ground: made from what staging answered, read back whole, and taken by the
-- candidate one output at a time. Its byte form is "Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork".
--
-- INACTIVE. No request reaches any of these: the planners take two cells at most, and the switch, the end and the reclamation of such work are
-- driven by nobody yet. They exist so that the format, its validation and its bounds are exercised by real plans.
--
-- A work is what staging answered: it is made from the 'Candidate' itself and by nothing else, so the rules staging writes by are staging's and
-- are not said again here. The roots keep the request and the checksum of the work as it was begun ('begunAs'), so stored work that is not the work
-- that was begun, but for how far it has come, is 'RecordsContradict' whatever is wrong with it. A page the window does not hold is asked for and is
-- never an absence.
--
-- State, ownership and lifetime: none. Pure functions; the roots own their copy until the build ends.
module Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild
  ( FunctionWork
  , functionControl
  , functionTakes
  , functionWork
  , forgedFunctionWork
  , functionHeader
  , readFunctionWork
  , planFunctionBegin
  , planFunctionTake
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
import Hetoimasia.Terrain.Discovery (Authority (..), Candidate, Header (..), RecordKey (..), RunBody (..), RunValue (..), candidateBase, candidateEdited, candidateNext, candidateWrites, placeWritesOf, recordRun)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (le32)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (regionOfTile)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree

-- | A whole private work: its control record and its outputs, in the order of their keys. Only 'functionWork' and a read make one.
data FunctionWork = FunctionWork !FunctionControl ![FunctionOutput]
  deriving stock (Eq, Show)

functionControl ∷ FunctionWork → FunctionControl
functionControl (FunctionWork c _) = c

functionTakes ∷ FunctionWork → [FunctionOutput]
functionTakes (FunctionWork _ outputs) = outputs

-- | TEST-ONLY. A work of any parts, for the suites that store what no planner would. Nothing outside them calls this.
forgedFunctionWork ∷ FunctionControl → [FunctionOutput] → FunctionWork
forgedFunctionWork = FunctionWork

-- | The work of a request from the candidate staging answered for it over a header; the marks of the regions it changes a cell of are added.
-- 'Nothing' for what no such work holds: a store that does not take exact corner contents, a request that is not of three different tiles or changes
-- none, a cell the palette does not assign, or a candidate of another header, of other tiles, or that gives a cell other than the one asked for.
functionWork ∷ StoreIdentity → Header → [CellReplacement] → Candidate → Maybe FunctionWork
functionWork ident base asked candidate = do
  -- counted before it is walked
  guard (null (drop maxReplacedCells asked))
  let entries = sortOn replaceTile asked
      next = candidateNext candidate
      outputs = sortOn functionOutputKey (map (uncurry OutputRecord) (candidateWrites candidate) <> map OutputMark (Set.toAscList (regionsOf entries)))
  guard (candidateBase candidate == hAuthority base && candidateEdited candidate == map replaceTile (changedIn entries))
  stored ← traverse (encodeFunctionOutput (storeCells ident)) outputs
  let known = authKnowledge (hAuthority next) /= authKnowledge (hAuthority base)
      work = FunctionWork (FunctionControl (hAuthority base) entries (length outputs) (functionDigest stored) (hBytes next - hBytes base) known (firstStage outputs)) outputs
  guard (fits ident base work && functionHeader base work == Just next)
  _ ← begunAs ident work
  Just work

-- | The header the outputs leave, over the one the work is prepared over, and over no other.
functionHeader ∷ Header → FunctionWork → Maybe Header
functionHeader base (FunctionWork c outputs) = do
  guard (functionBase c == hAuthority base)
  authority ← nextAuthority (hAuthority base) True (functionKnown c)
  Just base {hAuthority = authority, hTail = hTail base + fromIntegral (length [() | OutputRecord (KeyTodo _) _ ← outputs]), hBytes = hBytes base + functionGrown c, hReplaced = True}

-- | What the roots keep of a work from its beginning to its end: the 121 bytes of its request, and the checksum of its control record as it was
-- begun. That record holds the outputs' own checksum, so the two hold every part of the work but how far it has come.
begunAs ∷ StoreIdentity → FunctionWork → Maybe ShortByteString
begunAs ident (FunctionWork c outputs) = do
  request ← packFunctionRequest (siPalette ident) (functionRequest c)
  begun ← encodeFunctionControl (siPalette ident) c {functionStage = firstStage outputs}
  Just (toShort (request <> le32 (functionDigest begun)))

-- | Whether a work is one of this store over a header, within the bounds its steps are counted from, and gives the cells it asks for.
fits ∷ StoreIdentity → Header → FunctionWork → Bool
fits ident base work@(FunctionWork c outputs) =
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
workEntries ∷ StoreIdentity → FunctionWork → Maybe [(ByteString, ByteString)]
workEntries ident (FunctionWork c outputs) = guard (null (drop mostOutputs outputs)) *> ((<>) <$> encodeFunctionControl (siPalette ident) c <*> traverse (encodeFunctionOutput (storeCells ident)) outputs)

-- | The outputs of the widest work: its records, and the mark of each cell's region.
mostOutputs ∷ Int
mostOutputs = placeWritesOf maxReplacedCells + maxReplacedCells

-- | The live build's work, read whole and held against what the roots keep of it and the header the build is pinned to, or the plan that asks for a
-- page of it or refuses it.
readFunctionWork ∷ Bounds → StoreIdentity → Roots → [Pins] → ShortByteString → Header → Window → Either Planned FunctionWork
readFunctionWork bounds ident roots pins begun base win = planReading bounds ident roots pins win stored >>= maybe contradiction Right . whole
  where
    contradiction = Left (Refused (Integrity (RecordsContradict TreeWork)))
    stored = (,) <$> entriesFrom functionWorkFrom (Just functionOutputsFrom) functionFragments <*> entriesFrom functionOutputsFrom Nothing mostOutputs
    -- one past the most there are, so that more than those is seen
    entriesFrom from to most = reverse <$> foldKeys TreeWork (Disk <$> rWork roots) False from to (most + 1) (\es k v → Right ((k, v) : es)) []
    whole (fragments, entries) = do
      guard (map fst fragments == functionControlKeys)
      c ← decodeFunctionControl (siPalette ident) (BS.concat (map snd fragments))
      outputs ← traverse (uncurry (decodeFunctionOutput (storeCells ident))) entries
      let work = FunctionWork c outputs
      guard (begunAs ident work == Just begun && fits ident base work)
      Just work

-- | Plan the beginning of a build from a work made over the committed header. What the pages cannot hold is refused first, then a work made over
-- another version, then a build that is live or not yet cleaned up, and more boundary changes held than leave the work its room.
planFunctionBegin ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → FunctionWork → Window → Planned
planFunctionBegin bounds cfg ident roots pins work win = case (,) <$> workEntries ident work <*> begunAs ident work of
  Just (entries, begun)
    | functionBase c /= hAuthority base → Refused (Stale (StaleAuthority (functionBase c) (hAuthority base)))
    | fits ident base work, functionStage c == firstStage (functionTakes work) → case rPrivate roots of
        Building {} → Refused (Capacity BuildActive)
        NoBuild | rHeld roots <= functionHeldCap → planPreparation bounds cfg ident roots pins Ordinary (Preparation (CandidateBegins begun []) [(k, Just v) | (k, v) ← entries] Nothing []) win
        _ → Refused (Capacity MaintenanceDue)
  _ → Refused (Invalid UnsupportedRecordKind)
  where
    c = functionControl work
    base = rHeader roots

-- | Plan the next step of the live build: a run output's key is cleared or an output is written, and the control record is past it, in one
-- transaction. 'NoWork' when the work is complete, and when no build is live; a window that is not this version's is refused before either.
planFunctionTake ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → Window → Planned
planFunctionTake bounds cfg ident roots pins win = case rPrivate roots of
  Building begun next _ → case readFunctionWork bounds ident roots pins begun (pinHeader next) win of
    Left planned → planned
    Right work@(FunctionWork c outputs) → case functionStage c of
      ClearingRun n → taking work [(key, Nothing) | key ← take 1 (drop n (runsOf outputs))] [] (if n + 1 < length (runsOf outputs) then ClearingRun (n + 1) else WritingOutput 0)
      WritingOutput n →
        let output = take 1 (drop n outputs)
         in taking work [(key, record) | OutputRecord key record ← output] [region | OutputMark region ← output] (if n + 1 < length outputs then WritingOutput (n + 1) else FunctionComplete)
      FunctionComplete → NoWork
  _ → either id (const NoWork) (planReading bounds ident roots pins win (pure ()))
  where
    taking (FunctionWork c _) writes marks stage = case encodeFunctionControl (siPalette ident) c {functionStage = stage} of
      Just entries → planPreparation bounds cfg ident roots pins Ordinary (Preparation (CandidateTakes (storeCells ident) writes marks) [(k, Just v) | (k, v) ← entries] Nothing []) win
      Nothing → Refused (Invalid UnsupportedRecordKind)
