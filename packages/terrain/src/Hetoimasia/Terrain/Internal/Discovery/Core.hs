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
    Env (..)
  , EnvGround (..)
  , Recipe (..)
  , mkEnv
  , mkFunctionEnv
  , mkFunctionEnvWithSkies
  , envLimits
  , envSharedBytes
  , envRecipe
  , recipeM
  , GroundChunk
  , groundChunk
  , groundChunkPockets
  , regionGround
  , Ground
  , noGround
  , withChunk
  , groundRegions

    -- * Failures
  , Integrity (..)
  , Capacity (..)
  , Refusal (..)
  , Unresolved (..)
  , Observed (..)

    -- * Candidates
  , Candidate (..)
  , candidateBase
  , candidateNext
  , candidateWrites
  , candidateTerrain
  , candidateKnowledge
  , candidateFrontierOnly
  , candidateReport
  , candidateEdited
  , Report (..)

    -- * Staging
  , StageOutcome (..)
  , stageRemoval
  , stageRemovalTraced
  , PlaceOutcome (..)
  , stageReplacement
  , stageReplacementTraced
  , replacementSeals
  , validRun
  , workRecordSupported
  , touchingRunsJoin
  , NarrowOutcome (..)
  , stageNarrowing
  , stageNarrowingTraced
  , ChunkOutcome (..)
  , stageChunk
  , stageChunkTraced
  , Halt (..)
  , Step (..)
  , stepDiscovery
  , stepDiscoveryTraced
  , ReadSet (..)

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

    -- * The step monad, for the closure preparation
  , M (..)
  , S (..)
  , Caps (..)
  , Failure (..)
  , Stop (..)
  , Charge (..)
  , emptyS
  , capsOf
  , runM
  , askEnv
  , stopWith
  , corrupt
  , spend
  , getRec
  , nextRecord
  , findBound
  , attempt
  , privateGet
  , rangeLowest
  , rangeUpper
  , privateAbove
  , privatePut
  , noReads
  , readSetOf
  , CellNow (..)
  , floorRun
  , cellNow
  , cellUnder
  , sourceCellOf
  , openingsOf
  , cellOpenings
  , nodeOf
  , namesAt
  , findRoot
  , walkToRoot
  , retainedBody
  , runPiece
  , pieceRun
  , bump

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
  , BoundaryCursor (..)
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
  ) where

import Control.Applicative ((<|>))
import Control.DeepSeq (NFData (..))
import Control.Monad (ap, foldM, guard)
import Control.Monad.ST (ST)
import Data.Bits (clearBit, complement, countTrailingZeros, shiftL, (.&.), (.>>.), (.|.))
import Data.Array.ST (STUArray, newArray, readArray, runSTUArray, writeArray)
import Data.Array.Unboxed (Array, UArray, accumArray, elems, listArray, (!))
import Data.Functor ((<&>))
import Data.Functor.Identity (Identity (..))
import Data.Int (Int64)
import Data.IntMap.Strict (IntMap)
import Data.IntSet (IntSet)
import qualified Data.Set as Set
import Data.List (nub)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe, maybeToList)
import Data.Int (Int8)
import Data.Word (Word64, Word8)
import Control.Monad (forM, forM_, join, unless, when)
import Data.List (sort, sortOn)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), MaterialId, ZRange, cellOccupant, cellShapeKey, mkZRange)
import Hetoimasia.Terrain.Changes (CellReplacement (..), Replacement (..), narrowedCell, observationStaleOver, resolveReplacements, resolveReplacementsOver)
import qualified Hetoimasia.Terrain.Internal.Changes as Retention
import Hetoimasia.Terrain.Internal.Changes (Rewrite (..), retainFinal)
import Hetoimasia.Terrain.Internal.Cell (bottomLevel, exactCorners, maskedCell, topExclusive)
import Hetoimasia.Terrain.Changes (emptyChanges)
import Hetoimasia.Terrain.Internal.Shape (CornerMask, ShapeKey, allShapeKeys, cornerMaskValue, resolveCorner)
import Hetoimasia.Terrain.Coordinate (LocalCoord, RegionCoord (..), TileCoord (..), axisValue, decomposeTile, localX, localY, localZ, translateTile)
import Hetoimasia.Terrain.Internal.Connectivity.Index
  ( Across (..)
  , AcrossKind (..)
  , Axis (..)
  , BoundaryFace (..)
  , CellRange (..)
  , ComponentKey
  , Connectivity (..)
  , Stats (..)
  , VoidLookup (..)
  , componentBoundaryPage
  , componentMemberFrom
  , memberIndex
  , isExterior
  , lookupVoid
  )
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..), axisMaxValue, axisMinValue)
import Hetoimasia.Terrain.Internal.Discovery.Areas
import Hetoimasia.Terrain.Internal.Discovery.Faces (chunkAcross, facePairs, openingFaceBits, settledPockets)
import Hetoimasia.Terrain.Internal.Discovery.Grid
import Hetoimasia.Terrain.Internal.Discovery.Limits
import Hetoimasia.Terrain.Internal.Discovery.Records
import Hetoimasia.Terrain.Internal.Discovery.Volume (solidAdded, voidAdded, voidsOverlap)
import Hetoimasia.Terrain.Internal.Discovery.Work (ClosureProgress (..), Open (..), Phase (..), Piece (..), WorkFetch (..), WorkKey (..), WorkLookup (..), WorkProvider (..), WorkRecord (..), backingProvider, emptyBacking, workBytes, workKeyBytes)
import Hetoimasia.Terrain.Internal.Generated (Chunks, GeneratedSource, HeldSource (..), PackedChunk, chunkRegion, generatedHighest, generatedLowest, generatedMaterialList, generatedSky, groundCellAt, heldRegions, holdChunk, noChunks, packedRuns, readsSky, regionSupported, statesAir, whollyBelow, withColumnSkies)
import Hetoimasia.Terrain.Internal.Pockets (CellClass (..), ChunkPockets, PocketId (..), Pocket (..), cellClass, chunkPocketsOver, pocketList, spaceBelow)
import Hetoimasia.Terrain.Internal.Source (Source, sourceMaterialList)
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Shape (Side (..))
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

-- | The immutable inputs of every operation: the untouched ground and the validated limits.
data Env = Env
  { envGround ∷ !EnvGround
  , envLimitsField ∷ !DiscoveryLimits
  }

-- | Where untouched ground comes from: a recipe with its compiled connectivity, or a function source
-- with the chunks its caller has supplied. The two of a function source carry one brand, so the
-- ground of one source cannot be read as another's.
data EnvGround
  = RecipeGround !Recipe
  | ∀ s. FunctionGround !(GeneratedSource s) !Skies !(Ground s)

-- | Where an environment over a function source takes a column's sky level from: the source's own function, or the levels its
-- caller gave and the supplied chunks that keep them, never the function.
data Skies
  = SourceSkies
  | GivenSkies ![(Column, Integer)]

-- | A recipe: the validated source, the connectivity compiled from that same source, and the ordered
-- members of every class, built once with the environment. The later owner pairs a source with its own
-- compilation; this slice cannot check that, so the pairing is the caller's contract.
data Recipe = Recipe
  { recipeSource ∷ !Source
  , recipeConn ∷ !Connectivity
  , recipeMembers ∷ !(IntMap IntSet)
  }

-- | Pair a source with its compiled connectivity and validated limits.
mkEnv ∷ DiscoveryLimits → Source → Connectivity → Env
mkEnv limits source conn = Env (RecipeGround (Recipe source conn (memberIndex conn))) limits

-- | An environment over a function source and the ground its caller has supplied. Making it calls
-- neither of the source's functions and compiles nothing: its cost does not depend on the world's size.
-- The caller makes a new one whenever it supplies more ground; nothing is kept between operations.
mkFunctionEnv ∷ DiscoveryLimits → GeneratedSource s → Ground s → Env
mkFunctionEnv limits source ground = Env (FunctionGround source SourceSkies ground) limits

-- | 'mkFunctionEnv' that takes no sky level from the source: no operation over it calls the source's sky-level function, or its
-- chunk function. A column's level is the one given for it here, the first where several are, or else the one a supplied chunk
-- keeps for it ('groundChunk'), as one of its own columns or one across its sides; a level a chunk marks as outside the stated
-- levels is answered as such a level is. An operation that reads a tile between the stated levels whose column has neither
-- suspends naming the tile's chunk, as a chunk not supplied suspends it, and once that chunk is supplied the level is there.
-- With the levels and chunks it reads supplied, an operation answers what it answers over 'mkFunctionEnv'. 'queryCell' of a tile
-- reads the levels of the tile's column and of the four beside it and of no other.
mkFunctionEnvWithSkies ∷ DiscoveryLimits → GeneratedSource s → [(Column, Integer)] → Ground s → Env
mkFunctionEnvWithSkies limits source skies ground = Env (FunctionGround (withColumnSkies skies source) (GivenSkies skies) ground) limits

-- | The recipe of a recipe environment.
envRecipe ∷ Env → Maybe Recipe
envRecipe env = case envGround env of
  RecipeGround recipe → Just recipe
  FunctionGround {} → Nothing

-- | The recipe of the environment, for what only a recipe's history holds: a closure, the areas and
-- boundaries it leaves and the readers of a whole compiled component. Refused over a function source.
recipeM ∷ M Recipe
recipeM = askEnv >>= maybe (corrupt RecipeOnly) pure . envRecipe

-- | A packed chunk of a function source with its pockets, computed together once when it is made, so
-- both carry the source's brand and the pockets are always this chunk's.
data GroundChunk s = GroundChunk
  { gcChunk ∷ !(PackedChunk s)
  , gcPockets ∷ !ChunkPockets
  , gcSky ∷ !(Map PocketId Bool)
  -- ^ Whether each pocket touches open sky.
  , gcLevels ∷ !(UArray Int Int64)
  -- ^ The sky levels of the chunk's 256 columns and of the 64 across its sides, by 'levelSlot': a level inside the stated levels,
  -- 'outsideLevels' for one outside them, or 'unsupportedColumn' for a column outside the supported coordinates, which has none.
  -- An unboxed array of 320 words, whatever the function answers: the function's own number is never kept.
  }

type role GroundChunk nominal

-- | A supplied chunk evaluated whole: its packed chunk, its pockets and their sky contact, and the sky levels it keeps. A caller
-- that works a chunk out away from where it is used forces it there, so the work, every call of the sky-level function and any
-- exception of it, happens there.
instance NFData (GroundChunk s) where
  rnf (GroundChunk chunk pockets sky levels) = chunk `seq` rnf pockets `seq` rnf sky `seq` levels `seq` ()

-- | Analyse a packed chunk of a source ("Hetoimasia.Terrain.Pockets".'Hetoimasia.Terrain.Pockets.chunkPockets'), once, for a
-- caller to supply. It asks the sky level of each of the chunk's 256 columns and of each of the 64 across its four sides that is
-- in the supported coordinates, and keeps each in a word, or a mark that it is outside the stated levels; the analysis reads the
-- same levels. It never calls the chunk function. Its value holds every level, so evaluating it to its constructor asks them all.
groundChunk ∷ GeneratedSource s → PackedChunk s → GroundChunk s
groundChunk source chunk = GroundChunk chunk pockets (Map.fromList [(pocketId p, pocketTouchesSky p) | p ← pocketList pockets]) levels
  where
    region = chunkRegion chunk
    levels = keepLevels source region
    -- the pocket analysis reads only the columns the levels hold, so the function is not asked again
    pockets = chunkPocketsOver source (\column → fromMaybe (generatedSky source column) (keptLevel source region levels column)) chunk

-- | What an analysed chunk keeps for a level outside the stated levels: no level inside them, nor in the supported coordinates,
-- is this word.
outsideLevels ∷ Int64
outsideLevels = minBound

-- | What an analysed chunk keeps for a column outside the supported coordinates, whose level it never asks.
unsupportedColumn ∷ Int64
unsupportedColumn = maxBound

-- | The slot of a column in an analysed chunk's levels, given by its x and y relative to the chunk's first column: the chunk's own
-- 256 columns (x and y 0 to 15), then the 16 at each y of -1 and 16, then the 16 at each x of -1 and 16. A column beyond a corner,
-- or further, has none.
levelSlot ∷ Integer → Integer → Maybe Int
levelSlot lx ly
  | inside lx && inside ly = Just (fromInteger (lx * 16 + ly))
  | inside lx && ly == -1 = Just (256 + fromInteger lx)
  | inside lx && ly == 16 = Just (272 + fromInteger lx)
  | inside ly && lx == -1 = Just (288 + fromInteger ly)
  | inside ly && lx == 16 = Just (304 + fromInteger ly)
  | otherwise = Nothing
  where
    inside v = v >= 0 && v <= 15

-- | The column of each slot, relative to the chunk's first column: the inverse of 'levelSlot'.
slotColumn ∷ Int → (Integer, Integer)
slotColumn i
  | i < 256 = (toInteger i `div` 16, toInteger i `mod` 16)
  | i < 272 = (toInteger (i - 256), -1)
  | i < 288 = (toInteger (i - 272), 16)
  | i < 304 = (-1, toInteger (i - 288))
  | otherwise = (16, toInteger (i - 304))

-- | The levels an analysed chunk of this region keeps, asked of the source's function once each.
keepLevels ∷ GeneratedSource s → RegionCoord → UArray Int Int64
keepLevels source (RegionCoord rx ry _) = listArray (0, 319) [keep (slotColumn i) | i ← [0 .. 319]]
  where
    keep (lx, ly)
      | not (supported wx && supported wy) = unsupportedColumn
      | sky >= generatedLowest source && sky <= generatedHighest source = fromInteger sky
      | otherwise = outsideLevels
      where
        wx = toInteger rx * 16 + lx
        wy = toInteger ry * 16 + ly
        sky = generatedSky source (Column (AxisCoord (fromInteger wx)) (AxisCoord (fromInteger wy)))
    supported v = v >= axisMinValue && v <= axisMaxValue

-- | The level an analysed chunk of this region keeps for a column, if it keeps one: its own number inside the stated levels, or
-- for a column it marks as outside them the level just below the lowest, which every reader answers as it answers any level
-- outside them.
keptLevel ∷ GeneratedSource s → RegionCoord → UArray Int Int64 → Column → Maybe Integer
keptLevel source (RegionCoord rx ry _) levels (Column (AxisCoord x) (AxisCoord y)) = do
  slot ← levelSlot (toInteger x - toInteger rx * 16) (toInteger y - toInteger ry * 16)
  case levels ! slot of
    kept
      | kept == unsupportedColumn → Nothing
      | kept == outsideLevels → Just (generatedLowest source - 1)
      | otherwise → Just (toInteger kept)

-- | The level a supplied chunk keeps for a column, from a chunk whose own column it is, or else from one beside it.
suppliedLevel ∷ GeneratedSource s → Ground s → Column → Maybe Integer
suppliedLevel source (Ground _ held) column@(Column (AxisCoord x) (AxisCoord y)) =
  listToMaybe
    [ level
    | (cx, cy) ← [(rx, ry), (rx - 1, ry), (rx + 1, ry), (rx, ry - 1), (rx, ry + 1)]
    , Just (region, gc) ← [anyLevelOf cx cy]
    , Just level ← [keptLevel source region (gcLevels gc) column]
    ]
  where
    rx = x `div` 16
    ry = y `div` 16
    -- a supplied chunk of these region x and y, at any level: each keeps the same levels
    anyLevelOf cx cy = case Map.lookupGE (RegionCoord cx cy minBound) held of
      Just (region, gc) | regionX region == cx && regionY region == cy → Just (region, gc)
      _ → Nothing

-- | The pockets of a supplied chunk.
groundChunkPockets ∷ GroundChunk s → ChunkPockets
groundChunkPockets = gcPockets

-- | The chunks a caller has supplied, by region: the caller's own value, which an operation only reads.
data Ground s = Ground !(Chunks s) !(Map RegionCoord (GroundChunk s))

type role Ground nominal

-- | No chunk supplied.
noGround ∷ Ground s
noGround = Ground noChunks Map.empty

-- | Supply a chunk; one already supplied for its region is replaced.
withChunk ∷ GroundChunk s → Ground s → Ground s
withChunk gc (Ground chunks held) = Ground (holdChunk (gcChunk gc) chunks) (Map.insert (chunkRegion (gcChunk gc)) gc held)

-- | The regions supplied, ascending.
groundRegions ∷ Ground s → [RegionCoord]
groundRegions (Ground chunks _) = heldRegions chunks

-- | What a column's untouched ground is made of over the 32 levels of a region of a function source, for a plan by runs: the levels
-- strictly inside the region where it may change, in no order, and the runs of levels, @[lo, hi)@, that hold a slope. It changes at
-- the ends of its chunk's runs, at the column's sky level and at the lowest and the highest stated level, each where it is inside
-- the region. 'Left' is the column's chunk on the region's level, not supplied; a region with no level between the stated ones
-- needs none. It reads the supplied chunks and the sky levels they keep and calls neither of the source's functions. 'Nothing' over
-- a recipe. The region is one inside the supported coordinates.
regionGround ∷ Env → RegionCoord → Maybe (Column → Either RegionCoord ([Int64], [(Int64, Int64)]))
regionGround env (RegionCoord _ _ rz) = case envGround env of
  RecipeGround _ → Nothing
  FunctionGround source _ (Ground _ held) → Just (groundOf source held)
  where
    base = rz * 32
    groundOf ∷ GeneratedSource s → Map RegionCoord (GroundChunk s) → Column → Either RegionCoord ([Int64], [(Int64, Int64)])
    groundOf source held column@(Column (AxisCoord x) (AxisCoord y))
      | not (readsSky source (toInteger base) (toInteger base + 32)) = Right (inside stated, [])
      | otherwise = case Map.lookup region held of
          Nothing → Left region
          Just gc →
            let runs = packedRuns source (gcChunk gc) (fromIntegral (x `mod` 16) * 16 + fromIntegral (y `mod` 16))
                ends = [base + fromIntegral end | (end, _) ← runs]
                sky = maybeToList (keptLevel source region (gcLevels gc) column)
             in Right (inside (sky <> stated) <> filter (< base + 32) ends, [(lo, hi) | (lo, hi, (_, cell)) ← zip3 (base : ends) ends runs, slope cell])
      where
        region = RegionCoord (x `div` 16) (y `div` 16) rz
        stated = [generatedLowest source, generatedHighest source]
        inside levels = [fromInteger level | level ← levels, level > toInteger base, level < toInteger base + 32]
    slope = \case
      Air → False
      CornerSolid _ mask → cornerMaskValue mask /= 15
      CornerExact {} → True

-- | The materials the environment's source declares.
declaredMaterials ∷ Env → [MaterialId]
declaredMaterials env = case envGround env of
  RecipeGround recipe → sourceMaterialList (recipeSource recipe)
  FunctionGround source _ _ → generatedMaterialList source

-- | A replacement's entries as the environment's ground takes them, or 'Nothing' for a malformed request: a function source
-- takes exact corner contents and a recipe takes none.
resolvedOver ∷ Env → [CellReplacement] → Maybe [CellReplacement]
resolvedOver env = case envGround env of
  RecipeGround recipe → resolveReplacements (recipeSource recipe)
  FunctionGround source _ _ → resolveReplacementsOver (generatedMaterialList source)

-- | Whether the environment reads a function source.
isFunctionEnv ∷ Env → Bool
isFunctionEnv = isNothing . envRecipe

-- | The environment's limits.
envLimits ∷ Env → DiscoveryLimits
envLimits = envLimitsField

-- | The accounted bytes of the shared immutable source metadata the model reads:
-- the compiled connectivity and the ordered member index built from it (32 bytes
-- a node), charged once per arena by the owner and never to a candidate. A function source
-- compiles nothing and shares none.
envSharedBytes ∷ Env → Integer
envSharedBytes env = case envGround env of
  RecipeGround recipe → statResultBytes (cStats (recipeConn recipe)) + 32 * statNodes (cStats (recipeConn recipe))
  FunctionGround {} → 0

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
  | -- | Portals that connect where the compiled source has no component.
    ConnectionWithoutComponent !TileCoord
  | -- | The provider answered with a run that does not satisfy the floor query.
    BadFloor !Column !Int64
  | -- | An obligation whose cell holds no edit, in a history that holds no replacement.
    ObligationNotEdited !TileCoord
  | -- | The provider answered with an area that does not hold the tile asked for, or is no area.
    BadArea !TileCoord
  | -- | A boundary lookup answered on the wrong side of the coordinate asked about.
    BadBound !Int64
  | -- | A name a closure gave that no record holds any more: it answers only against the version
    -- that held it.
    RetiredNode !Node
  | -- | A boundary cursor that names no position of the component asked about.
    BadCursor
  | -- | In a history with a closure, a root counting more members than its class has records.
    OversizedClass !Node
  | -- | A byte or size total that does not match the records.
    BadAccounting
  | -- | A pocket its chunk does not have, or a pocket's name over a recipe.
    UnknownPocket !PocketId
  | -- | What only a recipe's history holds (a closure, its areas and boundaries, a compiled component's members), met over a
    -- function source.
    RecipeOnly
  | -- | A record that leads to a region wholly below the lowest level, where the source states air: no such region has a chunk,
    -- so none is ever asked for or wanted.
    NoChunkBelow !RegionCoord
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
  = MissingRecord !Lookup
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
  = StopMissing !Lookup
  | StopCorrupt !Integrity
  | -- | The resource and the figure the rejected charge would have reached.
    StopCapacity !Capacity !Int
  | -- | A sequence or revision that would wrap.
    StopOverflow
  | -- | A private record of a preparation the provider has not supplied.
    StopWork !WorkLookup
  | -- | A step held to the retained limit once, against what it leaves ('netRetained'), would leave this many bytes.
    StopRetained !Int

