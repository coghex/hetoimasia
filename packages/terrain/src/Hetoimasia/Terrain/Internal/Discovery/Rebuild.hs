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
  , runAt
  , Content (..)
  , contentAt
  , contentCell
  , contentOpenings
  , contentVoidCount
  , topPieces
  , overlapArea
  , areaOf
  , heightGain

    -- * The domain
  , Coarse (..)
  , domainEdges
  , findDomain

    -- * The final partition
  , Member (..)
  , FinalClass (..)
  , Final (..)
  , solveFinal
  ) where

import Control.Monad (guard)
import Data.Bits (testBit, (.|.))
import Data.Int (Int64)
import qualified Data.IntMap.Strict as IntMap
import Data.IntMap.Strict (IntMap)
import Data.List (nub, sort, sortOn)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import qualified Data.Set as Set
import Data.Set (Set)
import Data.Word (Word8)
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
    centroids =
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
-- The domain

-- | A coarse node of the old geometry: a source component or one whole run of the overlay.
data Coarse
  = CoarseSource !ComponentKey
  | CoarseRun !Column !Int64
  deriving stock (Eq, Ord, Show)

tileAt ∷ Integer → Integer → Integer → Maybe TileCoord
tileAt x y z = either (const Nothing) Just (tileCoord x y z)

-- | The coarse nodes whose void a tile holds.
coarseAt ∷ Source → Connectivity → Overlay → TileCoord → [Coarse]
coarseAt source conn ov tile@(TileCoord x y z) = case contentAt source ov tile of
  ContentAir → runNode
  ContentCell cell → [n | contentVoidCount (ContentCell cell) > 0, n ← runNode]
  ContentSource cell →
    [ CoarseSource key
    | index ← [0 .. length (cellComponents (contentOpenings (ContentSource cell))) - 1]
    , InComponent key ← [lookupVoid conn tile index]
    ]
  where
    runNode = [CoarseRun (Column x y) lo | Just (lo, _, _) ← [runAt ov (Column x y) (axisValue z)]]

-- | The z cuts of the lattice inside an open interval.
latticeZCuts ∷ Connectivity → Int64 → Int64 → [Int64]
latticeZCuts conn lo hi = Set.toAscList (fst (Set.split hi (snd (Set.split lo (cZCuts conn)))))

-- | The edges of the coarse graph that one run of the overlay makes: its side neighbours over every level of the run, cut
-- wherever the neighbouring column changes content, and the cells above and below it. An edge is found by the portals of the
-- two cells at one level of the segment, which are the same at every level of it.
runEdges ∷ Source → Connectivity → Overlay → Column → Int64 → Int64 → [(Coarse, Coarse)]
runEdges source conn ov col@(Column cx cy) lo hi =
  [ (CoarseRun col lo, other)
  | (dx, dy) ← [(1, 0), (-1, 0), (0, 1), (0, -1)]
  , Right nx ← [axisFromInteger (toInteger (axisValue cx) + dx)]
  , Right ny ← [axisFromInteger (toInteger (axisValue cy) + dy)]
  , let ncol = Column nx ny
        bounds = [b | Just runs ← [Map.lookup ncol ov], (l, (h, _)) ← Map.toAscList runs, b ← [l, h], b > lo, b < hi]
        cuts = sort (nub ([lo, hi] <> bounds <> latticeZCuts conn lo hi))
  , (s, e) ← zip cuts (drop 1 cuts)
  , level ← levelsOf ncol s e
  , Just a ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger level)]
  , Just b ← [tileAt (toInteger (axisValue nx)) (toInteger (axisValue ny)) (toInteger level)]
  , connects a b
  , other ← coarseAt source conn ov b
  ]
    <> [ (CoarseRun col lo, other)
       | (z0, z1) ← [(hi - 1, hi), (lo, lo - 1)]
       , z1 /= lo - 1 || lo > minBound
       , Just a ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger z0)]
       , z1 < topExclusive
       , Just b ← [tileAt (toInteger (axisValue cx)) (toInteger (axisValue cy)) (toInteger z1)]
       , connects a b
       , other ← coarseAt source conn ov b
       ]
  where
    connects a b = not (null (connectCells a (contentOpenings (contentAt source ov a)) b (contentOpenings (contentAt source ov b))))
    -- inside a segment the content is uniform; a source component that keeps the level as a parameter is a different component at
    -- every level of it, so those levels are each an attachment (a family that stays parameterised is the one place a level costs)
    levelsOf (Column ncx ncy) s e = case tileAt (toInteger (axisValue ncx)) (toInteger (axisValue ncy)) (toInteger s) of
      Just t
        | ContentSource _ ← contentAt source ov t
        , InComponent key ← lookupVoid conn t 0
        , any ((== AxisZ) . fst) (keyParameters key) → [s .. e - 1]
      _ → [s]

