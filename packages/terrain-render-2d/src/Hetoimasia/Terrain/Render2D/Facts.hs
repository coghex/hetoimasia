-- | The immutable terrain facts a plan reads, the three-way answer they give
-- (known air, known solid, unavailable) and the demand that names what is
-- missing.
--
-- == Authority and availability
--
-- Cell values come from the ground ('FactsGround') and the retained 'Changes'
-- (TRA-2), the same authority every other consumer reads. Whether a cell may
-- be /shown/ is a separate fact the residency owner supplies as an
-- 'Availability': which horizontal chunks (16 x 16 columns) are published and,
-- for each, which half-open intervals of levels are ready. A level in no ready
-- interval is /unavailable/, which is neither air nor solid: nothing is
-- invented for it, a decision that needs it is reported as incomplete, and
-- the demand names it. 'AllKnown' declares every level of every chunk ready.
--
-- A chunk absent from a 'KnownIntervals' map is wholly unavailable, including
-- its column summaries. A chunk present in the map has its column summaries
-- published, so an empty column of such a chunk is /known/ empty
-- ('SurfaceAbsent'); a column whose highest solid cell lies in an unready
-- interval is 'SurfaceUnavailable'.
--
-- Levels outside the supported range hold nothing and are known air: the world
-- ends there, and nothing wraps or clamps.
--
-- == Generated ground
--
-- The ground is a recipe's 'Source', which answers every read, or a
-- 'HeldGround': a function source with the chunks its caller holds. A ready
-- level whose read needs a chunk the ground does not hold is 'FUnknown', as an
-- unready one is: never air and never solid. A retained change that fixes its
-- own cell answers without the chunk.
--
-- The caller may state the sky level of chosen columns: the level at and above
-- which the column's untouched ground is air. A stated column is read without
-- the chunks at or above that level, so its highest solid cell can be known
-- without holding the sky. The level is the game's promise, as its sky-level
-- function is, and a wrong one gives a wrong picture. No reader here calls the
-- game's sky-level function or its chunk function.
--
-- == Cost
--
-- 'columnFacts' answers a window of one column as runs over the source's
-- intervals and the availability's, so a long gap of air, solid or removed
-- cells is one run however many levels it spans. Generated ground is read one
-- chunk's levels at a time, and the levels of a chunk it does not hold one by
-- one, at most 32 a chunk; the range limit bounds both.
--
-- State, ownership and lifetime: none. The caller owns the ground, changes and
-- availability values; a 'TerrainFacts' only names them and never mutates
-- them. It owns no thread or resource.
module Hetoimasia.Terrain.Render2D.Facts
  ( -- * Versions
    Versions (..)

    -- * Chunks and availability
  , ChunkKey (..)
  , chunkOfColumn
  , chunkColumns
  , regionOfLevel
  , Availability (..)
  , mkAvailability
  , unknownPieces

    -- * Facts
  , FactsGround (..)
  , TerrainFacts (..)
  , FKind (..)
  , FRun (..)
  , columnFacts
  , kindAt
  , SurfaceResult (..)
  , surfaceAt

    -- * Demand
  , ChunkDemand (..)
  , Demand (..)
  , emptyDemand
  , demandFrom
  , demandIntervalCount
  ) where

import Data.Int (Int64)
import Data.List (sortOn)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import Hetoimasia.Terrain.Cell
import Hetoimasia.Terrain.Changes (Changes)
import Hetoimasia.Terrain.Coordinate (AxisCoord, RegionCoord (..), TileCoord (..), axisFromInteger, axisValue)
import Hetoimasia.Terrain.Generated (GroundFailure (..), HeldGround, heldGroundLevels, statedSky)
import Hetoimasia.Terrain.Query
import Hetoimasia.Terrain.Shape (ShapeKey)
import Hetoimasia.Terrain.Source (Source)

-- | The three version identities one coherent plan carries: the arena
-- incarnation, the content revision and the residency generation. The caller
-- supplies them; a plan and a pick refuse inputs whose versions differ.
data Versions = Versions
  { versionArena ∷ !Word64
  , versionContent ∷ !Word64
  , versionResidency ∷ !Word64
  }
  deriving stock (Eq, Ord, Show)

-- | A horizontal storage chunk: 16 columns on each axis, by floor division.
data ChunkKey = ChunkKey !Int64 !Int64
  deriving stock (Eq, Ord, Show)

-- | The chunk holding a column.
chunkOfColumn ∷ Column → ChunkKey
chunkOfColumn column = ChunkKey (axisValue (columnX column) `div` 16) (axisValue (columnY column) `div` 16)

