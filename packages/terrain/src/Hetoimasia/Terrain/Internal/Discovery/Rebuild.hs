-- | The geometry of a closure: the empty space of a terrain, rebuilt from the terrain alone.
--
-- A replacement that adds solid can cut the space it fills into several, and only the final terrain says how. This module
-- works the partition out from the immutable source and the retained overlay (the air, mask and exact runs of every column), never
-- from a record of how the space was once joined:
--
-- * 'findDomain' walks the /old/ geometry from the changed cells: every old space a changed cell touched, every space beside
--   them and everything those are connected to, as /coarse nodes/ (a source component, or one run of the overlay). A node
--   reached is taken whole, so the domain can only be larger than the old components it must hold, never smaller, and a
--   distant bypass is inside it however far it runs.
-- * 'solveFinal' cuts the final terrain of that domain into a /grid/: the boxes of the compiled lattice (a source component's
--   cells are uniform inside a box), the runs of the overlay and the cells that changed, refined on every axis at every box
--   end, run end and changed cell. In a grid cell every tile holds the same content, so a cell is a node of the final
--   connection graph and its adjacent cells, found by the positive-area portals of their representative tiles, its edges.
--   The classes are the connected sets of that graph. A box whose cells do not connect along an axis it spans
--   (stacked closed ramps, a level parameter a shaft removed) is a /family/ along that axis: its levels are separate
--   until something joins them, and a family joined to a cell that spans its levels is one class.
--
-- The work is the number of boxes and runs, never the number of cells: a shaft a billion levels long is one grid cell, and a
-- cut through it makes two. A family whose levels stay separate is the one place where levels are enumerated, because
-- each level is then a class of its own.
--
-- State, ownership and lifetime: none. Every value is immutable; every function is pure.
module Hetoimasia.Terrain.Internal.Discovery.Rebuild
  ( -- * The overlay
    Overlay
  , overlayFromRuns
  , overlayRuns
  , mergeRanges
  , runAt
  , Content (..)
  , contentAt
  , contentCell
  , contentOpenings
  , contentVoidCount
  , topPieces
  , overlapArea
  , voidsOverlap
  , areaOf
  , heightGain

    -- * Paid work
  , Steps (..)
  , pay
  , foldW
  , foldWM

    -- * The domain
  , Coarse (..)
  , PieceClass
  , ZCuts
  , findDomainW

    -- * The final partition
  , Member (..)
  , FinalClass (..)
  , Final (..)
  , solveFinalW
  ) where

import Control.Monad (guard)
import Data.Bits (testBit, (.|.))
import Data.Int (Int64)
import qualified Data.IntMap.Strict as IntMap
import Data.IntMap.Strict (IntMap)
import Data.List (nub, sortOn)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import qualified Data.Set as Set
import Data.Set (Set)
import Data.Word (Word64, Word8)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), cellOccupant, cellShapeKey, cornerCell)
import Hetoimasia.Terrain.Changes (Replacement (..), emptyChanges)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisFromInteger, axisValue, tileCoord)
import Hetoimasia.Terrain.Geometry (FaceKind (..), surfaceHeight)
import Hetoimasia.Terrain.Internal.Cell (topExclusive)
import Hetoimasia.Terrain.Internal.Connectivity.Index
  ( Axis (..)
  , CellRange (..)
  , ComponentKey
  , Connectivity (..)
  , VoidLookup (..)
  , componentRangesRetained
  , keyParameters
  , lookupVoid
  )
import Hetoimasia.Terrain.Internal.Discovery.Records (RunValue (..))
import Hetoimasia.Terrain.Shape (ShapeKey)
import Hetoimasia.Terrain.Internal.Source (Source)
import Hetoimasia.Terrain.Opening
  ( CellOpenings
  , airOpenings
  , cellComponents
  , cellFaces
  , componentRefIndex
  , connectCells
  , connectionFrom
  , connectionTo
  , keyOpenings
  , neighbourTile
  , openingArea
  , openingPieces
  , portalComponent
  , portalOpening
  , portalsOn
  )
import Hetoimasia.Terrain.Query (cellAt)

-- ---------------------------------------------------------------------------
-- The overlay

-- | The runs of the overlay by column: the lower level of each run, its upper end and what it does.
type Overlay = Map Column (Map Int64 (Int64, RunValue))

-- | An overlay from runs of one column each, in any order.
overlayFromRuns ∷ [(Column, Int64, Int64, RunValue)] → Overlay
overlayFromRuns runs = Map.fromListWith Map.union [(col, Map.singleton lo (hi, v)) | (col, lo, hi, v) ← runs]

-- | Every run, in ascending order of column and level.
overlayRuns ∷ Overlay → [(Column, Int64, Int64, RunValue)]
overlayRuns ov = [(col, lo, hi, v) | (col, runs) ← Map.toAscList ov, (lo, (hi, v)) ← Map.toAscList runs]

-- | The run of a column that holds a level.
runAt ∷ Overlay → Column → Int64 → Maybe (Int64, Int64, RunValue)
runAt ov col z = do
  runs ← Map.lookup col ov
  (lo, (hi, v)) ← Map.lookupLE z runs
  guard (z < hi)
  pure (lo, hi, v)

