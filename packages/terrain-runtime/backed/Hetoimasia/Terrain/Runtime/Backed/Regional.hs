-- | Building a regional snapshot (#690) from ONE pinned committed version of an arena's store, through
-- the storage backend, as a resumable state machine of bounded steps.
--
-- 'startBuild' pins the version; the build then takes each region in turn:
--
-- 1. the removed runs of its 256 columns over its levels and one beyond each end ('D.regionReadLevels'),
--    which give its terrain part;
-- 2. the runs of the 64 columns beside it over the same levels, which its knowledge depends on;
-- 3. its knowledge plan ('D.planRegionKnowledge', pure), then 'D.queryCell' at each of the plan's tiles,
--    one tile a read, then the assembled, compressed answer ('D.assembleRegionKnowledge').
--
-- Every read runs on the same pin, through a window carried from read to read within a region, started
-- afresh for each region and whenever a read would need more than a reader may pin, so the build retains
-- ONE root identity however many windows it uses, and nothing it reads can come from another version. The
-- window has ONE owner at a time: the read in progress, or the evaluation step waiting to start the next
-- read; a read that starts afresh drops the window it replaced, so a build never holds more than one
-- window. Only the requested regions are copied; the columns beside them are read as dependencies and
-- kept only while their region is built. A finished region is evaluated in full at its end ('settledCopy'):
-- nothing of its reads, plan or answers survives it, so what a build retains between regions is its
-- packed copies alone.
--
-- == Over a function's ground
--
-- 'startGeneratedBuild' builds a copy of an arena whose ground is a function. It reads the same runs, the 64 columns beside a region
-- after its own. Its knowledge is planned by runs, every column on its own ('D.planRegionColumns'), and both the plan and each
-- 'D.queryCell' read analysed chunks, so it needs two things of its owner, for one PART of a region's work at a time ('groundParts'):
--
-- * the part's chunks in memory ('buildAsk', at most four: the region's own and those across its faces that the part's tiles
--   read). The region's own packed chunk is taken into the copy at the region's start, the arena's value shared;
-- * and, for the part's plan and evaluations, those chunks analysed ('buildInHand'), given to each quantum ('stepBuildWith') and never kept:
--   the state between two quanta holds an environment with no chunk, and an answer is evaluated before it is kept.
--
-- A part begins by planning its columns ('Planning'): each column of the region is planned once, in the first part that holds the chunks
-- beside it, and its pieces are kept, never the ground. Its tiles are evaluated in that part, but for one on the region's lowest or
-- highest level where the chunk below or above is another part's: that part, of the same corner, evaluates it.
--
-- Where a step comes to a part whose needs are not met it stops ('BWaits'), and the owner steps the build again when they are. What a
-- region's tiles are grouped by is the corner of the region they lie towards: one part for each of its eight corners, in an order
-- where one part and the next differ in one chunk, so a region all of whose neighbours are read takes eleven analyses if the chunks
-- two parts share are kept between them. A region outside the stated levels holds no chunk, and all but the one layer of its tiles
-- that touches them is evaluated with none.
--
-- == Whether a region was edited
--
-- 'startEditedBuild' is the same build with the copy left out: on the one pin it does ONE POINT LOOKUP for each region, of the store's own mark
-- of a region an explicit edit has changed a cell of ('readerRegionMarked'), and keeps whether there is one. It reads no run, no column beside a
-- region and no knowledge, and keeps no copy, so what it holds between regions is one flag for each region it has finished. A page that does not
-- arrive keeps it waiting, as for a snapshot; a page that fails or reads back invalid ends the build ('BFailed') instead of making the region
-- unavailable, because an answer of yes or no cannot be made without it.
--
-- == Failures
--
-- A page that does not arrive keeps the build waiting ('BBlocked'), never answered from the source or as
-- air. A page that fails, or reads back invalid, makes unavailable the parts that needed it (a failure in
-- the region's own columns both of its parts; beside them, or in a knowledge read, its knowledge) and is
-- handed to the owner to record as any failed read is ('BNoted'); the page is remembered, so any later
-- read of the build that needs it fails the same way without reading it again: a failed shared dependency
-- makes every dependent part unavailable, and parts established independently stay usable. Temporary
-- pressure keeps the build and starts the interrupted read again once it has changed ('BPressed'). A
-- closure or a defect ends it ('BFailed').
--
-- == State, owner, thread, lifetime
--
-- A 'Build' and the pin it holds are the terrain owner's, on its one thread, like a gather
-- ("Hetoimasia.Terrain.Runtime.Backed.Gather"): the pin lives from 'startBuild' to 'endBuild', which is
-- called on every exit once no read of the build is in flight ('BDone', 'BFailed' or 'BDrained'). What it
-- has copied so far is charged to its request's reservation; the copy it delivers holds no pin, page or
-- reader.
module Hetoimasia.Terrain.Runtime.Backed.Regional
  ( Build
  , startBuild
  , startBuildWith
  , startEditedBuild
  , startGeneratedBuild
  , stepBuild
  , stepBuildWith
  , cancelBuild
  , endBuild
  , buildDraining
  , buildProbing
  , buildVersion
  , buildRegionsDone
  , buildCopies
  , buildAsk
  , buildInHand
  , CopiedChunks (..)
  , buildChunks
  , groundParts
  , settledCopy
  , BProgress (..)
  ) where

import Control.Concurrent.STM (STM, atomically)
import Control.Exception (evaluate)
import Data.Int (Int64)
import qualified Data.IntMap.Strict as IntMap
import Data.List (findIndex, partition, sort, sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isNothing, maybeToList)
import qualified Data.Text as Text
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Changes (replacementRunsMeetingLevels)
import Hetoimasia.Terrain.Coordinate (LocalCoord, RegionCoord, TileCoord (..), axisValue, composeTile, decomposeTile, localX, localY, localZ, mkLocalCoord, translateTile)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Generated (Chunks, GeneratedSource, PackedChunk, holdChunk, noChunks, readsSky)
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing, Handling (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather (GProgress (..), Gather, GatherRefusal, GatherRun, PackedRuns, packedRunCount, packedRunList, cancelGather, gatherFetching, gatherOnPin, gatherPinLimit, gatherWindow, pinCommitted, stepGather)
import Hetoimasia.Terrain.Runtime.Backed.Mark (MProgress (..), Mark, cancelMark, markOnPin, markWindow, stepMark)
import Hetoimasia.Terrain.Runtime.Backed.Query (QProgress (..), Query, cancelQuery, queryFetching, queryOnPin, queryWindow, stepQuery, stepQueryWith)
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (PackedTerrain, RegionCopy (..), RegionWork (..), packKnowledge, packedTerrain, terrainBytes)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (BusyReason)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo, StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Condition (..), ReaderToken, Store, readerProviderFor, readerWindow, releaseReader, storeIdentity)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (Window)

-- | A regional build's continuation.
data Build = Build
  { bToken ∷ !ReaderToken
  , bVersion ∷ !Word64
  , bTodo ∷ ![RegionCoord]
  , bUnit ∷ !Unit
  , bDone ∷ ![(RegionCoord, RegionCopy)]
  -- ^ The regions copied so far, newest first, each evaluated in full ('settledCopy').
  , bRefused ∷ !(Map PageNo Condition)
  -- ^ Pages this build failed to read, with their cause.
  , bDraining ∷ !Bool
  , bPin ∷ !Int
  -- ^ The pages one read of the build may pin: 'gatherPinLimit' in production.
  , bMode ∷ !Mode
  , bEdited ∷ ![(RegionCoord, Bool)]
  -- ^ A probe's finished regions, newest first.
  , bFinished ∷ !Int
  -- ^ How many regions the build has finished, in 'bDone' and 'bEdited' together: one number, so that a quantum asks it in constant time.
  }

-- | What a build does for each region: copy it, through the arena's environment ('startBuild'), or only ask whether it was
-- edited ('startEditedBuild'), keeping no copy. A probe holds no environment: nothing of the arena's source is reachable from it.
data Mode
  = Copying !D.Env
  | -- | Copy it over a function's ground ('startGeneratedBuild').
    Generating !GroundCopy
  | Probing

-- | What a build over a function's ground keeps of it: the environment that supplies no chunk and takes no sky level of the source, the
-- source, where the arena's packed chunks are looked up, and the chunks copied so far, under the source's one brand.
data GroundCopy = ∀ s. GroundCopy !D.Env !(GeneratedSource s) !(RegionCoord → STM (Maybe (PackedChunk s))) !(Chunks s)

-- | The packed chunks a build copied, with their source.
data CopiedChunks = ∀ s. CopiedChunks !(GeneratedSource s) !(Chunks s)

-- | A part of one region's work over a function's ground: the chunks its columns' plans and its tiles read, at most four, ascending.
-- Empty for those that read none.
type Part = [RegionCoord]

-- | The read a build is in. The window the build reads through is held in exactly one place: the read in
-- progress, or ('Idle') the evaluation step about to start the next read; 'Between' holds none.
data Unit
  = Between
  | -- | The lookup of whether a region was edited ('startEditedBuild'): one point lookup of its mark.
    Marking !RegionCoord !Mark
  | -- | A region over a function's ground whose first part's chunks, its own among them, are not known to be in memory.
    Asking !D.Env !RegionCoord
  | -- | A region's own columns.
    OwnRuns !D.Env !RegionCoord !Gather
  | -- | The columns beside a region, with its own columns' runs.
    HaloRuns !D.Env !RegionCoord !PackedRuns !Gather
  | -- | A region's knowledge: its packed terrain, the columns and runs read for it, how it is planned and its tiles grouped, the tiles
    -- still to evaluate (of the group being evaluated), their answers so far (newest first) and the evaluation in progress or the
    -- window the next one starts from.
    Evaluate !D.Env !RegionCoord !PackedTerrain !Int !Int !Grouping ![TileCoord] ![D.CellKnowledge] !Step

-- | How a region's tiles are planned and evaluated: all together, in the plan's order; or, over a function's ground, a part at a time.
data Grouping
  = Whole !D.KnowledgePlan
  | InParts !Parts

-- | Where the work of a region over a function's ground is.
data Parts = Parts
  { psEdits ∷ !(Map Column [(Int64, Int64, D.RunValue)])
  -- ^ The runs of edits of the region's columns and of the columns beside it.
  , psPlanned ∷ ![D.ColumnPieces]
  -- ^ The columns planned so far.
  , psLater ∷ ![(Int, TileCoord)]
  -- ^ The planned tiles that a later part evaluates, each with that part's index.
  , psAnswered ∷ ![[D.CellKnowledge]]
  -- ^ The answers of the parts finished, the latest first and each in its tiles' order.
  , psPart ∷ !Part
  -- ^ The part in hand.
  , psRest ∷ ![Part]
  -- ^ Those to come.
  }

-- | Where a region's evaluation is: at a part whose columns are to be planned or between two evaluations (holding the window the
-- next starts from), or in one (whose query owns the window).
data Step
  = Planning !Window
  | Idle !Window
  | Running !(Query D.CellKnowledge)