-- | The columns of a chunk are the 16 x 16 tile coordinates that floor-divide
-- to its key: the lowest X and Y, so a caller can reason about seams.
chunkColumns ∷ ChunkKey → ((Integer, Integer), (Integer, Integer))
chunkColumns (ChunkKey cx cy) = ((lo cx, lo cx + 15), (lo cy, lo cy + 15))
  where
    lo c = toInteger c * 16

-- | The vertical region key (32 levels, floor division) holding a level.
regionOfLevel ∷ Integer → Integer
regionOfLevel level = level `div` 32

-- | Which levels are ready, per chunk. Intervals are half-open @[lo, hi)@.
data Availability
  = -- | Every level of every chunk is ready.
    AllKnown
  | -- | Only the listed intervals of the listed chunks are ready. Built by
    -- 'mkAvailability', which keeps each list sorted, disjoint and coalesced
    -- so that a seam between two adjacent ready intervals is invisible.
    -- Each chunk's intervals are keyed by their first level, so a query visits
    -- only the intervals that meet its window, never the others.
    KnownIntervals !(Map.Map ChunkKey (Map.Map Integer Integer))
  deriving stock (Eq, Show)

-- | The availability of the listed intervals. A chunk listed with no interval
-- is published with no ready level (its summaries are known).
mkAvailability ∷ [(ChunkKey, [ZRange])] → Availability
mkAvailability entries =
  KnownIntervals
    ( Map.map Map.fromDistinctAscList $
        Map.fromListWith
          (\new old → merge (old <> new))
          [(key, merge [(zRangeLo r, zRangeHi r) | r ← ranges]) | (key, ranges) ← entries]
    )
  where
    merge = coalesce . sortOn fst
    coalesce ((a, b) : (c, d) : rest)
      | c <= b = coalesce ((a, max b d) : rest)
    coalesce (x : rest) = x : coalesce rest
    coalesce [] = []

-- | The pieces of @[lo, hi)@ that are not ready in a chunk, ascending.
unknownPieces ∷ Availability → ChunkKey → Integer → Integer → [(Integer, Integer)]
unknownPieces availability key lo hi = [(a, b) | (a, b, False) ← pieces availability key lo hi]

-- The whole of @[lo, hi)@ partitioned into ready and unready pieces.
pieces ∷ Availability → ChunkKey → Integer → Integer → [(Integer, Integer, Bool)]
pieces _ _ lo hi | lo >= hi = []
pieces AllKnown _ lo hi = [(lo, hi, True)]
pieces (KnownIntervals chunks) key lo hi = go lo relevant
  where
    -- The intervals meeting @[lo, hi)@: the one that starts before @lo@ and
    -- reaches it, then those that start inside. The rest of the chunk's
    -- intervals are never visited, however many there are.
    intervals = Map.findWithDefault Map.empty key chunks
    relevant =
      [(a, b) | Just (a, b) ← [Map.lookupLT lo intervals], b > lo]
        <> Map.toAscList (Map.takeWhileAntitone (< hi) (Map.dropWhileAntitone (< lo) intervals))
    go from _ | from >= hi = []
    go from [] = [(from, hi, False)]
    go from ((a, b) : rest)
      | b <= from = go from rest
      | a >= hi = [(from, hi, False)]
      | a > from = (from, a, False) : go a ((a, b) : rest)
      | otherwise = let end = min b hi in (from, end, True) : go end rest

-- | The untouched ground the facts read.
data FactsGround
  = -- | A recipe, which answers every read.
    RecipeGround !Source
  | -- | Generated ground: the chunks the caller holds, and the sky levels it
    -- states, by column; there may be none. A stated level outside the ground's
    -- stated levels is ignored, and its column reads as one with none stated.
    -- The map alone states them: a sky level the ground was given with
    -- 'statedSky' does not count here.
    -- The levels are worked out by the caller beforehand: a reader only looks
    -- them up.
    GeneratedGround !HeldGround !(Map.Map Column Integer)

-- | The immutable inputs a plan reads: the version identities, the ground
-- and retained changes and what is ready. The caller changes the versions when
-- any of the others changes, the chunks held and the sky levels stated
-- included.
data TerrainFacts = TerrainFacts
  { factsVersions ∷ !Versions
  , factsGround ∷ !FactsGround
  , factsChanges ∷ !Changes
  , factsAvailability ∷ !Availability
  }

-- | What one level of one column holds, as far as the facts say.
data FKind
  = -- | Not ready: neither air nor solid.
    FUnknown
  | -- | Known air.
    FAir
  | -- | Known solid of a material and a /world/ shape key.
    FSolid !MaterialId !ShapeKey
  | -- | Known solid of exact corner contents, which name no one material, and
    -- its /world/ shape key.
    FExact !CornerContents !ShapeKey
  deriving stock (Eq, Show)

