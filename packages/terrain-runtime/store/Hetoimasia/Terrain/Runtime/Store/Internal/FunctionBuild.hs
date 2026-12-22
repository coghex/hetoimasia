-- | The private work of a three-cell replacement over function ground: made from what staging answered, read back whole, and taken by the
-- candidate one output at a time. Its byte form is "Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork".
--
-- INACTIVE. No request reaches any of these: the planners take two cells at most, and the switch, the end and the reclamation of such work are
-- driven by nobody yet. They exist so that the format, its validation and its bounds are exercised by real plans.
--
-- What is read back is held against three things that were written apart: the request the roots keep, the header the build is pinned to, and the
-- records themselves. Any that disagree are 'RecordsContradict'; a page the window does not hold is asked for and is never an absence.
--
-- State, ownership and lifetime: none. Pure functions; the roots own the request's copy until the build ends.
module Hetoimasia.Terrain.Runtime.Store.Internal.FunctionBuild
  ( FunctionWork (..)
  , functionWork
  , functionHeader
  , readFunctionWork
  , planFunctionBegin
  , planFunctionTake
  ) where

import Control.Monad (guard)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.Int (Int64)
import Data.List (sortOn)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), cellShapeKey)
import Hetoimasia.Terrain.Changes (CellReplacement (..), maxReplacedCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord (..), axisValue)
import Hetoimasia.Terrain.Discovery (Authority (..), Header (..), Node (..), Record (..), RecordKey (..), RunBody (..), RunValue (..), Todo (..), entryBytes, maxRecordBytes, placeWritesOf, recordRun, touchingRunsJoin)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (regionOfTile)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree

-- | A whole private work: its control record and its outputs, in the order of their keys.
data FunctionWork = FunctionWork
  { functionControl ∷ !FunctionControl
  , functionTakes ∷ ![FunctionOutput]
  }
  deriving stock (Eq, Show)

-- | The work of a request, over the header it was staged over, from the header and the records staging answered; the marks of the regions it
-- changes a cell of are added. 'Nothing' for what these records cannot hold: a store that does not take exact corner contents, a request that is
-- not of three different tiles or changes none, a cell the palette does not assign, or records and a header the request does not agree with.
functionWork ∷ StoreIdentity → Header → Header → [CellReplacement] → [(RecordKey, Maybe Record)] → Maybe FunctionWork
functionWork ident base next asked writes = do
  -- counted before they are walked
  guard (null (drop maxReplacedCells asked) && null (drop (placeWritesOf maxReplacedCells) writes))
  let entries = sortOn replaceTile asked
      outputs = sortOn functionOutputKey (map (uncurry OutputRecord) writes <> map OutputMark (Set.toAscList (regionsOf entries)))
  request ← packFunctionRequest (siPalette ident) entries
  stored ← traverse (encodeFunctionOutput (storeCells ident)) outputs
  let known = authKnowledge (hAuthority next) /= authKnowledge (hAuthority base)
      work = FunctionWork (FunctionControl (hAuthority base) entries (length outputs) (functionDigest stored) (hBytes next - hBytes base) known (firstStage outputs)) outputs
  guard (agrees ident base (toShort request) work && functionHeader base work == Just next)
  _ ← workEntries ident work
  Just work

-- | The header the outputs leave, over the one the work is prepared over.
functionHeader ∷ Header → FunctionWork → Maybe Header
functionHeader base (FunctionWork c outputs) = do
  authority ← nextAuthority (hAuthority base) True (functionKnown c)
  let obligations = fromIntegral (length [() | OutputRecord (KeyTodo _) _ ← outputs])
      bytes = toInteger (hBytes base) + toInteger (functionGrown c)
  -- as staging refuses them: a sequence past the last, and here a count of bytes no records have
  guard (hTail base <= maxBound - obligations && bytes >= 0 && bytes <= toInteger (maxBound ∷ Int))
  Just base {hAuthority = authority, hTail = hTail base + obligations, hBytes = fromInteger bytes, hReplaced = True}