-- | What a tile holds: air by an air run, an edited solid (a corner solid of the source's material, or an exact cell), or its
-- source cell. A mask over a level whose source cell is air reads as the source cell, as everywhere else.
data Content
  = ContentAir
  | ContentCell !Cell
  | ContentSource !Cell
  deriving stock (Eq, Show)

-- | What the tile holds.
contentAt ∷ Source → Overlay → TileCoord → Content
contentAt source ov tile@(TileCoord x y z) = case runAt ov (Column x y) (axisValue z) of
  Just (_, _, RunTag ReplaceAir) → ContentAir
  Just (_, _, RunTag (ReplaceMask mask)) → maybe (ContentSource src) (\(material, _) → ContentCell (cornerCell material mask)) (cellOccupant src)
  Just (_, _, RunExact cell) → ContentCell cell
  Nothing → ContentSource src
  where
    src = cellAt source emptyChanges tile

-- | The cell of the content.
contentCell ∷ Content → Cell
contentCell ContentAir = Air
contentCell (ContentCell cell) = cell
contentCell (ContentSource cell) = cell

-- | The openings of the content.
contentOpenings ∷ Content → CellOpenings
contentOpenings c = maybe airOpenings keyOpenings (cellShapeKey (contentCell c))

-- | How many voids the content has in its cell.
contentVoidCount ∷ Content → Int
contentVoidCount = length . cellComponents . contentOpenings

-- | The convex pieces of the open part of the upper face of one void of a cell: the face every void of a height field reaches.
topPieces ∷ CellOpenings → Int → [[(Rational, Rational)]]
topPieces openings i = concat [openingPieces (portalOpening p) | p ← portalsOn TopFace openings, portalComponent p == i]

-- | The area of a union of convex pieces without a common interior.
areaOf ∷ [[(Rational, Rational)]] → Rational
areaOf = sum . map polygonArea

polygonArea ∷ [(Rational, Rational)] → Rational
polygonArea ps = abs (sum [x1 * y2 - x2 * y1 | ((x1, y1), (x2, y2)) ← zip ps (drop 1 ps <> take 1 ps)]) / 2

-- | Whether a void that was known in a cell is outdone by the void that replaces it: the final cell is open over positive volume
-- the known void did not cover. A void is the space above the surface of its cell, so that is a surface that is lower somewhere over
-- a positive area. The surfaces are piecewise planar with every fold on a line of the footprint's halves and diagonals, so each
-- of the sixteen triangles that the two diagonals of every quarter of the footprint cut has one plane, and its centroid decides it.
-- A void that was not known covers nothing, and a cell with no void has its surface at the top.
heightGain ∷ Maybe ShapeKey → Bool → Maybe ShapeKey → Bool
heightGain old oldKnown final = any lower centroids
  where
    lower p@(x, y) = case (heightOf final x y, oldHeight x y) of
      (Just hf, Just ho) → hf < ho
      _ → const False p
    oldHeight x y = if oldKnown then heightOf old x y else Just 1
    heightOf key x y = case surfaceHeight key x y of
      Right (Just h) → Just h
      Right Nothing → Just 0
      Left _ → Nothing
    centroids = footprintCentroids

-- | The centroids of the sixteen triangles the two diagonals of every quarter of a footprint cut.
footprintCentroids ∷ [(Rational, Rational)]
footprintCentroids =
  [ ((cx + ax + bx) / 3, (cy + ay + by) / 3)
  | i ← [0, 1 ∷ Integer]
  , j ← [0, 1 ∷ Integer]
  , let x0 = fromIntegral i / 2
        y0 = fromIntegral j / 2
        cx = x0 + 1 / 4
        cy = y0 + 1 / 4
        corners = [(x0, y0), (x0 + 1 / 2, y0), (x0 + 1 / 2, y0 + 1 / 2), (x0, y0 + 1 / 2)]
  , ((ax, ay), (bx, by)) ← zip corners (drop 1 corners <> take 1 corners)
  ]

-- | Whether the voids of two cells share positive volume: each is the space above a surface, so they share some where both surfaces
-- are below the top of the cell over a positive area.
voidsOverlap ∷ Maybe ShapeKey → Maybe ShapeKey → Bool
voidsOverlap a b = any both footprintCentroids
  where
    height key x y = case surfaceHeight key x y of
      Right (Just h) → Just h
      Right Nothing → Just 0
      Left _ → Nothing
    both (x, y) = case (height a x y, height b x y) of
      (Just ha, Just hb) → max ha hb < 1
      _ → False

-- | The area two regions share: each a union of convex pieces, clipped piece by piece.
overlapArea ∷ [[(Rational, Rational)]] → [[(Rational, Rational)]] → Rational
overlapArea as bs = sum [polygonArea (clip a b) | a ← as, b ← bs]
  where
    -- Sutherland-Hodgman: clip the subject by every edge of the convex counter-clockwise clip polygon
    clip subject clipper = foldl' step subject (zip clipper (drop 1 clipper <> take 1 clipper))
    step [] _ = []
    step poly (c1, c2) = concat [edge p q | (p, q) ← zip poly (drop 1 poly <> take 1 poly)]
      where
        inside p = side c1 c2 p >= 0
        edge p q = case (inside p, inside q) of
          (True, True) → [q]
          (True, False) → [cross p q]
          (False, True) → [cross p q, q]
          (False, False) → []
        cross p q =
          let dp = side c1 c2 p
              dq = side c1 c2 q
              t = dp / (dp - dq)
           in (fst p + t * (fst q - fst p), snd p + t * (snd q - snd p))
    side (x1, y1) (x2, y2) (px, py) = (x2 - x1) * (py - y1) - (y2 - y1) * (px - x1)

-- ---------------------------------------------------------------------------
-- Steps that is paid for as it goes

-- | A computation that says what its next unit costs before it does the unit. 'Pay' is the cost of the unit that follows, and the
-- unit is a lazy value: nothing of it is computed until a caller has paid, so a caller that can afford one unit at a time computes
-- one unit at a time. The structure of a phase is its list of units; nothing is walked that is not paid for.
data Steps a = Done a | Pay !Int (Steps a)

instance Functor Steps where
  fmap f (Done a) = Done (f a)
  fmap f (Pay n w) = Pay n (fmap f w)

instance Applicative Steps where
  pure = Done
  wf <*> wa = wf >>= \f → fmap f wa

instance Monad Steps where
  Done a >>= k = k a
  Pay n w >>= k = Pay n (w >>= k)

-- | Pay for the unit that follows.
pay ∷ Int → Steps ()
pay n = Pay (max 1 n) (Done ())

-- | A strict left fold over a list consumed lazily, paying @cost x@ before each item.
foldW ∷ (a → Int) → (b → a → b) → b → [a] → Steps b
foldW cost f = go
  where
    go !acc [] = Done acc
    go !acc (x : xs) = Pay (max 1 (cost x)) (let acc' = f acc x in acc' `seq` go acc' xs)

-- | The same fold where the step is itself work.
foldWM ∷ (b → a → Steps b) → b → [a] → Steps b
foldWM f = go
  where
    go !acc [] = Done acc
    go !acc (x : xs) = f acc x >>= \acc' → acc' `seq` go acc' xs

-- ---------------------------------------------------------------------------
-- The domain

-- | A coarse node of the old geometry: a source component or one whole run of the overlay.
data Coarse
  = CoarseSource !ComponentKey !(Maybe Word64)
  | CoarseRun !Column !Int64
  | -- | One level of a run of cells that keep a solid of their own (a narrowed cell, an exact cell): the levels of such a run are
    -- voids of their own, joined only where a portal joins them, so each is a node of its own.
    CoarseLevel !Column !Int64
  deriving stock (Eq, Ord, Show)

tileAt ∷ Integer → Integer → Integer → Maybe TileCoord
tileAt x y z = either (const Nothing) Just (tileCoord x y z)

-- | The coarse nodes whose void a tile holds.
coarseAt ∷ PieceClass → Source → Connectivity → Overlay → TileCoord → [Coarse]
coarseAt pc source conn ov tile@(TileCoord x y z) = case contentAt source ov tile of
  ContentAir → runNode
  ContentCell cell → [CoarseLevel (Column x y) (axisValue z) | contentVoidCount (ContentCell cell) > 0]
  ContentSource cell →
    [ CoarseSource key (pc key tile index)
    | index ← [0 .. length (cellComponents (contentOpenings (ContentSource cell))) - 1]
    , InComponent key ← [lookupVoid conn tile index]
    ]
  where
    runNode = [CoarseRun (Column x y) lo | Just (lo, _, _) ← [runAt ov (Column x y) (axisValue z)]]

-- | The class a replacement gave the piece of a source component's grid that holds a void of a cell, when the component has been
-- rebuilt and the cell has a piece: the identity of the space it was left in.
type PieceClass = ComponentKey → TileCoord → Int → Maybe Word64

-- | The cuts of a source component's grid on the z axis inside an open interval: where the class of its pieces can change along a column.
type ZCuts = ComponentKey → Int64 → Int64 → [Int64]

-- | The z cuts of the lattice inside an open interval.
latticeZCuts ∷ Connectivity → Int64 → Int64 → [Int64]
latticeZCuts conn lo hi = Set.toAscList (fst (Set.split hi (snd (Set.split lo (cZCuts conn)))))

-- | One unit of the edges a run makes: the edges, and what finding them costs. The cost of a segment is one unit, and one more for
-- each level of it when the neighbour keeps the level as a parameter (each level is a component of its own, so each is an
-- attachment).
type EdgeUnit = (Int, [(Coarse, Coarse)])

-- | The units of the edges of one run of the overlay: its side neighbours over every level of the run, cut wherever the neighbouring
-- column changes content, and the cells above and below it. An edge is found by the portals of the two cells at one level of the
-- segment, which are the same at every level of it.
runUnits ∷ PieceClass → ZCuts → Source → Connectivity → Overlay → Column → Int64 → Int64 → RunValue → [EdgeUnit]
runUnits pc zc source conn ov col@(Column cx cy) lo hi value = case value of
  RunTag ReplaceAir → sides <> verticals
  -- the levels of a run of cells are voids of their own: each is a node, joined to what it touches over positive area, a level at a time
  _ → [levelUnit z | z ← [lo .. hi - 1]]
  where
    levelUnit z =
      ( 1
      , [ (CoarseLevel col z, other)
        | Just a ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger z)]
        , b ← neighbours z
        , connects a b
        , other ← coarseAt pc source conn ov b
        ]
      )
    faces6 ∷ [(Integer, Integer, Int64)]
    faces6 = [(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)]
    neighbours z =
      [ b
      | (dx, dy, dz) ← faces6
      , dz == 0 || (z + dz < topExclusive && z + dz > minBound)
      , Just b ← [tileAt (toInteger (axisValue cx) + dx) (toInteger (axisValue cy) + dy) (toInteger (z + dz))]
      ]
    here = CoarseRun col lo
    sides =
      [ (1, edges)
      | (dx, dy) ← [(1, 0), (-1, 0), (0, 1), (0, -1)]
      , Right nx ← [axisFromInteger (toInteger (axisValue cx) + dx)]
      , Right ny ← [axisFromInteger (toInteger (axisValue cy) + dy)]
      , let ncol = Column nx ny
            bounds = case Map.lookup ncol ov of
              Nothing → []
              Just runs →
                -- the runs that start inside the interval, and the end of the run that starts below it and ends inside it
                [b | (l, (h, _)) ← Map.toAscList (snd (Map.split (lo - 1) (fst (Map.split hi runs)))), b ← [l, h], b > lo, b < hi]
                  <> [h | Just (l, (h, _)) ← [Map.lookupLE lo runs], l < lo, h > lo, h < hi]
            cuts = Set.toAscList (Set.fromList ([lo, hi] <> bounds <> latticeZCuts conn lo hi))
      , (s0, e0) ← zip cuts (drop 1 cuts)
      -- inside such a segment the neighbour is one source component, whose pieces a replacement named earlier can end anywhere: the
      -- class of the space it holds changes at each cut of the grid it was left with
      , (s, e) ← pieceSegments nx ny s0 e0
      , level ← levelsOf cx cy nx ny s e
      , let edges =
              [ (here, other)
              | Just a ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger level)]
              , Just b ← [tileAt (toInteger (axisValue nx)) (toInteger (axisValue ny)) (toInteger level)]
              , connects a b
              , other ← coarseAt pc source conn ov b
              ]
      ]
    verticals =
      [ (1, edges)
      | (z0, z1) ← [(hi - 1, hi), (lo, lo - 1)]
      , z1 < topExclusive && z1 > minBound
      , let edges =
              [ (here, other)
              | Just a ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger z0)]
              , Just b ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger z1)]
              , connects a b
              , other ← coarseAt pc source conn ov b
              ]
      ]
    connects a b = not (null (connectCells a (contentOpenings (contentAt source ov a)) b (contentOpenings (contentAt source ov b))))
    pieceSegments nx ny s0 e0 = case tileAt (toInteger (axisValue nx)) (toInteger (axisValue ny)) (toInteger s0) of
      Just t
        | ContentSource _ ← contentAt source ov t
        , InComponent key ← lookupVoid conn t 0 →
            let bs = [s0] <> zc key s0 e0 <> [e0] in zip bs (drop 1 bs)
      _ → [(s0, e0)]
    -- inside a segment the content is uniform; a source component that keeps the level as a parameter is a different component at
    -- every level of it
    -- the openings are the same at every level of the segment, so a segment with no portal across the side attaches at no level, and its
    -- levels are not expanded
    levelsOf ax ay nx ny s e = case tileAt (toInteger (axisValue nx)) (toInteger (axisValue ny)) (toInteger s) of
      Just t
        | ContentSource _ ← contentAt source ov t
        , InComponent key ← lookupVoid conn t 0
        , any ((== AxisZ) . fst) (keyParameters key)
        , Just a ← tileAt (toInteger (axisValue ax)) (toInteger (axisValue ay)) (toInteger s)
        , connects a t → [s .. e - 1]
      _ → [s]

