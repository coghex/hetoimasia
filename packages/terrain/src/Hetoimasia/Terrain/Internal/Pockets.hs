-- | The pockets of covered air of one packed chunk of a function source: the analysis behind "Hetoimasia.Terrain.Pockets".
--
-- The analysis is a pure function of the source and one packed chunk. It classes every cell by the stated levels and the
-- sky-level function alone, takes every fact about where empty space passes from "Hetoimasia.Terrain.Internal.Connectivity.Kind"
-- (which asks "Hetoimasia.Terrain.Opening"), and joins the empty spaces of face-neighbouring covered cells with a union-find
-- over /pieces/. A piece is the unit of work: the covered cells of one run of one column that hold empty space, as one piece
-- when the run's kind joins itself upward (air, and every slope whose own top and bottom openings overlap), and as one piece
-- per level when it does not (two stacked cells of such a slope are not joined to each other). A run of air is therefore one
-- piece however many levels it spans, and no step walks it level by level. The pieces of a column ascend and are disjoint.
--
-- == Work and answer
--
-- There are at most as many pieces as covered cells of the chunk (one per cell is the worst case, reached only by stacked
-- slopes that do not join upward), so at most 256 columns of 32 levels. A piece joins the piece above it, and each pair of
-- neighbouring columns is swept once along its levels, every comparison passing one piece of one of the two columns, so the
-- joins of a pair are at most the sum of its two columns' piece counts. Each piece takes at most four sky and opening checks on
-- its side faces and two on its top and bottom, each a comparison of levels. The answer holds one run per piece at most, and at
-- most one opening run per piece and face. Both are bounded by the chunk's size alone. The sky-level function is called for the
-- 256 columns of the chunk and for the 64 columns that border it, at most once each; the chunk function is never called.
--
-- State, ownership and lifetime: none. Every value is immutable and every function pure.
module Hetoimasia.Terrain.Internal.Pockets
  ( PocketId (..)
  , PocketRun (..)
  , FaceContent (..)
  , FaceRun (..)
  , Pocket (..)
  , CellClass (..)
  , ChunkPockets
  , chunkPockets
  , chunkPocketsOver
  , pocketsRegion
  , pocketList
  , cellClass
  , spaceBelow
  ) where

import Control.DeepSeq (NFData (..))
import Control.Monad (forM_, when)
import Control.Monad.ST (ST)
import Data.Array (Array, listArray, (!))
import Data.Array.ST (STUArray, newListArray, readArray, runSTUArray, writeArray)
import Data.Array.Unboxed (UArray)
import qualified Data.Array.Unboxed as Unboxed
import Data.Int (Int64)
import Data.List (mapAccumL, sort, sortOn)
import qualified Data.Map.Strict as Map
import Data.Word (Word8)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Internal.Cell (Column (..))
import Hetoimasia.Terrain.Internal.Connectivity.Kind
  ( Kind
  , joined
  , joinedAlong
  , kindAir
  , kindHasVoid
  , kindOfCell
  , kindOpensOn
  )
import Hetoimasia.Terrain.Internal.Coordinate (AxisCoord (..), axisMaxValue, axisMinValue)
import Hetoimasia.Terrain.Internal.Generated
  ( GeneratedShape (..)
  , GeneratedSource
  , PackedChunk
  , chunkRegion
  , generatedHighest
  , generatedLowest
  , generatedShapeKey
  , generatedSky
  , packedRuns
  , statesAir
  )
import Hetoimasia.Terrain.Internal.Shape (ShapeKey (..), Side (..), cornerMaskValue)

-- ---------------------------------------------------------------------------
-- The answer

-- | A pocket's identity: its chunk's region and its first cell in ascending order of level, then y, then x, each as the
-- cell's offset within the chunk. Its order is the order of those fields, region first.
data PocketId = PocketId
  { pocketRegion ∷ !RegionCoord
  , pocketFirstLevel ∷ !Word8
  , pocketFirstY ∷ !Word8
  , pocketFirstX ∷ !Word8
  }
  deriving stock (Eq, Ord, Show)