-- | A stop with what the attempt had cost when it happened: the records the
-- provider had been asked for and the peak accounted scratch. Both are read from
-- the one charging function ('charge'), so a rejected or suspended attempt shows
-- exactly what it had been charged.
data Failure = Failure !Stop !Int !Int !ReadSet

-- | What the provider ANSWERED an operation, from the records it was asked for: the records and the floor-run answers, exactly as
-- the provider gave them and never a value the operation staged (a staged write lives in the overlay, a different map). A caller
-- that keeps the provider's answers between runs of the same operation (the page-resident store, when it must drop the pages it
-- fetched) can answer a later run from them: the operation reads the same records in the same order and gets the same values.
data ReadSet = ReadSet
  { readRecords ∷ ![(RecordKey, Maybe Record)]
  , readFloors ∷ ![((Column, Int64), Maybe (Int64, Int64, RunValue))]
  , readAreas ∷ ![(TileCoord, Maybe Area)]
  -- ^ The point lookups of areas; none in a history with no closure.
  , readNexts ∷ ![(Maybe RecordKey, Maybe (RecordKey, Record))]
  -- ^ The ordered lookups; only a closure makes them.
  , readBounds ∷ ![((Boundary, Axis, Bool, Int64), Maybe Int64)]
  -- ^ The boundary lookups; only a closure and a rebuilt history's whole-source readers make them.
  , readChunks ∷ ![RegionCoord]
  -- ^ The supplied chunks of a function source it read ground from, ascending; none over a recipe. Ground is the caller's,
  -- not the provider's, and a chunk read is not a record read.
  }
  deriving stock (Eq, Show)

-- | The answers an operation's state has read from the provider, and the chunks it read.
readSetOf ∷ S → ReadSet
readSetOf s = ReadSet (Map.toAscList (sCache s)) (Map.toAscList (sFloor s)) (Map.toAscList (sAreas s)) (Map.toAscList (sNext s)) (Map.toAscList (sBounds s)) (Set.toAscList (sChunks s))

noReads ∷ ReadSet
noReads = ReadSet [] [] [] [] [] []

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
  , sAreas ∷ !(Map TileCoord (Maybe Area))
  , sNext ∷ !(Map (Maybe RecordKey) (Maybe (RecordKey, Record)))
  , sBounds ∷ !(Map (Boundary, Axis, Bool, Int64) (Maybe Int64))
  , sChunks ∷ !(Set.Set RegionCoord)
  -- ^ The supplied chunks read; never charged.
  , sBacking ∷ WorkProvider
  -- ^ The private records a closure preparation reads; empty for every other operation.
  , sWork ∷ !(Map WorkKey (Maybe WorkRecord))
  -- ^ The private records this operation writes.
  , sWorkLive ∷ !(Set.Set WorkKey)
  -- ^ Those it writes and does not delete, to seek among.
  , sWorkCache ∷ !(Map WorkKey (Maybe WorkRecord))
  , sWorkAbove ∷ !(Map WorkKey (Maybe (WorkKey, WorkRecord)))
  , sWorkCost ∷ !Int
  , sReads ∷ !Int
  , sCost ∷ !Int
  -- ^ The accounted cost of the staged writes.
  , sScratch ∷ !Int
  -- ^ The accounted scratch now: reads, staged writes and query output.
  , sPeak ∷ !Int
  -- ^ The peak of 'sScratch'. It only rises, and only inside 'charge'.
  , sOwed ∷ !(Maybe (Maybe Node))
  -- ^ While a step of a function source works under an obligation ('owing'), the first member of the list that obligation
  -- heads, which a class that becomes known puts its ring in front of ('reveal'). 'Nothing' outside such a step.
  , sCaps ∷ !Caps
  }

emptyS ∷ Caps → S
emptyS = S Map.empty Map.empty Map.empty Map.empty Map.empty Map.empty Set.empty (backingProvider emptyBacking) Map.empty Set.empty Map.empty Map.empty 0 0 0 0 0 Nothing

-- | The accounted candidate payload so far: the header and the staged entries.
payloadNow ∷ S → Int
payloadNow s = headerBytes + sCost s + sWorkCost s

-- | The first resource the staged state overflows, if any, and the figure it would reach.
overCap ∷ S → Maybe (Capacity, Int)
overCap s
  | sReads s > capReads caps = Just (CapacityReads, sReads s)
  | written > capWrites caps = Just (CapacityWrites, written)
  | payloadNow s > capDelta caps = Just (CapacityDeltaBytes, payloadNow s)
  | sScratch s > capScratch caps = Just (CapacityScratchBytes, sScratch s)
  -- an operation that checks the retained limit itself leaves it uncapped here
  | capRetained caps /= maxBound && retained > capRetained caps = Just (CapacityRetainedBytes, retained)
  | otherwise = Nothing
  where
    caps = sCaps s
    written = Map.size (sOverlay s) + Map.size (sWork s)
    retained = capBase caps + snd (settleWrites s)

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
  | -- | A write or deletion of a private record of a preparation.
    ChargePrivate !WorkKey !(Maybe WorkRecord)

-- | Apply a charge, or name the resource it would overflow and the figure it would reach. The state is
-- returned unchanged on refusal, and the peak includes only charges made.
charge ∷ Charge → S → Either (Capacity, Int) S
charge what s = case what of
  ChargeRead → settle s {sReads = sReads s + 1, sScratch = sScratch s + maxRecordBytes}
  ChargeOutput n → settle s {sScratch = sScratch s + n}
  ChargePrivate key value →
    -- a deletion costs its key and the entry it takes away
    let size = maybe (entryOverheadBytes + workKeyBytes key) (workBytes key)
        before = maybe 0 size (Map.lookup key (sWork s))
        after = size value
     in settle
          s
            { sWork = Map.insert key value (sWork s)
            , sWorkLive = (maybe Set.delete (const Set.insert) value) key (sWorkLive s)
            , sWorkCost = sWorkCost s - before + after
            , sScratch = sScratch s - before + after
            }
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
      Just over → Left over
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
failure x s = Failure x (sReads s) (sPeak s) (readSetOf s)

corrupt ∷ Integrity → M a
corrupt = stopWith . StopCorrupt

-- | Charge, as a step of the monad.
spend ∷ Charge → M ()
spend what = M $ \_ _ s → case charge what s of
  Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
  Right s' → Right ((), s')

-- | Read a retained record: the staged writes first, then what was already
-- read, then the provider. A distinct read is charged before the provider is
-- asked.
getRec ∷ RecordKey → M (Maybe Record)
getRec key = M $ \env p s → case Map.lookup key (sOverlay s) of
  Just r → Right (r, s)
  Nothing → case Map.lookup key (sCache s) of
    Just r → Right (r, s)
    Nothing → case charge ChargeRead s of
      Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
      Right s1 → case fetchRecord p key of
        Found r
          | suppliedRunRecord env r → Right (Just r, s1 {sCache = Map.insert key (Just r) (sCache s1)})
          | otherwise → Left (failure (StopCorrupt (MalformedRecord key)) s1)
        Absent → Right (Nothing, s1 {sCache = Map.insert key Nothing (sCache s1)})
        Unavailable k → Left (failure (StopMissing k) s1)

-- | The area that holds a tile: one point lookup, charged before the provider is asked.
findArea ∷ TileCoord → M (Maybe Area)
findArea tile = M $ \_ p s → case Map.lookup tile (sAreas s) of
  Just r → Right (r, s)
  Nothing → case charge ChargeRead s of
    Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
    Right s1 → case fetchArea p tile of
      Found area
        | rebuiltName (areaNode area) && areaHolds area tile → Right (Just area, s1 {sAreas = Map.insert tile (Just area) (sAreas s1)})
        | otherwise → Left (failure (StopCorrupt (BadArea tile)) s1)
      Absent → Right (Nothing, s1 {sAreas = Map.insert tile Nothing (sAreas s1)})
      Unavailable k → Left (failure (StopMissing k) s1)

-- | The least boundary at or above a coordinate, or the greatest at or below it: one lookup.
findBound ∷ Boundary → Axis → Bool → Int64 → M (Maybe Int64)
findBound kind axis up v = M $ \_ p s → case Map.lookup query (sBounds s) of
  Just r → Right (r, s)
  Nothing → case charge ChargeRead s of
    Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
    Right s1 → case fetchBound p kind axis up v of
      Found c
        | (if up then c >= v else c <= v) → Right (Just c, s1 {sBounds = Map.insert query (Just c) (sBounds s1)})
        | otherwise → Left (failure (StopCorrupt (BadBound c)) s1)
      Absent → Right (Nothing, s1 {sBounds = Map.insert query Nothing (sBounds s1)})
      Unavailable k → Left (failure (StopMissing k) s1)
  where
    query = (kind, axis, up, v)

-- | Run something that may need a chunk of a function source the caller has not supplied: the chunk, with the state as it was,
-- when it does. The provider reads made before stay counted and the ground read stays traced.
awaitingChunk ∷ M a → M (Either Lookup a)
awaitingChunk (M f) = M $ \env p s → case f env p s of
  Right (a, s') → Right (Right a, s')
  Left (Failure (StopMissing k@(LookupChunk _)) reads' _ rs) → Right (Left k, s {sReads = reads', sChunks = sChunks s <> Set.fromList (readChunks rs)})
  Left other → Left other

-- | Run something that may not fit: 'Nothing', with the state as it was, when a resource stops it.
attempt ∷ M a → M (Maybe a)
attempt (M f) = M $ \env p s → case f env p s of
  Right (a, s') → Right (Just a, s')
  -- the provider was asked for what was read before the stop, so those reads stay counted, and the ground read stays traced
  Left (Failure (StopCapacity _ _) reads' _ rs) → Right (Nothing, s {sReads = reads', sChunks = sChunks s <> Set.fromList (readChunks rs)})
  Left (Failure (StopRetained _) reads' _ rs) → Right (Nothing, s {sReads = reads', sChunks = sChunks s <> Set.fromList (readChunks rs)})
  Left other → Left other

-- | Run a step with the retained limit lifted, then hold the step to it once, against what the candidate leaves: a step that frees
-- as much as it adds fits a limit already full, and one that grows past it is stopped naming the total it would leave
-- ('StopRetained'), which a caller can fund. Every other figure is checked at each charge as before. Only a chunk's steps use it.
netRetained ∷ M a → M a
netRetained step = retainedLifted step <* holdRetained StopRetained

-- | Run something with the retained limit lifted, every other figure checked at each charge, and the limit restored after it,
-- unchecked: the caller holds what follows to it.
retainedLifted ∷ M a → M a
retainedLifted (M f) = M $ \env p s →
  let caps = sCaps s
   in case f env p s {sCaps = caps {capRetained = maxBound}} of
        Left stop → Left stop
        Right (a, s') → Right (a, s' {sCaps = caps})

-- | Hold what the candidate leaves to the retained limit now, stopping with the total when it is over.
holdRetained ∷ (Int → Stop) → M ()
holdRetained stop = M $ \_ _ s →
  let caps = sCaps s
      retained = capBase caps + snd (settleWrites s)
   in if capRetained caps /= maxBound && retained > capRetained caps
        then Left (failure (stop retained) s)
        else Right ((), s)

-- | Whether a record the provider supplied holds a run the environment's ground takes. A recipe takes no run holding exact
-- corner contents, and one is refused as malformed wherever it is read: by key ('getRec'), in order ('nextRecord') or as a
-- floor ('floorRun'). A function source takes them. Any other record is checked where it is used, as before.
suppliedRunRecord ∷ Env → Record → Bool
suppliedRunRecord env r = maybe True (runTaken env . snd) (recordRun r)

-- | Whether the environment's ground takes a run: a function source takes every run, and a recipe an ordinary one. It is the
-- one rule of the 'Provider' window.
runTaken ∷ Env → RunValue → Bool
runTaken env run = isFunctionEnv env || ordinaryRun run

-- | Whether a run holds no exact corner contents.
ordinaryRun ∷ RunValue → Bool
ordinaryRun run = case rvBody run of
  BodyExact cell → not (exactCorners cell)
  _ → True