-- | The levels of one column as ascending ranges that touch: adjacent ranges are one.
mergeRanges ∷ [(Column, Int64, Int64)] → [(Column, Int64, Int64)]
mergeRanges rs = go (sortOn (\(c, lo, _) → (c, lo)) rs)
  where
    go ((c1, l1, h1) : (c2, l2, h2) : rest) | c1 == c2 && l2 <= h1 = go ((c1, l1, max h1 h2) : rest)
    go (r : rest) = r : go rest
    go [] = []

-- | The undirected edges of the coarse graph of an overlay, run by run.
domainEdgesW ∷ PieceClass → ZCuts → Source → Connectivity → Overlay → Steps (Map Coarse (Set Coarse))
domainEdgesW pc zc source conn ov = foldW fst add Map.empty units
  where
    units = concat [runUnits pc zc source conn ov col lo hi v | (col, lo, hi, v) ← overlayRuns ov]
    add m (_, es) = foldl' (\acc (a, b) → Map.insertWith Set.union a (Set.singleton b) (Map.insertWith Set.union b (Set.singleton a) acc)) m es

-- | The coarse nodes of the old geometry that a set of changed tiles reaches: the old spaces of the changed cells, what they are to
-- hold, the source cells under them, the old space of every neighbour the final cell connects to over positive area, and everything
-- those are connected to. Nodes are taken whole, so this holds every old space a changed cell touched, and every space those are
-- connected to.
findDomainW ∷ PieceClass → ZCuts → Source → Connectivity → Overlay → Overlay → [TileCoord] → Steps (Set Coarse)
findDomainW pc zc source conn ov finalOv changed = do
  edges ← domainEdgesW pc zc source conn ov
  -- the seeds, a unit for each changed cell and each of its faces
  seeds ← foldW (const 1) addSeed [] ([Left t | t ← changed] <> [Right (t, face) | t ← changed, face ← cellFaces])
  -- the walk: a unit for each node taken off the frontier, so a node with many neighbours costs what they are
  let go [] seen = Done seen
      go (n : rest) seen
        | Set.member n seen = Pay 1 (go rest seen)
        | otherwise = Pay 1 (go (Set.toList (Map.findWithDefault Set.empty n edges) <> rest) (Set.insert n seen))
  go (reverse seeds) Set.empty
  where
    -- the old spaces of the changed cell, what it is to hold and the source cell under it; and the old space of every neighbour the
    -- final cell connects to over positive area (a neighbour across a sealed face is not affected)
    addSeed acc (Left t) = reverse (nub (coarseAt pc source conn ov t <> coarseAt pc source conn finalOv t <> coarseAt pc source conn Map.empty t)) <> acc
    addSeed acc (Right (t, face)) = case neighbourTile face t of
      Right nb
        | not (null (connectCells t (contentOpenings (contentAt source finalOv t)) nb (contentOpenings (contentAt source finalOv nb)))) → reverse (coarseAt pc source conn ov nb) <> acc
      _ → acc

