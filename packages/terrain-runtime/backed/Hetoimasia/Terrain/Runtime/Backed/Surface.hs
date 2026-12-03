-- | What a surface read does with the runs it gathers: where its windows start, where they go on, and the overlay its runs make.
--
-- A surface (the highest occupied cell of a column) is read in windows, downward, over the runs of one committed version. Its FIRST read
-- is of the topmost level only: a gather that keeps the nearest run below its range ('Hetoimasia.Terrain.Runtime.Backed.Gather.startGatherFloored')
-- keeps the column's last run, and every level above that run's end and above the source's top reads the source, which is air there. The
-- windows then slide down from that level, each stepping over a gap no run covers to the next level that can be occupied.
--
-- State, ownership and lifetime: none. Pure functions of the runs a gather returned.
module Hetoimasia.Terrain.Runtime.Backed.Surface
  ( surfaceProbe
  , surfaceProbeTop
  , surfaceStepDown
  , surfaceHighest
  , surfaceCursorAt
  , changesOfGathered
  ) where

import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as Text
import Hetoimasia.Terrain.Cell (Column, mkZRange)
import Hetoimasia.Terrain.Changes (ChangeLimits (..), Changes, changesFromRuns, emptyChanges)
import Hetoimasia.Terrain.Coordinate (axisValue)
import Hetoimasia.Terrain.Discovery (bodyRetained)
import Hetoimasia.Terrain.Residency (Revision)
import qualified Hetoimasia.Terrain.Query as Q
import Hetoimasia.Terrain.Runtime.Backed.Gather (PackedRuns, packedRunList)
import Hetoimasia.Terrain.Source (Source)

-- | The range of a surface's first read: the topmost level, whose floor lookup finds the column's last run.
surfaceProbe ∷ (Int64, Int64)
surfaceProbe = (2 ^ (62 ∷ Int) - 1, 2 ^ (62 ∷ Int))

-- | The level above which nothing of the column is occupied, from the first read and the source: the higher of the source's top and the
-- end of the column's last run. 'Nothing' for a column with neither a solid source cell nor a run.
surfaceProbeTop ∷ Source → Column → PackedRuns → Maybe Int64
surfaceProbeTop source column runs = case [axisValue (Q.occupiedLevel top) + 1 | Just top ← [Q.highestOccupied source emptyChanges column]] <> [hi | (_, _, hi, _) ← packedRunList runs] of
  [] → Nothing
  -- the level is evaluated: a window kept for the next read holds none of this read's runs
  levels → let !top = maximum levels in Just top

-- | Where a surface read goes on after a window with floor @lo@ whose highest occupied level ('surfaceHighest') is @found@, not in it: the level the next window ends at, or 'Nothing' when nothing below can be occupied. It steps over a gap no run covers
-- to the next level that can be occupied: the source's highest occupied cell below the window, or the end of the nearest run below it (which
-- the gather keeps), whichever is higher; a run that reaches into the window from below starts the next window at its own start. Never above
-- the window's floor.
surfaceStepDown ∷ Maybe Int64 → Int64 → PackedRuns → Maybe Int64
surfaceStepDown found lo runs = case found of
  -- an occupied cell in or above the window is the answer
  Just level | level >= lo → Nothing
  _ → case [level + 1 | Just level ← [found]] <> below of
    [] → Nothing
    levels → let !top = min lo (maximum levels) in Just top
  where
    -- the run with the greatest start at or below the floor: the nearest below the window, or the one that reaches into it
    below = case [(rlo, rhi) | (_, rlo, rhi, _) ← packedRunList runs, rlo <= lo] of
      [] → []
      candidates → let (rlo, rhi) = maximum candidates in [if rhi <= lo then rhi else rlo]

-- | The highest solid cell of a surface's column as its read knows it: the packed runs of its window (and the nearest run below it) over the source, folded
-- one run at a time into 'Q.highestOccupiedOf', so no overlay and no list of runs is built. @Just ceiling@ is the window's top, above which every window
-- already read held no occupied cell (the levels no run covers there are air); 'Nothing' is the first read, which reads the source at every level. The runs
-- are one column's, ascending, and one that only names a void changes no cell.
surfaceHighest ∷ Source → Column → Maybe Int64 → PackedRuns → Maybe Q.Occupied
surfaceHighest source column ceiling' packed =
  Q.highestOccupiedOf source column ceiling' [(range lo hi, run) | (_, lo, hi, body) ← packedRunList packed, Just run ← [bodyRetained body]]
  where
    -- a gathered run's ends were checked when the store read it
    range lo hi = either (error . show) id (mkZRange (toInteger lo) (toInteger hi))

-- | The window a surface read goes on with, from the one its predecessor made and the content revision that predecessor was read at: the window
-- is read now only at that same revision. At another (a version committed between two windows, which can place a solid above the saved
-- window) the read starts over from its first read.
surfaceCursorAt ∷ Revision → Maybe (Revision, (Int64, Int64)) → Maybe (Int64, Int64)
surfaceCursorAt revision = \case
  Just (made, window) | made == revision → Just window
  _ → Nothing

-- | The runs a gather read, air, a corner mask or an exact cell, as the pure terrain model's changes. A run that only names a void changes
-- no cell and is left out.
changesOfGathered ∷ PackedRuns → Either Text Changes
changesOfGathered packed = either (Left . Text.pack . show) Right (changesFromRuns (ChangeLimits maxBound) kept)
  where
    -- one pass over the runs, as they are decoded: no length and no second walk. The count was held to the gather's cap at every step it kept runs (a gather
    -- that would keep more fails), and coalescing never adds a run, so the limit here would only repeat it.
    kept = [(column, range, run) | (column, lo, hi, body) ← packedRunList packed, Just run ← [bodyRetained body], let range = either (error . show) id (mkZRange (toInteger lo) (toInteger hi))]