-- | A maximal stretch of one kind, @[lo, hi)@.
data FRun = FRun
  { runLo ∷ !Integer
  , runHi ∷ !Integer
  , runKind ∷ !FKind
  }
  deriving stock (Eq, Show)

-- | The runs of one column over @[lo, hi)@, covering it exactly with no gap
-- and no two adjacent equal kinds, or the query refusal. Levels outside the
-- supported range are air, and a ready level whose chunk generated ground needs
-- and does not hold is unknown. The query limits apply to each ready piece; a
-- stretch of unknown levels counts as one run.
columnFacts ∷ QueryLimits → TerrainFacts → Column → Integer → Integer → Either QueryError [FRun]
columnFacts limits facts column lo hi
  | lo >= hi = Right []
  | otherwise = coalesceRuns . concat <$> traverse piece spans
  where
    worldLo = negate (2 ^ (62 ∷ Int))
    worldHi = 2 ^ (62 ∷ Int)
    key = chunkOfColumn column
    spans =
      [(lo, min hi worldLo, False) | lo < worldLo]
        <> [(max lo worldLo, min hi worldHi, True) | max lo worldLo < min hi worldHi]
        <> [(max lo worldHi, hi, False) | hi > worldHi]
    -- A void piece is air; an in-world piece is split by what is ready.
    piece (a, b, False) = Right [FRun a b FAir | a < b]
    piece (a, b, True) = concat <$> traverse known (pieces (factsAvailability facts) key a b)
    known (a, b, False) = Right [FRun a b FUnknown]
    known (a, b, True) = case factsGround facts of
      RecipeGround source → over a b (fmap (map foundRun) . columnRuns limits source (factsChanges facts) column)
      GeneratedGround held skies → heldFacts limits (fst (groundOf held skies column)) (factsChanges facts) column a b

-- Read @[a, b)@ as a checked interval; one with no supported level is air.
over ∷ Integer → Integer → (ZRange → Either QueryError [FRun]) → Either QueryError [FRun]
over a b ask = either (const (Right [FRun a b FAir])) ask (mkZRange a b)

foundRun ∷ Run → FRun
foundRun (Run range cell) = FRun (zRangeLo range) (zRangeHi range) (kindOf cell)

kindOf ∷ Cell → FKind
kindOf cell = case cellOccupant cell of
  Nothing → FAir
  Just (UniformMaterial material, key) → FSolid material key
  Just (PerCornerMaterials contents, key) → FExact contents key

-- The ground one column is read over, and the level at and above which that
-- ground is air: the sky level stated for the column when one inside the stated
-- levels is, and the highest stated level otherwise. The ground is always read
-- with that level, so one its maker gave it with 'statedSky' is not kept.
groundOf ∷ HeldGround → Map.Map Column Integer → Column → (HeldGround, Integer)
groundOf held skies column = (statedSky sky held, sky)
  where
    (lowest, highest) = heldGroundLevels held
    sky = case Map.lookup column skies of
      Just level | lowest <= level && level <= highest → level
      _ → highest

-- The runs of one ready piece over generated ground, under the query limits a
-- recipe's column read applies. The piece is read one chunk's levels at a time;
-- where that read names a chunk the ground does not hold, its levels are read
-- one by one, because a retained change may fix some of them.
heldFacts ∷ QueryLimits → HeldGround → Changes → Column → Integer → Integer → Either QueryError [FRun]
heldFacts limits ground changes column lo hi
  | hi - lo > toInteger (limitRangeLevels limits) = Left (RangeTooLarge (hi - lo) (limitRangeLevels limits))
  | otherwise = do
      runs ← coalesceRuns . concat <$> traverse chunkLevels (slices lo)
      if null (drop bound runs) then Right runs else Left (TooManyRuns bound)
  where
    bound = max 0 (limitReturnedRuns limits)
    slices a
      | a >= hi = []
      | otherwise = let b = min hi ((regionOfLevel a + 1) * 32) in (a, b) : slices b
    chunkLevels (a, b) = over a b $ \range → case columnRuns limits ground changes column range of
      Right runs → map foundRun <$> runs
      Left _ → Right [FRun z (z + 1) (levelKind z) | z ← [a .. b - 1]]
    levelKind z = case axisFromInteger z of
      Left _ → FAir
      Right level → either (const FUnknown) kindOf (cellAt ground changes (TileCoord (columnX column) (columnY column) level))

