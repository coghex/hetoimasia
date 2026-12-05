-- | Stepping through one column of source plus retained replacements.
--
-- A column's content is the composition of three interval maps: the column's
-- authored patches over the shared base layers give the source cell, and the
-- retained runs then make a level air, limit it to a corner mask of the source
-- cell's own material, or give it an exact final cell whatever the source holds
-- there. A level none of them covers is air. 'step'
-- answers, for one level, a run of constant content that ends at the nearest
-- boundary of any of the three, so a long empty, replaced or solid stretch is
-- one step. The
-- work of every query here is proportional to the intervals it crosses, never
-- to the levels between them.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Column
  ( ColumnView
  , columnView
  , step
  , sourceCellIn
  , cellIn
  , runsIn
  , runsUnder
  , highestIn
  , highestBetween
  ) where

import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Internal.Cell
import Hetoimasia.Terrain.Internal.Changes
import Hetoimasia.Terrain.Internal.Interval
import Hetoimasia.Terrain.Internal.Source

-- | One column's three composed interval maps.
data ColumnView = ColumnView
  { viewBase ∷ !(IntervalMap Cell)
  , viewPatches ∷ !(IntervalMap Cell)
  , viewReplaced ∷ !Replaced
  }

-- | The view of one column; building it reads only that column's records.
columnView ∷ Source → Changes → Column → ColumnView
columnView source changes column =
  ColumnView
    { viewBase = sourceLayerMap source
    , viewPatches = Map.findWithDefault Map.empty column (sourcePatchMap source)
    , viewReplaced = replacedIn changes column
    }

-- | The run of constant content around level @z@: @(lo, hi, cell)@ with
-- @lo <= z < hi@. Not necessarily maximal; adjacent equal runs are coalesced by
-- the caller. A mask run is resolved against the source material of this step,
-- and the step ends at every source boundary, so a mask run that spans a
-- material boundary reads each level with its own material. An exact run reads
-- its own cell at every level, so a solid in a source-air gap is found by the
-- same steps.
step ∷ ColumnView → Int64 → (Int64, Int64, Cell)
step view z = (lo, hi, cell)
  where
    base = spanAt (viewBase view) z
    patch = spanAt (viewPatches view) z
    replaced = replacedSpan (viewReplaced view) z
    lo = maximum [spanLo base, spanLo patch, spanLo replaced]
    hi = minimum [spanHi base, spanHi patch, spanHi replaced]
    source = sourceOf patch base
    cell = maybe source (replacedCell source) (spanValue replaced)

-- | What a source cell reads as under a retained run.
replacedCell ∷ Cell → ChangeRun → Cell
replacedCell source = \case
  Tagged ReplaceAir → Air
  Tagged (ReplaceMask mask) → case cellOccupant source of
    Just (material, _) → cornerCell material mask
    Nothing → Air
  Exact exact → exact

-- | The source's own cell at one level, before any retained run.
sourceCellIn ∷ ColumnView → Int64 → Cell
sourceCellIn view z = sourceOf (spanAt (viewPatches view) z) (spanAt (viewBase view) z)

-- | The source cell from the spans of its patches and base layers: a patch wins.
sourceOf ∷ Span Cell → Span Cell → Cell
sourceOf patch base = case (spanValue patch, spanValue base) of
  (Just patched, _) → patched
  (Nothing, Just layered) → layered
  (Nothing, Nothing) → Air

-- | The cell at one level.
cellIn ∷ ColumnView → Int64 → Cell
cellIn view z = let (_, _, cell) = step view z in cell

-- | The coalesced runs covering @[lo, hi)@ exactly, produced lazily in
-- ascending order so a consumer can stop at a bound without computing the rest.
runsIn ∷ ColumnView → Int64 → Int64 → [(Int64, Int64, Cell)]
runsIn view lo hi = coalesce (go lo)
  where
    go z
      | z >= hi = []
      | otherwise =
          let (_, stop, cell) = step view z
              end = min stop hi
           in (z, end, cell) : go end

-- | 'runsIn' of a view that holds no retained run, under the retained runs of its column given as a list, ascending and
-- disjoint, as a store holds them: the same runs 'runsIn' answers from their overlay. Each given run is passed once and
-- none is kept.
runsUnder ∷ ColumnView → Int64 → Int64 → [(Int64, Int64, ChangeRun)] → [(Int64, Int64, Cell)]
runsUnder view lo hi = coalesce . go lo
  where
    go z runs
      | z >= hi = []
      | otherwise =
          let (_, stop, source) = step view z
           in case dropWhile (\(_, end, _) → end <= z) runs of
                remaining@((from, to, run) : _)
                  | from <= z → let end = minimum [stop, to, hi] in (z, end, replacedCell source run) : go end remaining
                  | otherwise → let end = minimum [stop, from, hi] in (z, end, source) : go end remaining
                [] → let end = min stop hi in (z, end, source) : go end []

-- | Adjacent runs of one cell, joined.
coalesce ∷ [(Int64, Int64, Cell)] → [(Int64, Int64, Cell)]
coalesce ((a, b, c) : (b', e, c') : rest)
  | b == b' && c == c' = coalesce ((a, e, c) : rest)
coalesce (run : rest) = run : coalesce rest
coalesce [] = []

-- | The highest level holding a solid cell, searched downward one run at a
-- time from the top of the supported range, and 'Nothing' for an empty column.
highestIn ∷ ColumnView → Maybe (Int64, Cell)
highestIn view = highestBetween view bottomLevel topExclusive

-- | The highest level of @[bottom, ceiling)@ holding a solid cell, searched downward one run at a time from the ceiling.
highestBetween ∷ ColumnView → Int64 → Int64 → Maybe (Int64, Cell)
highestBetween view bottom = go
  where
    go top
      | top <= bottom = Nothing
      | otherwise =
          let z = top - 1
              (lo, _, cell) = step view z
           in case cell of
                Air → go lo
                Solid {} → Just (z, cell)
                CornerSolid {} → Just (z, cell)