-- | The undirected edges of the coarse graph of an overlay: every run with what lies beside, above and below it.
domainEdges ∷ Source → Connectivity → Overlay → Map Coarse (Set Coarse)
domainEdges source conn ov =
  Map.fromListWith
    Set.union
    ( concat
        [ [(a, Set.singleton b), (b, Set.singleton a)]
        | (col, lo, hi, _) ← overlayRuns ov
        , (a, b) ← runEdges source conn ov col lo hi
        ]
    )

-- | The coarse nodes of the old geometry that a set of changed tiles reaches: the voids of each tile and of its six
-- neighbours, and everything connected to them. Nodes are taken whole, so this holds every old space a changed cell touched or
-- sits beside, and every space those are connected to.
findDomain ∷ Source → Connectivity → Overlay → Overlay → [TileCoord] → Set Coarse
findDomain source conn ov finalOv changed = go seeds Set.empty
  where
    edges = domainEdges source conn ov
    -- the old spaces of the changed cells, what they are to hold, the source cells under them (a source component whose cell an
    -- edit overrode and a later one fills has no cell left, and is rebuilt to say so), and the old space of every neighbour the final
    -- cell connects to over positive area: a neighbour across a sealed face is not affected
    seeds =
      nub
        ( concat
            [ coarseAt source conn ov t <> coarseAt source conn finalOv t <> coarseAt source conn Map.empty t
              <> [ n
                 | face ← cellFaces
                 , Right nb ← [neighbourTile face t]
                 , not (null (connectCells t (contentOpenings (contentAt source finalOv t)) nb (contentOpenings (contentAt source finalOv nb))))
                 , n ← coarseAt source conn ov nb
                 ]
            | t ← changed
            ]
        )
    go [] seen = seen
    go (n : rest) seen
      | Set.member n seen = go rest seen
      | otherwise = go (Set.toList (Map.findWithDefault Set.empty n edges) <> rest) (Set.insert n seen)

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
  }
  deriving stock (Eq, Show)

