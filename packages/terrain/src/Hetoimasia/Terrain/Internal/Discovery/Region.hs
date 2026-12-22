-- | What #661's discovery model knows of every cell of one region, compressed (#690): the answers
-- 'Hetoimasia.Terrain.Internal.Discovery.Core.queryCell' gives over a 16 x 16 x 32 region, found
-- without evaluating cells one at a time where the answer cannot vary.
--
-- = Why the answer is uniform where it is
--
-- A cell's knowledge is a function of what it and its six face neighbours hold now (an air run, a
-- cell narrowed to a corner mask, or the source cell), the nodes of their voids (an air run's node,
-- a narrowed cell's own node, or the source component's key) and whether each node's class is known. The compiled connectivity describes the source by a
-- lattice of boxes: inside a box every cell has the same kind of content and its void belongs to
-- the same class, with the same key unless the box keeps a coordinate as a component parameter. So
-- two cells whose own box and neighbours' boxes agree, with no edit at or beside them and no
-- parameter telling their keys apart, have the same answer.
--
-- 'planRegionKnowledge' partitions the region by that rule, from the compiled connectivity and the
-- runs of the region's columns and of the 64 columns beside it ('regionColumns',
-- 'regionHaloColumns'), read by the caller from one committed version over 'regionReadLevels' (the
-- region's levels and one beyond each end):
--
-- * the columns into /classes/ with identical inputs: the same lattice intervals for the column and
--   its four side neighbours, no run in any of the five over the levels read, and the
--   column's own coordinate wherever a box there keeps it as a parameter. A column with an edit in
--   it or beside it is a class of its own;
-- * each class's levels into /pieces/, bounded by the lattice's Z cuts and, for a class of its own,
--   the ends of every run of the five columns. In a piece every cell but the first and the
--   last has the same inputs, its up and down neighbours included, so a piece is evaluated at its
--   first cell, one interior cell and its last cell. A piece in a box whose components keep the
--   level as a parameter (stacked non-flat cells, a component per level), and a piece inside a run
--   of narrowed cells in the column or beside it (equal masks of adjacent levels share a run and keep
--   separate voids, so their knowledge can differ from level to level), is evaluated at every level
--   ('planPerLevelTiles' counts those evaluations apart).
--
-- The caller evaluates 'queryCell' at 'planTiles', in order, against the same committed version, and
-- 'assembleRegionKnowledge' coalesces each class's runs and keeps one copy of each distinct column: a
-- region whose answer is uniform is one class of one run.
--
-- = Over a function source
--
-- There is no lattice, and the void of an untouched cell is open sky or its chunk's pocket. 'planRegionKnowledgeOf' evaluates every
-- level of every column there ('planRegionKnowledgeCells') and needs no chunk. 'planRegionColumns' plans by runs, from the chunks the
-- environment was supplied, every column on its own: two columns of the same content may lie in different pockets, so no column
-- shares an answer with another. A column's 32 levels are cut
--
-- * where its own ground changes, and that of the four columns beside it: at the ends of a chunk's runs, at the column's sky level
--   (open sky is another space than covered air of the same content) and at the lowest and the highest stated level;
-- * at the ends of the runs of edits of the five columns.
--
-- Inside such a piece the cell holds one content and lies in one space: air cells above one another in one chunk are one pocket, and
-- a region is one chunk. Each of the four sides shows one content and one space, and the cells above and below hold the cell's own
-- content at every level but the first and the last. So a piece is evaluated at its first cell, one interior cell and its last cell,
-- which holds of a full block and of air. A piece where one of the five columns holds a slope is evaluated at every level, since two
-- stacked slopes can be two pockets, and so is one inside a run of edits of any kind but air. Edits whose obligations are unfinished
-- change none of this: what is known of a space is the same for every level that names it.
--
-- A column needs its own chunk and those of the columns beside it, on the region's level. One that was not supplied is named, never
-- guessed ('Left'), so a caller can plan a region with a few chunks at a time; 'planOfColumns' makes the plan of all its columns.
--
-- = What a plan costs
--
-- Nothing here reads a record. The plan is arithmetic on the connectivity, or the supplied chunks, and the runs it is given;
-- its size grows with the lattice cuts or the ground's runs, the edits and the parameterised boxes inside the region,
-- never with its 8,192 cells otherwise. State, ownership and lifetime: none; every value is immutable.
module Hetoimasia.Terrain.Internal.Discovery.Region
  ( -- * What a plan reads
    regionColumns
  , regionHaloColumns
  , regionReadLevels

    -- * The plan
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

    -- * The compressed answer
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

import Control.Monad (guard)
import Data.Bits (testBit, (.|.))
import Data.Int (Int64)
import qualified Data.IntMap.Strict as IntMap
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word8)
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Changes (Replacement (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisFromInteger, axisMaxValue, axisMinValue, axisValue, columnSize, regionLevels)
import Hetoimasia.Terrain.Internal.Connectivity.Index (Connectivity (..), Node (..), cutIndex, latticeSize)
import Data.Maybe (catMaybes, fromMaybe)
import Hetoimasia.Terrain.Internal.Discovery.Core (CellKnowledge (..), Env, Recipe (..), SolidKnowledge (..), VoidKnowledge (..), envRecipe, regionGround)
import Hetoimasia.Terrain.Internal.Generated (regionSupported)
import Hetoimasia.Terrain.Internal.Discovery.Records (RunBody (..), RunValue (..), plainRun)

-- ---------------------------------------------------------------------------
-- What a plan reads

-- | The region's own 256 columns, row by row (local index @y * 16 + x@). A region whose cells are
-- not all supported tiles yields only the columns that are.
regionColumns ∷ RegionCoord → [Column]
regionColumns region =
  [ column
  | cy ← [0 .. side - 1]
  , cx ← [0 .. side - 1]
  , Just column ← [columnAt (x0 + cx) (y0 + cy)]
  ]
  where
    (x0, y0, _) = regionOrigin region

-- | The columns beside the region that its cells' side faces touch: the column west and east of each
-- row and north and south of each column (at most 64; those past the supported range do not exist).
regionHaloColumns ∷ RegionCoord → [Column]
regionHaloColumns region =
  [ column
  | (x, y) ←
      [(x0 - 1, y0 + i) | i ← [0 .. side - 1]]
        <> [(x0 + side, y0 + i) | i ← [0 .. side - 1]]
        <> [(x0 + i, y0 - 1) | i ← [0 .. side - 1]]
        <> [(x0 + i, y0 + side) | i ← [0 .. side - 1]]
  , Just column ← [columnAt x y]
  ]
  where
    (x0, y0, _) = regionOrigin region

-- | The levels a plan needs the runs of, @[lo, hi)@: the region's 32 and one beyond each end, within
-- the supported range.
regionReadLevels ∷ RegionCoord → (Int64, Int64)
regionReadLevels region =
  let (_, _, z0) = regionOrigin region
   in (fromInteger (max axisMinValue (z0 - 1)), fromInteger (min (axisMaxValue + 1) (z0 + levels + 1)))

-- ---------------------------------------------------------------------------
-- The plan

-- | How a region's knowledge is found: its column classes, each class's pieces, and the tiles to
-- evaluate. The constructor is private.
data KnowledgePlan = KnowledgePlan
  { kpRegion ∷ !RegionCoord
  , kpClassOf ∷ ![Int]
  -- ^ The class of each local column, by local index @y * 16 + x@.
  , kpClasses ∷ ![ClassPlan]
  }
  deriving stock (Eq, Show)

-- | One class: the column evaluated for all of it, and its pieces in ascending order, covering the
-- region's 32 levels exactly.
data ClassPlan = ClassPlan
  { cpColumn ∷ !(Integer, Integer)
  , cpPieces ∷ ![Piece]
  }
  deriving stock (Eq, Show)

-- | A piece of levels @[lo, hi)@.
data Piece
  = -- | Every level has its own components: each is evaluated.
    PerLevel !Int64 !Int64
  | -- | The first, one interior and the last level are evaluated; the interior answer is every
    -- interior level's.
    Span !Int64 !Int64
  deriving stock (Eq, Show)

-- | What a class's evaluation looks like before the answers come back.
data Signature
  = -- | A column with an edit in it or beside it: a class of its own.
    Own !Integer !Integer
  | -- | The lattice intervals of the column and its west, east, north and south neighbours, and
    -- the column's coordinates where a box keeps one as a parameter.
    Shared ![(Maybe Int, Maybe Int)] !(Maybe Integer) !(Maybe Integer)
  deriving stock (Eq, Ord, Show)

-- | Plan a region from its environment and the runs, @[lo, hi)@ and what each does, that its columns and the
-- columns beside it hold over 'regionReadLevels' (a column absent from the map holds none). The runs
-- must be those of the committed version the answers will be evaluated against.
planRegionKnowledge ∷ Env → RegionCoord → Map Column [(Int64, Int64, Replacement)] → KnowledgePlan
planRegionKnowledge env region = planRegionKnowledgeOf env region . fmap (map (\(lo, hi, tag) → (lo, hi, plainRun tag)))

-- | 'planRegionKnowledge' over runs of every kind: air, a mask, an exact cell, or a level that reads
-- its source cell and names its void. Inside any run but air each level has its own void, so its
-- levels are evaluated one by one.
--
-- Over a function source there is no lattice to read, and this function needs no chunk: the plan is 'planRegionKnowledgeCells''s, cell by
-- cell, and for a region outside the supported coordinates one class with no piece: it evaluates no tile.
planRegionKnowledgeOf ∷ Env → RegionCoord → Map Column [(Int64, Int64, RunValue)] → KnowledgePlan
planRegionKnowledgeOf env region runs = case envRecipe env of
  Just recipe → planOverLattice (recipeConn recipe) region runs
  -- one class with no piece: nothing is evaluated, and no coordinate of the region is narrowed to a level
  Nothing → fromMaybe (KnowledgePlan region (replicate (fromInteger (side * side)) 0) [ClassPlan (x0, y0) []]) (planRegionKnowledgeCells region)
  where
    (x0, y0, _) = regionOrigin region

-- | The plan of a recipe's region, from its compiled lattice.
planOverLattice ∷ Connectivity → RegionCoord → Map Column [(Int64, Int64, RunValue)] → KnowledgePlan
planOverLattice conn region runs = KnowledgePlan region classOf (map plan representatives)
  where
    (nx, ny, _) = latticeSize conn
    (x0, y0, z0) = regionOrigin region
    z1 = z0 + levels
    (readLo, readHi) = regionReadLevels region
    -- the lattice interval of a coordinate on an axis, when the coordinate is supported
    indexOn cuts v
      | v < axisMinValue || v > axisMaxValue = Nothing
      | otherwise = cutIndex cuts (fromInteger v)
    xi = indexOn (cXCuts conn)
    yj = indexOn (cYCuts conn)
    zk = indexOn (cZCuts conn)
    axesAt i j k = maybe (0 ∷ Word8) nodeAxes (IntMap.lookup (i + nx * (j + ny * k)) (cNodeAt conn) >>= (`IntMap.lookup` cNodes conn))
    zIntervals = case (zk (toInteger readLo), zk (toInteger readHi - 1)) of
      (Just a, Just b) → [a .. b]
      _ → []
    -- the column and its four side neighbours, as coordinates
    fiveOf x y = [(x, y), (x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
    boxesOf x y = [(xi a, yj b) | (a, b) ← fiveOf x y]
    runsOf (x, y) = maybe [] (\column → Map.findWithDefault [] column runs) (columnAt x y)
    meeting (lo, hi, _) = hi > readLo && lo < readHi
    special x y = any (any meeting . runsOf) (fiveOf x y)
    signature (cx, cy) =
      let x = x0 + cx
          y = y0 + cy
          boxes = boxesOf x y
          axes = foldr (.|.) 0 [axesAt i j k | (Just i, Just j) ← boxes, k ← zIntervals]
       in if special x y
            then Own x y
            else Shared boxes (if testBit axes 0 then Just x else Nothing) (if testBit axes 1 then Just y else Nothing)
    locals = [(cx, cy) | cy ← [0 .. side - 1], cx ← [0 .. side - 1]]
    signatures = map signature locals
    -- classes numbered in the order their first column appears
    numbering = foldl (\acc sig → if Map.member sig acc then acc else Map.insert sig (Map.size acc) acc) Map.empty signatures
    classOf = [numbering Map.! sig | sig ← signatures]
    representatives =
      map snd . Map.toAscList $
        Map.fromListWith (\_ earlier → earlier) [(numbering Map.! sig, (x0 + cx, y0 + cy, sig)) | ((cx, cy), sig) ← zip locals signatures]
    plan (x, y, sig) = ClassPlan (x, y) (map piece (zip breaks (drop 1 breaks)))
      where
        cuts = [toInteger c | c ← Set.toAscList (Set.takeWhileAntitone (< fromInteger z1) (Set.dropWhileAntitone (<= fromInteger z0) (cZCuts conn)))]
        runEnds = case sig of
          Own {} → [toInteger e | col ← fiveOf x y, (lo, hi, _) ← runsOf col, e ← [lo, hi], toInteger e > z0, toInteger e < z1]
          Shared {} → []
        breaks = dedup (sort ([z0, z1] <> cuts <> runEnds))
        boxes = boxesOf x y
        -- A piece lies inside or outside each run, whose ends are breaks. Equal masks of
        -- adjacent levels share a run and keep separate voids, as do the levels of an exact run, so
        -- inside any run but air, in this column or beside it, the answer can differ from level to level.
        inMask a b = case sig of
          Own {} → or [True | col ← fiveOf x y, (lo, hi, RunValue body _) ← runsOf col, body /= BodyAir, toInteger lo <= a, b <= toInteger hi]
          Shared {} → False
        piece (a, b) =
          let levelParam = case zk a of
                Just k → any (\(mi, mj) → maybe False (\(i, j) → testBit (axesAt i j k) 2) ((,) <$> mi <*> mj)) boxes
                Nothing → False
           in (if levelParam || inMask a b then PerLevel else Span) (fromInteger a) (fromInteger b)

-- | The plan for a region of a history that holds a closure: every level of every column is
-- evaluated, since the lattice alone no longer says where two cells' answers agree. 'Nothing' for a
-- region outside the supported coordinates, which holds no tile: a region is wholly inside them or
-- wholly outside. 'planRegionKnowledge' and 'planRegionKnowledgeOf' are for a history with none.
planRegionKnowledgeCells ∷ RegionCoord → Maybe KnowledgePlan
planRegionKnowledgeCells region
  | all supported [(x0, side), (y0, side), (z0, levels)] =
      Just (KnowledgePlan region [0 .. fromInteger (side * side) - 1] (map plan [(x0 + cx, y0 + cy) | cy ← [0 .. side - 1], cx ← [0 .. side - 1]]))
  | otherwise = Nothing
  where
    (x0, y0, z0) = regionOrigin region
    -- compared before anything is narrowed to a coordinate
    supported (origin, extent) = origin >= axisMinValue && origin + extent - 1 <= axisMaxValue
    plan column = ClassPlan column [PerLevel (fromInteger z0) (fromInteger (z0 + levels))]

-- | One column's pieces, planned by 'planRegionColumns', and the region they are for. The constructor is private. It is evaluated in
-- full when it is made, so it keeps nothing of the chunks and runs it was planned from.
data ColumnPieces = ColumnPieces !RegionCoord !Column ![Piece]
  deriving stock (Eq, Show)

-- | Plan the columns asked for, each on its own and by runs, from the ground the environment was supplied and the runs of edits that
-- each column and the four beside it hold over 'regionReadLevels' (a column absent from the map holds none): their pieces, in the
-- order asked, or the first chunk that was not supplied. The runs must be those of the committed version the answers will be
-- evaluated against. The module's header says how a column is cut and why a piece needs so few evaluations.
--
-- In a region with a level between the stated ones a column needs its own chunk and the chunks that hold the columns west, east, at
-- the lower and at the higher y, looked for in that order, all on the region's own level; a column outside the supported coordinates
-- is no neighbour. Any other region needs none. Over a recipe every level of the columns asked is evaluated, as
-- 'planRegionKnowledgeCells' does, and in a region outside the supported coordinates none is.
planRegionColumns ∷ Env → RegionCoord → Map Column [(Int64, Int64, RunValue)] → [Column] → Either RegionCoord [ColumnPieces]
planRegionColumns env region runs
  | not (regionSupported region) = Right . map (\column → ColumnPieces region column [])
  | otherwise = maybe (Right . map (\column → ColumnPieces region column [PerLevel z0 z1])) (traverse . planned) (regionGround env region)
  where
    (_, _, origin) = regionOrigin region
    z0 = fromInteger origin
    z1 = fromInteger (origin + levels)
    planned groundOf column@(Column x y) = do
      let at dx dy = columnAt (toInteger (axisValue x) + dx) (toInteger (axisValue y) + dy)
          five = column : catMaybes [at (-1) 0, at 1 0, at 0 (-1), at 0 1]
      grounds ← traverse groundOf five
      let edits = concat [Map.findWithDefault [] c runs | c ← five]
          ends = [end | (lo, hi, _) ← edits, end ← [lo, hi], end > z0, end < z1]
          breaks = dedup (sort (z0 : z1 : ends <> concatMap fst grounds))
          -- the runs of levels whose voids may differ from one level to the next
          apart = [(lo, hi) | (lo, hi, RunValue body _) ← edits, body /= BodyAir] <> concatMap snd grounds
          piece a b
            | any (\(lo, hi) → lo <= a && b <= hi) apart = PerLevel a b
            | otherwise = Span a b
          pieces = zipWith piece breaks (drop 1 breaks)
      pure $! foldr seq (ColumnPieces region column pieces) pieces

-- | The tiles of a column to evaluate, ascending: those 'planTiles' lists for it in a plan it is part of.
columnTiles ∷ ColumnPieces → [TileCoord]
columnTiles (ColumnPieces _ column pieces) = classTiles (columnClass column pieces)

-- | The plan of a region from the pieces of all its columns, given in any order: each column a class of its own. 'Nothing' unless
-- each of the region's columns is there exactly once, planned for this region; so for a region outside the supported coordinates.
planOfColumns ∷ RegionCoord → [ColumnPieces] → Maybe KnowledgePlan
planOfColumns region given = do
  guard (regionSupported region && length given == length columns && and [planned == region | ColumnPieces planned _ _ ← given])
  classes ← traverse (\column → columnClass column <$> Map.lookup column held) columns
  pure (KnowledgePlan region (zipWith const [0 ..] columns) classes)
  where
    columns = regionColumns region
    held = Map.fromList [(column, pieces) | ColumnPieces _ column pieces ← given]

columnClass ∷ Column → [Piece] → ClassPlan
columnClass (Column x y) = ClassPlan (toInteger (axisValue x), toInteger (axisValue y))

-- | The region the plan is for.
planRegion ∷ KnowledgePlan → RegionCoord
planRegion = kpRegion

-- | The tiles to evaluate, in the order 'assembleRegionKnowledge' takes their answers.
planTiles ∷ KnowledgePlan → [TileCoord]
planTiles = concatMap classTiles . kpClasses

classTiles ∷ ClassPlan → [TileCoord]
classTiles (ClassPlan (x, y) pieces) =
  [ tile
  | z ← concatMap pieceLevels pieces
  , Right tile ← [TileCoord <$> axisFromInteger x <*> axisFromInteger y <*> axisFromInteger (toInteger z)]
  ]

-- | How many column classes the plan has.
planClasses ∷ KnowledgePlan → Int
planClasses = length . kpClasses

-- | How many pieces its classes have, in all.
planPieces ∷ KnowledgePlan → Int
planPieces kp = sum [length (cpPieces c) | c ← kpClasses kp]

-- | How many of 'planTiles' are in a piece that is evaluated at every level.
planPerLevelTiles ∷ KnowledgePlan → Int
planPerLevelTiles kp = sum [fromIntegral (b - a) | c ← kpClasses kp, PerLevel a b ← cpPieces c]

-- | The levels of a piece that are evaluated.
pieceLevels ∷ Piece → [Int64]
pieceLevels = \case
  PerLevel a b → [a .. b - 1]
  Span a b
    | b - a >= 3 → [a, a + 1, b - 1]
    | b - a == 2 → [a, a + 1]
    | otherwise → [a]

-- ---------------------------------------------------------------------------
-- The compressed answer

-- | The knowledge of every cell of one region: each distinct column's runs, @[lo, hi)@ in absolute
-- levels covering the region's 32 exactly, coalesced, and which of them each column has. A region
-- whose answer is uniform is one class of one run. The constructor is private.
data RegionKnowledge = RegionKnowledge
  { rkRegion ∷ !RegionCoord
  , rkClasses ∷ ![[(Int64, Int64, CellKnowledge)]]
  , rkColumns ∷ ![Int]
  -- ^ The class of each local column (@y * 16 + x@); empty when there is one class.
  }
  deriving stock (Eq, Show)

-- | Build the answer from a plan and the answers of 'planTiles', in order. 'Nothing' when the answers
-- do not match the plan's tiles in number, or when a class of the plan evaluates no level: the plan of a
-- region outside the supported coordinates over a function source.
assembleRegionKnowledge ∷ KnowledgePlan → [CellKnowledge] → Maybe RegionKnowledge
assembleRegionKnowledge kp answers0 = do
  (classRuns, rest) ← takeClasses (kpClasses kp) answers0
  if not (null rest) then Nothing else Just ()
  -- classes are told apart by their runs (keyed by an encoding: 'CellKnowledge' has no order)
  let keyOf runs = [(a, b, knowledgeKey k) | (a, b, k) ← runs]
      distinct = foldl (\acc runs → if Map.member (keyOf runs) acc then acc else Map.insert (keyOf runs) (Map.size acc, runs) acc) Map.empty classRuns
      renumber = [fst (distinct Map.! keyOf runs) | runs ← classRuns]
      classes = map snd (sortOn fst (Map.elems distinct))
      columns = [renumber !! c | c ← kpClassOf kp]
  pure (RegionKnowledge (kpRegion kp) classes (if length classes == 1 then [] else columns))
  where
    takeClasses [] answers = Just ([], answers)
    takeClasses (ClassPlan _ [] : _) _ = Nothing
    takeClasses (ClassPlan _ pieces : more) answers = do
      (runs, rest) ← takePieces pieces answers
      (others, rest') ← takeClasses more rest
      pure (coalesce runs : others, rest')
    takePieces [] answers = Just ([], answers)
    takePieces (p : ps) answers = do
      let n = length (pieceLevels p)
      if length (take n answers) < n then Nothing else Just ()
      let (mine, rest) = splitAt n answers
          runs = case (p, mine) of
            (PerLevel a _, _) → [(z, z + 1, k) | (z, k) ← zip [a ..] mine]
            (Span a b, [k]) → [(a, b, k)]
            (Span a b, [k0, k1]) → [(a, a + 1, k0), (a + 1, b, k1)]
            (Span a b, [k0, k1, k2]) → [(a, a + 1, k0), (a + 1, b - 1, k1), (b - 1, b, k2)]
            _ → []
      (others, rest') ← takePieces ps rest
      pure (runs <> others, rest')
    coalesce ((a, _, k) : (_, d, k') : more) | k == k' = coalesce ((a, d, k) : more)
    coalesce (r : more) = r : coalesce more
    coalesce [] = []

-- | Rebuild an answer from its parts (the inverse of the accessors, for a value decoded from a copy):
-- 'Nothing' unless every class covers the region's 32 levels with ordered, adjacent, coalesced runs,
-- there is at least one class, and the column map is empty for one class or names a class for each of
-- the 256 columns.
mkRegionKnowledge ∷ RegionCoord → [[(Int64, Int64, CellKnowledge)]] → [Int] → Maybe RegionKnowledge
mkRegionKnowledge region classes columns
  | null classes = Nothing
  | not (all covers classes) = Nothing
  | length classes == 1 && not (null columns) = Nothing
  | length classes > 1 && (toInteger (length columns) /= side * side || any (\c → c < 0 || c >= length classes) columns) = Nothing
  | otherwise = Just (RegionKnowledge region classes columns)
  where
    (_, _, z0) = regionOrigin region
    covers runs =
      not (null runs)
        && and [a < b | (a, b, _) ← runs]
        && and (zipWith (\(_, b, k) (c, _, k') → b == c && k /= k') runs (drop 1 runs))
        && (case runs of (a, _, _) : _ → toInteger a == z0; [] → False)
        && (case reverse runs of (_, b, _) : _ → toInteger b == z0 + levels; [] → False)

regionKnowledgeRegion ∷ RegionKnowledge → RegionCoord
regionKnowledgeRegion = rkRegion

-- | The distinct column runs.
regionKnowledgeClasses ∷ RegionKnowledge → [[(Int64, Int64, CellKnowledge)]]
regionKnowledgeClasses = rkClasses

-- | The class of each local column (@y * 16 + x@); empty when there is one class.
regionKnowledgeColumns ∷ RegionKnowledge → [Int]
regionKnowledgeColumns = rkColumns

-- | The one answer of every cell, when the region is uniform.
regionKnowledgeUniform ∷ RegionKnowledge → Maybe CellKnowledge
regionKnowledgeUniform rk = case rkClasses rk of
  [[(_, _, k)]] → Just k
  _ → Nothing

-- | The runs of one of the region's columns; 'Nothing' for a column outside it.
regionKnowledgeColumn ∷ RegionKnowledge → Column → Maybe [(Int64, Int64, CellKnowledge)]
regionKnowledgeColumn rk (Column x y) = do
  let (x0, y0, _) = regionOrigin (rkRegion rk)
      cx = toInteger (axisValue x) - x0
      cy = toInteger (axisValue y) - y0
  if cx < 0 || cx >= side || cy < 0 || cy >= side then Nothing else Just ()
  let index = fromInteger (cy * side + cx)
  case rkClasses rk of
    [only] → Just only
    classes → (classes !!) <$> lookupIndex index (rkColumns rk)
  where
    lookupIndex i xs = case drop i xs of
      c : _ → Just c
      [] → Nothing

-- | The knowledge of one cell of the region; 'Nothing' for a cell outside it.
regionKnowledgeAt ∷ RegionKnowledge → TileCoord → Maybe CellKnowledge
regionKnowledgeAt rk (TileCoord x y z) = do
  runs ← regionKnowledgeColumn rk (Column x y)
  case [k | (a, b, k) ← runs, axisValue z >= a, axisValue z < b] of
    k : _ → Just k
    [] → Nothing

-- ---------------------------------------------------------------------------
-- Helpers

-- | A cell's knowledge as a number, to tell classes apart.
knowledgeKey ∷ CellKnowledge → (Int, Int)
knowledgeKey (CellKnowledge solid void) =
  ( case solid of NoSolid → 0; SolidKnown → 1; SolidUnknown → 2
  , case void of NoVoidHere → 0; VoidKnown → 1; VoidUnknown → 2
  )

side ∷ Integer
side = toInteger columnSize

levels ∷ Integer
levels = toInteger regionLevels

regionOrigin ∷ RegionCoord → (Integer, Integer, Integer)
regionOrigin (RegionCoord rx ry rz) = (toInteger rx * side, toInteger ry * side, toInteger rz * levels)

columnAt ∷ Integer → Integer → Maybe Column
columnAt x y = case (axisFromInteger x, axisFromInteger y) of
  (Right ax, Right ay) → Just (Column ax ay)
  _ → Nothing

dedup ∷ Eq a ⇒ [a] → [a]
dedup (a : b : rest) | a == b = dedup (b : rest)
dedup (a : rest) = a : dedup rest
dedup [] = []