-- | Where a step left the build.
data BProgress
  = -- | Step again (after serving whatever else the owner has to do).
    BMore
  | -- | A page failed: the parts that needed it are unavailable. The owner records the failure as it
    -- records any failed read's, and steps again.
    BNoted !Handling
  | -- | Wait for this (one read job), then step again.
    BBlocked !(STM ())
  | -- | Temporary pressure: the interrupted read starts again once the storage service or the edit bank
    -- has changed.
    BPressed !BusyReason
  | -- | Over a function's ground: the build has come to a part whose chunks it needs in memory ('buildAsk') or analysed
    -- ('buildInHand'). Step it again once they are.
    BWaits
  | -- | An evaluation over a function's ground named a chunk its part does not ask for. The pin is still held: 'endBuild'.
    BNeedsChunk !RegionCoord
  | -- | Every region, ascending. The pin is still held: 'endBuild'.
    BDone ![(RegionCoord, RegionCopy)]
  | -- | A probe's every region, ascending, with whether it was edited, and how many it finished. The pin is still held: 'endBuild'.
    BEdited {-# UNPACK #-} !Int ![(RegionCoord, Bool)]
  | -- | A closure or a defect. The pin is still held: 'endBuild'.
    BFailed !Handling
  | -- | Cancelled and drained: nothing of the backend is held for it. The pin is still held: 'endBuild'.
    BDrained

-- | Pin the committed version and begin building the regions.
startBuild ∷ Store → D.Env → [RegionCoord] → Either GatherRefusal (Store, Build)
startBuild = startBuildWith gatherPinLimit

-- | The same with the pages one read may pin given: a build on a small store, or one whose reads must start afresh, can be
-- made with fewer than the reader's credit. The production bound is 'gatherPinLimit'.
startBuildWith ∷ Int → Store → D.Env → [RegionCoord] → Either GatherRefusal (Store, Build)
startBuildWith pin store env = startWith pin store (Copying env)

-- | Pin the committed version and begin asking whether each region was edited, each lookup through at most this many pages.
startEditedBuild ∷ Int → Store → [RegionCoord] → Either GatherRefusal (Store, Build)
startEditedBuild pin store = startWith pin store Probing

-- | Pin the committed version and begin building the regions of an arena whose ground is this function, its held packed chunks
-- looked up as given.
startGeneratedBuild ∷ Store → D.DiscoveryLimits → GeneratedSource s → (RegionCoord → STM (Maybe (PackedChunk s))) → [RegionCoord] → Either GatherRefusal (Store, Build)
startGeneratedBuild store limits source look = startWith gatherPinLimit store (Generating (GroundCopy (D.mkFunctionEnvWithSkies limits source [] D.noGround) source look noChunks))

startWith ∷ Int → Store → Mode → [RegionCoord] → Either GatherRefusal (Store, Build)
startWith pin store mode regions = do
  (token, pinned, _, version) ← pinCommitted store
  Right (pinned, Build token version regions Between [] Map.empty False pin mode [] 0)

-- | Release the build's pin (releasing twice changes nothing). Called once no read of it is in flight.
endBuild ∷ Store → Build → Store
endBuild store b = snd (releaseReader (bToken b) store)

buildDraining ∷ Build → Bool
buildDraining = bDraining

-- | Whether the build only asks whether regions hold a change ('startEditedBuild').
buildProbing ∷ Build → Bool
buildProbing b = case bMode b of
  Probing → True
  Copying _ → False
  Generating _ → False

-- | The committed version the build pinned.
buildVersion ∷ Build → Word64
buildVersion = bVersion

-- | How many regions the build has finished.
buildRegionsDone ∷ Build → Int
buildRegionsDone = bFinished

-- | The regions the build has finished, newest first (for verification: each is evaluated in full).
buildCopies ∷ Build → [(RegionCoord, RegionCopy)]
buildCopies = bDone

-- | The chunks the build needs in memory for the part it is in, ascending: none between two regions, for a part that reads none, or
-- over a recipe.
buildAsk ∷ Build → [RegionCoord]
buildAsk b = case (bMode b, bUnit b) of
  (Generating (GroundCopy _ source _ _), Asking _ region) → firstPart source region
  (Generating (GroundCopy _ source _ _), OwnRuns _ region _) → firstPart source region
  (Generating (GroundCopy _ source _ _), HaloRuns _ region _ _) → firstPart source region
  (_, Evaluate _ _ _ _ _ (InParts parts) _ _ _) → psPart parts
  _ → []
  where
    firstPart ∷ GeneratedSource s → RegionCoord → Part
    firstPart source = concat . take 1 . groundParts source

-- | The chunks the build needs analysed to go on: those of the part it plans and evaluates. None in any other step.
buildInHand ∷ Build → [RegionCoord]
buildInHand b = case bUnit b of
  Evaluate _ _ _ _ _ (InParts parts) _ _ _ → psPart parts
  _ → []

-- | The packed chunks copied so far, with their source; 'Nothing' for a build that is not over a function's ground.
buildChunks ∷ Build → Maybe CopiedChunks
buildChunks b = case bMode b of
  Generating (GroundCopy _ source _ copied) → Just (CopiedChunks source copied)
  _ → Nothing

-- | THE PARTS OF A REGION'S WORK over a function's ground, in the order they are taken. A tile reads the chunk of its own region and of
-- each region across a face of it, each where the level it reads there lies between the stated levels. Of a region with such a
-- level, each part is the region's own chunk and one of those beside it, if any, on each axis; of any other region, the one chunk
-- above or below it that its nearest layer touches, if there is one, then the tiles that read no chunk.
groundParts ∷ GeneratedSource s → RegionCoord → [Part]
groundParts source region
  | statedRegion source region = [sort (region : concatMap maybeToList corner) | corner ← corners [options [-1, 1] east, options [-1, 1] north, options [-1, 1] up]]
  | otherwise = [[beside] | Just beside ← [across up (-1), across up 1]] <> [[]]
  where
    east by = (by, 0, 0)
    north by = (0, by, 0)
    up by = (0, 0, by)
    options steps axis = case [Just beside | Just beside ← map (across axis) steps] of
      [] → [Nothing]
      some → some
    across axis by = do
      local ← rightly (if by < 0 then mkLocalCoord 0 0 0 else mkLocalCoord 15 15 31)
      corner ← rightly (composeTile region local)
      let (dx, dy, dz) = axis by
      beside ← rightly (translateTile dx dy dz corner)
      -- across a side face the levels are the region's own; across the top or the bottom one level decides
      if dz == 0 || statedLevel source beside then Just (fst (decomposeTile beside)) else Nothing
    -- one choice on each axis, each next to one that differs from it on one axis
    corners = \case
      [] → [[]]
      axis : rest → concat [map (choice :) (if even i then corners rest else reverse (corners rest)) | (i, choice) ← zip [0 ∷ Int ..] axis]

-- | Whether a region has a level between the stated levels: whether it has a chunk. None has where the lowest level is the highest.
statedRegion ∷ GeneratedSource s → RegionCoord → Bool
statedRegion source region = case (corner 0 0 0, corner 15 15 31) of
  (Just (TileCoord _ _ low), Just (TileCoord _ _ high)) → readsSky source (toInteger (axisValue low)) (toInteger (axisValue high) + 1)
  _ → False
  where
    corner x y z = rightly (mkLocalCoord x y z) >>= rightly . composeTile region

statedLevel ∷ GeneratedSource s → TileCoord → Bool
statedLevel source (TileCoord _ _ z) = readsSky source (toInteger (axisValue z)) (toInteger (axisValue z) + 1)

rightly ∷ Either e a → Maybe a
rightly = either (const Nothing) Just

-- | The first of a region's parts that holds all these chunks.
partHolding ∷ [Part] → [RegionCoord] → Maybe Int
partHolding parts chunks = findIndex (\part → all (`elem` part) chunks) parts

-- | The chunks on the region's own level that a tile's column reads: its own and those of the columns beside it. None in a region
-- without a chunk.
sideChunks ∷ GeneratedSource s → RegionCoord → LocalCoord → TileCoord → [RegionCoord]
sideChunks source region local tile
  | statedRegion source region = region : map (fst . decomposeTile) (tilesAcross (sideFaces local) tile)
  | otherwise = []

-- | The four side faces, each with whether a tile at this place in its region lies on it, and the step across it.
sideFaces ∷ LocalCoord → [(Bool, Int64, Int64, Int64)]
sideFaces local = [(localX local == 0, -1, 0, 0), (localX local == 15, 1, 0, 0), (localY local == 0, 0, -1, 0), (localY local == 15, 0, 1, 0)]

-- | The tiles across the faces a tile lies on, in the supported coordinates.
tilesAcross ∷ [(Bool, Int64, Int64, Int64)] → TileCoord → [TileCoord]
tilesAcross faces tile = [beside | (crosses, dx, dy, dz) ← faces, crosses, Right beside ← [translateTile dx dy dz tile]]

-- | The columns of a region that are planned in a part, in the region's order: those the part is the first to hold the chunks for.
columnsOfPart ∷ GeneratedSource s → RegionCoord → Int → [Column]
columnsOfPart source region index =
  [ column
  | column@(Column x y) ← D.regionColumns region
  , Just (TileCoord _ _ level) ← [lowestCorner]
  , let tile = TileCoord x y level
  , partHolding parts (sideChunks source region (snd (decomposeTile tile)) tile) == Just index
  ]
  where
    parts = groundParts source region
    lowestCorner = rightly (mkLocalCoord 0 0 0) >>= rightly . composeTile region

-- | Which of a region's parts a tile of it is evaluated in: the first that holds the chunks its column is planned from and those the tile
-- reads. So it is never a part before its column's, also for a tile outside the stated levels, which reads no chunk. It is the same for
-- all tiles of one place ('partsOfPlaces'), where it is asked for one of them.
partOfTile ∷ GeneratedSource s → RegionCoord → [Part] → TileCoord → Maybe Int
partOfTile source region parts tile = partHolding parts (sideChunks source region local tile <> asks)
  where
    local = snd (decomposeTile tile)
    faces = sideFaces local <> [(localZ local == 0, 0, 0, -1), (localZ local == 31, 0, 0, 1)]
    asks = [fst (decomposeTile read') | read' ← tile : tilesAcross faces tile, statedLevel source read']

-- | THE PART OF EVERY PLACE of a region, by 'placeOf': which chunks a tile reads depends only on the faces of its region it lies on. What
-- lies across a face is there for all of its tiles or for none, as the supported coordinates end on region borders. In a region with a
-- level between the stated levels every tile asks for the chunks of its column, so its own level adds none; in one without, no tile
-- asks for a chunk on its own level; and across the top or the bottom one level decides for the whole place. Made in the step that
-- uses it and never kept.
partsOfPlaces ∷ GeneratedSource s → RegionCoord → IntMap.IntMap Int
partsOfPlaces source region =
  IntMap.fromList
    [ (placeOf local, part)
    | x ← [0, 1, 15]
    , y ← [0, 1, 15]
    , z ← [0, 1, 31]
    , Just local ← [rightly (mkLocalCoord x y z)]
    , Just tile ← [rightly (composeTile region local)]
    , Just part ← [partOfTile source region parts tile]
    ]
  where
    parts = groundParts source region

-- | A tile's place in its region: on the first face of an axis, on the last or on neither, for each axis. There are 27.
placeOf ∷ LocalCoord → Int
placeOf local = 9 * along 15 (localX local) + 3 * along 15 (localY local) + along 31 (localZ local)
  where
    along end at
      | at == 0 = 0
      | at == end = 2
      | otherwise = 1

-- | The part of a tile, from its region's places.
partAt ∷ IntMap.IntMap Int → TileCoord → Maybe Int
partAt places tile = IntMap.lookup (placeOf (snd (decomposeTile tile))) places

-- | Plan a part's columns over an environment that supplies the part's chunks: the state with them planned, and the tiles the part
-- evaluates, in the plan's order; or the chunk the plan lacks. Which part a planned tile belongs to is decided here, by its place
-- ('partsOfPlaces'), and everything is evaluated before it is kept, so the state keeps nothing of the chunks.
planPart ∷ GeneratedSource s → D.Env → RegionCoord → Parts → Either RegionCoord (Parts, [TileCoord])
planPart source ground region parts = do
  planned ← D.planRegionColumns ground region (psEdits parts) (columnsOfPart source region index)
  let decided = psLater parts <> [(fromMaybe index (partAt places tile), tile) | tile ← concatMap D.columnTiles planned]
      (later, now) = partition ((> index) . fst) decided
      -- the plan's order: the region's columns row by row, each ascending
      tiles = sortOn (\(TileCoord x y z) → (y, x, z)) (map snd now)
  settled later `seq` settled tiles `seq` Right (parts {psPlanned = planned <> psPlanned parts, psLater = later}, tiles)
  where
    index = length (psAnswered parts)
    places = partsOfPlaces source region
    settled = foldr seq ()

-- | The answers of every part, each in its tiles' order, as the answers of the plan's tiles in the plan's. 'Nothing' when they are not
-- the plan's in number.
answersOfParts ∷ GeneratedSource s → RegionCoord → D.KnowledgePlan → [[D.CellKnowledge]] → Maybe [D.CellKnowledge]
answersOfParts source region plan answered = go (IntMap.fromList (zip [0 ..] answered)) (D.planTiles plan)
  where
    places = partsOfPlaces source region
    go left = \case
      [] → if all null left then Just [] else Nothing
      tile : rest → do
        index ← partAt places tile
        answer : others ← IntMap.lookup index left
        (answer :) <$> go (IntMap.insert index others left) rest

-- | A copy evaluated in full: its packed parts and its work counters, so it keeps nothing of the build that
-- made it (a part left unevaluated would keep its region's reads, plan and answers).
settledCopy ∷ RegionCopy → RegionCopy
settledCopy c@(RegionCopy terrain knowledge work) = part terrain `seq` part knowledge `seq` work `seq` c
  where
    part = maybe () (`seq` ())

-- | The most steps that need no wait one call of 'stepBuild' takes: a quantum is bounded by this many
-- ranged reads or evaluations, and ends early at any wait.
stepsPerQuantum ∷ Int
stepsPerQuantum = 16

-- | Take one bounded quantum of the build: at most 'stepsPerQuantum' steps, ending at any wait and when a
-- region is finished (a quantum never spans two regions). The owner calls it masked.
stepBuild ∷ Io → Closing → Store → Build → IO (Build, BProgress)
stepBuild = stepBuildWith Nothing

-- | 'stepBuild' given the environment that supplies the analysed chunks of the part the build is in ('buildInHand'), for this
-- quantum only: the build it returns keeps none of it.
stepBuildWith ∷ Maybe D.Env → Io → Closing → Store → Build → IO (Build, BProgress)
stepBuildWith grounded io closing store = go stepsPerQuantum
  where
    go n b = do
      (b', p) ← stepOnce grounded io closing store b
      case p of
        BMore | n > 1, buildRegionsDone b' == buildRegionsDone b → go (n - 1) b'
        _ → pure (b', p)

-- | One step: one ranged read, one evaluation, or a transition between them.
stepOnce ∷ Maybe D.Env → Io → Closing → Store → Build → IO (Build, BProgress)
stepOnce grounded io closing store b = case bUnit b of
  Between → case bTodo b of
    [] → pure (b, if buildProbing b then BEdited (bFinished b) (reverse (bEdited b)) else BDone (reverse (bDone b)))
    -- EACH REGION STARTS FROM A FRESH WINDOW ON THE SAME PIN: what one region kept is dropped, so the
    -- window never holds more than one reader may pin whatever the build spans, and every window reads
    -- the one version the build pinned
    region : rest → case readerWindow store (bToken b) of
      Right fresh → case bMode b of
        Probing → region `seq` pure (b {bTodo = rest, bUnit = Marking region (markOnPin (bPin b) (bToken b) fresh (bRefused b) region)}, BMore)
        Copying env → region `seq` pure (b {bTodo = rest, bUnit = OwnRuns env region (ownGatherOf b fresh region)}, BMore)
        -- over a function's ground, first the chunks of the region's first part, if it has any
        Generating (GroundCopy env source _ _)
          | null (concat (take 1 (groundParts source region))) → region `seq` pure (b {bTodo = rest, bUnit = OwnRuns env region (ownGatherOf b fresh region)}, BMore)
          | otherwise → region `seq` pure (b {bTodo = rest, bUnit = Asking env region}, BWaits)
      Left why → pure (b, BFailed (HandleDefect (Text.pack ("a build's own pin was refused: " <> show why))))
  -- the region's one lookup: its answer is a flag, and the lookup and its window are dropped with the unit
  Marking region c → do
    (c', p) ← stepMark io closing store c
    case p of
      CMore → pure (b {bUnit = Marking region c'}, BMore)
      CBlocked wait → pure (b {bUnit = Marking region c'}, BBlocked wait)
      CDone changed → pure (b {bUnit = Between, bEdited = (region, changed) : bEdited b, bFinished = bFinished b + 1}, BMore)
      -- a page that did not arrive keeps pressure waiting; any other failure ends the build, for a region cannot be answered without it
      CFailed (HandleRetryLater busy) → pure (b {bUnit = Marking region (markOnPin (bPin b) (bToken b) (markWindow c') (bRefused b) region)}, BPressed busy)
      CFailed handling → pure (b {bUnit = Between}, BFailed handling)
      CDrained → pure (b {bUnit = Between}, BDrained)
  -- the first part's chunks are in memory: the region's own, if it has one, is taken into the copy, the arena's value shared
  Asking env region → case (bMode b, readerWindow store (bToken b)) of
    (Generating (GroundCopy blank source look copied), Right fresh) → do
      let reads' ground = b {bMode = Generating ground, bUnit = OwnRuns env region (ownGatherOf b fresh region)}
      if statedRegion source region
        then
          atomically (look region) >>= \case
            Just chunk → pure (reads' (GroundCopy blank source look (holdChunk chunk copied)), BMore)
            Nothing → pure (b, BWaits)
        else pure (reads' (GroundCopy blank source look copied), BMore)
    (_, Right _) → pure (b, BFailed (HandleDefect "a build over a recipe asked for a chunk"))
    (_, Left why) → pure (b, BFailed (HandleDefect (Text.pack ("a build's own pin was refused: " <> show why))))
  OwnRuns env region g → do
    (g', p) ← stepGather io closing store g
    case p of
      GMore → pure (b {bUnit = OwnRuns env region g'}, BMore)
      GBlocked wait → pure (b {bUnit = OwnRuns env region g'}, BBlocked wait)
      -- the gather's window passes to the next read; the gather is dropped with its runs
      GDone own → pure (b {bUnit = HaloRuns env region own (haloGather (gatherWindow g') region)}, BMore)
      GFailed handling → failed handling (gatherFetching g) (gatherWindow g') (RegionCopy Nothing Nothing (RegionWork 256 0 0 0 0 0)) region (\w → OwnRuns env region (ownGatherOf b w region))
      GChanges {} → pure (b, BFailed (HandleDefect "a region's own read built an overlay"))
      GDrained → pure (b {bUnit = Between}, BDrained)
  HaloRuns env region own g → do
    (g', p) ← stepGather io closing store g
    case p of
      GMore → pure (b {bUnit = HaloRuns env region own g'}, BMore)
      GBlocked wait → pure (b {bUnit = HaloRuns env region own g'}, BBlocked wait)
      GDone halo →
        let edits = runsByColumn (packedRunList own <> packedRunList halo)
            window = gatherWindow g'
            columns = 256 + length (D.regionHaloColumns region)
            terrain = packedTerrain palette region (packedRunList own)
            evaluating grouping tiles step = b {bUnit = Evaluate env region terrain columns (packedRunCount own + packedRunCount halo) grouping tiles [] step}
         -- the terrain is strict by type ('PackedTerrain'): the state that waits on the knowledge reads keeps the bytes and nothing behind them
         in terrain `seq` case bMode b of
              -- over a function's ground each part plans its own columns, once its chunks are analysed
              Generating (GroundCopy _ source _ _) → case groundParts source region of
                part : rest → pure (evaluating (InParts (Parts edits [] [] [] part rest)) [] (Planning window), if null part then BMore else BWaits)
                [] → pure (b, BFailed (HandleDefect "a region over a function's ground has no part"))
              _ →
                let byRuns = D.planRegionKnowledgeOf env region edits
                    -- a history that holds a closure is planned cell by cell: its classes are not the lattice's
                    rebuilt = either (const False) D.providerRebuilt (readerProviderFor store (bToken b) window)
                    plan = if rebuilt then fromMaybe byRuns (D.planRegionKnowledgeCells region) else byRuns
                 in pure (evaluating (Whole plan) (D.planTiles plan) (Idle window), BMore)
      GFailed handling → failed handling (gatherFetching g) (gatherWindow g') (RegionCopy (terrainBytes (packedTerrain palette region (packedRunList own))) Nothing (RegionWork (256 + length (D.regionHaloColumns region)) (packedRunCount own) 0 0 0 0)) region (\w → HaloRuns env region own (haloGather w region))
      GChanges {} → pure (b, BFailed (HandleDefect "a region's halo read built an overlay"))
      GDrained → pure (b {bUnit = Between}, BDrained)
  -- a part over a function's ground goes on only with its chunks analysed
  Evaluate _ _ _ _ _ (InParts Parts {psPart = _ : _}) _ _ _ | isNothing grounded → pure (b, BWaits)
  Evaluate env region terrain columns runs grouping tiles answers step → case step of
    -- A PART'S BEGINNING: its columns are planned from its chunks, or from none where it reads none
    Planning window → case (grouping, bMode b) of
      (InParts parts, Generating (GroundCopy _ source _ _)) → case planPart source (fromMaybe env grounded) region parts of
        Right (parts', mine) → pure (b {bUnit = Evaluate env region terrain columns runs (InParts parts') mine [] (Idle window)}, BMore)
        Left missing → pure (b, BNeedsChunk missing)
      _ → pure (b, BFailed (HandleDefect "a build over a recipe came to a part"))
    -- THE END OF A PART that is not the region's last: the next one's chunks are another set
    Idle window
      | [] ← tiles
      , InParts parts@Parts {psRest = next : rest} ← grouping →
          pure
            ( b {bUnit = Evaluate env region terrain columns runs (InParts parts {psAnswered = reverse answers : psAnswered parts, psPart = next, psRest = rest}) [] [] (Planning window)}
            , if null next then BMore else BWaits
            )
    Idle window → case tiles of
      [] → case assembled region grouping answers of
        Nothing → pure (b, BFailed (HandleDefect "a region's answers did not match its plan"))
        -- THE REGION'S END: its copy is evaluated in full before it is kept, and the window, the plan and
        -- the answers are dropped with the unit
        Just (plan, rk) → do
          copy ← evaluate (settledCopy (RegionCopy (terrainBytes terrain) (Just (packKnowledge rk)) (workOf columns runs plan)))
          pure (b {bUnit = Between, bDone = (region, copy) : bDone b, bFinished = bFinished b + 1}, BMore)
      tile : _ → pure (b {bUnit = Evaluate env region terrain columns runs grouping tiles answers (Running (evaluation env window tile))}, BMore)
    Running q → do
      (q', p) ← case (grouping, grounded, tiles) of
        (InParts Parts {psPart = _ : _}, Just ground, tile : _) → stepQueryWith io closing store (\provider → D.queryCell ground provider tile) q
        _ → stepQuery io closing store q
      let continue = Evaluate env region terrain columns runs grouping tiles answers
      case p of
        QMore → pure (b {bUnit = continue (Running q')}, BMore)
        QBlocked wait → pure (b {bUnit = continue (Running q')}, BBlocked wait)
        -- the answer is evaluated before it is kept, so it keeps nothing of the chunks it was read from
        QDone known → known `seq` pure (b {bUnit = Evaluate env region terrain columns runs grouping (drop 1 tiles) (known : answers) (Idle (queryWindow q'))}, BMore)
        -- a recipe's arena asks for no chunk, and a part names every chunk its tiles read
        QNeedsChunk missing → case grouping of
          Whole _ → pure (b, BFailed (HandleDefect (Text.pack ("a regional build's query named a chunk: " <> show missing))))
          InParts _ → pure (b, BNeedsChunk missing)
        QFailed handling →
          let restart w = continue (maybe (Idle w) (Running . evaluation env w) (take1 tiles))
              work = maybe (RegionWork columns runs 0 0 0 0) (workOf columns runs) (wholePlan region grouping)
           in failed handling (queryFetching q) (queryWindow q') (RegionCopy (terrainBytes terrain) Nothing work) region restart
        QDrained → pure (b {bUnit = Between}, BDrained)
  where
    palette = siPalette (storeIdentity store)
    -- what a read of these columns can keep: the runs the region's levels and one beyond each end hold
    keep columns = columns * replacementRunsMeetingLevels (34 ∷ Int)
    haloGather window region = let cols = ranged region (D.regionHaloColumns region) in gatherOnPin (bPin b) (bToken b) (bVersion b) window (bRefused b) (keep (length cols)) cols
    ranged region columns = let (lo, hi) = D.regionReadLevels region in [(c, lo, hi) | c ← columns]
    evaluation env window tile = queryOnPin (bPin b) (bToken b) (bVersion b) window (bRefused b) (\provider → D.queryCell env provider tile)
    -- the plan of the whole region: over a function's ground, once every part has planned its columns
    wholePlan region = \case
      Whole plan → Just plan
      InParts parts → D.planOfColumns region (psPlanned parts)
    assembled region grouping answers = do
      plan ← wholePlan region grouping
      ordered ← case (grouping, bMode b) of
        (InParts parts, Generating (GroundCopy _ source _ _)) → answersOfParts source region plan (reverse (reverse answers : psAnswered parts))
        _ → Just (reverse answers)
      (,) plan <$> D.assembleRegionKnowledge plan ordered
    take1 = \case
      t : _ → Just t
      [] → Nothing
    workOf columns runs plan = RegionWork columns runs (D.planClasses plan) (D.planPieces plan) (length (D.planTiles plan)) (D.planPerLevelTiles plan)
    -- A read of the region failed: unavailable parts and the page remembered; pressure keeps the read to
    -- start again from the failed read's window; anything else ends the build. The failed read is dropped
    -- either way, so only the restarted read holds a window.
    failed handling page window copy region restart = case handling of
      HandleRetryLater busy → pure (b {bUnit = restart window}, BPressed busy)
      HandlePause cause _ → unavailable cause
      HandlePausedFor cause → unavailable cause
      HandleDomain _ → unavailable CondIo
      other → pure (b, BFailed other)
      where
        unavailable cause = do
          settled ← evaluate (settledCopy copy)
          pure
            ( b
                { bUnit = Between
                , bDone = (region, settled) : bDone b
                , bFinished = bFinished b + 1
                , bRefused = maybe (bRefused b) (\p → Map.insert p cause (bRefused b)) page
                }
            , BNoted handling
            )

-- | The owner no longer wants the build (its request ended, its arena closed): a read in flight is
-- withdrawn if queued and stopped at its next safe point if running; nothing is released until it has
-- returned. Called masked, then again until 'BDrained'.
cancelBuild ∷ Io → Build → IO (Build, BProgress)
cancelBuild io b = case bUnit b of
  Marking region c → cancelMark io c >>= \(c', p) → case p of
    CBlocked wait → pure (b {bDraining = True, bUnit = Marking region c'}, BBlocked wait)
    CFailed handling → pure (b {bDraining = True, bUnit = Between}, BFailed handling)
    _ → pure (b {bDraining = True, bUnit = Between}, BDrained)
  OwnRuns env region g → onGather (OwnRuns env region) =<< cancelGather io g
  HaloRuns env region own g → onGather (HaloRuns env region own) =<< cancelGather io g
  Evaluate env region terrain columns runs grouping tiles answers (Running q) → cancelQuery io q >>= \(q', p) → case p of
    QDrained → pure (b {bDraining = True, bUnit = Between}, BDrained)
    QBlocked wait → pure (b {bDraining = True, bUnit = Evaluate env region terrain columns runs grouping tiles answers (Running q')}, BBlocked wait)
    QFailed handling → pure (b {bDraining = True, bUnit = Between}, BFailed handling)
    _ → pure (b {bDraining = True, bUnit = Between}, BDrained)
  _ → pure (b {bDraining = True, bUnit = Between}, BDrained)
  where
    onGather unit (g', p) = case p of
      GDrained → pure (b {bDraining = True, bUnit = Between}, BDrained)
      GBlocked wait → pure (b {bDraining = True, bUnit = unit g'}, BBlocked wait)
      GFailed handling → pure (b {bDraining = True, bUnit = Between}, BFailed handling)
      _ → pure (b {bDraining = True, bUnit = Between}, BDrained)

-- | The read of a region's own columns, on the build's pin and from this window.
ownGatherOf ∷ Build → Window → RegionCoord → Gather
ownGatherOf b window region =
  let (lo, hi) = D.regionReadLevels region
      cols = [(c, lo, hi) | c ← D.regionColumns region]
   in gatherOnPin (bPin b) (bToken b) (bVersion b) window (bRefused b) (length cols * replacementRunsMeetingLevels (34 ∷ Int)) cols

-- | The runs of each column, of every kind, for a plan.
runsByColumn ∷ [GatherRun] → Map Column [(Int64, Int64, D.RunValue)]
runsByColumn runs = Map.map reverse (Map.fromListWith (<>) [(c, [(lo, hi, D.RunValue body Nothing)]) | (c, lo, hi, body) ← runs])