-- | The partition of the final terrain of a domain.
data Final = Final
  { fClasses ∷ ![FinalClass]
  -- ^ The classes in the order of their lowest cell in (z, y, x), the identity order.
  , fCuts ∷ !(Map ComponentKey [(Word8, Integer)])
  -- ^ For every source component of the domain whose pieces are named, the cuts of its grid: the axis and the coordinate.
  , fUnits ∷ !Int
  -- ^ The grid cells and edges the work took: what a step is charged.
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

-- | The rebuilt partition of the final terrain of a domain.
--
-- The domain is given as the source components it holds and the runs of the /final/ overlay in it (named by column and lower
-- level), with the cuts the components were left with before, so that old knowledge boundaries stay boundaries.
solveFinal ∷ Source → Connectivity → Overlay → [ComponentKey] → [(Column, Int64)] → Map ComponentKey [(Word8, Integer)] → [TileCoord] → Final
solveFinal source conn ov srcKeys runKeys oldCuts changed =
  Final
    { fClasses = classes
    , fCuts = cutsOut
    , fUnits = length cells + 3 * length cells
    }
  where
    -- the boxes of the source components of the domain
    srcBoxes ∷ [(ComponentKey, CellRange, Word8)]
    srcBoxes = [(key, r, m) | key ← srcKeys, Just boxes ← [componentRangesRetained conn key], (r, m) ← boxes]
    -- the final runs of the domain, with their ends
    domainRuns = [(col, lo, hi, v) | (col, lo) ← runKeys, Just (lo', hi, v) ← [runLookup col lo], lo' == lo]
    runLookup col lo = do
      runs ← Map.lookup col ov
      (hi, v) ← Map.lookup lo runs
      pure (lo, hi, v)
    -- every final run that cuts a source box of the domain: an edit inside a component, void or solid
    holeRuns =
      [ (col, lo, hi, v)
      | (col@(Column cx cy), lo, hi, v) ← overlayRuns ov
      , let x = toInteger (axisValue cx)
            y = toInteger (axisValue cy)
      , any (\(_, r, _) → x >= rangeXLo r && x < rangeXHi r && y >= rangeYLo r && y < rangeYHi r && toInteger hi > rangeZLo r && toInteger lo < rangeZHi r) srcBoxes
      ]
    allRuns = Map.elems (Map.fromList [((c, l), (c, l, h, v)) | (c, l, h, v) ← domainRuns <> holeRuns])
    changedCoords = [(toInteger (axisValue x), toInteger (axisValue y), toInteger (axisValue z)) | TileCoord x y z ← changed]
    -- the cuts of each axis
    cutsFor axis =
      Set.toAscList . Set.fromList $
        concat
          [ [lo, hi]
          | (_, r, _) ← srcBoxes
          , let (lo, hi) = axisRange axis r
          ]
          <> concat
            [ [lo', hi']
            | (Column cx cy, lo, hi, _) ← allRuns
            , let (lo', hi') = case axis of
                    0 → (toInteger (axisValue cx), toInteger (axisValue cx) + 1)
                    1 → (toInteger (axisValue cy), toInteger (axisValue cy) + 1)
                    _ → (toInteger lo, toInteger hi)
            ]
          <> concat [[c, c + 1] | t ← changedCoords, let c = coordOf axis t]
          <> [c | (_, cs) ← Map.toList oldCuts, (a, c) ← cs, fromIntegral a == axis]
          <> perLevelCuts axis
    coordOf axis (x, y, z) = case axis of
      0 → x
      1 → y
      _ → z
    axisRange axis r = case axis of
      0 → (rangeXLo r, rangeXHi r)
      1 → (rangeYLo r, rangeYHi r)
      _ → (rangeZLo r, rangeZHi r)
    -- a run that holds edited cells, other than air, has a void of its own at every level
    perLevelCuts axis
      | axis == (2 ∷ Int) =
          concat [[toInteger l .. toInteger h] | (_, l, h, v) ← allRuns, isCellRun v]
      | otherwise = []
    isCellRun (RunTag ReplaceAir) = False
    isCellRun _ = True
    -- the cuts that a family along an axis needs: the first and the last level stand alone, because only they meet what
    -- lies beyond the box on that axis
    familyAxisCuts axis =
      concat
        [ [lo + 1, hi - 1]
        | (_, r, m) ← srcBoxes
        , testBit m axis
        , let (lo, hi) = axisRange axis r
        , hi - lo > 1
        ]
    cutLists = [Set.toAscList (Set.fromList (cutsFor a <> familyAxisCuts a)) | a ← [0, 1, 2]]
    cutX = cutLists !! 0
    cutY = cutLists !! 1
    cutZ = cutLists !! 2
    index xs = Map.fromList (zip xs [0 ∷ Int ..])
    ixX = index cutX
    ixY = index cutY
    ixZ = index cutZ
    inside xs lo hi = takeWhile (< hi) (dropWhile (< lo) xs)
    intervalsIn xs lo hi = let bs = lo : inside xs (lo + 1) hi <> [hi] in zip bs (drop 1 bs)
    -- the grid cells of the source boxes
    srcCells ∷ [(Owner, Cell3, Cell3, Word8)]
    srcCells =
      [ (OwnSource key, (xa, ya, za), (xb, yb, zb), m)
      | (key, r, m) ← srcBoxes
      , (za, zb) ← intervalsIn cutZ (rangeZLo r) (rangeZHi r)
      , (ya, yb) ← intervalsIn cutY (rangeYLo r) (rangeYHi r)
      , (xa, xb) ← intervalsIn cutX (rangeXLo r) (rangeXHi r)
      ]
    -- the grid cells of the runs
    runCells ∷ [(Owner, Cell3, Cell3, Word8)]
    runCells =
      [ (OwnRun col lo, (x, y, za), (x + 1, y + 1, zb), 0)
      | (col@(Column cx cy), lo, hi, v) ← domainRuns
      , let x = toInteger (axisValue cx)
            y = toInteger (axisValue cy)
      , (za, zb) ← intervalsIn cutZ (toInteger lo) (toInteger hi)
      , let _ = v
      ]
    cells ∷ [GCell]
    cells = zipWith mk [0 ..] (mapMaybe usable (srcCells <> runCells))
    usable (owner, lo@(x, y, z), hi, m) = do
      tile ← tileAt x y z
      let content = contentAt source ov tile
          voids = case (owner, content) of
            (OwnSource key, ContentSource _) → [i | i ← [0 .. contentVoidCount content - 1], lookupVoid conn tile i == InComponent key]
            (OwnRun _ _, ContentAir) → [0]
            (OwnRun _ _, ContentCell _) → [0 .. contentVoidCount content - 1]
            _ → []
      guard (not (null voids))
      pure (owner, lo, hi, m, content, voids)
    mk n (owner, lo, hi, m, content, voids) = GCell n owner lo hi content voids (familyAxes owner lo hi m)
    familyAxes owner lo hi m = case owner of
      OwnSource _ → foldl' (.|.) 0 [bit' a | a ← [0, 1, 2 ∷ Int], testBit m a, spans a lo hi]
      OwnRun _ _ → 0
    bit' a = (2 :: Word8) ^ a
    spans a (x0, y0, z0) (x1, y1, z1) = case a of
      0 → x1 - x0 > 1
      1 → y1 - y0 > 1
      _ → z1 - z0 > 1
    cellMap ∷ Map (Int, Int, Int) GCell
    cellMap = Map.fromList [(gridIndex c, c) | c ← cells]
    gridIndex c =
      let (x, y, z) = gcLo c
       in (ixX Map.! x, ixY Map.! y, ixZ Map.! z)
    -- the edges: for every cell and axis, the cell beside it on the high side
    edges ∷ [((GCell, Int), (GCell, Int))]
    edges = concat [cellEdges c a | c ← cells, a ← [0, 1, 2 ∷ Int]]
    cellEdges c a =
      [ ((c, i), (d, j))
      | Just d ← [Map.lookup (step (gridIndex c) a) cellMap]
      , Just ta ← [tileAtHi c a]
      , Just tb ← [tileAtLo d a]
      , conn' ← connectCells ta (contentOpenings (gcContent c)) tb (contentOpenings (gcContent d))
      , let i = componentRefIndex (connectionFrom conn')
            j = componentRefIndex (connectionTo conn')
      , i `elem` gcVoids c
      , j `elem` gcVoids d
      ]
        <> [ ((c, i), (c, j))
           | spans a (gcLo c) (gcHi c)
           , Just ta ← [tileAtLo c a]
           , Just tb ← [tileAtSecond c a]
           , conn' ← connectCells ta (contentOpenings (gcContent c)) tb (contentOpenings (gcContent c))
           , let i = componentRefIndex (connectionFrom conn')
                 j = componentRefIndex (connectionTo conn')
           , i /= j
           , i `elem` gcVoids c
           , j `elem` gcVoids c
           ]
    step (i, j, k) a = case a of
      0 → (i + 1, j, k)
      1 → (i, j + 1, k)
      _ → (i, j, k + 1)
    tileAtLo c a = let (x, y, z) = gcLo c in case a of _ → tileAt x y z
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
    -- the nodes, and a node's union-find
    nodes = [(c, i) | c ← cells, i ← gcVoids c]
    selfConnected c i a =
      or
        [ componentRefIndex (connectionFrom k) == i && componentRefIndex (connectionTo k) == i
        | spans a (gcLo c) (gcHi c)
        , Just ta ← [tileAtLo c a]
        , Just tb ← [tileAtSecond c a]
        , k ← connectCells ta (contentOpenings (gcContent c)) tb (contentOpenings (gcContent c))
        ]
    -- the family of a node: the axes its levels are separate along
    familyOf c i = foldl' (.|.) 0 [bit' a | a ← [0, 1, 2 ∷ Int], testBit (gcFamily c) a, not (selfConnected c i a)]
    -- the extent of a family on the axes it is a family along, and nothing on the others
    extentOf m c =
      let (x0, y0, z0) = gcLo c
          (x1, y1, z1) = gcHi c
          on a r = if testBit m a then r else (0, 0)
       in (on 0 (x0, x1), on 1 (y0, y1), on 2 (z0, z1))
    uf0 = UF (IntMap.fromList [(nodeId c i, nodeId c i) | (c, i) ← nodes]) (IntMap.fromList [(nodeId c i, 1) | (c, i) ← nodes]) (IntMap.fromList [(nodeId c i, (m, extentOf m c)) | (c, i) ← nodes, let m = familyOf c i, m /= 0])
    uf = foldl' (\u ((a, i), (b, j)) → union u (nodeId a i) (nodeId b j)) uf0 edges
    -- the sky: a cell at the top of the world with a portal of positive area on its upper face
    skyNodes =
      [ nodeId c i
      | (c, i) ← nodes
      , let (_, _, z1) = gcHi c
      , z1 == toInteger topExclusive
      , any (\p → portalComponent p == i && openingArea (portalOpening p) > 0) (portalsOn TopFace (contentOpenings (gcContent c)))
      ]
    skyRoots = Set.fromList [find uf n | n ← skyNodes]
    -- classes: roots, then family roots expanded level by level
    rootsOf = Map.fromListWith (<>) [(find uf (nodeId c i), [(c, i)]) | (c, i) ← nodes]
    classList =
      concat
        [ case IntMap.lookup root (ufFamily uf) of
            Nothing → [(minKey members, members, Nothing, Set.member root skyRoots)]
            Just (m, _) → [(k, members, Just off, False) | (k, off) ← familyOffsets m members]
        | (root, members) ← Map.toList rootsOf
        ]
    minKey members = minimum [(z, y, x) | (c, _) ← members, let (x, y, z) = gcLo c]
    -- the instances of a family, each with its offset from the lowest cell of every member and the key it is ordered by
    familyOffsets m members =
      [ ((kz + oz, ky + oy, kx + ox), (ox, oy, oz))
      | (c, _) ← take 1 members
      , let (x0, y0, z0) = gcLo c
            (x1, y1, z1) = gcHi c
            (kz, ky, kx) = minKey members
      , oz ← if testBit m 2 then [0 .. z1 - z0 - 1] else [0]
      , oy ← if testBit m 1 then [0 .. y1 - y0 - 1] else [0]
      , ox ← if testBit m 0 then [0 .. x1 - x0 - 1] else [0]
      ]
    ordered = sortOn (\(k, _, _, _) → k) classList
    classes = [mkClass members off sky | (_, members, off, sky) ← ordered]
    mkClass members off sky =
      FinalClass
        { fcMembers = coalesceRuns (concat [memberOf c i off | (c, i) ← members])
        , fcCells = [cell | (c, i) ← members, Just cell ← [cellTile c i off]]
        , fcSky = sky
        , fcSize = length members
        }
    cellTile c i off =
      let (x, y, z) = gcLo c
          (ox, oy, oz) = fromMaybe (0, 0, 0) off
       in (\t → (t, i)) <$> tileAt (x + ox) (y + oy) (z + oz)
    memberOf c i off =
      let (x, y, z) = gcLo c
          (x1, y1, z1) = gcHi c
          (ox, oy, oz) = fromMaybe (0, 0, 0) off
       in case gcOwner c of
            OwnSource key → [MemberPiece key (x + ox, y + oy, z + oz) i]
            OwnRun col _ → [MemberRun col (fromInteger (z + oz)) (fromInteger (z + oz + (if isJust off then 1 else z1 - z))) i | let _ = (x1, y1)]
    coalesceRuns ms = go (sort ms)
      where
        go (MemberRun c1 l1 h1 i1 : MemberRun c2 l2 h2 i2 : rest)
          | c1 == c2 && i1 == i2 && h1 == l2 = go (MemberRun c1 l1 h2 i1 : rest)
        go (m : rest) = m : go rest
        go [] = []
    cutsOut =
      Map.map (Set.toAscList . Set.fromList) $
        Map.fromListWith
          (<>)
          ( [ (key, [(fromIntegral a, c) | a ← [0, 1, 2 ∷ Int], c ← cutsAlong a lo hi])
            | (key, r, _) ← srcBoxes
            , let lo = (rangeXLo r, rangeYLo r, rangeZLo r)
                  hi = (rangeXHi r, rangeYHi r, rangeZHi r)
            ]
              <> [ (key, [(fromIntegral a, c) | a ← [0, 1, 2 ∷ Int], testBit m a, c ← [coordOf a lo .. coordOf a hi]])
                 | (_, members, Just _, _) ← classList
                 , (c', _) ← members
                 , OwnSource key ← [gcOwner c']
                 , let lo = gcLo c'
                       hi = gcHi c'
                       m = gcFamily c'
                 ]
          )
    cutsAlong a (xl, yl, zl) (xh, yh, zh) = case a of
      0 → xl : inside cutX xl xh
      1 → yl : inside cutY yl yh
      _ → zl : inside cutZ zl zh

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