-- | The name of the one space below the lowest level of a source that states air there: that of a pocket whose first cell is the
-- lowest supported cell of the world, which the space holds. No chunk of such a source has a pocket of this name, since a whole
-- region lies below the lowest level. Over a source that states a full block below, it is the name of an ordinary pocket.
spaceBelow ∷ PocketId
spaceBelow = PocketId (RegionCoord (lowestIn 16) (lowestIn 16) (lowestIn 32)) 0 0 0
  where
    lowestIn size = fromInteger (axisMinValue `div` size)

-- | The levels of one column that a pocket holds consecutively: local x and y (0 to 15), the first level and one past the last
-- (levels 0 to 32 of the chunk).
data PocketRun = PocketRun
  { runX ∷ !Int
  , runY ∷ !Int
  , runLo ∷ !Int
  , runHi ∷ !Int
  }
  deriving stock (Eq, Ord, Show)

-- | What a pocket's cell holds where it opens on a face: air, or the slope.
data FaceContent = FaceAir | FaceSlope !GeneratedShape
  deriving stock (Eq, Ord, Show)

-- | A pocket's opening on a face of the chunk: the face, the local x and y of the pocket's cell, the levels of the cells in a
-- run (first, and one past the last) and what the cell holds. A run on the top or bottom face is one level: the chunk's own top
-- or bottom level, or on the bottom, where the lowest level of a source that states air below lies in the chunk, that level.
data FaceRun = FaceRun
  { openingFace ∷ !FaceKind
  , openingX ∷ !Int
  , openingY ∷ !Int
  , openingLo ∷ !Int
  , openingHi ∷ !Int
  , openingContent ∷ !FaceContent
  }
  deriving stock (Eq, Ord, Show)

-- | One pocket: its identity, whether it touches open sky, its cells by runs ascending by level, then y, then x, and its
-- openings ascending by face (the top, the walls North, East, South and West, the bottom), then x, y and level.
data Pocket = Pocket
  { pocketId ∷ !PocketId
  , pocketTouchesSky ∷ !Bool
  , pocketRuns ∷ ![PocketRun]
  , pocketOpenings ∷ ![FaceRun]
  }
  deriving stock (Eq, Show)

-- | What a cell of the chunk is.
data CellClass
  = -- | At or above its column's sky level.
    OpenSky
  | -- | Covered, and holding no empty space.
    NoEmptySpace
  | -- | Covered, and its empty space is in this pocket.
    InPocket !PocketId
  | -- | Below the lowest level, where the source states air: in the one space below ('spaceBelow').
    InSpaceBelow
  deriving stock (Eq, Show)

-- | The pockets of one chunk, and the class of each of its cells.
data ChunkPockets = ChunkPockets
  { cpRegion ∷ !RegionCoord
  , cpPockets ∷ ![Pocket]
  , cpClasses ∷ !(Array Int [(Int, Int, CellClass)])
  }

-- | Every field of these is strict and of a type whose head normal form is its normal form, so evaluating one evaluates it
-- whole.
instance NFData PocketId where
  rnf p = p `seq` ()

instance NFData PocketRun where
  rnf r = r `seq` ()

instance NFData FaceContent where
  rnf c = c `seq` ()

instance NFData FaceRun where
  rnf o = o `seq` ()

instance NFData CellClass where
  rnf c = c `seq` ()

instance NFData Pocket where
  rnf (Pocket _ _ runs openings) = rnf runs `seq` rnf openings

-- | The pockets and the class of every cell, evaluated whole: what a caller that keeps an analysis forces before it keeps it, so
-- nothing of the analysis is computed later, or kept alive as work not yet done.
instance NFData ChunkPockets where
  rnf (ChunkPockets _ pockets classes) = rnf pockets `seq` rnf classes

-- | The chunk's region.
pocketsRegion ∷ ChunkPockets → RegionCoord
pocketsRegion = cpRegion

-- | The chunk's pockets, ascending by identity.
pocketList ∷ ChunkPockets → [Pocket]
pocketList = cpPockets

-- | The class of the cell at a local x and y (0 to 15) and level offset (0 to 31), or 'Nothing' outside the chunk.
cellClass ∷ ChunkPockets → Int → Int → Int → Maybe CellClass
cellClass chunk x y z
  | x < 0 || x > 15 || y < 0 || y > 15 || z < 0 || z > 31 = Nothing
  | otherwise = case [cl | (lo, hi, cl) ← cpClasses chunk ! (x * 16 + y), lo <= z, z < hi] of
      cl : _ → Just cl
      [] → Nothing