-- | Whether every part agrees with the others, and is what staging answers for the request: the request with the copy the roots keep, byte for
-- byte; the base with the pinned header; the outputs with their count and checksum, with the order of their keys, each given once, with the history
-- they make, and with the cells that change, by the rules staging writes by ("Hetoimasia.Terrain.Discovery"). What only the base's own records say
-- is not here: a run left out beside a changed cell, and the cell a run leaves to the ground.
agrees ∷ StoreIdentity → Header → ShortByteString → FunctionWork → Bool
agrees ident base request (FunctionWork c outputs) =
  siExactCorners ident == AcceptExactCorners
    && not (hRebuilt base)
    && (packFunctionRequest (siPalette ident) (functionRequest c) == Just (fromShort request))
    && functionBase c == hAuthority base
    && length outputs == functionOutputs c
    -- the tree holds them sorted and each key once, so any others would be read back as other outputs
    && and (zipWith (<) keys (drop 1 keys))
    && (functionDigest <$> traverse (encodeFunctionOutput (storeCells ident)) outputs) == Just (functionChecksum c)
    && maybe False (\next → and [recordAllowed next key record | OutputRecord key (Just record) ← outputs] && runsAgree next changed runs) (functionHeader base (FunctionWork c outputs))
    -- a replacement writes runs and obligations and no other record: over function ground it joins no void and asks for no chunk
    && and [case key of KeyRun _ _ → True; KeyTodo _ → True; _ → False | OutputRecord key _ ← outputs]
    -- what the steps and the marks of the work are counted from: a record of one kind is not room for another
    && length runs + length changed <= placeWritesOf (length changed)
    && Set.fromList [region | OutputMark region ← outputs] == regionsOf (functionRequest c)
    && [(key, record) | OutputRecord key@(KeyTodo _) record ← outputs] == zip (map KeyTodo [hTail base ..]) [Just (RecTodo (Todo (replaceTile e) 1)) | e ← changed, cellShapeKey (replaceObserved e) /= cellShapeKey (replaceFinal e)]
    -- each run output takes the place of one run at most, and an obligation of none
    && functionGrown c <= written
    && functionGrown c >= written - length runs * maxRecordBytes
    && case functionStage c of
      ClearingRun n → n < length runs
      _ → True
  where
    changed = changedIn (functionRequest c)
    keys = map functionOutputKey outputs
    runs = [(col, lo, record) | OutputRecord (KeyRun col lo) record ← outputs]
    written = sum [entryBytes key record | OutputRecord key (Just record) ← outputs]

-- | Whether run outputs, in key order, are ones staging writes for cells that change. In a cell's column it moves the run that reaches the cell from
-- below, the one that begins at it and the one that begins just above it, and it leaves runs that neither overlap nor say the same where they touch.
runsAgree ∷ Header → [CellReplacement] → [(Column, Int64, Maybe Record)] → Bool
runsAgree next changed runs = all beside runs && all given changed && and (zipWith apart written (drop 1 written)) && and [bornAt col lo node | (col, lo, _, run) ← written, Just node ← [rvOrigin run]]
  where
    written = [(col, lo, hi, run) | (col, lo, Just record) ← runs, Just (hi, run) ← [recordRun record]]
    levels col = [axisValue z | e ← changed, let TileCoord x y z = replaceTile e, Column x y == col]
    beside (col, lo, record) = case recordRun =<< record of
      Just (hi, _) → any (\z → lo <= z + 1 && hi >= z) (levels col)
      Nothing → any (\z → lo == z || lo == z + 1) (levels col)
    -- the run over a changed cell gives it the cell asked for. One that is left to the ground is not of exact corner contents, and the run that was
    -- there is gone from it
    given e =
      let TileCoord x y z' = replaceTile e
          z = axisValue z'
          here = [run | (col, lo, hi, run) ← written, col == Column x y, lo <= z, z < hi]
       in case here of
            [] → holds BodySource (replaceFinal e) && or [col == Column x y && lo <= z | (col, lo, _) ← runs]
            _ → all (\run → holds (rvBody run) (replaceFinal e)) here
    holds body final = case body of
      BodyAir → final == Air
      BodyExact cell → cell == final
      -- no ground has exact corner contents of its own
      BodyMask mask → case final of CornerSolid _ mask' → mask == mask'; _ → False
      BodySource → case final of CornerExact _ → False; _ → True
    apart (c1, lo1, hi1, r1) (c2, lo2, _, r2) = c1 /= c2 || hi1 < lo2 || (hi1 == lo2 && not (touchingRunsJoin True c1 lo1 r1 lo2 r2))
    -- a void this change opens is named by the cell it opens in
    bornAt (Column x y) lo = \case
      BornNode revision at | revision == authContent (hAuthority next) → at `elem` map replaceTile changed && (let TileCoord x' y' z = at in x' == x && y' == y && axisValue z == lo)
      _ → True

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