-- ---------------------------------------------------------------------------
-- The final partition

-- | Where a void of a final class lies, in the form the retained records name it.
data Member
  = -- | A piece of a source component: its lowest cell (x, y, z) and the index of the void in the cell.
    MemberPiece !ComponentKey !(Integer, Integer, Integer) !Int
  | -- | Cells of one column of the overlay: the column, the levels @[lo, hi)@ and the index of the void.
    MemberRun !Column !Int64 !Int64 !Int
  deriving stock (Eq, Ord, Show)

-- | One class of the final terrain.
data FinalClass = FinalClass
  { fcMembers ∷ ![Member]
  , fcCells ∷ ![(TileCoord, Int)]
  -- ^ One tile of every piece of the class, with the index of the void there: the cells the old knowledge is read at.
  , fcSky ∷ !Bool
  -- ^ Whether a cell of the class opens, over positive area, through the upper boundary of the world.
  , fcSize ∷ !Int
  -- ^ The pieces the class holds.
  , fcFamily ∷ !Word8
  -- ^ The axes (bit 0 X, 1 Y, 2 Z) along which its instances are classes of their own: zero for an ordinary class.
  }
  deriving stock (Eq, Show)

-- | The partition of the final terrain of a domain.
data Final = Final
  { fClasses ∷ ![FinalClass]
  -- ^ The classes in the order of their lowest cell in (z, y, x), the identity order.
  , fCuts ∷ !(Map ComponentKey [(Word8, Integer)])
  -- ^ For every source component of the domain whose pieces are named, the cuts of its grid: the axis and the coordinate.
  , fDomainRuns ∷ !(Map Column [(Int64, Int64)])
  -- ^ The levels of each column that lie over the old runs of the domain and at the changed cells.
  }
  deriving stock (Eq, Show)