coalesceRuns ∷ [FRun] → [FRun]
coalesceRuns (FRun a b k : FRun c d l : rest)
  | b == c && k == l = coalesceRuns (FRun a d k : rest)
coalesceRuns (x : rest) = x : coalesceRuns rest
coalesceRuns [] = []

-- | The kind a run list gives one level. A level the list does not cover is
-- reported unavailable, never air.
kindAt ∷ [FRun] → Integer → FKind
kindAt runs level = case [k | FRun a b k ← runs, a <= level, level < b] of
  (k : _) → k
  [] → FUnknown

-- | The highest remaining solid cell of a column, as the facts allow.
data SurfaceResult
  = -- | The highest remaining solid level.
    SurfacePresent !AxisCoord
  | -- | A known empty column.
    SurfaceAbsent
  | -- | Its facts are not ready: not a known empty column. The chunk and the
    -- level (when the column has a solid cell at all) that are missing.
    SurfaceUnavailable !ChunkKey !(Maybe AxisCoord)
  deriving stock (Eq, Show)

-- | The followed surface of a column. The highest cell is taken from the
-- ground and retained changes together, and is reported only if its level is
-- ready. Over generated ground the read goes down from the column's sky level,
-- and where it needs a chunk the ground does not hold the surface is
-- unavailable at the highest level of that chunk the read could reach, so a
-- demand for that level names the chunk.
surfaceAt ∷ TerrainFacts → Column → SurfaceResult
surfaceAt facts column = case factsGround facts of
  RecipeGround source → found (highestOccupied source (factsChanges facts) column)
  GeneratedGround held skies →
    let (ground, sky) = groundOf held skies column
     in either (SurfaceUnavailable key . missing sky) found (highestOccupied ground (factsChanges facts) column)
  where
    found = \case
      Just occupied
        | ready (toInteger (axisValue (occupiedLevel occupied))) → SurfacePresent (occupiedLevel occupied)
        | otherwise → SurfaceUnavailable key (Just (occupiedLevel occupied))
      Nothing
        | published → SurfaceAbsent
        | otherwise → SurfaceUnavailable key Nothing
    -- The ground is air at and above its sky level, so a chunk the read lacks
    -- holds a level below it.
    missing sky = \case
      ChunkNeeded (RegionCoord _ _ region) → either (const Nothing) Just (axisFromInteger (min (sky - 1) (toInteger region * 32 + 31)))
      -- 'groundOf' reads no column with a sky level outside the stated levels.
      SkyLevelOutside _ → Nothing
    key = chunkOfColumn column
    availability = factsAvailability facts
    ready level = null (unknownPieces availability key level (level + 1))
    published = case availability of
      AllKnown → True
      KnownIntervals chunks → Map.member key chunks

-- | What one chunk is missing: explicit half-open level intervals, ascending
-- and coalesced, and the vertical region keys (32 levels) they touch.
data ChunkDemand = ChunkDemand
  { demandChunk ∷ !ChunkKey
  , demandIntervals ∷ ![(Integer, Integer)]
  , demandRegions ∷ ![Integer]
  }
  deriving stock (Eq, Show)

-- | The missing facts of a plan or a camera, ascending by chunk. It names
-- spatial keys only: coalescing, admission and execution belong to the
-- residency owner.
newtype Demand = Demand {demandChunks ∷ [ChunkDemand]}
  deriving stock (Eq, Show)

emptyDemand ∷ Demand
emptyDemand = Demand []

-- | The demand for the listed @(chunk, lo, hi)@ intervals: intervals merged
-- per chunk, regions derived.
demandFrom ∷ [(ChunkKey, Integer, Integer)] → Demand
demandFrom wants = Demand [chunkDemand key (merge ranges) | (key, ranges) ← Map.toAscList grouped]
  where
    grouped = Map.fromListWith (<>) [(key, [(lo, hi)]) | (key, lo, hi) ← wants, lo < hi]
    merge = coalesce . sortOn fst
    coalesce ((a, b) : (c, d) : rest)
      | c <= b = coalesce ((a, max b d) : rest)
    coalesce (x : rest) = x : coalesce rest
    coalesce [] = []
    chunkDemand key intervals =
      ChunkDemand
        { demandChunk = key
        , demandIntervals = intervals
        , demandRegions = mergeRegions (concat [[regionOfLevel a .. regionOfLevel (b - 1)] | (a, b) ← intervals])
        }
    mergeRegions = foldr insertAscending []
    insertAscending r rs = if r `elem` rs then rs else r : rs

-- | The number of intervals a demand names, for a caller's bound.
demandIntervalCount ∷ Demand → Int
demandIntervalCount (Demand chunks) = sum [length (demandIntervals chunk) | chunk ← chunks]