-- | The live build's work, read whole and held against the request the roots keep and the header the build is pinned to, or the plan that asks
-- for a page of it or refuses it.
readFunctionWork ∷ Bounds → StoreIdentity → Roots → [Pins] → ShortByteString → Header → Window → Either Planned FunctionWork
readFunctionWork bounds ident roots pins request base win = planReading bounds ident roots pins win stored >>= maybe contradiction Right . whole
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
      guard (agrees ident base request work)
      Just work

-- | Plan the beginning of a build from a work made over the committed header. What the pages cannot hold is refused first, then a work made over
-- another version, then a build that is live or not yet cleaned up, and more boundary changes held than leave the work its room.
planFunctionBegin ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → FunctionWork → Window → Planned
planFunctionBegin bounds cfg ident roots pins work win = case (,) <$> packFunctionRequest (siPalette ident) (functionRequest c) <*> workEntries ident work of
  Just (request, entries)
    | functionBase c /= hAuthority base → Refused (Stale (StaleAuthority (functionBase c) (hAuthority base)))
    | agrees ident base (toShort request) work, functionStage c == firstStage (functionTakes work) → case rPrivate roots of
        Building {} → Refused (Capacity BuildActive)
        NoBuild | rHeld roots <= functionHeldCap → planPreparation bounds cfg ident roots pins Ordinary (Preparation (CandidateBegins (toShort request) []) [(k, Just v) | (k, v) ← entries] Nothing []) win
        _ → Refused (Capacity MaintenanceDue)
  _ → Refused (Invalid UnsupportedRecordKind)
  where
    c = functionControl work
    base = rHeader roots

-- | Plan the next step of the live build: a run output's key is cleared or an output is written, and the control record is past it, in one
-- transaction. 'NoWork' when the work is complete, and when no build is live.
planFunctionTake ∷ Bounds → StoreConfig → StoreIdentity → Roots → [Pins] → Window → Planned
planFunctionTake bounds cfg ident roots pins win = case rPrivate roots of
  Building request next _ → case readFunctionWork bounds ident roots pins request (pinHeader next) win of
    Left planned → planned
    Right work@(FunctionWork c outputs) → case functionStage c of
      ClearingRun n → taking work [(key, Nothing) | key ← take 1 (drop n (runsOf outputs))] [] (if n + 1 < length (runsOf outputs) then ClearingRun (n + 1) else WritingOutput 0)
      WritingOutput n →
        let output = take 1 (drop n outputs)
         in taking work [(key, record) | OutputRecord key record ← output] [region | OutputMark region ← output] (if n + 1 < length outputs then WritingOutput (n + 1) else FunctionComplete)
      FunctionComplete → NoWork
  _ → NoWork
  where
    taking (FunctionWork c _) writes marks stage = case encodeFunctionControl (siPalette ident) c {functionStage = stage} of
      Just entries → planPreparation bounds cfg ident roots pins Ordinary (Preparation (CandidateTakes (storeCells ident) writes marks) [(k, Just v) | (k, v) ← entries] Nothing []) win
      Nothing → Refused (Invalid UnsupportedRecordKind)