-- | Whether a private record the work provider supplied holds no exact corner contents: none in the
-- entries or the run being built of a preparation's control record, and no run holding them among its
-- outputs. Private records are a closure's, which is a recipe's alone, so they are refused with no ground to
-- ask. 'Provider' and 'WorkProvider' are the only two windows through which discovery reads records it
-- did not just make: the first applies 'runTaken', the second this ('privateGet', 'privateAbove' and a
-- finished preparation's reads).
workRecordSupported ∷ WorkRecord → Bool
workRecordSupported = \case
  WorkState progress →
    not (any (\entry → exactCorners (replaceObserved entry) || exactCorners (replaceFinal entry)) (progressEntries progress))
      && case progressPhase progress of
        Runs _ (Just (Open _ _ _ (PieceRun run))) → ordinaryRun run
        _ → True
  WorkWrites (Just record) → maybe True (ordinaryRun . snd) (recordRun record)
  _ → True

-- | The record of the least key above a key: one read, ignoring staged writes.
nextRecord ∷ Maybe RecordKey → M (Maybe (RecordKey, Record))
nextRecord after = M $ \env p s → case Map.lookup after (sNext s) of
  Just r → Right (r, s)
  Nothing → case charge ChargeRead s of
    Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
    Right s1 → case fetchNext p after of
      Found (k, r)
        | maybe True (< k) after && suppliedRunRecord env r → Right (Just (k, r), s1 {sNext = Map.insert after (Just (k, r)) (sNext s1)})
        | otherwise → Left (failure (StopCorrupt (MalformedRecord k)) s1)
      Absent → Right (Nothing, s1 {sNext = Map.insert after Nothing (sNext s1)})
      Unavailable k → Left (failure (StopMissing k) s1)

-- | A private record: this operation's writes first, then the provider, one read.
privateGet ∷ WorkKey → M (Maybe WorkRecord)
privateGet key = M $ \_ _ s → case Map.lookup key (sWork s) of
  Just r → Right (r, s)
  Nothing → case Map.lookup key (sWorkCache s) of
    Just r → Right (r, s)
    -- the control record is larger than one terrain record, and is charged at its bound
    Nothing → case charge ChargeRead s >>= (if key == WorkProgress then charge (ChargeOutput (controlRecordBytes - maxRecordBytes)) else Right) of
      Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
      Right s1 → case workRecord (sBacking s1) key of
        WorkFound r
          | workRecordSupported r → Right (Just r, s1 {sWorkCache = Map.insert key (Just r) (sWorkCache s1)})
          | otherwise → Left (failure (StopCorrupt BadAccounting) s1)
        WorkAbsent → Right (Nothing, s1 {sWorkCache = Map.insert key Nothing (sWorkCache s1)})
        WorkUnavailable k → Left (failure (StopWork k) s1)

-- | The private record of the least key above one: of the provider's, the first this operation has
-- not deleted, and of those it writes, the first that is a record.
privateAbove ∷ WorkKey → M (Maybe (WorkKey, WorkRecord))
privateAbove key = do
  provided ← supplied key
  M $ \_ _ s →
    let written = Set.lookupGT key (sWorkLive s) >>= \k → case Map.lookup k (sWork s) of
          Just (Just r) → Just (k, r)
          _ → Nothing
        first (Just one) (Just two) = Just (if fst one <= fst two then one else two)
        first one two = maybe two Just one
     in Right (first written provided, s)
  where
    supplied from = M $ \e p s → case Map.lookup from (sWorkAbove s) of
      Just r → kept r e p s
      Nothing → case charge ChargeRead s of
        Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
        Right s1 →
          let remember r = kept r e p s1 {sWorkAbove = Map.insert from r (sWorkAbove s1)}
           in case workAbove (sBacking s1) from of
                WorkFound found
                  | workRecordSupported (snd found) → remember (Just found)
                  | otherwise → Left (failure (StopCorrupt BadAccounting) s1)
                WorkAbsent → remember Nothing
                WorkUnavailable k → Left (failure (StopWork k) s1)
    -- one this operation deleted is passed over; one it replaced answers through its own write
    kept found e p s = case found of
      Just (k, _) | Map.lookup k (sWork s) == Just Nothing → let M next = supplied k in next e p s
      other → Right (other, s)

-- | Write or delete a private record, refused before it is made when it would overflow.
privatePut ∷ WorkKey → Maybe WorkRecord → M ()
privatePut key value = spend (ChargePrivate key value)

askRebuilt ∷ M Bool
askRebuilt = M (\_ p s → Right (providerRebuilt p, s))

-- | Whether a run can be one over the levels @[lo, hi)@, whatever the ground: a mask is never zero, since zero is air; an
-- exact cell is a solid, never air; a run that names its node covers one level unless it is air; a run that
-- exists only to name its node does name one. A name a closure gave may cover any number of levels. It does not
-- say that a ground takes the run: a recipe takes none holding exact corner contents, and every read of a record
-- over one refuses it.
validRun ∷ Int64 → Int64 → RunValue → Bool
validRun lo hi (RunValue body origin) = case body of
  BodyAir → True
  BodyMask mask → cornerMaskValue mask /= 0 && single
  BodyExact cell → isJust (cellShapeKey cell) && single
  BodySource → isJust origin && hi == lo + 1
  where
    single = maybe True rebuiltName origin || hi == lo + 1

-- | Whether two runs of one column that touch (the first from @l1@, the second from @l2@) are one run that was never joined: two air runs that
-- name one void (or, before any replacement, any two air runs, which every ordinary edit joins), or two runs of one value that name none. A run
-- that names a node covers one level unless it is air, so two such runs are never joined. The flag is whether the header records a replacement.
touchingRunsJoin ∷ Bool → Column → Int64 → RunValue → Int64 → RunValue → Bool
touchingRunsJoin replaced col l1 r1 l2 r2 = case (runPiece col l1 r1, runPiece col l2 r2) of
  (PieceAir a, PieceAir b) → not replaced || a == b
  (PieceRun a, PieceRun b) → a == b && isNothing (rvOrigin a)
  _ → False

-- | The run of a column with the greatest lower end at or below a level: its
-- two ends and what it does to its levels. Floor answers ignore staged writes:
-- no operation stages a run before it has read every run it depends on.
floorRun ∷ Column → Int64 → M (Maybe (Int64, Int64, RunValue))
floorRun col z = M $ \env p s → case Map.lookup (col, z) (sFloor s) of
  Just r → Right (r, s)
  Nothing → case charge ChargeRead s of
    Left (cap, needed) → Left (failure (StopCapacity cap needed) s)
    Right s1 → case fetchFloorRun p col z of
      Found run@(lo, hi, payload)
        | lo <= z && lo < hi && lo >= bottomLevel && hi <= topExclusive && validRun lo hi payload && runTaken env payload →
            Right
              ( Just run
              , s1
                  { sFloor = Map.insert (col, z) (Just run) (sFloor s1)
                  , sCache = Map.insert (KeyRun col lo) (Just (runRecord hi payload)) (sCache s1)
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
-- exactly when the compiled source calls it exterior, and a pocket exactly when it touches open sky
-- (which reads its chunk). The space below the lowest level, where a source states air, is unknown, and known only where the
-- lowest level is the highest and so nothing but air exists; no chunk is read for it. An air run, a narrowed
-- cell's void and a void born by a replacement are unknown (one reaching the top boundary is
-- made known by its own obligation). Open sky is known.
implicitRoot ∷ Node → M Root
implicitRoot node = case node of
  SrcNode key → do
    env ← askEnv
    case envGround env of
      RecipeGround recipe → case isExterior (recipeConn recipe) key of
        Nothing → corrupt (UnknownComponent key)
        Just ext → pure (Root 1 ext)
      FunctionGround {} → corrupt (UnknownComponent key)
  PocketNode pid → do
    env ← askEnv
    case envGround env of
      RecipeGround _ → corrupt (UnknownPocket pid)
      FunctionGround source _ _ | statesAir source && pid == spaceBelow → pure (Root 1 (generatedLowest source == generatedHighest source))
      FunctionGround _ _ ground → do
        gc ← suppliedChunk ground (pocketRegion pid)
        maybe (corrupt (UnknownPocket pid)) (pure . Root 1) (Map.lookup pid (gcSky gc))
  SkyNode → pure (Root 1 True)
  RunNode _ _ → pure (Root 1 False)
  CellNode _ _ → pure (Root 1 False)
  BornNode _ _ → pure (Root 1 False)
  -- a class a closure made always has a record, so one with none has been replaced
  RebuiltNode {} → corrupt (RetiredNode node)

-- | The root of a node's class and the root's value. Reads at most
-- 'findReadsBound' records.
findRoot ∷ Node → M (Node, Root)
findRoot start = (\(node, root, _) → (node, root)) <$> walkToRoot start

-- | 'findRoot' with the number of links walked. The chain is held to what 'retainedFromRecords' requires of it: a class a closure made
-- known ends at a known root, and in a history with a closure a root counts at least two to the power of the links beneath it.
walkToRoot ∷ Node → M (Node, Root, Int)
-- open sky has no record and is asked for none: it is its own known root
walkToRoot SkyNode = pure (SkyNode, Root 1 True, 0)
walkToRoot start = do
  rebuilt ← askRebuilt
  function ← isFunctionEnv <$> askEnv
  go rebuilt function (if rebuilt then maxClosureChain else maxLinkChain) Nothing Nothing start (0 ∷ Int)
  where
    -- @unringed@ is the first record walked that names no next: over a function source no record of a hidden class is one
    go rebuilt function limit named unringed node depth
      | depth > limit = corrupt (ChainTooLong start)
      -- no record names open sky, so no link leads to it
      | node == SkyNode = corrupt (MalformedRecord (KeyLink start))
      | otherwise = do
          r ← getRec (KeyLink node)
          -- the first name met that says its class is known
          let known = case node of RebuiltNode _ _ True | isNothing named → Just node; _ → named
          case r of
            -- only the node asked for may be an implicit root: a child names a stored root, as 'retainedFromRecords' requires
            Nothing | depth == 0 → (\root → (node, root, 0)) <$> implicitRoot node
            Nothing → corrupt (MalformedRecord (KeyLink node))
            Just record → case linkOf record of
              -- only a function source's records name a next or carry an ask
              Just (_, ring) | ring /= noRing && not function → corrupt (MalformedRecord (KeyLink node))
              Just (LinkRoot root, ring)
                | rebuilt && toInteger (rootSize root) < 2 ^ depth → corrupt (ChainTooLong start)
                | Just name ← known, not (rootKnown root) → corrupt (MalformedRecord (KeyLink name))
                -- over a function source every stored record of a hidden class names the next record of its ring
                | function && not (rootKnown root), Just bad ← unringed <|> (node <$ guard (isNothing (ringNext ring))) →
                    corrupt (MalformedRecord (KeyLink bad))
                | otherwise → pure (node, root, depth)
              Just (LinkChild parent, ring) →
                go rebuilt function limit known (unringed <|> (node <$ guard (isNothing (ringNext ring)))) parent (depth + 1)
              Nothing → corrupt (MalformedRecord (KeyLink node))

-- | The result of joining two classes: nothing to do, a join, or (for open sky, which is never
-- joined) the other class made known. Each names the roots of the classes that became known.
data Joined = AlreadyJoined | Joined [Node] | MarkedKnown [Node]

-- | Join the classes of two nodes by size, the smaller beneath the larger and a
-- tie broken by node order, so the result depends on the nodes alone. The new
-- root is known when either was. The nodes of a class that became known are
-- returned. Open sky is joined to nothing: a class that meets it is made known, as one that reaches
-- the upper boundary of the world is, so nothing accumulates in a class of the sky.
unionNodes ∷ Node → Node → M Joined
unionNodes SkyNode SkyNode = pure AlreadyJoined
unionNodes SkyNode other = meetsSky other
unionNodes other SkyNode = meetsSky other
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
      function ← isFunctionEnv <$> askEnv
      (ringW, ringL) ← if function then joinedRings win wr lose lr else pure (noRing, noRing)
      putRec (KeyLink lose) (linkRecord (LinkChild win) ringL)
      putRec (KeyLink win) (linkRecord (LinkRoot (Root size known)) ringW)
      pure (Joined ([lose | known, not (rootKnown lr)] <> [win | known, not (rootKnown wr)]))

-- | The rings the two roots of a join of a function source keep, the winner's first, in the two records the join writes anyway.
-- Two hidden classes exchange their roots' nexts, which splices their rings into one: a root with no record is a ring of
-- itself. A hidden class joined to a known one is revealed ('reveal'). A known root keeps its ring as it is, so a record still
-- owed a visit keeps its asks, its next and its place on its list. No ring is walked.
joinedRings ∷ Node → Root → Node → Root → M (Ring, Ring)
joinedRings win wr lose lr = do
  w ← storedRing win
  l ← storedRing lose
  case (rootKnown wr, rootKnown lr) of
    (False, False) → pure ((ringOr w) {ringNext = Just (nextOf lose l)}, (ringOr l) {ringNext = Just (nextOf win w)})
    (True, False) → (ringOr w,) <$> reveal lose l
    (False, True) → (,ringOr l) <$> reveal win w
    (True, True) → pure (ringOr w, ringOr l)
  where
    ringOr = fromMaybe noRing
    nextOf node ring = fromMaybe node (ring >>= ringNext)

-- | The ring of a node's stored link record, if it has one. Read after the node's root lookup, it costs no read.
storedRing ∷ Node → M (Maybe Ring)
storedRing node =
  getRec (KeyLink node) >>= \case
    Nothing → pure Nothing
    Just record → maybe (corrupt (MalformedRecord (KeyLink node))) (pure . Just . snd) (linkOf record)

-- | Put the ring of a hidden class of a function source that becomes known in front of the list of the obligation this step
-- writes, given its root and the root's stored ring; the ring the root's record keeps. The root then names the list's old first
-- member and the obligation the record that followed the root, so the ring is opened at the root and nothing but the root's
-- record and the obligation's is written. A class with no record owes nothing.
reveal ∷ Node → Maybe Ring → M Ring
reveal _ Nothing = pure noRing
reveal root (Just ring) = do
  -- the root lookup refuses a hidden stored root that names no next
  first ← maybe (corrupt (MalformedRecord (KeyLink root))) pure (ringNext ring)
  owed ← M (\_ _ s → Right (sOwed s, s))
  case owed of
    -- every step that can make a class known works under the obligation it writes ('owing')
    Nothing → corrupt (MalformedRecord (KeyLink root))
    Just old → do
      M (\_ _ s → Right ((), s {sOwed = Just (Just first)}))
      pure ring {ringNext = old}

-- | Run the work of a step of a function source under the obligation it writes, which heads a list from a first member: a class
-- that becomes known in it puts its ring in front of that list ('reveal'). Returns the list's first member once it is done.
owing ∷ Maybe Node → M a → M (a, Maybe Node)
owing first body = do
  M (\_ _ s → Right ((), s {sOwed = Just first}))
  a ← body
  M (\_ _ s → Right ((a, join (sOwed s)), s {sOwed = Nothing}))

meetsSky ∷ Node → M Joined
meetsSky other = markKnown other >>= \case
  [] → pure AlreadyJoined
  newly → pure (MarkedKnown newly)

-- | Make a node's class known (the removal reached the upper boundary).
markKnown ∷ Node → M [Node]
markKnown node = do
  (root, ro) <- findRoot node
  if rootKnown ro
    then pure []
    else do
      function ← isFunctionEnv <$> askEnv
      ring ← if function then storedRing root >>= reveal root else pure noRing
      putRec (KeyLink root) (linkRecord (LinkRoot ro {rootKnown = True}) ring)
      pure [root]

-- ---------------------------------------------------------------------------
-- Cells now

-- | What a tile holds now: the cell as it reads and the run that covers its level. A mask over a
-- level whose source cell is air reads as the source cell, as it does in "Hetoimasia.Terrain.Changes",
-- and is not a covering run.
data CellNow = CellNow
  { nowCell ∷ !Cell
  , nowRun ∷ !(Maybe (Int64, RunValue))
  -- ^ The lower end of the covering run and the run.
  }

-- | The cell a level reads under a run, or from its source cell when no run covers it.
runCell ∷ Cell → Maybe RunValue → Cell
runCell source Nothing = source
runCell source (Just (RunValue body _)) = case body of
  BodyAir → Air
  BodyMask mask → maskedCell mask source
  BodyExact cell → cell
  BodySource → source

-- | What a tile holds now, given its source cell and the run that covers its level, if any.
cellUnderSource ∷ Cell → Maybe (Int64, RunValue) → CellNow
cellUnderSource source cover = CellNow (runCell source (snd <$> cover)) cover'
  where
    cover' = case cover of
      Just (_, RunValue (BodyMask _) _) | isNothing (cellOccupant source) → Nothing
      _ → cover

-- | What a tile holds now, given the run that covers its level, if any. A run of air or of an exact
-- cell fixes the cell whatever the ground under it, so the source cell is read only under any other
-- run or none: over a function source that read can need a chunk.
cellUnder ∷ TileCoord → Maybe (Int64, RunValue) → M CellNow
cellUnder tile cover = case cover of
  Just (_, RunValue BodyAir _) → pure (CellNow Air cover)
  Just (_, RunValue (BodyExact cell) _) → pure (CellNow cell cover)
  _ → (`cellUnderSource` cover) <$> sourceCellOf tile

cellNow ∷ TileCoord → M CellNow
cellNow tile@(TileCoord x y z) = do
  r ← floorRun (Column x y) (axisValue z)
  cellUnder tile $ case r of
    Just (lo, hi, run) | axisValue z < hi → Just (lo, run)
    _ → Nothing

-- | The untouched cell of a tile. Over a recipe it is the source's cell. Over a function source the
-- stated levels and the column's sky level settle it where they can, as the kernel's reads do;
-- otherwise it is read from the supplied chunk, and a chunk not supplied suspends the operation naming
-- it. So does a column whose sky level is outside the stated levels, between them: no chunk of it can be
-- supplied, since packing it fails ('Hetoimasia.Terrain.Generated.packChunk'). So does a column whose level
-- an environment that takes none from the source lacks ('tileSource').
sourceCellOf ∷ TileCoord → M Cell
sourceCellOf tile@(TileCoord x y z) = do
  env ← askEnv
  case envGround env of
    RecipeGround recipe → pure (cellAt (recipeSource recipe) emptyChanges tile)
    FunctionGround base skies ground@(Ground chunks _) → do
      source ← tileSource base skies ground tile
      case groundCellAt (HeldSource source chunks) emptyChanges (Column x y) (axisValue z) of
        Right cell → do
          when (readsChunk source tile) (noteChunk region)
          pure cell
        Left _ → stopWith (StopMissing (LookupChunk region))
  where
    (region, _) = decomposeTile tile

-- | The source as a read of one tile sees it. Over the source's own levels it is the source. Over given levels, a tile between the
-- stated levels has its column's level given or kept by a supplied chunk ('mkFunctionEnvWithSkies'), or the operation suspends
-- naming the tile's chunk: a lacking level is never read as one. A tile below the lowest stated level or at or above the highest
-- asks for none, and its source answers every column outside the stated levels without calling the function.
tileSource ∷ GeneratedSource s → Skies → Ground s → TileCoord → M (GeneratedSource s)
tileSource source skies ground tile@(TileCoord x y z) = case skies of
  SourceSkies → pure source
  GivenSkies given
    | level < generatedLowest source || level >= generatedHighest source → pure source
    | otherwise → case lookup column given <|> suppliedLevel source ground column of
        Just sky → pure (withColumnSkies [(column, sky)] source)
        Nothing → stopWith (StopMissing (LookupChunk (fst (decomposeTile tile))))
  where
    column = Column x y
    level = toInteger (axisValue z)

-- | Whether the untouched cell of a tile is read from its chunk: it lies between the stated levels and
-- below a sky level that is inside them.
readsChunk ∷ GeneratedSource s → TileCoord → Bool
readsChunk source (TileCoord x y z) = level >= lowest && level < highest && skyStated && level < sky
  where
    level = toInteger (axisValue z)
    lowest = generatedLowest source
    highest = generatedHighest source
    sky = generatedSky source (Column x y)
    skyStated = sky >= lowest && sky <= highest

-- | Whether an untouched cell is open sky: at or above the highest stated level, or at or above its
-- column's sky level when that is inside the stated levels. Below the lowest stated level a cell is
-- solid or in the space below ('inSpaceBelow'), and the sky level is not asked for.
openSkyAt ∷ GeneratedSource s → TileCoord → Bool
openSkyAt source (TileCoord x y z) = level >= lowest && (level >= highest || (skyStated && level >= sky))
  where
    level = toInteger (axisValue z)
    lowest = generatedLowest source
    highest = generatedHighest source
    sky = generatedSky source (Column x y)
    skyStated = sky >= lowest && sky <= highest

-- | Whether a tile lies below the lowest level of a source that states air there: its void, however it came to be, is the one
-- space below ('spaceBelow').
inSpaceBelow ∷ GeneratedSource s → TileCoord → Bool
inSpaceBelow source (TileCoord _ _ z) = statesAir source && toInteger (axisValue z) < generatedLowest source

-- | Refuse a region that lies wholly in the space below: it has no chunk, so a record that leads to one is damaged, which replay,
-- having no source, cannot tell. It stands where every such path passes: where a chunk's ground is looked up ('suppliedChunk'),
-- where a want is written ('wantChunk'), where a visit takes up an ask ('visitMember') and where a chunk's record is read for a
-- caller ('queryChunk', 'queryWanted'). A record that only names such a region and leads to no chunk, such as a stored root, is
-- not looked for.
refuseBelow ∷ RegionCoord → M ()
refuseBelow region =
  askEnv >>= \env → case envGround env of
    FunctionGround source _ _ | whollyBelow source region → corrupt (NoChunkBelow region)
    _ → pure ()

-- | A supplied chunk, read: the operation suspends naming it when it was not supplied, and refuses a region that has none
-- ('refuseBelow').
suppliedChunk ∷ Ground s → RegionCoord → M (GroundChunk s)
suppliedChunk (Ground _ held) region = do
  refuseBelow region
  case Map.lookup region held of
    Nothing → stopWith (StopMissing (LookupChunk region))
    Just gc → gc <$ noteChunk region

-- | Remember that a supplied chunk was read; it is not a provider read and is not charged.
noteChunk ∷ RegionCoord → M ()
noteChunk region = M (\_ _ s → Right ((), s {sChunks = Set.insert region (sChunks s)}))

-- | The space of the void of an untouched cell of a function source that holds one: the space below the lowest level, which
-- needs no chunk, open sky, or the pocket its chunk's analysis puts it in.
functionSpace ∷ GeneratedSource s → Skies → Ground s → TileCoord → M Node
functionSpace source skies ground tile
  | inSpaceBelow source tile = pure (PocketNode spaceBelow)
  | otherwise = do
      open ← (`openSkyAt` tile) <$> tileSource source skies ground tile
      if open
        then pure SkyNode
        else do
          gc ← suppliedChunk ground region
          case cellClass (gcPockets gc) (offset localX) (offset localY) (offset localZ) of
            Just (InPocket pid) → pure (PocketNode pid)
            Just OpenSky → pure SkyNode
            _ → corrupt (ConnectionWithoutComponent tile)
  where
    (region, local) = decomposeTile tile
    offset ∷ (LocalCoord → Word8) → Int
    offset f = fromIntegral (f local)

-- | The openings of a cell as the geometry sees it.
cellOpenings ∷ Cell → CellOpenings
cellOpenings = maybe airOpenings keyOpenings . cellShapeKey

openingsOf ∷ CellNow → CellOpenings
openingsOf = cellOpenings . nowCell

-- | Whether a tile holds solid now.
occupiedNow ∷ CellNow → Bool
occupiedNow = isJust . cellShapeKey . nowCell

-- | The node of one void of a tile's current content. A cell held by a run has at most one void,
-- named by the run: an air run's void by the node the run names or its lower end, any other level's by
-- the node the run names or by the level itself, which no edit changes, so it survives every
-- split and coalescing of the storage run that holds the cell. A cell no run covers has the void of
-- the area that holds it, in a rebuilt history, and of its source component otherwise.
nodeOf ∷ TileCoord → CellNow → Int → M (Maybe Node)
nodeOf tile@(TileCoord x y _) now index = case nowRun now of
  Nothing → sourceNodeOf tile index
  Just (lo, RunValue body origin) → case body of
    BodyAir → pure (single (fromMaybe (RunNode col lo) origin))
    BodyMask _ → implied origin
    BodyExact _ → implied origin
    BodySource → case origin of
      Just o | index == 0 && hasVoid → pure (Just o)
      _ → sourceNodeOf tile index
  where
    col = Column x y
    hasVoid = not (null (cellComponents (openingsOf now)))
    single node
      | index == 0 && hasVoid = Just node
      | otherwise = Nothing
    -- the level's void is asked for only when the cell has one and its run names none, so a cell the run settles needs no level
    implied origin
      | index /= 0 || not hasVoid = pure Nothing
      | otherwise = maybe (Just <$> impliedNode tile) (pure . Just) origin

-- | The node a level's void has when its run names none: the level's own ('CellNode'), or, over a function source at a tile of
-- open sky, open sky itself, so a void a replacement leaves in the sky stays open sky with no record naming it. Its cost: such a
-- void is open sky, and known, even once placed solid boxes it in; knowledge is never lost in any case. Below the lowest level of
-- a source that states air there it is the space below, the only pocket this answers.
impliedNode ∷ TileCoord → M Node
impliedNode tile@(TileCoord x y z) = do
  env ← askEnv
  case envGround env of
    FunctionGround source skies ground
      | inSpaceBelow source tile → pure (PocketNode spaceBelow)
      | otherwise → do
          open ← (`openSkyAt` tile) <$> tileSource source skies ground tile
          pure (if open then SkyNode else cell)
    RecipeGround _ → pure cell
  where
    cell = CellNode (Column x y) (axisValue z)

-- | The node of a void an edit opens with no void to keep, given what its level implies ('impliedNode') and the name it would
-- get. Below the lowest level of a source that states air there every void is the one space, so it gets none.
openedNode ∷ Node → Node → Node
openedNode implied name = case implied of
  PocketNode _ → implied
  _ → name

-- | The node a tile's void has when no run covers it. A full block has no void and is never asked
-- for an area. Over a function source the void is open sky, its chunk's pocket or the space below.
sourceNodeOf ∷ TileCoord → Int → M (Maybe Node)
sourceNodeOf tile index = do
  env ← askEnv
  case envGround env of
    RecipeGround recipe → case lookupVoid (recipeConn recipe) tile index of
      InComponent key → do
        rebuilt ← askRebuilt
        area ← if rebuilt then findArea tile else pure Nothing
        pure (Just (maybe (SrcNode key) areaNode area))
      _ → pure Nothing
    FunctionGround source skies ground → do
      cell ← sourceCellOf tile
      if index == 0 && not (null (cellComponents (cellOpenings cell)))
        then Just <$> functionSpace source skies ground tile
        else pure Nothing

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
-- void, is joined when the edit is staged. The cell is read as it is now: after a replacement
-- a restoration or a fill may leave it holding no void, and then the face joins nothing.
inspectEdge ∷ Header → TileCoord → Int → M EdgeResult
inspectEdge hdr tile slot = do
  me ← cellNow tile
  -- before a replacement every cell an obligation names holds an edit
  case nowRun me of
    Nothing | not (hReplaced hdr) → corrupt (ObligationNotEdited tile)
    _ → pure ()
  let ours = openingsOf me
      face = cellFaces !! (slot - 1)
  case neighbourTile face tile of
    Left _
      | face == TopFace → case [portalComponent p | p ← portalsOn TopFace ours, openingArea (portalOpening p) > 0] of
          index : _ → nodeOf tile me index >>= \case
            Nothing → corrupt (ConnectionWithoutComponent tile)
            Just node → do
              newly ← markKnown node
              pure (EdgeResult (if null newly then EdgeAlready else EdgeMarked) newly)
          [] → pure (EdgeResult EdgeNone [])
      | otherwise → pure (EdgeResult EdgeNone [])
    Right nb → do
      env ← askEnv
      -- over a function source a face this cell does not open connects nothing, and its neighbour's ground is not asked for
      if isFunctionEnv env && null [() | p ← portalsOn face ours, openingArea (portalOpening p) > 0]
        then pure (EdgeResult EdgeNone [])
        else inspectAcross tile me ours nb

-- | The connections across one face of an edited cell to the neighbour beyond it.
inspectAcross ∷ TileCoord → CellNow → CellOpenings → TileCoord → M EdgeResult
inspectAcross tile me ours nb = do
      now ← cellNow nb
      let connections = connectCells tile ours nb (openingsOf now)
          pairs = nub [(componentRefIndex (connectionFrom c), componentRefIndex (connectionTo c)) | c ← connections]
      nodes ← fmap catMaybes (forM pairs (\(i, j) → (\a b → (,) <$> a <*> b) <$> nodeOf tile me i <*> nodeOf nb now j))
      if length nodes /= length pairs
        then corrupt (ConnectionWithoutComponent nb)
        else do
          results ← mapM (uncurry unionNodes) nodes
          let flips = concat ([ns | Joined ns ← results] <> [ns | MarkedKnown ns ← results])
              joined = not (null [() | Joined _ ← results])
              marked = not (null [() | MarkedKnown _ ← results])
          pure $
            if null nodes
              then EdgeResult EdgeNone []
              else
                if joined
                  then EdgeResult EdgeJoined flips
                  else if marked then EdgeResult EdgeMarked flips else EdgeResult EdgeAlready []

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
  , cEdited ∷ ![TileCoord]
  -- ^ The tiles whose cells an explicit edit changes, in tile order: none for discovery.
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

-- | The tiles whose cells the candidate changes, when it is an explicit edit (a removal, a narrowing, a placement or a
-- replacement), in tile order: at most three, and none for discovery. An entry of a replacement whose final cell equals the cell
-- it replaces is no change.
candidateEdited ∷ Candidate → [TileCoord]
candidateEdited = cEdited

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
  -- an obligation is read before it is deleted: an edit's costs 40, a chunk's what its record did
  KeyTodo _ → maybe 40 recordBytes (join (Map.lookup k (sCache s)))
  KeyRun _ _ → maybe 8 recordBytes (join (Map.lookup k (sCache s)))
  KeyArea _ → 80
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
  | -- | A replacement of this many cells.
    WorkReplacement !Int

-- | The figure a resource needs for one minimal step (a removal, a narrowing or
-- one update) and the figure available, for a typed refusal. A removal's figures
-- are those of a history without narrowed cells; one that holds them needs at
-- most the narrowing's. A replacement of one cell is held to a pair's figures.
capacityFigures ∷ Work → DiscoveryLimits → Caps → Capacity → (Int, Int)
capacityFigures work limits caps cap = case cap of
  CapacityReads → (figure worstEditReads worstNarrowReads worstEdgeReads placeReadsOf, capReads caps)
  CapacityWrites → (figure worstEditWrites worstNarrowWrites worstEdgeWrites placeWritesOf, capWrites caps)
  CapacityDeltaBytes → (figure (worstEditBytes + headerBytes) minimumDeltaBytes (headerBytes + worstEdgeBytes) placeDeltaBytesOf, capDelta caps)
  CapacityScratchBytes → (figure worstEditScratch worstNarrowScratch worstEdgeScratch placeScratchOf, capScratch caps)
  CapacityRetainedBytes → (minimumRetainedBytes, capRetained caps)
  CapacityObligations → (1, limitPendingObligations limits)
  where
    figure removal narrowing edge place = case work of
      WorkRemoval → removal
      WorkNarrowing → narrowing
      WorkEdge → edge
      WorkReplacement cells → place (max 2 cells)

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
    EditSuspended !Lookup
  deriving stock (Eq, Show)

-- | The result of staging a narrowing.
data NarrowOutcome
  = -- | The cell the model resolves from its own records and the target are not a
    -- narrowing: the cell is air, a corner solid
    -- with mask 0, or the target equals its corners or sets one it does not have.
    -- Nothing was staged: no record, obligation or revision, and not a
    -- suspension.
    NarrowRefused
  | -- | The complete paired delta, as for a removal.
    NarrowStaged !Candidate
  | -- | A required record has not been supplied. Nothing was staged.
    NarrowSuspended !Lookup
  deriving stock (Eq, Show)

-- | The shared result of staging an edit.
data EditOutcome = EditNothing | EditStaged !Candidate | EditWaits !Lookup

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
    removal cell = ReplaceAir <$ cellShapeKey cell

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
    narrowing cell = do
      _ ← narrowedCell cell target
      pure (maybe ReplaceAir (const (ReplaceMask target)) (resolveCorner target))

-- | The piece a stored run makes, from its lower end.
runPiece ∷ Column → Int64 → RunValue → Piece
runPiece col lo run = case run of
  RunValue BodyAir origin → PieceAir (fromMaybe (RunNode col lo) origin)
  _ → PieceRun run

-- | The run a piece makes stored from a lower end: an air run names its node only when its key does not
-- imply it, so equal runs have one form.
pieceRun ∷ Column → Int64 → Piece → RunValue
pieceRun col lo (PieceAir node) = RunValue BodyAir (if node == RunNode col lo then Nothing else Just node)
pieceRun _ _ (PieceRun run) = run

-- | The node of an air run.
airNode ∷ Column → Int64 → RunValue → Node
airNode col lo run = case runPiece col lo run of
  PieceAir node → node
  PieceRun _ → RunNode col lo

-- | Merge neighbouring pieces that touch, in ascending order. Air merges with air, whatever node each
-- names: the caller joins their classes. Any other run merges with an equal one that names no node,
-- since each of its levels has its own void. With an anchor, the level an ordinary edit made, air merges only across it;
-- with @sameNode@ it merges only with air of the same node.
coalescePieces ∷ Maybe (Int64, Int64) → Bool → [(Int64, Int64, Piece)] → [(Int64, Int64, Piece)]
coalescePieces anchor sameNode = go
  where
    go ((a, b, p) : (c, d, q) : rest)
      | b == c && mergeable (a, b) p (c, d) q = go ((a, d, p) : rest)
    go (piece : rest) = piece : go rest
    go [] = []
    -- an ordinary edit joins the air it touches and nothing else, so air merges with air only across the level the
    -- edit made; once a replacement has been made (and for a replacement, which stages no join) it merges only with
    -- air of the same node, so a void that survives keeps the run that names it
    mergeable x (PieceAir m) y (PieceAir n) =
      maybe True (\level → meets level x || meets level y) anchor && (not sameNode || m == n)
    mergeable _ (PieceRun r) _ (PieceRun t) = r == t && isNothing (rvOrigin r)
    mergeable _ _ _ _ = False
    meets (lo, hi) (a, b) = a < hi && lo < b

-- | The body a retention rule keeps, or 'Nothing' when the level reads its source cell.
retainedBody ∷ Rewrite → Maybe RunBody
retainedBody (Set (Retention.Tagged ReplaceAir)) = Just BodyAir
retainedBody (Set (Retention.Tagged (ReplaceMask mask))) = Just (BodyMask mask)
retainedBody (Set (Retention.Exact cell)) = Just (BodyExact cell)
retainedBody _ = Nothing

-- | The content revision a candidate that changes terrain makes, which names the voids it opens.
nextContent ∷ Header → M Revision
nextContent hdr = case bump (authContent (hAuthority hdr)) of
  Right r → pure r
  Left _ → stopWith StopOverflow

-- | The one edit worker. @decide@ is given the cell the tile holds now and
-- returns what the level becomes, or 'Nothing' when the edit changes nothing.
-- The level's run is rewritten from the runs it meets, so a split, a coalescing
-- and a join of the runs on either side are one computation; an air run that
-- loses its key is joined to the run that takes its place, the new cell's void is
-- joined to the void the cell held, and the frontier gains the obligation to
-- inspect the cell's faces.
--
-- A void this edit opens with no void to join is named @fresh@: the name its key implies in a history
-- that no replacement has touched, and its birth ('BornNode') afterwards; below the lowest level of a source that states air
-- there it is the space below and gets no name ('openedNode'). A level that an exact run
-- holds follows the retention rule of "Hetoimasia.Terrain.Changes", so it may return to its source
-- cell: the run then ends, or stays only to name the void the level opens.
stageEdit ∷ Work → (Cell → Maybe Replacement) → Env → Header → Provider → Allowance → TileCoord → (Either Refusal EditOutcome, ReadSet)
stageEdit work decide env hdr prov0 allow tile@(TileCoord ax ay az) =
  case runM editM env prov (emptyS caps) of
    Left (Failure (StopCapacity cap _) _ _ rs) → (Left (uncurry (CapacityBlocked cap) (editFigures cap)), rs)
    Left (Failure (StopMissing k) _ _ rs) → (Right (EditWaits k), rs)
    Left (Failure (StopCorrupt i) _ _ rs) → (Left (Corrupt i), rs)
    Left (Failure StopOverflow _ _ rs) → (Left AuthorityOverflow, rs)
    Left (Failure (StopWork _) _ _ rs) → (Left (Corrupt BadAccounting), rs)
    Left (Failure (StopRetained _) _ _ rs) → (Left (uncurry (CapacityBlocked CapacityRetainedBytes) (editFigures CapacityRetainedBytes)), rs)
    Right (Nothing, s) → (Right EditNothing, readSetOf s)
    Right (Just (flips, joins), s) → (finish s flips joins, readSetOf s)
  where
    limits = envLimitsField env
    prov = prov0 {providerRebuilt = hRebuilt hdr}
    caps = capsOf limits allow hdr
    -- The frontier needs one more obligation than it holds.
    editFigures CapacityObligations = (fromIntegral (pendingObligations hdr) + 1, limitPendingObligations limits)
    editFigures cap = capacityFigures work limits caps cap
    col = Column ax ay
    z = axisValue az
    tailSeq = hTail hdr
    editM ∷ M (Maybe ([Node], Int))
    editM = do
      here ← floorRun col z
      let cover = case here of
            Just run@(_, hi, _) | hi > z → Just run
            _ → Nothing
      held ← cellUnder tile ((\(lo, _, run) → (lo, run)) <$> cover)
      let effective = nowCell held
      case decide effective of
        Nothing → pure Nothing
        Just payload → do
          -- A real change: the frontier must have room and the sequence must
          -- not wrap, before anything is read or staged for it.
          if pendingObligations hdr >= fromIntegral (limitPendingObligations limits)
            then stopWith (StopCapacity CapacityObligations 0)
            else pure ()
          if tailSeq == maxBound then stopWith StopOverflow else pure ()
          born ← if hReplaced hdr then (\rev → Just (BornNode rev tile)) <$> nextContent hdr else pure Nothing
          above ← if z + 1 < topExclusive then floorRun col (z + 1) else pure Nothing
          oldNode ← nodeOf tile held 0
          implied ← impliedNode tile
          -- an exact cell's level returns to its source cell when the edit makes that cell, so it reads the source
          exactSource ← case cover of
            Just (_, _, RunValue (BodyExact _) _) → Just <$> sourceCellOf tile
            _ → pure Nothing
          -- The run that ends at the level: the floor answer when the level is
          -- free, and one more lookup below a cell that starts its run.
          below ← case cover of
            Nothing → pure here
            Just (lo, _, _) | lo == z && z > bottomLevel → floorRun col (z - 1)
            _ → pure Nothing
          let belowRun = [run | Just run@(_, hi, _) ← [below], hi == z]
              aboveRun = [run | Just run@(lo, _, _) ← [above], lo == z + 1]
              airBelow = [airNode col lo run | (lo, _, run@(RunValue BodyAir _)) ← belowRun]
              -- once a replacement has been made a surviving void keeps its node and a void with none to keep is born now,
              -- whatever air lies beside it; before, the run takes the name its key implies and joins the void the cell held
              airTarget
                | hReplaced hdr = fromMaybe (fromMaybe (RunNode col z) born) oldNode
                | otherwise = case airBelow of
                    n : _ → n
                    [] → RunNode col z
              olds = belowRun <> maybe [] pure cover <> aboveRun
              final = case payload of
                ReplaceAir → Air
                ReplaceMask mask → maskedCell mask effective
              body = case exactSource of
                Just source → retainedBody (retainFinal source final)
                Nothing → Just (case payload of ReplaceAir → BodyAir; ReplaceMask mask → BodyMask mask)
              hasVoid = not (null (cellComponents (cellOpenings final)))
              airAbove = [airNode col lo run | (lo, _, run@(RunValue BodyAir _)) ← aboveRun]
              -- a run names its void only when its key does not imply it, so no run names open sky ('impliedNode')
              named node = if node == implied then Nothing else Just node
              fresh = openedNode implied (fromMaybe implied born)
          -- the level's own source void is looked up only where the answer decides the run: a level
          -- that reads its source cell and keeps the void it held
          sourceNode ← if isNothing body && hasVoid && isJust oldNode then sourceNodeOf tile 0 else pure Nothing
          let -- The node of the new cell's void, the stretch the new level makes (none when the level
              -- reads its source cell) and the voids joined to it, in the order they are joined.
              (target, here', joined) = case body of
                Just BodyAir →
                  let node = airTarget
                      -- after a closure a void with none to keep may lie where one was cut apart:
                      -- it is a class of its own until discovery reaches it through its faces
                      beside = if hRebuilt hdr && isNothing oldNode then [] else airBelow <> airAbove
                      -- air left in open sky is the sky: the level reads its source cell, which is that air
                      piece = if node == SkyNode then Nothing else Just (PieceAir node)
                   in (Just node, piece, [n | n ← beside <> maybe [] pure oldNode, n /= node])
                Just other
                  | hasVoid →
                      let keeps = isJust cover || hReplaced hdr
                          node = case oldNode of
                            Just x | keeps → x
                            _ → fresh
                          absorbed = case oldNode of
                            Just x | not keeps → [x]
                            _ → []
                       in (Just node, Just (PieceRun (RunValue other (named node))), absorbed)
                  | otherwise → (Nothing, Just (PieceRun (RunValue other Nothing)), [])
                Nothing
                  | not hasVoid → (Nothing, Nothing, [])
                  -- the void the cell held survives under its node: the level reads its source cell, so it holds a run
                  -- to name that node unless the source component is the node
                  | Just x ← oldNode →
                      if Just x == sourceNode
                        then (sourceNode, Nothing, [])
                        else (Just x, Just (PieceRun (RunValue BodySource (Just x))), [])
                  -- a cell taken out of the space below is that space again, and its level reads its source cell
                  | otherwise → (Just fresh, PieceRun (RunValue BodySource (Just fresh)) <$ named fresh, [])
              pieces =
                sortOn
                  (\(lo, _, _) → lo)
                  ( [(lo, min hi z, runPiece col lo q) | (lo, hi, q) ← olds, lo < z]
                      <> [(z, z + 1, p) | Just p ← [here']]
                      <> [(max lo (z + 1), hi, runPiece col lo q) | (lo, hi, q) ← olds, hi > z + 1]
                  )
              news = [(lo, hi, pieceRun col lo piece) | (lo, hi, piece) ← coalescePieces (Just (z, z + 1)) (hReplaced hdr) pieces]
              newLos = [lo | (lo, _, _) ← news]
          forM_ olds $ \(lo, _, _) → unless (lo `elem` newLos) (delRec (KeyRun col lo))
          forM_ news $ \run@(lo, hi, q) → unless (run `elem` olds) (putRec (KeyRun col lo) (runRecord hi q))
          putRec (KeyTodo tailSeq) (RecTodo (Todo tile 1))
          -- The voids the new run absorbed, then the void the cell held, join the new cell's void
          -- from the start: a cell that was known stays known.
          -- over a function source a class these joins make known is owed a visit by this edit's obligation
          (joins', owed) ← owing Nothing $ case target of
            Nothing → pure []
            Just node → mapM (\other → joinFlips <$> unionNodes node other) joined
          forM_ owed (putRec (KeyTodo tailSeq) . RecOwed (OwnEdit (Todo tile 1)))
          let flips = concatMap fst joins'
              joins = sum (map snd joins')
          -- The cell is now empty space of its class. When that class is known
          -- the cell is new known space (and exposes new walls): a knowledge
          -- change even when no class flips, whether the cell extended a known
          -- run, bridged runs already in one known class, joined a known old void
          -- or widened a known narrowed cell's void.
          gained ← case target of
            Nothing → pure []
            Just node → do
              (root, ro) ← findRoot node
              pure [root | rootKnown ro, root `notElem` flips]
          pure (Just (flips <> gained, joins))
    joinFlips AlreadyJoined = ([], 0)
    joinFlips (Joined ns) = (ns, 1)
    joinFlips (MarkedKnown ns) = (ns, 0)
    finish s flips joins = do
      authority ← nextAuthority (hAuthority hdr) True flips
      let (writes, grown) = settleWrites s
          next =
            hdr
              { hAuthority = authority
              , hTail = tailSeq + 1
              , hBytes = hBytes hdr + grown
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
      pure (EditStaged (Candidate (hAuthority hdr) next writes True (gainsKnowledge flips) report [tile]))

-- ---------------------------------------------------------------------------
-- Replacing observed cells

-- | The result of staging a replacement of observed cells.
data PlaceOutcome
  = -- | The request is malformed. Decided from the request and the source's declared materials alone.
    PlaceInvalid
  | -- | Some observed cell differs from the cell the records resolve there. No cell changes.
    PlaceStale
  | -- | Every final cell equals the cell resolved there: no candidate, obligation or revision.
    PlaceUnchanged
  | -- | The request adds solid and the local detour test cannot show that every space it touches
    -- stays connected. Nothing was staged.
    MaySeal
  | -- | The complete delta: the runs, the obligations and the header, which apply together.
    PlaceStaged !Candidate
  | -- | A required record has not been supplied. Nothing was staged.
    PlaceSuspended !Lookup
  deriving stock (Eq, Show)

-- | Stage the replacement of observed cells by exact final cells, in one candidate: one to three over a function source
-- ('Hetoimasia.Terrain.Changes.maxReplacedCells'), one or two over a recipe.
--
-- All entries are resolved against the one base, in tile order, whatever order the request names
-- them. The outcome order is fixed: a malformed request is refused from the request alone, an observed
-- cell that differs from the resolved cell is stale, a request whose final cells all equal the resolved
-- ones is unchanged, and only a matched request that changes a cell and adds solid is put to the
-- detour test ('MaySeal'), which a function source never is. A cell the provider has not supplied suspends the request; it is never read
-- as air or solid. A resource too small is the typed 'CapacityBlocked'.
--
-- A surviving void keeps its node, a newly opened void with no old void to keep starts unknown under a
-- fresh node named by the new content revision and its cell, a full solid has no void, and the
-- knowledge revision advances once when positive volume is newly known. The candidate writes at most
-- three runs and one obligation for each changed point and joins nothing.
stageReplacement ∷ Env → Header → Provider → Allowance → [CellReplacement] → Either Refusal PlaceOutcome
stageReplacement env hdr prov allow entries = fst (stageReplacementTraced env hdr prov allow entries)

-- | 'stageReplacement' and the records the provider answered it, whatever the outcome.
stageReplacementTraced ∷ Env → Header → Provider → Allowance → [CellReplacement] → (Either Refusal PlaceOutcome, ReadSet)
stageReplacementTraced env hdr prov0 allow entries = case resolvedOver env entries of
  Nothing → (Right PlaceInvalid, noReads)
  Just resolved → case runM (placeM env hdr (sortOn replaceTile resolved)) env prov (emptyS caps {capRetained = maxBound}) of
    Left (Failure (StopCapacity cap _) _ _ rs) → (Left (uncurry (CapacityBlocked cap) (figures cap)), placeFacts rs)
    Left (Failure (StopMissing k) _ _ rs) → (Right (PlaceSuspended k), placeFacts rs)
    Left (Failure (StopCorrupt i) _ _ rs) → (Left (Corrupt i), placeFacts rs)
    Left (Failure StopOverflow _ _ rs) → (Left AuthorityOverflow, placeFacts rs)
    Left (Failure (StopWork _) _ _ rs) → (Left (Corrupt BadAccounting), placeFacts rs)
    Left (Failure (StopRetained _) _ _ rs) → (Left (uncurry (CapacityBlocked CapacityRetainedBytes) (figures CapacityRetainedBytes)), placeFacts rs)
    Right (Left (Decided outcome), s) → (Right outcome, placeReadSet s)
    Right (Left (NeedsObligations n), s) → (Left (CapacityBlocked CapacityObligations (fromIntegral (pendingObligations hdr) + n) (limitPendingObligations limits)), placeReadSet s)
    Right (Right placed, s) → (finishPlace caps hdr s placed, placeReadSet s)
  where
    limits = envLimitsField env
    prov = prov0 {providerRebuilt = hRebuilt hdr}
    caps = capsOf limits allow hdr
    -- asked only of a request that resolved, so of at most three entries
    figures cap = capacityFigures (WorkReplacement (length entries)) limits caps cap

-- | What a replacement read from the provider, as facts to replay it from: the floor answers and the
-- records it reached through the forest. The run record a floor answer names is derived from that answer
-- and is not a fact of its own, so it is not listed twice.
placeReadSet ∷ S → ReadSet
placeReadSet = placeFacts . readSetOf

-- | The facts of a replacement's trace, whether it finished or stopped: each run record a floor answer names is
-- derived from that answer, so only the answer is a fact.
placeFacts ∷ ReadSet → ReadSet
placeFacts rs = rs {readRecords = [kv | kv@(k, _) ← readRecords rs, not (isRunKey k)]}
  where
    isRunKey (KeyRun _ _) = True
    isRunKey _ = False

-- | Why a request stops before it stages anything.
data Early
  = Decided !PlaceOutcome
  | -- | The frontier has room for fewer obligations than the request makes: how many it makes.
    NeedsObligations !Int

-- | What a staged replacement changed: the nodes of the classes it made known, the obligations it
-- allocated and the number of points it changed.
data Placed = Placed
  { placedKnown ∷ [Node]
  , placedTodos ∷ !Int
  , placedPoints ∷ !Int
  , placedTiles ∷ ![TileCoord]
  -- ^ The tiles of the entries that change their cell, in tile order.
  }

-- | The candidate of a staged replacement. The retained bytes are checked here, against the whole joint delta and not
-- after each write: a request may insert one run and delete another that together leave the total as it was, and the
-- bytes it needs are the base and the net growth.
finishPlace ∷ Caps → Header → S → Placed → Either Refusal PlaceOutcome
finishPlace caps hdr s placed
  | capBase caps + snd (settleWrites s) > capRetained caps = Left (CapacityBlocked CapacityRetainedBytes (capBase caps + snd (settleWrites s)) (capRetained caps))
  | otherwise = do
  authority ← nextAuthority (hAuthority hdr) True (placedKnown placed)
  let (writes, grown) = settleWrites s
      next =
        hdr
          { hAuthority = authority
          , hTail = hTail hdr + fromIntegral (placedTodos placed)
          , hBytes = hBytes hdr + grown
          , hReplaced = True
          }
      report =
        Report
          { reportUpdates = placedPoints placed
          , reportJoins = 0
          , reportRetired = 0
          , reportReads = sReads s
          , reportAttemptedReads = sReads s
          , reportWrites = Map.size (sOverlay s)
          , reportDeltaBytes = payloadNow s
          , reportScratchBytes = sPeak s
          , reportNewlyKnown = placedKnown placed
          , reportPendingAfter = pendingObligations next
          }
  pure (PlaceStaged (Candidate (hAuthority hdr) next writes True (gainsKnowledge (placedKnown placed)) report (placedTiles placed)))

-- | One entry that changes its cell, with what the tile holds now.
data Change = Change
  { chEntry ∷ !CellReplacement
  , chNow ∷ !CellNow
  }

placeM ∷ Env → Header → [CellReplacement] → M (Either Early Placed)
placeM env hdr entries = do
  nows ← mapM (cellNow . replaceTile) entries
  let declared = declaredMaterials env
      pairs = zip entries nows
      changes = [Change e now | (e, now) ← pairs, replaceFinal e /= nowCell now]
  if any (\(e, now) → observationStaleOver declared e (nowCell now)) pairs
    then pure (Left (Decided PlaceStale))
    else
      if null changes
        then pure (Left (Decided PlaceUnchanged))
        else do
          -- over a function source a replacement never rebuilds, so nothing is put to the detour test: a void that
          -- survives keeps its space, whatever the new solid cuts
          certified ←
            if not (isFunctionEnv env) && any (\c → solidAdded (cellShapeKey (nowCell (chNow c))) (cellShapeKey (replaceFinal (chEntry c)))) changes
              then certify (map replaceTile entries) changes
              else pure True
          let needed = length [() | c ← changes, cellShapeKey (nowCell (chNow c)) /= cellShapeKey (replaceFinal (chEntry c))]
          if not certified
            then pure (Left (Decided MaySeal))
            else
              if pendingObligations hdr + fromIntegral needed > fromIntegral (limitPendingObligations (envLimitsField env))
                then pure (Left (NeedsObligations needed))
                else Right <$> stagePlacement env hdr changes

-- ---------------------------------------------------------------------------
-- The local detour test

-- | The shape keys of the catalog and a cell's tag among them: air is 0.
shapeTable ∷ Array Int (Maybe ShapeKey)
shapeTable = listArray (0, length allShapeKeys) (Nothing : map Just allShapeKeys)

-- | The openings of each tag, shared by every request.
openingsTable ∷ Array Int CellOpenings
openingsTable = fmap (maybe airOpenings keyOpenings) shapeTable

shapeTag ∷ Cell → Word8
shapeTag cell = case [i | (i, key) ← zip [0 ..] (elems shapeTable), key == cellShapeKey cell] of
  i : _ → i
  [] → 0

-- | The rows of a window, a recipe's alone: the cells of at most two boxes of 3 x 3 x 3 around the entries, 27 rows to a box. A row holds
-- no tile: the tile of a row is its box's centre and the offset its number gives, a row that falls outside the world or
-- inside an earlier box is not valid, and rows are found by arithmetic on the offsets, with no index and no list. What a
-- row keeps is a validity bit and the shape tag of the cell before and of the cell after (a byte each), and, while it is
-- flooded, a one-byte component label and stack slot. That is what 'certificateScratchBytes' charges: 64 bytes a row, and
-- 512 for the marks of the components and the boxes.
data Rows = Rows
  { rowCentres ∷ ![TileCoord]
  , rowCount ∷ !Int
  , rowValid ∷ !(UArray Int Bool)
  , rowOld ∷ !(UArray Int Word8)
  , rowFinal ∷ !(UArray Int Word8)
  }

-- | The offset of a row in its box.
rowOffset ∷ Int → (Int64, Int64, Int64)
rowOffset r = let k = r `mod` 27 in (fromIntegral (k `mod` 3) - 1, fromIntegral ((k `div` 3) `mod` 3) - 1, fromIntegral (k `div` 9) - 1)

-- | The tile of a row, if the box has a cell there.
rowTile ∷ [TileCoord] → Int → Maybe TileCoord
rowTile centres r = case drop (r `div` 27) centres of
  c : _ → let (dx, dy, dz) = rowOffset r in either (const Nothing) Just (translateTile dx dy dz c)
  [] → Nothing

-- | The row of a tile in the first box that holds it.
rowOf ∷ [TileCoord] → TileCoord → Maybe Int
rowOf centres (TileCoord x y z) = case [27 * b + 9 * fromIntegral (dz + 1) + 3 * fromIntegral (dy + 1) + fromIntegral (dx + 1) | (b, TileCoord cx cy cz) ← zip [0 ..] centres, let dx = axisValue x - axisValue cx, let dy = axisValue y - axisValue cy, let dz = axisValue z - axisValue cz, abs dx <= 1, abs dy <= 1, abs dz <= 1] of
  r : _ → Just r
  [] → Nothing

-- | The rows of a window of these boxes that are cells of the world and not already in an earlier box, built in place: one mutable
-- unboxed array, written once and frozen once.
validRows ∷ [TileCoord] → UArray Int Bool
validRows centres = runSTUArray $ do
  let n = 27 * length centres
  valid ← newArray (0, max 0 (n - 1)) False
  forM_ [0 .. n - 1] $ \r → case rowTile centres r of
    Just t | rowOf centres t == Just r → writeArray valid r True
    _ → pure ()
  pure valid

-- | The shape tags of the rows read so far, six bits to a row and ten rows to a word. The cells are read in 'M', which holds no
-- mutable array, so each is reduced to a tag in these strict words as it is read, and nothing else is kept of it.
data Tags = Tags !Word64 !Word64 !Word64 !Word64 !Word64 !Word64

noTags ∷ Tags
noTags = Tags 0 0 0 0 0 0

-- | Put the tag of a row, which holds none yet.
putTag ∷ Int → Word8 → Tags → Tags
putTag r t (Tags a b c d e f) = case r `div` 10 of
  0 → Tags (set a) b c d e f
  1 → Tags a (set b) c d e f
  2 → Tags a b (set c) d e f
  3 → Tags a b c (set d) e f
  4 → Tags a b c d (set e) f
  _ → Tags a b c d e (set f)
  where
    set w = w .|. (fromIntegral t `shiftL` (6 * (r `mod` 10)))

getTag ∷ Tags → Int → Word8
getTag (Tags a b c d e f) r = fromIntegral ((word .>>. (6 * (r `mod` 10))) .&. 63)
  where
    word = case r `div` 10 of
      0 → a
      1 → b
      2 → c
      3 → d
      4 → e
      _ → f

-- | Flood the voids of one side of the window: the component of every row (-1 for a row with no void) and which
-- components reach the sky. A cell of the catalog has at most one void, so a row is one vertex, and two are joined
-- across a face exactly when their portals overlap over positive area ('connectCells'). A void reaches the sky when
-- its cell is the top level of the world and open above; separate openings never join through the sky. The stack holds
-- a row once, since a row is labelled when it is pushed.
flood ∷ Rows → UArray Int Word8 → (UArray Int Int8, UArray Int Bool)
flood rows tags = (labels, sky)
  where
    n = rowCount rows
    centres = rowCentres rows
    openingsAt i = openingsTable ! fromIntegral (tags ! i)
    hasVoid i = rowValid rows ! i && not (null (cellComponents (openingsAt i)))
    joined i j = case (rowTile centres i, rowTile centres j) of
      (Just ti, Just tj) → not (null (connectCells ti (openingsAt i) tj (openingsAt j)))
      _ → False
    around i = case rowTile centres i of
      Nothing → []
      Just t → [j | face ← cellFaces, Right m ← [neighbourTile face t], Just j ← [rowOf centres m], hasVoid j]
    labels = runSTUArray $ do
      marks ← newArray (0, max 0 (n - 1)) (-1) ∷ ST s (STUArray s Int Int8)
      stack ← newArray (0, max 0 (n - 1)) 0 ∷ ST s (STUArray s Int Word8)
      let visit next i
            | i >= n = pure ()
            | otherwise = do
                m ← readArray marks i
                if not (hasVoid i) || m /= -1
                  then visit next (i + 1)
                  else do
                    writeArray marks i next
                    writeArray stack 0 (fromIntegral i)
                    drain next 1
                    visit (next + 1) (i + 1)
          drain _ (0 ∷ Int) = pure ()
          drain next top = do
            i ← fromIntegral <$> readArray stack (top - 1)
            top' ← foldM (push next i) (top - 1) (around i)
            drain next top'
          push next i top j = do
            m ← readArray marks j
            -- a row already labelled is not looked at again, so each pair of portals is compared at most once from its first side
            if m /= -1 || not (joined i j)
              then pure top
              else do
                writeArray marks j next
                writeArray stack top (fromIntegral j)
                pure (top + 1)
      visit 0 0
      pure marks
    sky =
      accumArray
        (\_ b → b)
        False
        (0, max 0 (n - 1))
        [ (fromIntegral (labels ! i), True)
        | i ← [0 .. n - 1]
        , labels ! i >= 0
        , Just t ← [rowTile centres i]
        , Left _ ← [neighbourTile TopFace t]
        , p ← portalsOn TopFace (openingsAt i)
        , openingArea (portalOpening p) > 0
        ]

-- | The detour test over the window of a request: each old connected void that keeps positive volume in
-- the final terrain must keep all of it in one final connected void, which reaches the sky when the old one did.
-- The window is that of every entry of the request, a matched unchanged one included; only the changed
-- cells are overridden.
--
-- /Layout is the bound./ A row is a validity bit and a shape tag of the cell before and of the cell after; the tags
-- are accumulated in six strict words while the cells are read, and each set of rows is one mutable unboxed array,
-- written in place and frozen once, so no immutable update, list or lazy accumulator of the window is ever retained.
certify ∷ [TileCoord] → [Change] → M Bool
certify entryTiles changes = do
  spend (ChargeOutput certificateScratchBytes)
  certifyCells (fmap nowCell . cellNow) entryTiles [(replaceTile (chEntry c), nowCell (chNow c), replaceFinal (chEntry c)) | c ← changes]

-- | Whether the replacement of these resolved entries would answer 'MaySeal' over the cells as the function
-- gives them: some changed cell adds solid and the detour test fails. It is the test 'stageReplacement' applies,
-- for a caller that holds the cells of the window itself and decides before it plans anything. The function is
-- asked for the entry tiles and the cells of their 3 x 3 x 3 windows. The entries are a recipe's, so at most two: the window has room
-- for no more. It does not judge the observations: a
-- caller compares them first.
replacementSeals ∷ (TileCoord → Cell) → [CellReplacement] → Bool
replacementSeals cellOf entries =
  any (\(_, old, final) → solidAdded (cellShapeKey old) (cellShapeKey final)) changes
    && not (runIdentity (certifyCells (pure . cellOf) (map replaceTile entries) changes))
  where
    changes =
      [ (replaceTile e, old, replaceFinal e)
      | e ← entries
      , let old = cellOf (replaceTile e)
      , replaceFinal e /= old
      ]

-- | The test itself over any source of cells, given each changed cell's tile, old cell and final cell.
certifyCells ∷ Monad m ⇒ (TileCoord → m Cell) → [TileCoord] → [(TileCoord, Cell, Cell)] → m Bool
certifyCells cellOf entryTiles changes = do
  let centres = Set.toAscList (Set.fromList entryTiles)
      n = 27 * length centres
      valid = validRows centres
      byTile = [(tile, (old, final)) | (tile, old, final) ← changes]
      readRow tags r = case rowTile centres r of
        Just t | valid ! r → do
          cell ← maybe (cellOf t) (pure . fst) (lookup t byTile)
          pure $! putTag r (shapeTag cell) tags
        _ → pure tags
  packed ← foldM readRow noTags [0 .. n - 1]
  let oldTags = runSTUArray $ do
        tags ← newArray (0, max 0 (n - 1)) 0
        forM_ [0 .. n - 1] $ \r → writeArray tags r (getTag packed r)
        pure tags
      finalTags = runSTUArray $ do
        tags ← newArray (0, max 0 (n - 1)) 0
        forM_ [0 .. n - 1] $ \r → writeArray tags r (oldTags ! r)
        forM_ byTile $ \(t, (_, final)) → forM_ (rowOf centres t) $ \r → writeArray tags r (shapeTag final)
        pure tags
      rows = Rows {rowCentres = centres, rowCount = n, rowValid = valid, rowOld = oldTags, rowFinal = finalTags}
      (before, skyBefore) = flood rows oldTags
      (after, skyAfter) = flood rows finalTags
      -- the final void that shares positive volume with an old void, by the old void's component: -1 for none, -2 for two. Two voids
      -- of one cell always share volume ('voidsOverlap'), so a cell that has one before and after carries it over
      kept =
        accumArray
          (\held f → if held == -1 || held == f then f else -2)
          (-1)
          (0, max 0 (n - 1))
          [ (fromIntegral (before ! i), after ! i)
          | i ← [0 .. n - 1]
          , before ! i >= 0
          , after ! i >= 0
          ] ∷ UArray Int Int8
      sound o = let f = kept ! o in f /= -2 && (f == -1 || not (skyBefore ! o) || skyAfter ! fromIntegral f)
  pure (all sound [0 .. n - 1])

-- ---------------------------------------------------------------------------
-- Staging the exchange

-- | The level a change gives one tile, with the node its void keeps.
data Level = Level
  { lvTile ∷ !TileCoord
  , lvPiece ∷ !(Maybe Piece)
  -- ^ The stretch the level makes, or 'Nothing' when it reads its source cell.
  , lvGains ∷ !(Maybe Node)
  -- ^ The void whose class gains positive known volume if it is known: the one kept, or below the lowest level of a source that
  -- states air there the space below, kept or not.
  }

stagePlacement ∷ Env → Header → [Change] → M Placed
stagePlacement env hdr changes = do
  let points = length changes
      obligations = [c | c ← changes, cellShapeKey (nowCell (chNow c)) /= cellShapeKey (replaceFinal (chEntry c))]
      count = length obligations
      tailSeq = hTail hdr
  if tailSeq > maxBound - fromIntegral count then stopWith StopOverflow else pure ()
  born ← nextContent hdr
  levels ← mapM (levelOf env born) changes
  let columns = Map.fromListWith (<>) [(Column x y, [l]) | l ← levels, let TileCoord x y _ = lvTile l]
  mapM_ (uncurry editColumn) (Map.toAscList columns)
  mapM_ (\(i, c) → putRec (KeyTodo (tailSeq + i)) (RecTodo (Todo (replaceTile (chEntry c)) 1))) (zip [0 ..] obligations)
  gains ← fmap concat . forM (mapMaybe lvGains levels) $ \node → do
    (root, ro) ← findRoot node
    pure [root | rootKnown ro]
  pure Placed {placedKnown = nub gains, placedTodos = count, placedPoints = points, placedTiles = sort (map (replaceTile . chEntry) changes)}

-- | What a change gives its level. The final cell's void keeps the node of the old void when they share
-- positive volume, and is otherwise born now, or below the lowest level of a source that states air there the space below. The
-- retention rule of "Hetoimasia.Terrain.Changes" decides the body; a level that equals its source cell holds a run only to name
-- a void that the source does not already imply.
levelOf ∷ Env → Revision → Change → M Level
levelOf _ born (Change e now) = do
  oldNode ← nodeOf tile now 0
  source ← sourceCellOf tile
  implied ← impliedNode tile
  let kept = case oldNode of
        Just held | voidsOverlap (cellShapeKey old) (cellShapeKey final) → Just held
        _ → Nothing
      opened = openedNode implied (BornNode born tile)
      node = if hasVoid then Just (fromMaybe opened kept) else Nothing
      -- a void born now adds to no known class; one kept can, and so can one opened in the space below, whose name is implied
      gain = [n | Just n ← [node], isJust kept || n == implied, voidAdded (cellShapeKey old) (cellShapeKey final)]
      -- a void kept from open sky, or of the space below, is named by its run's key alone ('impliedNode')
      perLevel body = case node of
        Just n | n /= implied → Just (PieceRun (RunValue body (Just n)))
        _ → Just (PieceRun (RunValue body Nothing))
  -- the level's own source void is looked up only where the answer decides the run
  piece ← case retainedBody (retainFinal source final) of
    Just BodyAir → pure (if node == Just SkyNode then Nothing else PieceAir <$> node)
    Just body → pure (perLevel body)
    Nothing
      | isNothing node → pure Nothing
      | otherwise → do
          sourceNode ← sourceNodeOf tile 0
          pure (if node == sourceNode then Nothing else Just (PieceRun (RunValue BodySource node)))
  pure (Level tile piece (listToMaybe gain))
  where
    tile = replaceTile e
    old = nowCell now
    final = replaceFinal e
    hasVoid = not (null (cellComponents (cellOpenings final)))

-- | Rewrite the runs of one column for the levels a replacement changes, in one diff: the old runs that
-- meet the levels and their neighbours are split at the levels, each new level takes its stretch, and the
-- result is coalesced where the body and the void agree, so that two changes cannot undo each other's run.
-- Reads at most the three floor lookups around each level.
editColumn ∷ Column → [Level] → M ()
editColumn col levels = do
  let zs = sort [axisValue z | l ← levels, let TileCoord _ _ z = lvTile l]
      zlo = minimum zs
      zhi = maximum zs
      wanted = Set.toList (Set.fromList [z' | z ← zs, z' ← [z - 1, z, z + 1], z' >= bottomLevel, z' < topExclusive])
  floors ← mapM (floorRun col) wanted
  let olds = nub [run | Just run@(lo, hi, _) ← floors, lo <= zhi + 1, hi >= zlo]
      cut (lo, hi, run) = [(a, b, runPiece col lo run) | (a, b) ← segments lo hi]
      -- the old run less the levels the replacement changes
      segments lo hi = go lo [z | z ← zs, z >= lo, z < hi]
        where
          go from [] = [(from, hi) | from < hi]
          go from (z : rest) = [(from, z) | from < z] <> go (z + 1) rest
      fresh = [(axisValue z, axisValue z + 1, p) | l ← levels, Just p ← [lvPiece l], let TileCoord _ _ z = lvTile l]
      pieces = sortOn (\(lo, _, _) → lo) (concatMap cut olds <> fresh)
      news = [(lo, hi, pieceRun col lo piece) | (lo, hi, piece) ← coalescePieces Nothing True pieces]
      newLos = [lo | (lo, _, _) ← news]
  forM_ olds $ \(lo, _, _) → unless (lo `elem` newLos) (delRec (KeyRun col lo))
  forM_ news $ \run@(lo, hi, q) → unless (run `elem` olds) (putRec (KeyRun col lo) (runRecord hi q))

-- ---------------------------------------------------------------------------
-- Processing a chunk

-- | The result of processing a chunk of a function source.
data ChunkOutcome
  = -- | Nothing to record: the chunk is recorded as processed already, or none of its pockets has an opening on a face and it
    -- was not wanted. No candidate, obligation or revision.
    ChunkUnchanged
  | -- | The chunk recorded as processed and its want removed, with the obligation that compares its faces and settles its
    -- pockets when it has either to do. Terrain and knowledge are unchanged.
    ChunkStaged !Candidate
  | -- | The chunk's ground, or a record, has not been supplied. Nothing was staged.
    ChunkSuspended !Lookup
  | -- | The environment reads a recipe, which has no chunks to process. Nothing was staged.
    ChunkOverRecipe
  deriving stock (Eq, Show)

-- | Whether a chunk's untouched ground can meet the space below: the source states air there and the chunk holds the lowest level,
-- itself below the highest (otherwise the space is known from the start). Such a chunk meets it through open sky at the lowest
-- level ('skyMeetsBelow') or through a pocket that opens on the bottom, and its chunk below is never looked up or asked for.
holdsLowest ∷ GeneratedSource s → RegionCoord → Bool
holdsLowest source (RegionCoord _ _ rz) = statesAir source && base <= lowest && lowest < base + 32 && lowest < generatedHighest source
  where
    base = toInteger rz * 32
    lowest = generatedLowest source

-- | Whether open sky of one of a chunk's own columns lies on the space below ('holdsLowest'): its sky level is the lowest level.
skyMeetsBelow ∷ GeneratedSource s → GroundChunk s → Bool
skyMeetsBelow source gc = holdsLowest source (chunkRegion (gcChunk gc)) && or [toInteger (gcLevels gc ! slot) == generatedLowest source | slot ← [0 .. 255]]

-- | The faces a chunk's processed record holds: those its pockets open on, and the bottom where its open sky meets the space below.
-- The bottom bit of a chunk that holds the lowest level is therefore set exactly when it meets that space.
chunkFaces ∷ GeneratedSource s → GroundChunk s → Word8
chunkFaces source gc = openingFaceBits (gcPockets gc) .|. (if skyMeetsBelow source gc then faceBit BottomFace else 0)

-- | The updates that settle a chunk's top and bottom, worked out from its ground alone, so the same each time: each pocket that
-- opens on a face settled asks for the chunk across it. A chunk that holds the lowest level settles its bottom against the space
-- below instead, after its top: open sky that meets the space makes it known, and then each pocket that opens on the bottom is
-- compared with the space, as two pockets are across a face. There is at most one such pocket for each column, and none in a
-- column whose open sky meets the space, so these updates are at most 256 and no position passes its bound
-- ('chunkTodoPlausible').
settlements ∷ GeneratedSource s → GroundChunk s → Word8 → [M EdgeResult]
settlements source gc faces
  | holdsLowest source region = asking (faces .&. complement settleBottom) <> (if faces .&. settleBottom /= 0 then below else [])
  | otherwise = asking faces
  where
    region = chunkRegion (gcChunk gc)
    asking bits = [settlePocket region pid settled | (pid, settled) ← settledPockets bits (gcPockets gc)]
    below =
      [markSpace | skyMeetsBelow source gc]
        <> [comparePockets (pid, spaceBelow) | (pid, _) ← settledPockets settleBottom (gcPockets gc)]
    markSpace = (\newly → EdgeResult (if null newly then EdgeAlready else EdgeMarked) newly) <$> markKnown (PocketNode spaceBelow)

-- | Process one chunk of a function source, staged like an edit. The chunk is recorded as processed when one of its pockets
-- has an opening on a face, when its open sky meets the space below the lowest level, or when it was wanted; its want is then
-- removed. A face it shares with a chunk recorded as processed before, which has an opening on that face too, is to be
-- compared, and its pockets that open onto the chunk above or below, where that chunk is not recorded as processed, are to be
-- settled, as is whatever meets the space below: when there is either, the candidate holds an obligation naming the chunk,
-- which 'stepDiscovery' works. Only the chunk's own ground and its neighbours' records are read; the neighbours' ground is read
-- by the obligation. A chunk recorded as processed already, or one with no opening that was not wanted, is 'ChunkUnchanged'.
stageChunk ∷ Env → Header → Provider → Allowance → RegionCoord → Either Refusal ChunkOutcome
stageChunk env hdr prov allow region = fst (stageChunkTraced env hdr prov allow region)

-- | 'stageChunk' and the records the provider answered it, with the chunks it read.
stageChunkTraced ∷ Env → Header → Provider → Allowance → RegionCoord → (Either Refusal ChunkOutcome, ReadSet)
stageChunkTraced env hdr prov0 allow region
  | not (isFunctionEnv env) = (Right ChunkOverRecipe, noReads)
  | otherwise = case runM (netRetained chunkM) env prov (emptyS caps) of
      Left (Failure (StopCapacity cap _) _ _ rs) → (Left (uncurry (CapacityBlocked cap) (figures cap)), rs)
      Left (Failure (StopRetained needed) _ _ rs) → (Left (CapacityBlocked CapacityRetainedBytes needed (capRetained caps)), rs)
      Left (Failure (StopMissing k) _ _ rs) → (Right (ChunkSuspended k), rs)
      Left (Failure (StopCorrupt i) _ _ rs) → (Left (Corrupt i), rs)
      Left (Failure StopOverflow _ _ rs) → (Left AuthorityOverflow, rs)
      Left (Failure (StopWork _) _ _ rs) → (Left (Corrupt BadAccounting), rs)
      Right (Nothing, s) → (Right ChunkUnchanged, readSetOf s)
      Right (Just queued, s) → (finish s queued, readSetOf s)
  where
    limits = envLimitsField env
    prov = prov0 {providerRebuilt = hRebuilt hdr}
    caps = capsOf limits allow hdr
    -- staging a chunk is held to an edit's figures
    figures CapacityObligations = (fromIntegral (pendingObligations hdr) + 1, limitPendingObligations limits)
    figures cap = capacityFigures WorkRemoval limits caps cap
    tailSeq = hTail hdr
    settleBit TopFace = settleTop
    settleBit BottomFace = settleBottom
    settleBit _ = 0
    chunkM ∷ M (Maybe Bool)
    chunkM =
      askEnv >>= \e → case envGround e of
        RecipeGround _ → corrupt RecipeOnly
        FunctionGround source _ ground → do
          gc ← suppliedChunk ground region
          let opens = chunkFaces source gc
          getRec (KeyProcessed region) >>= \case
            Just (RecProcessed _) → pure Nothing
            Just _ → corrupt (MalformedRecord (KeyProcessed region))
            Nothing → do
              wanted ← getRec (KeyWanted region) >>= \case
                Nothing → pure False
                Just RecWanted → pure True
                Just _ → corrupt (MalformedRecord (KeyWanted region))
              if opens == 0 && not wanted
                then pure Nothing
                else do
                  -- each face it opens on: compared when the chunk across was processed with an opening on it, settled when that
                  -- chunk is above or below and was not processed; the bottom that meets the space below is always settled
                  work ← forM [face | face ← cellFaces, opens .&. faceBit face /= 0] $ \face → case chunkAcross face region of
                    _ | face == BottomFace && holdsLowest source region → pure settleBottom
                    Nothing → pure 0
                    Just across →
                      getRec (KeyProcessed across) >>= \case
                        Just (RecProcessed theirs) → pure (if theirs .&. faceBit (oppositeFace face) /= 0 then faceBit face else 0)
                        Nothing → pure (settleBit face)
                        Just _ → corrupt (MalformedRecord (KeyProcessed across))
                  let faces = foldr (.|.) 0 work
                  when wanted (delRec (KeyWanted region))
                  queued ←
                    if faces == 0
                      then pure False
                      else do
                        when (pendingObligations hdr >= fromIntegral (limitPendingObligations limits)) (stopWith (StopCapacity CapacityObligations 0))
                        when (tailSeq == maxBound) (stopWith StopOverflow)
                        putRec (KeyTodo tailSeq) (RecChunkTodo (ChunkTodo region faces (compareBits faces) 0))
                        pure True
                  putRec (KeyProcessed region) (RecProcessed opens)
                  pure (Just queued)
    finish s queued = do
      authority ← nextAuthority (hAuthority hdr) False []
      let (writes, grown) = settleWrites s
          next =
            hdr
              { hAuthority = authority
              , hTail = if queued then tailSeq + 1 else tailSeq
              , hBytes = hBytes hdr + grown
              }
          report =
            Report
              { reportUpdates = 0
              , reportJoins = 0
              , reportRetired = 0
              , reportReads = sReads s
              , reportAttemptedReads = sReads s
              , reportWrites = Map.size (sOverlay s)
              , reportDeltaBytes = payloadNow s
              , reportScratchBytes = sPeak s
              , reportNewlyKnown = []
              , reportPendingAfter = pendingObligations next
              }
      -- a chunk of a function source is discovery, not an explicit edit: it changes no cell's mark
      pure (ChunkStaged (Candidate (hAuthority hdr) next writes False False report []))

-- | One structural update of a chunk's obligation: the next connecting pair of pockets across the face it compares (or that
-- face alone, when no pair connects across it), or else the next of its 'settlements'. The obligation then moves on, or is
-- retired when nothing is left. The pairs and the pockets are worked out from the two chunks' ground each time; the record
-- keeps only the position. The update is held to the retained limit once, against what it leaves ('netRetained').
inspectChunk ∷ Header → Word64 → ChunkTodo → M (Header, Bool, EdgeResult)
inspectChunk hdr seqNo todo@(ChunkTodo region faces left at) = netRetained $ do
  unless (chunkTodoPlausible todo) (corrupt (MalformedRecord (KeyTodo seqNo)))
  askEnv >>= \e → case envGround e of
    RecipeGround _ → corrupt RecipeOnly
    FunctionGround source _ ground → do
      mine ← suppliedChunk ground region
      let settlingFrom i = drop i (settlements source mine faces)
          index = fromIntegral at ∷ Int
          malformed ∷ M a
          malformed = corrupt (MalformedRecord (KeyTodo seqNo))
      (update, left', at') ←
        if left /= 0
          then do
            let bit = countTrailingZeros left
                face = cellFaces !! bit
            across ← maybe malformed pure (chunkAcross face region)
            theirs ← suppliedChunk ground across
            case drop index (facePairs face (gcPockets mine) (gcPockets theirs)) of
              pair : rest
                | null rest → pure (comparePockets pair, clearBit left bit, 0)
                | otherwise → pure (comparePockets pair, left, at + 1)
              -- no pair connects: the face is retired by an update of its own
              [] | index == 0 → pure (pure (EdgeResult EdgeNone []), clearBit left bit, 0)
              _ → malformed
          else case settlingFrom index of
            update : _ → pure (update, 0, at + 1)
            [] | index == 0 → pure (pure (EdgeResult EdgeNone []), 0, at + 1)
            _ → malformed
      let finished = left' == 0 && null (settlingFrom (fromIntegral at'))
      (result, owed) ← owing Nothing update
      settleObligation hdr seqNo (if finished then OwnDone else OwnChunk todo {chunkTodoLeft = left', chunkTodoAt = at'}) owed result

-- | Write an obligation after one of its updates: its own work as it now stands and the first member of the list it heads. One
-- whose own work is finished and that heads no list is retired, and the head passes it; one whose own work is finished stays
-- while its list holds a member.
settleObligation ∷ Header → Word64 → Own → Maybe Node → EdgeResult → M (Header, Bool, EdgeResult)
settleObligation hdr seqNo own first result = case obligationRecord own first of
  Nothing → do
    delRec (KeyTodo seqNo)
    pure (hdr {hHead = seqNo + 1}, True, result)
  Just record → do
    putRec (KeyTodo seqNo) record
    pure (hdr, False, result)

-- | Compare two pockets that connect across a chunk face, against the state now. Known space is never joined: when both are
-- known nothing is written, and when one is the other's class is made known. Two hidden classes are joined.
comparePockets ∷ (PocketId, PocketId) → M EdgeResult
comparePockets (p, q) = do
  (rp, op) ← findRoot (PocketNode p)
  (rq, oq) ← findRoot (PocketNode q)
  if rp == rq
    then pure (EdgeResult EdgeAlready [])
    else case (rootKnown op, rootKnown oq) of
      (True, True) → pure (EdgeResult EdgeAlready [])
      (True, False) → EdgeResult EdgeMarked <$> markKnown (PocketNode q)
      (False, True) → EdgeResult EdgeMarked <$> markKnown (PocketNode p)
      (False, False) →
        unionNodes (PocketNode p) (PocketNode q) <&> \case
          Joined ns → EdgeResult EdgeJoined ns
          _ → EdgeResult EdgeAlready []

-- | Settle a pocket that opens onto the chunk above or below: when its space is known now, each of those chunks that is not
-- recorded as processed becomes wanted. A hidden pocket remembers each of those chunks as an ask in its own link record, gaining
-- one, a ring of itself, when it has none: its class asks for them when it becomes known ('visitMember').
settlePocket ∷ RegionCoord → PocketId → [FaceKind] → M EdgeResult
settlePocket region pid settled = do
  let node = PocketNode pid
  (_, root) ← findRoot node
  unprocessed ← fmap catMaybes . forM settled $ \face → case chunkAcross face region of
    Nothing → pure Nothing
    Just across →
      getRec (KeyProcessed across) >>= \case
        Just (RecProcessed _) → pure Nothing
        Just _ → corrupt (MalformedRecord (KeyProcessed across))
        Nothing → pure (Just (face, across))
  if rootKnown root
    then forM_ unprocessed (wantChunk . snd)
    else do
      let ask = foldr ((.|.) . askOf . fst) 0 unprocessed
      unless (ask == 0) $
        getRec (KeyLink node) >>= \case
          -- a pocket with no record is the hidden root of a class of itself
          Nothing → putRec (KeyLink node) (linkRecord (LinkRoot root) (Ring (Just node) ask))
          Just record → case linkOf record of
            Just (link, ring) → putRec (KeyLink node) (linkRecord link ring {ringAsk = ringAsk ring .|. ask})
            Nothing → corrupt (MalformedRecord (KeyLink node))
  pure (EdgeResult EdgeNone [])
  where
    askOf TopFace = askUp
    askOf BottomFace = askDown
    askOf _ = 0

-- | Make a chunk wanted unless it is wanted already. The caller has found it not recorded as processed. The one writer of a want,
-- so none is ever written for a region that has no chunk ('refuseBelow').
wantChunk ∷ RegionCoord → M ()
wantChunk across = do
  refuseBelow across
  getRec (KeyWanted across) >>= \case
    Nothing → putRec (KeyWanted across) RecWanted
    Just RecWanted → pure ()
    Just _ → corrupt (MalformedRecord (KeyWanted across))

-- | One structural update of the visit of the first member of the list an obligation heads: a member that carries an ask has
-- each chunk it asks for that is neither recorded as processed nor wanted made wanted, and loses its asks, staying first; a
-- member with none is taken off the list, losing its next, and the obligation names the member that followed it, or is retired
-- when none is left and its own work is finished. It reads no ground. It checks its member alone: a link record of a node kind
-- a function source has, in a known class, with an ask only on a pocket. An ask of a pocket whose region has no chunk, the space
-- below among them, and an ask for such a region are refused before any record of the chunk asked for is read ('refuseBelow').
-- It never advances knowledge.
visitMember ∷ Header → Word64 → Own → Node → M (Header, Bool, EdgeResult)
visitMember hdr seqNo own member = netRetained $ do
  unless (ownPlausible own) (corrupt (MalformedRecord (KeyTodo seqNo)))
  unless (functionNode member) malformed
  (link, ring) ← getRec (KeyLink member) >>= maybe malformed pure . (>>= linkOf)
  (_, root) ← findRoot member
  unless (rootKnown root) malformed
  case member of
    PocketNode pid | ringAsk ring /= 0 → do
      -- the region above one with no chunk can have a chunk, so the pocket that asks is tested as well as what it asks for
      refuseBelow (pocketRegion pid)
      forM_ [(askUp, TopFace), (askDown, BottomFace)] $ \(bit, face) → when (ringAsk ring .&. bit /= 0) $ do
        across ← maybe malformed pure (chunkAcross face (pocketRegion pid))
        refuseBelow across
        getRec (KeyProcessed across) >>= \case
          Just (RecProcessed _) → pure ()
          Just _ → corrupt (MalformedRecord (KeyProcessed across))
          Nothing → wantChunk across
      putRec (KeyLink member) (linkRecord link ring {ringAsk = 0})
      pure (hdr, False, EdgeResult EdgeNone [])
    _ | ringAsk ring /= 0 → malformed
    _ → do
      putRec (KeyLink member) (linkRecord link ring {ringNext = Nothing})
      settleObligation hdr seqNo own (ringNext ring) (EdgeResult EdgeNone [])
  where
    malformed ∷ M a
    malformed = corrupt (MalformedRecord (KeyLink member))

-- | Whether the own work of an obligation that heads a list is held to today's rules: an edit's count of inspected connections,
-- a chunk's faces and position ('chunkTodoPlausible').
ownPlausible ∷ Own → Bool
ownPlausible = \case
  OwnEdit (Todo _ done) → done >= 1 && done < edgeCount
  OwnChunk todo → chunkTodoPlausible todo
  OwnDone → True

-- ---------------------------------------------------------------------------
-- Discovery batches

-- | Why a batch stopped.
data Halt
  = -- | It performed the batch limit of structural updates; more may remain.
    HaltBatchFull
  | -- | No unfinished obligation remains.
    HaltDrained
  | -- | The next inspection needs a record the provider has not supplied.
    HaltSuspended !Lookup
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
    -- the provider has not supplied. The obligation is intact. Over a function source, an inspection
    -- that needs a chunk the caller has not supplied stalls the whole batch, however many inspections
    -- before it finished.
    Stalled !Lookup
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
-- completed (what its candidate was computed from); for 'Stalled', those the batch resolved before the one it waits
-- for, with the chunks it read; empty otherwise. The outcome is exactly 'stepDiscovery''s.
stepDiscoveryTraced ∷ Env → Header → Provider → Allowance → (Either Refusal Step, ReadSet)
stepDiscoveryTraced env hdr0 prov0 allow
  | hHead hdr0 == hTail hdr0 = (Right Idle, noReads)
  | otherwise = loop (Acc (emptyS caps) hdr0 0 0 0 [] 0 0)
  where
    limits = envLimitsField env
    prov = prov0 {providerRebuilt = hRebuilt hdr0}
    caps = capsOf limits allow hdr0
    batch = limitBatchUpdates limits
    loop acc
      | accUpdates acc >= batch = conclude acc HaltBatchFull noReads
      | hHead (accHeader acc) == hTail (accHeader acc) = conclude acc HaltDrained noReads
      | otherwise = case runM (inspectHead (accHeader acc)) env prov (accS acc) of
          -- ground a batch needs and was not given stops the whole batch, its finished inspections included: retried from the
          -- same header with the chunk supplied, it gives the result it would have given with the chunk there from the start
          Left (Failure (StopMissing k@(LookupChunk _)) _ _ rs) → (Right (Stalled k), rs)
          Left (Failure (StopMissing k) n peak rs) → conclude (counted n peak acc) (HaltSuspended k) rs
          Left (Failure (StopCapacity cap _) n peak rs) → conclude (counted n peak acc) (HaltCapacity cap) rs
          -- a chunk update held to the retained limit against what it leaves: refused alone, it names that total
          Left (Failure (StopRetained needed) n peak rs) → concludeWith (Just needed) (counted n peak acc) (HaltCapacity CapacityRetainedBytes) rs
          -- a refusal keeps no provider answer, but the ground the batch read stays traced
          Left (Failure (StopCorrupt i) _ _ rs) → (Left (Corrupt i), chunksOnly rs)
          Left (Failure StopOverflow _ _ rs) → (Left AuthorityOverflow, chunksOnly rs)
          Left (Failure (StopWork _) _ _ rs) → (Left (Corrupt BadAccounting), chunksOnly rs)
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
    counted n peak acc = acc {accAttempted = max n (accAttempted acc), accPeak = max peak (accPeak acc)}
    -- the provider's answers are those of the inspections the result keeps; the ground read is every chunk the batch read, the
    -- inspection that stopped it included
    conclude = concludeWith Nothing
    concludeWith retained acc halt failed
      | accUpdates acc == 0 = case halt of
          HaltSuspended k → (Right (Stalled k), failed)
          HaltCapacity cap →
            let figures = maybe (capacityFigures WorkEdge limits caps cap) (\needed → (needed, capRetained caps)) retained
             in (Left (uncurry (CapacityBlocked cap) figures), chunksOnly failed)
          _ → (Right Idle, noReads)
      | otherwise = (build acc halt, withChunks (readSetOf (accS acc)) failed)
    withChunks rs failed = rs {readChunks = Set.toAscList (Set.fromList (readChunks rs <> readChunks failed))}
    chunksOnly failed = noReads {readChunks = readChunks failed}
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
      Right (Progress (Candidate base next writes False knowledgeChanged report []) halt)

-- | Inspect the next connection of the oldest obligation and advance or retire
-- it. Returns the header once that update is staged.
inspectHead ∷ Header → M (Header, Bool, EdgeResult)
inspectHead hdr = do
  let seqNo = hHead hdr
  env ← askEnv
  if isFunctionEnv env
    then do
      -- over function ground the head's read is held to the retained limit as the update it leads to is: a chunk's once,
      -- against what it leaves; an edit's at once, as every charge of an edit is
      r ← retainedLifted (getRec (KeyTodo seqNo))
      case r of
        Just (RecChunkTodo todo) → inspectChunk hdr seqNo todo
        -- while it heads a list, its next update is a visit, held to the limit as a chunk's is
        Just (RecOwed own first) → visitMember hdr seqNo own first
        _ → holdRetained (StopCapacity CapacityRetainedBytes) >> inspectEdgeTodo hdr seqNo r
    else
      -- over a recipe, which has no chunk steps, the read is charged as every other read is
      getRec (KeyTodo seqNo) >>= \case
        Just (RecChunkTodo todo) → inspectChunk hdr seqNo todo
        r → inspectEdgeTodo hdr seqNo r

-- | 'inspectHead' for an edit's obligation, or a missing or malformed one.
inspectEdgeTodo ∷ Header → Word64 → Maybe Record → M (Header, Bool, EdgeResult)
inspectEdgeTodo hdr seqNo r =
  case r of
    -- a closure finished it: the head passes it
    Just (RecTodo (Todo _ 0)) | hRebuilt hdr && hConsumed hdr > 0 → do
      delRec (KeyTodo seqNo)
      pure (hdr {hHead = seqNo + 1, hConsumed = hConsumed hdr - 1}, False, EdgeResult EdgeNone [])
    Just (RecTodo (Todo tile done)) | done >= 1 && done < edgeCount → do
      (result, owed) ← owing Nothing (inspectEdge hdr tile (fromIntegral done))
      settleObligation hdr seqNo (if done + 1 == edgeCount then OwnDone else OwnEdit (Todo tile (done + 1))) owed result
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
  Retained (Header (Authority arena (Revision 0) (Revision 0) (Revision 0)) 0 0 0 False False 0) Map.empty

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

-- | A provider over a header's map of records: exact lookups, a floor lookup over the runs of a
-- column, the area that holds a tile, the next record and the boundaries the records name. The
-- header says whether the history holds a closure; the records alone cannot. The area and
-- boundary indexes are built when first asked.
recordProvider ∷ Header → Map RecordKey Record → Provider
recordProvider header m =
  Provider
    { fetchRecord = \k → maybe Absent Found (Map.lookup k m)
    , fetchFloorRun = \col z → case Map.lookupLE (KeyRun col z) m of
        Just (KeyRun c lo, record) | c == col, Just (hi, run) ← recordRun record → Found (lo, hi, run)
        _ → Absent
    , fetchArea = \tile → maybe Absent Found (areaAt areas tile)
    , fetchNext = \after → maybe Absent Found (maybe (Map.lookupMin m) (`Map.lookupGT` m) after)
    , fetchBound = \kind axis up v →
        maybe Absent Found (Map.lookup (kind, axis) bounds >>= (if up then Set.lookupGE else Set.lookupLE) v)
    , providerRebuilt = hRebuilt header
    , providerReplaced = hReplaced header
    }
  where
    areas = areaIndex [Area lo hi node | (KeyArea lo, RecArea hi node) ← Map.toAscList (snd (Map.split (KeyTodo maxBound) m))]
    bounds = Map.fromListWith Set.union [((kind, axis), Set.singleton v) | (k, r) ← Map.toList m, (kind, axis, v) ← recordBounds k r]

-- | The retained runs of one kind as the overlay lists them: ascending, with the runs of one column that
-- touch and hold equal values merged, since two runs that differ only in the void they name are one run of
-- the cells they hold.
projected ∷ Eq p ⇒ Retained → (RunValue → Maybe p) → [(Column, ZRange, p)]
projected r pick =
  [ (col, range, p)
  | (col, lo, hi, p) ← merge [(col, lo, hi, p) | (KeyRun col lo, record) ← Map.toAscList (rRecords r), Just (hi, run) ← [recordRun record], Just p ← [pick run]]
  , Right range ← [mkZRange (toInteger lo) (toInteger hi)]
  ]
  where
    merge ((c1, a, b, p) : (c2, c, d, q) : rest)
      | c1 == c2 && b == c && p == q = merge ((c1, a, d, p) : rest)
    merge (x : rest) = x : merge rest
    merge [] = []

-- | The retained air runs as validated intervals, for the existing removal-based
-- consumers ('Hetoimasia.Terrain.Changes.changesFromIntervals'). A run that
-- limits its levels to a corner mask is not removed and is in none of them: a
-- consumer reading these intervals reads every one as air. A run's origin is not part of what
-- a level holds, so air runs that name different voids and touch are one interval.
retainedRemovals ∷ Retained → [(Column, ZRange)]
retainedRemovals r = [(col, range) | (col, range, ()) ← projected r (\run → case rvBody run of BodyAir → Just (); _ → Nothing)]

-- | Every retained air or mask run in ascending order of column and level: the tagged form of
-- "Hetoimasia.Terrain.Changes". An exact run is not listed here (see 'retainedExactRuns'), and a run that
-- exists only to name the void of a level that reads its source cell is in neither list.
retainedReplacements ∷ Retained → [(Column, ZRange, Replacement)]
retainedReplacements r = projected r (\run → case rvBody run of BodyAir → Just ReplaceAir; BodyMask mask → Just (ReplaceMask mask); _ → Nothing)

-- | Every retained exact run in ascending order of column and level: the cell every level of the run
-- holds, whatever the source holds there.
retainedExactRuns ∷ Retained → [(Column, ZRange, Cell)]
retainedExactRuns r = projected r (\run → case rvBody run of BodyExact cell → Just cell; _ → Nothing)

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
-- touch could be one (air with air, or equal runs that name no node, each of whose levels has its own
-- void), forest chains are short and end at a stored root, obligations are
-- exactly the sequences the header names and the byte total matches. A header that records no
-- replacement holds no record that only a replacement makes. The records name no ground, so exact corner
-- contents are kept whole, but a history only a recipe has, one with a closure or a record naming a compiled
-- component's or a closure's void, holds none: such a run is malformed there.
retainedFromRecords ∷ Header → [(RecordKey, Record)] → Either Integrity Retained
retainedFromRecords h entries = do
  let m = Map.fromList entries
  mapM_ kindOk (Map.toList m)
  runsOk m
  areasOk m
  liveOk m
  mapM_ (chainOk m) [k | (KeyLink k, r) ← Map.toList m, Just (LinkChild _, _) ← [linkOf r]]
  if hRebuilt h then sizesOk m else Right ()
  mapM_ (stillKnown m) [k | (KeyLink k@(RebuiltNode _ _ True), _) ← Map.toList m]
  todosOk m
  chunksOk m
  owedOk m
  if hRebuilt h && not (hReplaced h) then Left BadAccounting else pure ()
  if hBytes h /= sum [entryBytes k r | (k, r) ← Map.toList m] then Left BadAccounting else pure ()
  pure (Retained h m)
  where
    kindOk (k, r) = case (k, r) of
      (KeyRun _ lo, _) | Just (hi, run) ← recordRun r, runKind r → if lo >= bottomLevel && lo < hi && hi <= topExclusive && validRun lo hi run && runAllowed run && (ordinaryRun run || not recipeHistory) then Right () else Left (MalformedRecord k)
      (KeyLink node, RecRoot (Root size _)) | size >= 1 && forestAllowed node → Right ()
      (KeyLink node, RecChild parent) | parent /= node && forestAllowed node && forestAllowed parent → Right ()
      -- a next, an ask and an owed member are a function source's alone, never a closure's history's or a recipe node's
      (KeyLink node, RecLink link ring)
        | not (hRebuilt h)
        , linkRecord link ring == r
        , functionNode node && forestAllowed node
        , maybe True (\n → functionNode n && nodeAllowed n) (ringNext ring)
        , ringAsk ring .&. complement (askUp .|. askDown) == 0
        , ringAsk ring == 0 || isPocket node
        , case link of
            LinkRoot (Root size _) → size >= 1
            LinkChild parent → parent /= node && functionNode parent && forestAllowed parent →
          Right ()
      (KeyTodo _, RecTodo (Todo _ done)) | done < edgeCount && (done >= 1 || hRebuilt h) → Right ()
      (KeyTodo _, RecOwed own first)
        | not (hRebuilt h)
        , functionNode first && nodeAllowed first
        , case own of
            OwnEdit (Todo _ done) → done >= 1 && done < edgeCount
            OwnChunk todo → regionSupported (chunkTodoRegion todo) && chunkTodoPlausible todo
            OwnDone → True →
          Right ()
      (KeyArea lo, RecArea hi node) | hRebuilt h && areaBounds lo hi && rebuiltName node && nodeAllowed node → Right ()
      -- the chunk records are a function source's, and a closure is a recipe's: no history holds both
      (KeyTodo _, RecChunkTodo todo@(ChunkTodo region faces _ _))
        | not (hRebuilt h) && regionSupported region && faces /= 0 && chunkTodoPlausible todo → Right ()
      (KeyProcessed region, RecProcessed opens) | not (hRebuilt h) && regionSupported region && opens < 64 → Right ()
      (KeyWanted region, RecWanted) | not (hRebuilt h) && regionSupported region → Right ()
      _ → Left (MalformedRecord k)
    -- whether the records say the ground is a recipe: a closure, or a name no function source gives
    recipeHistory = hRebuilt h || any (any (not . functionNode) . namedBy) entries
    namedBy (k, r) =
      [node | KeyLink node ← [k]]
        <> [parent | Just (LinkChild parent, _) ← [linkOf r]]
        <> [node | Just (_, RunValue _ (Just node)) ← [recordRun r]]
    -- only a header that records a replacement holds what a replacement makes: an exact or origin-only run,
    -- a run that names a node, a void born by one
    runAllowed run = (hReplaced h || isJust (plainFloor run)) && maybe True nodeAllowed (rvOrigin run)
    -- a void is born by an edit that has happened: no later than the header's content revision
    nodeAllowed node = case node of
      BornNode born _ → hReplaced h && generation born
      RebuiltNode born _ _ → hRebuilt h && generation born
      -- a replay has no source to ask, so a pocket's name is checked for its shape alone
      PocketNode pid → pocketNameValid pid
      -- no record names open sky
      SkyNode → False
      _ → True
    -- every void is opened by an edit, which advances the content revision first
    generation born = born > Revision 0 && born <= authContent (hAuthority h)
    forestAllowed = nodeAllowed
    -- a name a closure gave, held by a run or an area, has the record that keeps it live
    liveOk m =
      let named =
            [(k, node) | (k@(KeyArea _), RecArea _ node) ← Map.toList m]
              <> [(k, node) | (k@(KeyRun _ _), r) ← Map.toList m, Just (_, RunValue _ (Just node)) ← [recordRun r]]
          dead node = rebuiltName node && not (Map.member (KeyLink node) m)
       in case [k | (k, node) ← named, dead node] of
            k : _ → Left (MalformedRecord k)
            [] → Right ()
    areaBounds (TileCoord x y z) (x1, y1, z1) = and [axisValue lo < hi && hi <= topExclusive | (lo, hi) ← [(x, x1), (y, y1), (z, z1)]]
    areasOk m = case overlapping [Area lo hi node | (KeyArea lo, RecArea hi node) ← Map.toAscList m] of
      Just area → Left (MalformedRecord (KeyArea (areaLower area)))
      Nothing → Right ()
    -- a record is in the form 'runRecord' gives its run
    runKind r = case recordRun r of
      Just (hi, run) → runRecord hi run == r
      Nothing → False
    runsOk m =
      let runs = [(col, lo, hi, run) | (KeyRun col lo, record) ← Map.toAscList m, Just (hi, run) ← [recordRun record]]
          bad = [KeyRun c2 l2 | ((c1, l1, h1, r1), (c2, l2, _, r2)) ← zip runs (drop 1 runs), c1 == c2, l2 < h1 || (l2 == h1 && coalescible c1 l1 r1 l2 r2)]
       in case bad of
            (k : _) → Left (MalformedRecord k)
            [] → Right ()
    isPocket = \case PocketNode _ → True; _ → False
    -- touching air runs are joined by every ordinary edit; only a replacement leaves two that name different voids
    coalescible = touchingRunsJoin (hReplaced h)
    linkAt m node = Map.lookup (KeyLink node) m >>= linkOf
    -- knowledge is never lost: a class a closure made known ends at a known root
    stillKnown m node = go node
      where
        go cur = case linkAt m cur of
          Just (LinkChild parent, _) → go parent
          Just (LinkRoot (Root _ True), _) → Right ()
          _ → Left (MalformedRecord (KeyLink node))
    -- a history with a closure bounds its chains more tightly: 'maxClosureChain'
    -- a root counts no more members than its class has records: with 2^hops no larger than its
    -- size ('chainOk'), no join of accepted classes can make a chain longer than the bound
    sizesOk m =
      let held = Map.fromListWith (+) [(rootIn m node, 1 ∷ Word64) | (KeyLink node, _) ← Map.toList m]
       in case [root | (KeyLink root, r) ← Map.toList m, Just (LinkRoot (Root size _), _) ← [linkOf r], size > Map.findWithDefault 0 root held] of
            root : _ → Left (OversizedClass root)
            [] → Right ()
    -- the root of a stored node, its chain already checked ('chainOk')
    rootIn m node = case linkAt m node of
      Just (LinkChild parent, _) → rootIn m parent
      _ → node
    chainOk m node = go node (0 ∷ Int)
      where
        limit = if hRebuilt h then maxClosureChain else maxLinkChain
        go cur depth
          | depth > limit = Left (ChainTooLong node)
          | otherwise = case linkAt m cur of
              Just (LinkRoot (Root size _), _)
                  | hRebuilt h && toInteger size < 2 ^ depth → Left (ChainTooLong node)
                  | otherwise → Right ()
              Just (LinkChild parent, _) → go parent (depth + 1)
              _ → Left (MalformedRecord (KeyLink cur))
    -- Over a function source every stored hidden class is exactly one ring of its records, every list an obligation heads names
    -- records of known classes each on no other list, every record of a known class that names a next or carries an ask is on a
    -- list, and every ask is a pocket's towards a face its processed chunk opens on. A history that shows no function source may
    -- be a recipe's: its hidden classes name no next, as before.
    owedOk m = do
      let links = [(node, link, ring) | (KeyLink node, r) ← Map.toList m, Just (link, ring) ← [linkOf r]]
          rootOf = rootIn m
          knownRoot node = case linkAt m (rootOf node) of
            Just (LinkRoot root, _) → rootKnown root
            _ → False
          classes = Map.fromListWith (<>) [(rootOf node, [node]) | (node, _, _) ← links]
          nextAt node = linkAt m node >>= ringNext . snd
          lists = [(KeyTodo q, first) | (KeyTodo q, RecOwed _ first) ← Map.toList m]
      when (functionHistory m) $
        forM_ (Map.toList classes) $ \(root, members) → unless (knownRoot root) $ do
          -- walking the nexts from the root must meet every member once and come back to the root
          let size = length members
              (walk, back) = splitAt size (take (size + 1) (iterate (>>= nextAt) (Just root)))
              met = catMaybes walk
          unless (length met == size && Set.fromList met == Set.fromList members && back == [Just root]) $
            Left (MalformedRecord (KeyLink (fromMaybe root (listToMaybe [n | n ← members, isNothing (nextAt n)]))))
      owed ← foldM (walkList knownRoot nextAt) Set.empty lists
      forM_ links $ \(node, _, ring) →
        when (ring /= noRing && knownRoot node && not (node `Set.member` owed)) (Left (MalformedRecord (KeyLink node)))
      forM_ links $ \(node, _, ring) → case node of
        PocketNode pid | ringAsk ring /= 0 → do
          let region = pocketRegion pid
              opens = processedFaces (Map.lookup (KeyProcessed region) m)
              towards bit face = ringAsk ring .&. bit == 0 || (maybe False (\o → o .&. faceBit face /= 0) opens && isJust (chunkAcross face region))
          unless (towards askUp TopFace && towards askDown BottomFace) (Left (MalformedRecord (KeyLink node)))
        _ → Right ()
      where
        -- every member, a plain record at the end of a list included, is a node a function source has, as is its parent
        walkList knownRoot nextAt seen (key, first) = go seen (Just first)
          where
            go acc Nothing = Right acc
            go acc (Just node)
              | node `Set.member` acc || not (functionLink node) || not (knownRoot node) = Left (MalformedRecord key)
              | otherwise = go (Set.insert node acc) (nextAt node)
            functionLink node = functionNode node && case linkAt m node of
              Just (LinkChild parent, _) → functionNode parent
              Just (LinkRoot _, _) → True
              Nothing → False
    -- what only a function source's history holds: a chunk's record, a pocket's name, a next, an ask, an owed member or a run
    -- of exact corner contents, which no recipe takes
    functionHistory m = any functionRecord (Map.toList m)
    functionRecord = \case
      (KeyProcessed _, _) → True
      (KeyWanted _, _) → True
      (KeyTodo _, RecChunkTodo _) → True
      (KeyTodo _, RecOwed _ _) → True
      (KeyLink node, r) → isPocket node || maybe False (\(link, ring) → ring /= noRing || linkNamesPocket link) (linkOf r)
      (KeyRun _ _, r) → maybe False (\(_, run) → not (ordinaryRun run) || maybe False isPocket (rvOrigin run)) (recordRun r)
      _ → False
    linkNamesPocket = \case LinkChild parent → isPocket parent; LinkRoot _ → False
    -- no chunk is both wanted and processed, and a chunk's obligation names a processed chunk and only the faces it opens on,
    -- each face it compares shared with a processed chunk that opens on it too
    chunksOk m = do
      case [KeyWanted r | (KeyWanted r, _) ← Map.toList m, Map.member (KeyProcessed r) m] of
        k : _ → Left (MalformedRecord k)
        [] → Right ()
      let fits faces opens =
            compareBits faces .&. complement opens == 0
              && (faces .&. settleTop == 0 || opens .&. faceBit TopFace /= 0)
              && (faces .&. settleBottom == 0 || opens .&. faceBit BottomFace /= 0)
      let compared r faces = and [opensOn (oppositeFace face) (chunkAcross face r) | face ← cellFaces, compareBits faces .&. faceBit face /= 0]
          opensOn face = maybe False (\n → maybe False ((/= 0) . (.&. faceBit face)) (processedFaces (Map.lookup (KeyProcessed n) m)))
          legitimate r faces = maybe False (fits faces) (processedFaces (Map.lookup (KeyProcessed r) m)) && compared r faces
      case [KeyTodo q | (KeyTodo q, record) ← Map.toList m, Just (ChunkTodo r faces _ _) ← [chunkOwn record], not (legitimate r faces)] of
        k : _ → Left (MalformedRecord k)
        [] → Right ()
    processedFaces (Just (RecProcessed opens)) = Just opens
    processedFaces _ = Nothing
    chunkOwn record = case obligationOf record of
      Just (OwnChunk todo, _) → Just todo
      _ → Nothing
    todosOk m =
      let present = [s | (KeyTodo s, _) ← Map.toAscList m]
          expected = if hTail h == hHead h then [] else [hHead h .. hTail h - 1]
          finished = [() | (KeyTodo _, RecTodo (Todo _ 0)) ← Map.toList m]
       in if hTail h < hHead h || present /= expected
            then Left (MissingObligation (hHead h))
            else if fromIntegral (length finished) /= hConsumed h then Left BadAccounting else Right ()

-- ---------------------------------------------------------------------------
-- Queries

runQuery ∷ Env → Provider → M a → Observed a
runQuery env prov m = case runM m env prov (emptyS caps) of
  Right (a, s) → Observed (Right a) (sReads s)
  Left (Failure (StopMissing k) n _ _) → Observed (Left (MissingRecord k)) n
  Left (Failure (StopCorrupt i) n _ _) → Observed (Left (Inconsistent i)) n
  Left (Failure (StopCapacity CapacityReads _) n _ _) → Observed (Left (ReadLimit (capReads caps))) n
  Left (Failure (StopCapacity cap _) n _ _) → Observed (Left (QueryCapacity cap)) n
  Left (Failure StopOverflow n _ _) → Observed (Left (Inconsistent BadAccounting)) n
  Left (Failure (StopWork _) n _ _) → Observed (Left (Inconsistent BadAccounting)) n
  Left (Failure (StopRetained _) n _ _) → Observed (Left (QueryCapacity CapacityRetainedBytes)) n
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

-- | The root of a node's class, for comparing classes.
queryNodeClass ∷ Env → Provider → Node → Observed Node
queryNodeClass env prov node = runQuery env prov $ do
  (root, _) ← findRoot node
  when (providerRebuilt prov) $ do
    live ← classHasVoid root
    unless live (corrupt (RetiredNode node))
  pure root

-- | Whether some void the current terrain holds belongs to a root's class. The class's names are
-- its root and every link beneath it. A void is named by one of them either implicitly, only where
-- the name's key says: a 'CellNode' at its tile, a 'RunNode' in its column, a 'SrcNode' in its
-- component's cells; or explicitly, by any run or area that writes the name.
classHasVoid ∷ Node → M Bool
classHasVoid root = do
  names ← members (Set.singleton root) Nothing
  implicit ← anyM implicitlyHeld (Set.toAscList names)
  if implicit then pure True else writtenIn names Nothing
  where
    members found after =
      nextRecord after >>= \case
        Just (key@(KeyLink name), record) | Just (LinkChild _, _) ← linkOf record → do
          (top, _) ← findRoot name
          spend (ChargeOutput (nodeKeyBytes name))
          members (if top == root then Set.insert name found else found) (Just key)
        Just (key, _) → members found (Just key)
        Nothing → pure found
    writtenIn names after =
      nextRecord after >>= \case
        Nothing → pure False
        Just (key, record) → do
          here ← case (key, record) of
            (KeyRun (Column x y) lo, _)
              | Just (hi, RunValue _ (Just name)) ← recordRun record
              , Set.member name names →
                  anyBox (columnRange x y lo hi) (heldAs name . boxTile)
            (KeyArea lowest, RecArea (x1, y1, z1) name)
              | Set.member name names →
                  let TileCoord x y z = lowest
                      from = toInteger . axisValue
                   in anyBox (CellRange (from x) (toInteger x1) (from y) (toInteger y1) (from z) (toInteger z1)) (heldAs name . boxTile)
            _ → pure False
          if here then pure True else writtenIn names (Just key)

-- | The cells of one column from one level to another.
columnRange ∷ AxisCoord → AxisCoord → Int64 → Int64 → CellRange
columnRange x y lo hi = CellRange (from x) (from x + 1) (from y) (from y + 1) (toInteger lo) (toInteger hi)
  where
    from = toInteger . axisValue

heldAs ∷ Node → TileCoord → M Bool
heldAs name tile = do
  now ← cellNow tile
  elem name <$> namesAt tile now

-- | The names a tile's voids are held under: what both liveness ('classHasVoid') and a closure's
-- retirement ask of a tile.
namesAt ∷ TileCoord → CellNow → M [Node]
namesAt tile now = catMaybes <$> mapM (nodeOf tile now) [0 .. length (cellComponents (openingsOf now)) - 1]

-- | Whether a void is named so without a record writing the name.
implicitlyHeld ∷ Node → M Bool
implicitlyHeld name = case name of
  CellNode (Column x y) z → heldAs name (TileCoord x y (AxisCoord z))
  RunNode column@(Column x y) _ → do
    let inColumn after =
          nextRecord (Just after) >>= \case
            Just (key@(KeyRun other lo), record) | other == column, Just (hi, _) ← recordRun record → do
              here ← anyBox (columnRange x y lo hi) (heldAs name . boxTile)
              if here then pure True else inColumn key
            _ → pure False
    inColumn (KeyRun column minBound)
  SrcNode source → memberBoxes source (`anyBox` (heldAs name . boxTile))
  BornNode _ _ → pure False
  RebuiltNode {} → pure False
  -- only a closure makes a rebuilt history, and none runs over a function source
  PocketNode _ → pure False
  SkyNode → pure False

-- | Whether some grid box of a range passes, asked in order and no further than the first that does.
anyBox ∷ CellRange → (BoxKey → M Bool) → M Bool
anyBox range test = go (rangeLowest range)
  where
    go box =
      test box >>= \case
        True → pure True
        False → do
          upper ← boxUpper range box
          maybe (pure False) go (followingBox range box upper)

-- | The compiled component a key names, refused when it names none. A function source compiles
-- nothing, so over one every key names none.
knownComponent ∷ ComponentKey → M ()
knownComponent key = do
  env ← askEnv
  case envGround env of
    RecipeGround recipe → maybe (corrupt (UnknownComponent key)) (const (pure ())) (isExterior (recipeConn recipe) key)
    FunctionGround {} → corrupt (UnknownComponent key)

-- | Whether some member box of a component passes, sought one at a time in the member index, so
-- an early answer or a refusal pays only for the members it reached.
memberBoxes ∷ ComponentKey → (CellRange → M Bool) → M Bool
memberBoxes key test = do
  knownComponent key
  recipe ← recipeM
  let go from = case componentMemberFrom (recipeConn recipe) (recipeMembers recipe) key from of
        Nothing → pure False
        Just (found, Nothing) → go (found + 1)
        Just (found, Just range) →
          test range >>= \case
            True → pure True
            False → go (found + 1)
  go 0

-- | The root of the class of the void a tile holds, for comparing classes; 'Nothing' for a tile
-- with no void.
queryCellClass ∷ Env → Provider → TileCoord → Observed (Maybe Node)
queryCellClass env prov tile = runQuery env prov $ do
  now ← cellNow tile
  nodeOf tile now 0 >>= traverse (fmap fst . findRoot)

-- | Whether a tile is currently air by removal. A narrowed cell still holds solid
-- and is not removed.
queryRemoved ∷ Env → Provider → TileCoord → Observed Bool
queryRemoved env prov (TileCoord x y z) = runQuery env prov $ do
  -- the floor run alone decides it: only an air run that covers the level removed it, so no ground is read
  r ← floorRun (Column x y) (axisValue z)
  pure $ case r of
    Just (_, hi, RunValue BodyAir _) → axisValue z < hi
    _ → False

-- | The cell a tile holds, resolved from the source and the retained runs alone. It is the cell
-- "Hetoimasia.Terrain.Query".'Hetoimasia.Terrain.Query.cellAt' reads over the changes that
-- 'Hetoimasia.Terrain.Changes.replaceCells', 'Hetoimasia.Terrain.Changes.removeCell' and
-- 'Hetoimasia.Terrain.Changes.narrowCell' produce for the same edits.
queryResolvedCell ∷ Env → Provider → TileCoord → Observed Cell
queryResolvedCell env prov tile = runQuery env prov (nowCell <$> cellNow tile)

-- | Whether a source component's class is known. A component of the compiled
-- source is known exactly when its class holds an exterior component or has
-- been joined to known space. After a replacement, certified or not, it is known
-- when its surviving void has at least one class ('queryComponentParts') and every
-- one is known.
queryComponentKnown ∷ Env → Provider → ComponentKey → Observed Bool
queryComponentKnown env prov key = runQuery env prov $ do
  noComponentsOver env key
  if answersFromTerrain prov
    then do
      -- the first unknown part settles the answer
      parts ← survivingParts (not . partKnown) key
      pure (not (null parts) && all partKnown parts)
    else nodeKnown (SrcNode key)

-- | A function source has no compiled component for a whole-component reader to name.
noComponentsOver ∷ Env → ComponentKey → M ()
noComponentsOver env key = when (isFunctionEnv env) (corrupt (UnknownComponent key))

-- | Whether a whole-component reader walks what survives: a replacement, certified or not, can
-- consume a void or give a reopened one a new class, so the compiled source no longer says.
answersFromTerrain ∷ Provider → Bool
answersFromTerrain prov = providerRebuilt prov || providerReplaced prov

-- | The classes of a source component's surviving void: of every cell of the component whose
-- current void shares positive volume with its source void. None when nothing survives. It walks
-- every grid box of the component, so it is bounded by the query's read limit. A history with no
-- replacement has one class for the component, which is answered by one root lookup; a certified
-- replacement can consume a void or give a reopened one a new class.
queryComponentParts ∷ Env → Provider → ComponentKey → Observed [Node]
queryComponentParts env prov key = runQuery env prov $ do
  noComponentsOver env key
  if answersFromTerrain prov
    then do
      parts ← survivingParts (const False) key
      pure (Set.toAscList (Set.fromList (map partRoot parts)))
    else do
      knownComponent key
      (root, _) ← findRoot (SrcNode key)
      pure [root]

-- | One box of a component's surviving void: its lowest corner, its upper end on each axis, the
-- root of its class and whether that is known.
data Part = Part !BoxKey !(Int64, Int64, Int64) !Node !Bool

partRoot ∷ Part → Node
partRoot (Part _ _ root _) = root

partKnown ∷ Part → Bool
partKnown (Part _ _ _ known) = known

-- | The boundaries of a history, each looked up as it is needed.
providerBounds ∷ Bounds M
providerBounds = Bounds (\kind axis v → findBound kind axis True v) (\kind axis v → findBound kind axis False v)

onAxis ∷ Axis → (a, a, a) → a
onAxis AxisX (x, _, _) = x
onAxis AxisY (_, y, _) = y
onAxis AxisZ (_, _, z) = z

rangeLowest ∷ CellRange → BoxKey
rangeLowest r = BoxKey (fromInteger (rangeZLo r)) (fromInteger (rangeYLo r)) (fromInteger (rangeXLo r))

rangeUpper ∷ CellRange → (Int64, Int64, Int64)
rangeUpper r = (fromInteger (rangeXHi r), fromInteger (rangeYHi r), fromInteger (rangeZHi r))

-- | The upper end of the grid box at a position inside a component's range.
boxUpper ∷ CellRange → BoxKey → M (Int64, Int64, Int64)
boxUpper range key = do
  recipe ← recipeM
  let upper axis = min (onAxis axis (rangeUpper range)) <$> nextCut (recipeConn recipe) providerBounds axis (keyAlong axis key)
  (,,) <$> upper AxisX <*> upper AxisY <*> upper AxisZ

-- | The box after one inside a range, in the order x, then y, then z.
followingBox ∷ CellRange → BoxKey → (Int64, Int64, Int64) → Maybe BoxKey
followingBox range key (x1, y1, z1)
  | x1 < xEnd = Just (setAlong AxisX x1 key)
  | y1 < yEnd = Just (setAlong AxisY y1 (setAlong AxisX (keyAlong AxisX lowest) key))
  | z1 < zEnd = Just (setAlong AxisZ z1 (setAlong AxisY (keyAlong AxisY lowest) (setAlong AxisX (keyAlong AxisX lowest) key)))
  | otherwise = Nothing
  where
    (xEnd, yEnd, zEnd) = rangeUpper range
    lowest = rangeLowest range

-- | The part a box of a component holds, when its current void shares volume with the source's.
partAt ∷ BoxKey → (Int64, Int64, Int64) → M (Maybe Part)
partAt box upper = do
  let tile = boxTile box
  source ← cellShapeKey <$> sourceCellOf tile
  now ← cellNow tile
  if voidsOverlap source (cellShapeKey (nowCell now))
    then
      nodeOf tile now 0 >>= \case
        Nothing → pure Nothing
        Just node → do
          (root, ro) ← findRoot node
          pure (Just (Part box upper root (rootKnown ro)))
    else pure Nothing

-- | The parts of a component's surviving void, in the order of its members, up to and including the
-- first that settles the question.
survivingParts ∷ (Part → Bool) → ComponentKey → M [Part]
survivingParts settles key = do
  knownComponent key
  recipe ← recipeM
  let members from acc = case componentMemberFrom (recipeConn recipe) (recipeMembers recipe) key from of
        Nothing → pure acc
        Just (found, Nothing) → members (found + 1) acc
        Just (found, Just range) → boxes found range (rangeLowest range) acc
      boxes found range box acc = do
        upper ← boxUpper range box
        here ← partAt box upper
        spend (ChargeOutput (maybe 0 (const boundaryFaceBytes) here))
        let acc' = maybe acc (: acc) here
            onwards further = maybe (members (found + 1) further) (\next → boxes found range next further) (followingBox range box upper)
        if maybe False settles here
          then pure acc'
          else do
            -- a box holds one content: if nothing of its lowest level survives, none of it does
            each ← (isJust here &&) . ownLevels . nowRun <$> cellNow (boxTile box)
            if each then levels box upper (keyAlong AxisZ box + 1) acc' onwards else onwards acc'
      -- a mask or exact run that names nothing gives each level a class of its own, and a box
      -- can span many of them; each is found and charged
      levels box upper@(_, _, high) level acc onwards
        | level >= high = onwards acc
        | otherwise =
            partAt (setAlong AxisZ level box) upper >>= \case
              Just part → do
                spend (ChargeOutput boundaryFaceBytes)
                if settles part then pure (part : acc) else levels box upper (level + 1) (part : acc) onwards
              Nothing → levels box upper (level + 1) acc onwards
      ownLevels = \case
        Just (_, RunValue (BodyMask _) Nothing) → True
        Just (_, RunValue (BodyExact _) Nothing) → True
        _ → False
  members 0 []

-- | One page of a known component's compressed boundary. The description is
-- paged so that neither the traversal nor the output is unbounded: a page holds
-- whole boxes of the component's class: at most 'limitBoundaryFaces' boxes are
-- scanned and as many faces returned (a page may hold fewer, or none, when the
-- boxes it scans lie inside the class), and 'pageNext' is where the next page
-- begins.
data BoundaryPage = BoundaryPage
  { pageFaces ∷ [BoundaryFace]
  , pageNext ∷ !(Maybe BoundaryCursor)
  -- ^ Where the next page begins.
  , pageVisited ∷ !Int
  -- ^ The member entries this page visited. Never above the limit: resuming
  -- seeks in an ordered set and walks nothing before the page.
  }
  deriving stock (Eq, Show)

-- | Where a boundary page begins: a box identity of the compiled component, or, after a
-- replacement, the component it was made for, a box identity of it, the lowest corner (z, y, x)
-- of a grid box in it and a face of that box.
data BoundaryCursor
  = BoundaryBox !Int
  | BoundaryAt !ComponentKey !Int !Int64 !Int64 !Int64 !Int
  deriving stock (Eq, Ord, Show)

-- | The first page of any boundary.
boundaryStart ∷ BoundaryCursor
boundaryStart = BoundaryBox 0

-- | The compressed exposed boundary of a source component, when the component is
-- known, one bounded page at a time (start at 'boundaryStart'; each page names
-- where the next resumes): at most six
-- faces per box of the class, each a rectangle of cells with what lies across,
-- never an enumeration of exposed tiles. The page's accounted bytes are charged
-- through the same function as every read and write, before the page is built; a
-- limit too small for a page is refused ('QueryCapacity'). It describes the
-- immutable source; a removal's effect on a boundary is read cell by cell with
-- 'queryCell'. The whole description is the pages in order. After a replacement
-- it answers from the current terrain instead ('rebuiltBoundary').
queryKnownBoundary ∷ Env → Provider → ComponentKey → BoundaryCursor → Observed (Maybe BoundaryPage)
queryKnownBoundary env prov key _
  | isFunctionEnv env = runQuery env prov (corrupt (UnknownComponent key))
queryKnownBoundary env prov key from
  | answersFromTerrain prov = runQuery env prov (Just <$> rebuiltBoundary key from)
queryKnownBoundary env prov key cursor = runQuery env prov $ do
  from ← case cursor of
    BoundaryBox n → pure (max 0 n)
    BoundaryAt {} → corrupt BadCursor
  known ← nodeKnown (SrcNode key)
  if not known
    then pure Nothing
    else do
      let limit = limitBoundaryFaces (envLimitsField env)
      spend (ChargeOutput (boundaryPageBytes limit))
      recipe ← recipeM
      case componentBoundaryPage (recipeConn recipe) (recipeMembers recipe) key from limit of
        Nothing → corrupt (UnknownComponent key)
        Just (faces, next, visited) → pure (Just (BoundaryPage faces (BoundaryBox <$> next) visited))

-- | A page of the boundary of a rebuilt history: the faces of the known surviving boxes of the
-- component. A face of a box is listed unless the box's void continues across it into the same
-- class, and each is as wide as one box, so what lies across it is the same over all of it.
--
-- A page resumes at a face of a grid box of one member box of the compiled component, sought in the
-- ordered member index, so it never walks what precedes it. It holds at most the face limit's faces
-- and visits at most as many boxes, charging each face as it is made, and ends before a face that
-- would overflow a resource; its first face must fit. A cursor that names no such position of this
-- component, as the terrain is now, is refused.
rebuiltBoundary ∷ ComponentKey → BoundaryCursor → M BoundaryPage
rebuiltBoundary key from = do
  knownComponent key
  env ← askEnv
  recipe ← recipeM
  let limit = limitBoundaryFaces (envLimitsField env)
      memberFrom = componentMemberFrom (recipeConn recipe) (recipeMembers recipe) key
  start ← case from of
    BoundaryBox 0 → pure (SearchFrom 0)
    BoundaryBox _ → corrupt BadCursor
    BoundaryAt made index z y x face
      -- components can share box identities, so a cursor serves the one it was made for
      -- another source can give a different component the same key
      | made /= key → corrupt BadCursor
      -- a search resumes after a box of this component
      | face == searching
      , index == 0 || fmap fst (memberFrom (index - 1)) == Just (index - 1) →
          pure (SearchFrom index)
      | face >= 0
      , face < length directions
      , Just (found, Just range) ← memberFrom index
      , found == index
      , inside range (BoxKey z y x) → do
          -- a box of the grid as it is now: an edit since the cursor was made can remove a cut
          let origin axis = do
                let at = keyAlong axis (BoxKey z y x)
                if at == keyAlong axis (rangeLowest range)
                  then pure True
                  else (== at) <$> prevCut (recipeConn recipe) providerBounds axis at
          whole ← and <$> mapM origin [AxisX, AxisY, AxisZ]
          unless whole (corrupt BadCursor)
          pure (AtFace index range (BoxKey z y x) face)
      | otherwise → corrupt BadCursor
  let cursorAt position = case position of
        SearchFrom index → BoundaryAt key index 0 0 0 searching
        AtFace index _ (BoxKey z y x) face → BoundaryAt key index z y x face
      -- the faces made so far and their count
      page started visited count acc position = do
        let done next = pure (BoundaryPage (reverse acc) next visited)
            stopped = done (Just (cursorAt position))
        case position of
          SearchFrom index
            | visited >= limit → stopped
            | otherwise → case memberFrom index of
                Nothing → done Nothing
                Just (found, Nothing) → page started (visited + 1) count acc (SearchFrom (found + 1))
                Just (found, Just range) → page started visited count acc (AtFace found range (rangeLowest range) 0)
          AtFace index range box face
            | visited >= limit || count >= limit → stopped
            | otherwise → do
                let one = do
                      upper ← boxUpper range box
                      partAt box upper >>= \case
                        Just part | partKnown part → do
                          found ← boxFace part (directions !! face)
                          forM_ found (const (spend (ChargeOutput boundaryFaceBytes)))
                          pure (found, upper, True)
                        _ → pure (Nothing, upper, False)
                result ← if started then attempt one else Just <$> one
                case result of
                  Nothing → stopped
                  Just (found, upper, listed) → do
                    let acc' = maybe acc (: acc) found
                        count' = if isJust found then count + 1 else count
                    if listed && face + 1 < length directions
                      then page True visited count' acc' (AtFace index range box (face + 1))
                      else
                        page True (visited + 1) count' acc' $
                          maybe (SearchFrom (index + 1)) (\next → AtFace index range next 0) (followingBox range box upper)
  page False 0 (0 ∷ Int) [] start
  where
    -- the face number of a cursor that has yet to find its member
    searching = -1
    inside range (BoxKey z y x) =
      let (x1, y1, z1) = rangeUpper range
          BoxKey z0 y0 x0 = rangeLowest range
       in x >= x0 && x < x1 && y >= y0 && y < y1 && z >= z0 && z < z1

-- | Where a rebuilt boundary page is: looking for a member box, or at a face of a grid box of one.
data BoundaryPosition
  = SearchFrom !Int
  | AtFace !Int !CellRange !BoxKey !Int

-- | One face of a known box, when its void does not continue across it into its own class.
boxFace ∷ Part → (Axis, Bool) → M (Maybe BoundaryFace)
boxFace (Part lowest upper root _) (axis, up) = do
  here ← cellNow (boxTile lowest)
  let openings = openingsOf here
      family = familyAxes lowest (`onAxis` upper) openings
      low = keyAlong axis lowest
      high = onAxis axis upper
      whole a = (toInteger (keyAlong a lowest), toInteger (onAxis a upper))
      rangeWith (lo, hi) =
        let pick a = if a == axis then (toInteger lo, toInteger hi) else whole a
            (xa, xb) = pick AxisX
            (ya, yb) = pick AxisY
            (za, zb) = pick AxisZ
         in CellRange xa xb ya yb za zb
      kind = case (axis, up) of
        (AxisX, False) → WallFace West
        (AxisX, True) → WallFace East
        (AxisY, False) → WallFace North
        (AxisY, True) → WallFace South
        (AxisZ, False) → BottomFace
        (AxisZ, True) → TopFace
      layer = rangeWith (if up then (high - 1, high) else (low, low + 1))
      beyond = if up then high else low - 1
      step = if up then 1 else -1
      familyBit = case axis of
        AxisX → 1
        AxisY → 2
        AxisZ → 4
  if family .&. familyBit /= 0
    -- each level of a family is a void of its own, closed to the next: every level has the face
    then pure (Just (BoundaryFace (rangeWith (low, high)) kind (AcrossTiles (rangeWith (low + step, high + step)) AcrossOtherVoid)))
    else
      if beyond < bottomLevel || beyond >= topExclusive
        then pure (Just (BoundaryFace layer kind AcrossLimit))
        else do
          -- the layer of tiles that touches the face holds one content: it lies in one box
          let other = boxTile (setAlong axis beyond lowest)
              near = boxTile (setAlong axis (if up then high - 1 else low) lowest)
          there ← cellNow other
          let theirs = openingsOf there
              listed content = Just (BoundaryFace layer kind (AcrossTiles (rangeWith (beyond, beyond + 1)) content))
          if null (cellComponents theirs)
            then pure (listed AcrossSolid)
            else
              if connects near openings other theirs
                then do
                  node ← nodeOf other there 0
                  theirRoot ← traverse (fmap fst . findRoot) node
                  pure (if theirRoot == Just root then Nothing else listed AcrossOtherVoid)
                else pure (listed AcrossOtherVoid)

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
  voidKnown ← knownVoid tile now
  if occupiedNow now
    then do
      solid ← solidKnown env tile now (voidKnown == VoidKnown)
      pure (CellKnowledge (if solid then SolidKnown else SolidUnknown) voidKnown)
    else pure (CellKnowledge NoSolid voidKnown)

knownVoid ∷ TileCoord → CellNow → M VoidKnowledge
knownVoid tile now = nodeOf tile now 0 >>= \case
  Nothing → pure NoVoidHere
  Just node → (\k → if k then VoidKnown else VoidUnknown) <$> nodeKnown node

-- | Whether a solid tile is exposed, over positive area, to known empty space:
-- its own void when that is known (the surface of a ramp faces it), a known
-- neighbour whose portal lies over the tile's solid face section, or the sky
-- above the top level.
solidKnown ∷ Env → TileCoord → CellNow → Bool → M Bool
solidKnown env tile now ownKnown
  | ownKnown = pure True
  -- over a function source a face whose neighbour needs a chunk not supplied waits for the others: any one may show the solid exposed,
  -- and only when none does is the chunk asked for
  | isFunctionEnv env = eachFace Nothing cellFaces
  | otherwise = anyM exposedOn cellFaces
  where
    eachFace missing [] = maybe (pure False) (stopWith . StopMissing) missing
    eachFace missing (face : faces) = awaitingChunk (exposedOn face) >>= \case
      Right True → pure True
      Right False → eachFace missing faces
      Left k → eachFace (Just (fromMaybe k missing)) faces
    ours = openingsOf now
    exposedOn face = case neighbourTile face tile of
      Left _
        | face == TopFace → pure (sum [openingArea (portalOpening p) | p ← portalsOn TopFace ours] < 1)
        | otherwise → pure False
      -- over a function source a face the cell opens entirely exposes no solid, and its neighbour's ground is not asked for
      Right _ | isFunctionEnv env && sum [openingArea (portalOpening p) | p ← portalsOn face ours] >= 1 → pure False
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
                then nodeOf nb other index >>= \case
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
        -- what 'inspectHead' accepts: a zero marker only where a closure has finished one
        Just (RecTodo (Todo _ done))
          | done == 0 && hRebuilt hdr && hConsumed hdr > 0 → pure (Just Expanded)
          | done == 1 → pure (Just Unseen)
          | done > 1 && done < edgeCount → pure (Just Pending)
        -- a chunk's is unseen until its first update moves its position
        Just (RecChunkTodo todo)
          | not (chunkTodoPlausible todo) → corrupt (MalformedRecord (KeyTodo seqNo))
          | chunkTodoLeft todo == compareBits (chunkTodoFaces todo) && chunkTodoAt todo == 0 → pure (Just Unseen)
          | otherwise → pure (Just Pending)
        -- one that heads a list is pending, its own work held to today's rules; the list is not read
        Just (RecOwed own _)
          | isFunctionEnv env && ownPlausible own → pure (Just Pending)
        Nothing → corrupt (MissingObligation seqNo)
        Just _ → corrupt (MalformedRecord (KeyTodo seqNo))

-- | What the records say of a chunk of a function source.
data ChunkState
  = -- | Neither asked for nor processed.
    ChunkUnrecorded
  | -- | Asked for, and not processed.
    ChunkWanted
  | -- | Recorded as processed.
    ChunkProcessed
  deriving stock (Eq, Show)

-- | Whether a chunk is wanted, recorded as processed, or neither. A record of either kind for a region that has no chunk is refused
-- ('refuseBelow').
queryChunk ∷ Env → Provider → RegionCoord → Observed ChunkState
queryChunk env prov region = runQuery env prov $
  getRec (KeyProcessed region) >>= \case
    Just (RecProcessed _) → ChunkProcessed <$ refuseBelow region
    Just _ → corrupt (MalformedRecord (KeyProcessed region))
    Nothing →
      getRec (KeyWanted region) >>= \case
        Just RecWanted → ChunkWanted <$ refuseBelow region
        Nothing → pure ChunkUnrecorded
        Just _ → corrupt (MalformedRecord (KeyWanted region))

-- | One page of the wanted chunks, ascending by region.
data WantedPage = WantedPage
  { wantedChunks ∷ ![RegionCoord]
  , wantedAfter ∷ !(Maybe RegionCoord)
  -- ^ Where the next page starts, after this region: the last of a full page. 'Nothing' once no wanted chunk is left beyond the
  -- page.
  }
  deriving stock (Eq, Show)

-- | The wanted chunks after a region (from the first, given none), at most the size given, ascending by region. Each is one
-- ordered read, and its output is charged. A size below one reads nothing and answers the position it was given.
queryWanted ∷ Env → Provider → Maybe RegionCoord → Int → Observed WantedPage
queryWanted env prov after size = runQuery env prov (go start size [])
  where
    -- every processed chunk's key is below every wanted one's
    start = Just (maybe (KeyProcessed (RegionCoord maxBound maxBound maxBound)) KeyWanted after)
    go _ n acc
      | n <= 0 = pure (WantedPage (reverse acc) (case acc of r : _ → Just r; [] → after))
    go from n acc =
      nextRecord from >>= \case
        Just (key@(KeyWanted r), RecWanted) → do
          refuseBelow r
          spend (ChargeOutput (keyBytes key))
          go (Just key) (n - 1) (r : acc)
        Just (key@(KeyWanted _), _) → corrupt (MalformedRecord key)
        _ → pure (WantedPage (reverse acc) Nothing)