-- ---------------------------------------------------------------------------
-- The analysis

-- | The unit of work: the covered cells of one run of one column that hold empty space, as levels @[lo, hi)@ of a kind.
data Piece = Piece
  { pieceId ∷ !Int
  , pieceX ∷ !Int
  , pieceY ∷ !Int
  , pieceLo ∷ !Int64
  , pieceHi ∷ !Int64
  , pieceKind ∷ !Kind
  }

-- | The pockets of a packed chunk of a source. The chunk function is never called; the sky-level function is called for the
-- chunk's columns and the columns that border it.
chunkPockets ∷ GeneratedSource s → PackedChunk s → ChunkPockets
chunkPockets source = chunkPocketsOver source (generatedSky source)

-- | 'chunkPockets' with the sky levels of the columns read from the function given, which answers as the source's sky-level
-- function does: what an analysis that has asked those levels already gives it, so that each is asked once. It is asked for the
-- chunk's columns and the columns across its four sides, never for a corner beyond them.
chunkPocketsOver ∷ GeneratedSource s → (Column → Integer) → PackedChunk s → ChunkPockets
chunkPocketsOver source skyOf chunk =
  ChunkPockets
    { cpRegion = region
    , cpPockets = sortOn pocketId (Map.elems pockets)
    , cpClasses = listArray (0, 255) [classes i | i ← [0 .. 255]]
    }
  where
    region@(RegionCoord rx ry rz) = chunkRegion chunk
    base = rz * 32 ∷ Int64
    top = base + 32
    lowestLevel = generatedLowest source
    highestLevel = generatedHighest source
    lowest = fromInteger lowestLevel ∷ Int64
    highest = fromInteger highestLevel ∷ Int64

    -- The first level of the chunk that is analysed. Where the source states air below the lowest level, the chunk is cut there
    -- before anything is numbered or joined, so two pockets never join through the space below.
    cut = if statesAir source then max base (min top lowest) else base
    -- whether a cell under the first level analysed can hold air: one of the chunk below, or of the space below
    opensDown = base > lowest || statesAir source

    -- The level at and above which a column is open sky. A level below the lowest is what the source states there whatever the
    -- column says, and a column whose sky level is outside the stated levels is covered between them: its threshold is the
    -- highest.
    thresholdOf ∷ Integer → Int64
    thresholdOf sky
      | sky >= lowestLevel && sky <= highestLevel = fromInteger sky
      | otherwise = highest

    -- The threshold of the column at a local x and y of a chunk-sized window one cell wider on every side. A column outside the
    -- supported columns has none. Only the columns a face asks for are evaluated.
    thresholds ∷ Array (Int, Int) (Maybe Int64)
    thresholds = listArray ((-1, -1), (16, 16)) [threshold x y | x ← [-1 .. 16 ∷ Int], y ← [-1 .. 16 ∷ Int]]
    threshold lx ly
      | wx < axisMinValue || wx > axisMaxValue || wy < axisMinValue || wy > axisMaxValue = Nothing
      | otherwise = Just (thresholdOf (skyOf (Column (AxisCoord (fromInteger wx)) (AxisCoord (fromInteger wy)))))
      where
        wx = toInteger rx * 16 + toInteger lx
        wy = toInteger ry * 16 + toInteger ly
    -- the thresholds of the chunk's own columns, which the window holds
    ownThreshold ∷ Int → Int → Int64
    ownThreshold lx ly = maybe highest id (thresholds ! (lx, ly))

    -- The pieces of every column, numbered across the chunk.
    columnPieces ∷ Array Int [Piece]
    columnPieces = listArray (0, 255) (snd (mapAccumL numbered 0 [rawPieces lx ly | lx ← [0 .. 15], ly ← [0 .. 15]]))
    numbered next raw = (next + length raw, [Piece i x y lo hi k | (i, (x, y, lo, hi, k)) ← zip [next ..] raw])
    pieceCount = sum [length (columnPieces ! i) | i ← [0 .. 255]]
    allPieces = concat [columnPieces ! i | i ← [0 .. 255]]
    piecesAt lx ly = columnPieces ! (lx * 16 + ly)

    -- A column's pieces: its runs clipped to the levels under its sky level, the cells that hold empty space, split into one
    -- piece per level where a run's kind does not join itself upward.
    rawPieces lx ly =
      concatMap split
        [ (max lo cut, min hi covered, kind)
        | (lo, hi, cell) ← runsOf (lx * 16 + ly)
        , max lo cut < min hi covered
        , let kind = kindOfCell cell
        , kindHasVoid kind
        ]
      where
        covered = min top (ownThreshold lx ly)
        split (lo, hi, kind)
          | joinedAlong 2 kind = [(lx, ly, lo, hi, kind)]
          | otherwise = [(lx, ly, z, z + 1, kind) | z ← [lo .. hi - 1]]
    runsOf i = go base (packedRuns source chunk i)
      where
        go _ [] = []
        go lo ((end, cell) : later) = let hi = base + fromIntegral end in (lo, hi, cell) : go hi later

    -- Every join of empty spaces inside the chunk: up a column, and east and south between neighbouring columns.
    joins =
      concat
        [ [(pieceId a, pieceId b) | (a, b) ← zip ps (drop 1 ps), pieceHi a == pieceLo b, joined 2 (pieceKind a) (pieceKind b)]
        | lx ← [0 .. 15]
        , ly ← [0 .. 15]
        , let ps = piecesAt lx ly
        ]
        <> concat [sweep 0 (piecesAt lx ly) (piecesAt (lx + 1) ly) | lx ← [0 .. 14], ly ← [0 .. 15]]
        <> concat [sweep 1 (piecesAt lx ly) (piecesAt lx (ly + 1)) | lx ← [0 .. 15], ly ← [0 .. 14]]
    -- the pieces of two neighbouring columns, which overlap in levels in order
    sweep ∷ Int → [Piece] → [Piece] → [(Int, Int)]
    sweep axis = go
      where
        go (a : as) (b : bs) =
          let here = [(pieceId a, pieceId b) | max (pieceLo a) (pieceLo b) < min (pieceHi a) (pieceHi b), joined axis (pieceKind a) (pieceKind b)]
              rest
                | pieceHi a < pieceHi b = go as (b : bs)
                | pieceHi b < pieceHi a = go (a : as) bs
                | otherwise = go as bs
           in here <> rest
        go _ _ = []

    roots ∷ UArray Int Int
    roots = unionAll pieceCount joins

    -- The cell of a column across a side face, as a local x and y of the window, and whether it lies outside the chunk.
    across s lx ly = case s of
      North → (lx, ly - 1)
      East → (lx + 1, ly)
      South → (lx, ly + 1)
      West → (lx - 1, ly)
    outsideChunk (nx, ny) = nx < 0 || nx > 15 || ny < 0 || ny > 15

    -- Whether a piece touches open sky: its top face, or a side face, has a portal of positive area onto a cell at or above the
    -- sky level of its column. Below it is never open sky.
    touchesSky ∷ Piece → Bool
    touchesSky p =
      (kindOpensOn TopFace kind && pieceHi p >= ownThreshold (pieceX p) (pieceY p))
        || or
          [ kindOpensOn (WallFace s) kind && max (pieceLo p) t' < pieceHi p
          | s ← [North, East, South, West]
          , Just t' ← [thresholds ! across s (pieceX p) (pieceY p)]
          ]
      where
        kind = pieceKind p

    -- The openings of a piece on the faces of the chunk: a portal of positive area onto a covered cell across the face. A column
    -- outside the supported columns, and the named full block below the lowest level, give none. Air stated below the lowest
    -- level is under the first level analysed, and gives an opening on the bottom.
    openingsOf ∷ Piece → [FaceRun]
    openingsOf p =
      [FaceRun TopFace lx ly 31 32 content | kindOpensOn TopFace kind, hi == top, hi < ownThreshold lx ly]
        <> [FaceRun BottomFace lx ly (fromIntegral (cut - base)) (fromIntegral (cut - base) + 1) content | kindOpensOn BottomFace kind, lo == cut, opensDown]
        <> [ FaceRun (WallFace s) lx ly (fromIntegral (a - base)) (fromIntegral (b - base)) content
           | s ← [North, East, South, West]
           , kindOpensOn (WallFace s) kind
           , let across' = across s lx ly
           , outsideChunk across'
           , Just t' ← [thresholds ! across']
           , let a = max lo lowest
           , let b = min hi t'
           , a < b
           ]
      where
        lx = pieceX p
        ly = pieceY p
        kind = pieceKind p
        content = faceContent kind
        lo = pieceLo p
        hi = pieceHi p

    -- The pockets: each root's pieces.
    grouped ∷ Map.Map Int [Piece]
    grouped = Map.fromListWith (<>) [(roots Unboxed.! pieceId p, [p]) | p ← allPieces]
    pockets ∷ Map.Map Int Pocket
    pockets = Map.map build grouped
    build ps =
      Pocket
        { pocketId = identityOf ps
        , pocketTouchesSky = any touchesSky ps
        , pocketRuns = sortOn (\r → (runLo r, runY r, runX r)) (mergeRuns (sortOn (\p → (pieceX p, pieceY p, pieceLo p)) ps))
        , pocketOpenings = mergeOpenings (sort (concatMap openingsOf ps))
        }
    -- the first cell in ascending order of level, then y, then x
    identityOf ps =
      let (z, y, x) = minimum [(pieceLo p, pieceY p, pieceX p) | p ← ps]
       in PocketId region (fromIntegral (z - base)) (fromIntegral y) (fromIntegral x)
    -- consecutive levels of one column are one run; the runs sort by level, then y, then x
    mergeRuns ∷ [Piece] → [PocketRun]
    mergeRuns = foldr add []
      where
        add p (next : rest)
          | runX next == pieceX p && runY next == pieceY p && runLo next == fromIntegral (pieceHi p - base) =
              PocketRun (pieceX p) (pieceY p) (fromIntegral (pieceLo p - base)) (runHi next) : rest
        add p rest = PocketRun (pieceX p) (pieceY p) (fromIntegral (pieceLo p - base)) (fromIntegral (pieceHi p - base)) : rest
    mergeOpenings ∷ [FaceRun] → [FaceRun]
    mergeOpenings = foldr add []
      where
        add r (next : rest)
          | openingFace next == openingFace r
          , openingX next == openingX r
          , openingY next == openingY r
          , openingContent next == openingContent r
          , openingLo next == openingHi r =
              r {openingHi = openingHi next} : rest
        add r rest = r : rest

    -- The pocket each piece is in, and the class of every cell of a column.
    identities ∷ Map.Map Int PocketId
    identities = Map.map pocketId pockets
    classes i =
      let (lx, ly) = i `divMod` 16
          covered = max cut (min top (ownThreshold lx ly))
          segment a b cl = [(fromIntegral (a - base), fromIntegral (b - base), cl) | a < b]
          go z [] = segment z covered NoEmptySpace <> segment (max z covered) top OpenSky
          go z (p : ps) = segment z (pieceLo p) NoEmptySpace <> segment (pieceLo p) (pieceHi p) (InPocket (identities Map.! (roots Unboxed.! pieceId p))) <> go (pieceHi p) ps
       in segment base cut InSpaceBelow <> go cut (columnPieces ! i)

-- | The content a face run reports: air, or the slope whose corner mask is the kind.
faceContent ∷ Kind → FaceContent
faceContent kind
  | kind == kindAir = FaceAir
  | otherwise = case [shape | shape ← [minBound .. maxBound], maskOf shape == kind] of
      shape : _ → FaceSlope shape
      [] → FaceAir
  where
    maskOf shape = case generatedShapeKey shape of
      CornerKey mask → cornerMaskValue mask

-- | A representative of every piece after the joins: the lowest numbered piece of each set.
unionAll ∷ Int → [(Int, Int)] → UArray Int Int
unionAll count edges = runSTUArray $ do
  parent ← newListArray (0, count - 1) [0 .. count - 1]
  forM_ edges $ \(a, b) → do
    ra ← find parent a
    rb ← find parent b
    when (ra /= rb) (writeArray parent (max ra rb) (min ra rb))
  forM_ [0 .. count - 1] $ \x → find parent x >>= writeArray parent x
  pure parent
  where
    find ∷ STUArray s Int Int → Int → ST s Int
    find parent x = do
      p ← readArray parent x
      if p == x
        then pure x
        else do
          grand ← readArray parent p
          writeArray parent x grand
          find parent grand