type Cell3 = (Integer, Integer, Integer)

data Owner = OwnSource !ComponentKey | OwnRun !Column !Int64
  deriving stock (Eq, Ord, Show)

data GCell = GCell
  { gcId ∷ !Int
  , gcOwner ∷ !Owner
  , gcLo ∷ !Cell3
  , gcHi ∷ !Cell3
  , gcContent ∷ !Content
  , gcVoids ∷ ![Int]
  , gcFamily ∷ !Word8
  -- ^ The axes along which the cell spans more than one tile and its tiles are not connected to one another.
  }

-- | A node of the final graph: a cell and the index of one of its voids.
nodeId ∷ GCell → Int → Int
nodeId c i = gcId c * 8 + i

-- | The cuts of the three axes.
data Cuts = Cuts !(Set Integer) !(Set Integer) !(Set Integer)

cutsOn ∷ Int → Cuts → Set Integer
cutsOn a (Cuts x y z) = case a of
  0 → x
  1 → y
  _ → z

addCuts ∷ Int → [Integer] → Cuts → Cuts
addCuts a vs (Cuts x y z) = case a of
  0 → Cuts (foldl' (flip Set.insert) x vs) y z
  1 → Cuts x (foldl' (flip Set.insert) y vs) z
  _ → Cuts x y (foldl' (flip Set.insert) z vs)

-- | The rebuilt partition of the final terrain of a domain, as paid work.
--
-- The domain is given as the source components it holds and the runs of the /old/ overlay in it (named by column and lower level),
-- with the cuts the components were left with before, so that old knowledge boundaries stay boundaries. Every unit is paid for before
-- it is done: a box, a run, a segment of a run, a grid cell, a face, a node, a class, a member.
solveFinalW ∷ PieceClass → Source → Connectivity → Overlay → Set (ComponentKey, Maybe Word64) → [(Column, Int64, Int64)] → Map ComponentKey [(Word8, Integer)] → [TileCoord] → [TileCoord] → Steps Final
solveFinalW pc source conn ov domainSrc oldRuns oldCuts changed knowledgeLevels = do
  -- the boxes of the source components of the domain, and the cuts they make
  (boxes, cuts0) ← foldW (const 1) addBox ([], Cuts Set.empty Set.empty Set.empty) srcBoxUnits
  let srcSet = Set.map fst domainSrc
  -- the final runs that lie over the old runs of the domain, and those at the changed cells, a unit for each run and each cut of the lattice inside it
  (runs1, cuts1) ← foldW (const 1) addRunTask (Map.empty, cuts0) domainRunTasks
  -- every final run that cuts a source box of the domain: an edit inside a component, void or solid, a unit for each segment of each run
  (runs2, cuts2) ← foldW (const 1) (addHole srcSet) (runs1, cuts1) holeTasks
  -- the cuts of the lattice inside the runs that are holes, a unit for each
  cutsH ← foldW (const 1) (\cs c → addCuts 2 [toInteger c] cs) cuts2 [c | ((col, lo), (hi, _)) ← Map.toAscList runs2, not (Map.member (col, lo) runs1), c ← latticeZCuts conn lo hi]
  -- the changed cells and the cuts the components had before, a unit for each
  cuts3 ← foldW (const 1) (\cs t → let (x, y, z) = coords t in addCuts 0 [x, x + 1] (addCuts 1 [y, y + 1] (addCuts 2 [z, z + 1] cs))) cutsH (changed <> knowledgeLevels)
  cuts4 ← foldW (const 1) (\cs (key, a, v) → if Set.member key srcSet then addCuts (fromIntegral a) [v] cs else cs) cuts3 [(key, a, v) | (key, acs) ← Map.toList oldCuts, (a, v) ← acs]
  let cutXS = cutsOn 0 cuts4
      cutYS = cutsOn 1 cuts4
      cutZS = cutsOn 2 cuts4
      cutX = Set.toAscList cutXS
      cutY = Set.toAscList cutYS
      cutZ = Set.toAscList cutZS
      insertIx m (x, i) = Map.insert x i m
  -- the index of each axis's cuts, a unit for each cut
  ixX ← foldW (const 1) insertIx Map.empty (zip cutX [0 ∷ Int ..])
  ixY ← foldW (const 1) insertIx Map.empty (zip cutY [0 ∷ Int ..])
  ixZ ← foldW (const 1) insertIx Map.empty (zip cutZ [0 ∷ Int ..])
  let intervalsIn xs lo hi = let bs = lo : insideS xs (lo + 1) hi <> [hi] in zip bs (drop 1 bs)
      srcCellUnits =
        [ (OwnSource key, (xa, ya, za), (xb, yb, zb), m)
        | (key, r, m) ← boxes
        , (za, zb) ← intervalsIn cutZS (rangeZLo r) (rangeZHi r)
        , (ya, yb) ← intervalsIn cutYS (rangeYLo r) (rangeYHi r)
        , (xa, xb) ← intervalsIn cutXS (rangeXLo r) (rangeXHi r)
        ]
      runCellUnits =
        [ (OwnRun col lo, (x, y, za), (x + 1, y + 1, zb), 0 ∷ Word8)
        | ((col@(Column cx cy), lo), (hi, _)) ← Map.toAscList runs2
        , let x = toInteger (axisValue cx)
              y = toInteger (axisValue cy)
        , (za, zb) ← intervalsIn cutZS (toInteger lo) (toInteger hi)
        ]
  -- the grid cells, one unit each
  (cellMap, cellList, _) ← foldW (const 1) (addCell ixX ixY ixZ) (Map.empty, [], 0 ∷ Int) (srcCellUnits <> runCellUnits)
  let cells = reverse cellList
  -- the nodes and their families
  uf0 ← foldW (const 1) addNode (UF IntMap.empty IntMap.empty IntMap.empty) [(c, ()) | c ← cells]
  -- the connections: every cell with the cell beside it on each axis, and with itself where it spans more than one tile
  uf ← foldW (const 1) (unionAt cellMap ixX ixY ixZ) uf0 [(c, a) | c ← cells, a ← [0, 1, 2 ∷ Int]]
  -- the classes, one unit a node
  let nodes = [(c, i) | c ← cells, i ← gcVoids c]
  accs ← foldW (const 1) (collect uf) Map.empty nodes
  -- the final classes, in the order of their lowest cell
  ordered ← foldW (const 1) orderClass Map.empty (Map.toList accs)
  classes ← foldWM (\acc (_, ra) → (\fc → fc : acc) <$> finishClass uf ra) [] (Map.toDescList ordered)
  -- the cuts of the grid of each component whose pieces are named, a unit for each
  cutsOut ← foldW (const 1) addOutCut Map.empty [(key, ax) | (key, r, _) ← boxes, ax ← outCutsOf cutXS cutYS cutZS r]
  pure Final {fClasses = classes, fCuts = Map.map Set.toAscList cutsOut, fDomainRuns = Map.fromListWith (<>) [(col, [(lo, hi)]) | ((col, lo), (hi, _)) ← Map.toList runs1]}
  where
    coords (TileCoord x y z) = (toInteger (axisValue x), toInteger (axisValue y), toInteger (axisValue z))
    srcKeys = Set.toAscList (Set.map fst domainSrc)
    srcBoxUnits = [(key, r, m) | key ← srcKeys, Just bs ← [componentRangesRetained conn key], (r, m) ← bs]
    axisRange axis r = case axis of
      0 → (rangeXLo r, rangeXHi r)
      1 → (rangeYLo r, rangeYHi r)
      _ → (rangeZLo r, rangeZHi r)
    addBox (bs, cs) (key, r, m) =
      let ends a = let (lo, hi) = axisRange a r in [lo, hi] <> (if testBit m a && hi - lo > 1 then [lo + 1, hi - 1] else [])
          cs' = addCuts 0 (ends 0) (addCuts 1 (ends 1) (addCuts 2 (ends 2) cs))
       in ((key, r, m) : bs, cs')
    -- the final runs over the old runs of the domain and at the changed cells, and the cuts of the lattice inside each: a unit apiece
    domainRunTasks =
      concat
        [ concat [DRun col flo' fhi' v : [DCut c | c ← latticeZCuts conn flo' fhi'] | (flo, fhi, v) ← overlapping col lo hi, let flo' = max flo lo, let fhi' = min fhi hi]
        | (col, lo, hi) ← mergeRanges (oldRuns <> [(Column x y, axisValue z, axisValue z + 1) | TileCoord x y z ← changed])
        ]
    overlapping col lo hi = case Map.lookup col ov of
      Nothing → []
      Just fruns → [(flo, fhi, v) | (flo, (fhi, v)) ← Map.toAscList (maybe id (\(l, r) → Map.insert l r) (Map.lookupLE lo fruns) (snd (Map.split (lo - 1) (fst (Map.split hi fruns))))), fhi > lo, flo < hi]
    addRunTask (rs, cs) task = case task of
      DRun col@(Column cx cy) flo fhi v → (Map.insert (col, flo) (fhi, v) rs, runCuts (toInteger (axisValue cx)) (toInteger (axisValue cy)) flo fhi v cs)
      DCut c → (rs, addCuts 2 [toInteger c] cs)
    -- a run is a hole when one of its levels is a cell of a source component of the domain: a unit for each segment of each run
    holeTasks = [(col, lo, hi, v, s, e) | (col, lo, hi, v) ← overlayRuns ov, let ss = lo : latticeZCuts conn lo hi, (s, e) ← zip ss (drop 1 ss <> [hi])]
    -- only the levels of the run that are cells of a source component of the domain are a hole of it
    addHole _ (rs, cs) (col@(Column cx cy), _, _, v, s, e)
      | Map.member (col, s) rs = (rs, cs)
      | inDomain = (Map.insert (col, s) (e, v) rs, runCuts (toInteger (axisValue cx)) (toInteger (axisValue cy)) s e v cs)
      | otherwise = (rs, cs)
      where
        inDomain = case tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger s) of
          Just t → any (\(k, i) → Set.member (k, pc k t i) domainSrc) [(key, i) | i ← [0 .. length (cellComponents (contentOpenings (ContentSource (cellAt source emptyChanges t)))) - 1], InComponent key ← [lookupVoid conn t i]]
          Nothing → False
    -- the cuts a run makes: its column, its ends and, for a run of cells with a void of their own, the first and last level (a family
    -- along z keeps only those two levels meeting what lies beyond the run). The cuts of the lattice inside it are tasks of their own.
    runCuts x y lo hi v cs =
      addCuts 0 [x, x + 1] $
        addCuts 1 [y, y + 1] $
          addCuts 2 ([toInteger lo, toInteger hi] <> (if isCellRun v && hi - lo > 1 then [toInteger lo + 1, toInteger hi - 1] else [])) cs
    isCellRun (RunTag ReplaceAir) = False
    isCellRun _ = True
    bit' a = (2 ∷ Word8) ^ a
    spans a (x0, y0, z0) (x1, y1, z1) = case a of
      0 → x1 - x0 > 1
      1 → y1 - y0 > 1
      _ → z1 - z0 > 1
    familyAxes owner lo hi m content = case owner of
      OwnSource _ → foldl' (.|.) 0 [bit' a | a ← [0, 1, 2 ∷ Int], testBit m a, spans a lo hi]
      OwnRun _ _ → case content of
        ContentCell _ | spans (2 ∷ Int) lo hi → bit' (2 ∷ Int)
        _ → 0
    addCell ixX ixY ixZ (cm, acc, n) (owner, lo@(x, y, z), hi, m) = case usable owner lo m of
      Nothing → (cm, acc, n)
      Just (content, voids) →
        let c = GCell n owner lo hi content voids (familyAxes owner lo hi m content)
         in (Map.insert (ixX Map.! x, ixY Map.! y, ixZ Map.! z) c cm, c : acc, n + 1)
      where
        _unused = (hi, y)
    usable owner (x, y, z) _ = do
      tile ← tileAt x y z
      let content = contentAt source ov tile
          voids = case (owner, content) of
            (OwnSource key, ContentSource _) → [i | i ← [0 .. contentVoidCount content - 1], lookupVoid conn tile i == InComponent key, Set.member (key, pc key tile i) domainSrc]
            (OwnRun _ _, ContentAir) → [0]
            (OwnRun _ _, ContentCell _) → [0 .. contentVoidCount content - 1]
            _ → []
      guard (not (null voids))
      pure (content, voids)
    tileAtLo c = let (x, y, z) = gcLo c in tileAt x y z
    tileAtHi c a =
      let (x, y, z) = gcLo c
          (x1, y1, z1) = gcHi c
       in case a of
            0 → tileAt (x1 - 1) y z
            1 → tileAt x (y1 - 1) z
            _ → tileAt x y (z1 - 1)
    tileAtSecond c a =
      let (x, y, z) = gcLo c
       in case a of
            0 → tileAt (x + 1) y z
            1 → tileAt x (y + 1) z
            _ → tileAt x y (z + 1)
    selfConnected c i a =
      or
        [ componentRefIndex (connectionFrom k) == i && componentRefIndex (connectionTo k) == i
        | spans a (gcLo c) (gcHi c)
        , Just ta ← [tileAtLo c]
        , Just tb ← [tileAtSecond c a]
        , k ← connectCells ta (contentOpenings (gcContent c)) tb (contentOpenings (gcContent c))
        ]
    familyOf c i = foldl' (.|.) 0 [bit' a | a ← [0, 1, 2 ∷ Int], testBit (gcFamily c) a, not (selfConnected c i a)]
    extentOf m c =
      let (x0, y0, z0) = gcLo c
          (x1, y1, z1) = gcHi c
          on a r = if testBit m a then r else (0, 0)
       in (on 0 (x0, x1), on 1 (y0, y1), on 2 (z0, z1))
    addNode uf (c, _) = foldl' (\u i → let n = nodeId c i; m = familyOf c i in u {ufParent = IntMap.insert n n (ufParent u), ufSize = IntMap.insert n 1 (ufSize u), ufFamily = if m /= 0 then IntMap.insert n (m, extentOf m c) (ufFamily u) else ufFamily u}) uf (gcVoids c)
    stepIx (i, j, k) a = case a of
      0 → (i + 1, j, k)
      1 → (i, j + 1, k)
      _ → (i, j, k + 1)
    unionAt cellMap ixX ixY ixZ uf (c, a) =
      let (x, y, z) = gcLo c
          here = (ixX Map.! x, ixY Map.! y, ixZ Map.! z)
          across =
            [ (nodeId c i, nodeId d j)
            | Just d ← [Map.lookup (stepIx here a) cellMap]
            , Just ta ← [tileAtHi c a]
            , Just tb ← [tileAtLo d]
            , k ← connectCells ta (contentOpenings (gcContent c)) tb (contentOpenings (gcContent d))
            , let i = componentRefIndex (connectionFrom k)
                  j = componentRefIndex (connectionTo k)
            , i `elem` gcVoids c
            , j `elem` gcVoids d
            ]
          within =
            [ (nodeId c i, nodeId c j)
            | spans a (gcLo c) (gcHi c)
            , Just ta ← [tileAtLo c]
            , Just tb ← [tileAtSecond c a]
            , k ← connectCells ta (contentOpenings (gcContent c)) tb (contentOpenings (gcContent c))
            , let i = componentRefIndex (connectionFrom k)
                  j = componentRefIndex (connectionTo k)
            , i /= j
            , i `elem` gcVoids c
            , j `elem` gcVoids c
            ]
       in foldl' (\u (p, q) → union u p q) uf (across <> within)
    -- one node taken into its class: the class's lowest cell in (z, y, x) (the order of identities), its pieces and the sky: a cell at the
    -- top of the world with a portal of positive area on its upper face
    collect uf acc (c, i) =
      let root = find uf (nodeId c i)
          (x, y, z) = gcLo c
          (_, _, z1) = gcHi c
          sky = z1 == toInteger topExclusive && any (\p → portalComponent p == i && openingArea (portalOpening p) > 0) (portalsOn TopFace (contentOpenings (gcContent c)))
          cellsOf = [(t, i) | Just t ← [tileAtLo c]]
          part = ClassAcc (z, y, x) (Set.fromList (memberOf c i)) cellsOf 1 sky
       in Map.insertWith mergeAcc root part acc
    mergeAcc (ClassAcc k1 m1 c1 n1 s1) (ClassAcc k2 m2 c2 n2 s2) = ClassAcc (min k1 k2) (Set.union m1 m2) (c1 <> c2) (n1 + n2) (s1 || s2)
    memberOf c i =
      let (x, y, z) = gcLo c
          (_, _, z1) = gcHi c
       in case gcOwner c of
            OwnSource key → [MemberPiece key (x, y, z) i]
            OwnRun col _ → MemberRun col (fromInteger z) (fromInteger z1) i : underSource c i
    -- an edited cell over a cell of a source component of the domain is a surviving part of that component too
    underSource c _ =
      let (x, y, z) = gcLo c
       in case tileAt x y z of
            Just t
              -- only the volume the final cell leaves open of the source's void survives: a void that shares none is a new space
              | voidsOverlap (cellShapeKey (cellAt source emptyChanges t)) (cellShapeKey (contentCell (contentAt source ov t))) →
                  [MemberPiece key (x, y, z) j | j ← [0 .. length (cellComponents (contentOpenings (ContentSource (cellAt source emptyChanges t)))) - 1], InComponent key ← [lookupVoid conn t j], Set.member (key, pc key t j) domainSrc]
            _ → []
    -- the classes in the order of their lowest cell: a unit each
    orderClass acc (root, a) = Map.insert (caKey a) (root, a) acc
    -- one class, its members coalesced: a unit for each
    finishClass uf (root, a) = do
      ms ← foldW (const 1) coalesceStep [] (Set.toAscList (caMembers a))
      let fam = maybe 0 fst (IntMap.lookup root (ufFamily uf))
      pure
        FinalClass
          { fcMembers = reverse ms
          , fcCells = caCells a
          , fcSky = caSky a && fam == 0
          , fcSize = caSize a
          , fcFamily = fam
          }
    coalesceStep acc m = case (acc, m) of
      (MemberRun c1 l1 h1 i1 : rest, MemberRun c2 l2 h2 i2) | c1 == c2 && i1 == i2 && h1 == l2 → MemberRun c1 l1 h2 i1 : rest
      _ → m : acc
    outCutsOf cutX cutY cutZ r =
      [(0 ∷ Word8, rangeXLo r)] <> [(0, c) | c ← insideS cutX (rangeXLo r) (rangeXHi r)] <> [(1, rangeYLo r)] <> [(1, c) | c ← insideS cutY (rangeYLo r) (rangeYHi r)] <> [(2, rangeZLo r)] <> [(2, c) | c ← insideS cutZ (rangeZLo r) (rangeZHi r)]
    -- the cuts in [lo, hi): a seek into the ordered set, then the entries of the interval alone
    insideS set lo hi = Set.toAscList (fst (Set.split hi (snd (Set.split (lo - 1) set))))
    addOutCut m (key, ax) = Map.insertWith Set.union key (Set.singleton ax) m

-- | One unit of the runs a domain's final terrain holds: a run, or a cut of the lattice inside one.
data DTask = DRun !Column !Int64 !Int64 !RunValue | DCut !Int64

-- | A class while its nodes are taken in: the lowest cell it holds, its pieces, one tile of each, how many there are and whether it reaches the sky.
data ClassAcc = ClassAcc
  { caKey ∷ !(Integer, Integer, Integer)
  , caMembers ∷ !(Set Member)
  , caCells ∷ ![(TileCoord, Int)]
  , caSize ∷ !Int
  , caSky ∷ !Bool
  }

-- ---------------------------------------------------------------------------
-- Union-find with families

-- | The forest, the size of each tree and, for a root that is still a family, the axes its levels are separate along and the
-- extent of the family on each.
data UF = UF
  { ufParent ∷ !(IntMap Int)
  , ufSize ∷ !(IntMap Int)
  , ufFamily ∷ !(IntMap (Word8, ((Integer, Integer), (Integer, Integer), (Integer, Integer))))
  }

find ∷ UF → Int → Int
find uf n = case IntMap.lookup n (ufParent uf) of
  Just p | p /= n → find uf p
  _ → n

-- | Join two trees. Two families of the same axes and extent stay a family, level by level; a family joined to anything else
-- is one class, because every level of it then touches the same space.
union ∷ UF → Int → Int → UF
union uf a b
  | ra == rb = uf
  | otherwise =
      let (win, lose) = if sa > sb || (sa == sb && ra < rb) then (ra, rb) else (rb, ra)
          fam = case (IntMap.lookup ra (ufFamily uf), IntMap.lookup rb (ufFamily uf)) of
            (Just fa, Just fb) | fa == fb → Just fa
            _ → Nothing
          families = IntMap.delete lose (IntMap.delete win (ufFamily uf))
       in uf
            { ufParent = IntMap.insert lose win (ufParent uf)
            , ufSize = IntMap.insert win (sa + sb) (ufSize uf)
            , ufFamily = maybe families (\f → IntMap.insert win f families) fam
            }
  where
    ra = find uf a
    rb = find uf b
    sa = IntMap.findWithDefault 1 ra (ufSize uf)
    sb = IntMap.findWithDefault 1 rb (ufSize uf)
