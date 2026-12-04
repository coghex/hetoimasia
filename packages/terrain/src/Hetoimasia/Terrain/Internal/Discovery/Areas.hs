-- | A point lookup over disjoint areas, for the provider over a map of records.
--
-- The areas are split on one axis at the lower end of the middle one: those that cross that cut
-- are disjoint in the other two axes, and are indexed the same way on the next axis; on the last,
-- disjoint intervals are an ordered map. A lookup follows one side of each cut, so it does not
-- grow with the number of areas as a scan would.
--
-- State, ownership and lifetime: none. Pure values.
module Hetoimasia.Terrain.Internal.Discovery.Areas
  ( AreaIndex
  , areaIndex
  , areaAt
  , areaHolds
  , overlapping
  ) where

import Control.Applicative ((<|>))
import Data.Int (Int64)
import Data.List (partition, sort)
import qualified Data.Map.Strict as Map
import Data.Map.Strict (Map)
import Hetoimasia.Terrain.Coordinate (TileCoord (..), axisValue)
import Hetoimasia.Terrain.Internal.Connectivity.Index (Axis (..))
import Hetoimasia.Terrain.Internal.Discovery.Records

data AreaIndex
  = Empty
  | -- | Areas whose intervals on one axis are disjoint, by their lower end.
    Ordered !Axis !(Map Int64 Area)
  | -- | The areas that cross a cut of an axis, with the least lower and greatest upper end they
    -- have on it, those wholly below the cut and those wholly above.
    Split !Axis !Int64 !Int64 !Int64 AreaIndex AreaIndex AreaIndex

lowerOn ∷ Axis → Area → Int64
lowerOn axis (Area (TileCoord x y z) _ _) = axisValue (pick axis (x, y, z))

upperOn ∷ Axis → Area → Int64
upperOn axis (Area _ upper _) = pick axis upper

pick ∷ Axis → (a, a, a) → a
pick AxisX (x, _, _) = x
pick AxisY (_, y, _) = y
pick AxisZ (_, _, z) = z

-- | Index areas no two of which share a tile.
areaIndex ∷ [Area] → AreaIndex
areaIndex = build [AxisX, AxisY, AxisZ]
  where
    build _ [] = Empty
    build [axis] areas = Ordered axis (Map.fromList [(lowerOn axis a, a) | a ← areas])
    build axes@(axis : rest) areas =
      case drop (length areas `div` 2) (sort (map (lowerOn axis) areas)) of
        [] → Empty
        cut : _ →
          let (below, others) = partition (\a → upperOn axis a <= cut) areas
              (above, across) = partition (\a → lowerOn axis a > cut) others
              lowest = minimum (cut : map (lowerOn axis) across)
              highest = maximum (cut : map (upperOn axis) across)
           in Split axis cut lowest highest (build rest across) (build axes below) (build axes above)
    build [] _ = Empty

-- | The area that holds a tile.
areaAt ∷ AreaIndex → TileCoord → Maybe Area
areaAt index tile@(TileCoord x y z) = go index
  where
    own axis = axisValue (pick axis (x, y, z))
    go Empty = Nothing
    go (Ordered axis areas) = case Map.lookupLE (own axis) areas of
      Just (_, area) | areaHolds area tile → Just area
      _ → Nothing
    -- the crossing areas are searched only where one of them could reach the tile
    go (Split axis cut lowest highest across below above) =
      (if own axis >= lowest && own axis < highest then go across else Nothing)
        <|> go (if own axis < cut then below else above)

-- | An area that shares a tile with another, if any does: a sweep over a segment tree of each axis
-- in turn (Zomorodian and Edelsbrunner's streamed boxes), which never grows with the pairs that
-- are apart. Two boxes meet when on each axis one's lower end lies in the other; areas are ordered
-- by lower end and then position, so no two ends tie.
overlapping ∷ [Area] → Maybe Area
overlapping areas = sweep indexed indexed Nothing Nothing [AxisX, AxisY, AxisZ]
  where
    indexed = zip [0 ∷ Int ..] areas

    -- the point of an area on an axis, and whether an interval holds another area's point
    point axis (n, a) = (lowerOn axis a, n)
    holds axis i p = point axis i < point axis p && lowerOn axis (snd p) < upperOn axis (snd i)

    meet a b = and [lowerOn axis a < upperOn axis b && lowerOn axis b < upperOn axis a | axis ← [AxisX, AxisY, AxisZ]]

    pairwise intervals points =
      case [snd p | i ← intervals, p ← points, fst i /= fst p, meet (snd i) (snd p)] of
        found : _ → Just found
        [] → Nothing

    -- intervals against the points that lie in [low, high) of the first axis left
    sweep intervals points low high axes
      | null intervals || null points = Nothing
      | few intervals || few points = pairwise intervals points
      | otherwise = case axes of
          [] → pairwise intervals points
          [axis] →
            -- on the last axis every pair reached already meets on the others
            let sorted = Map.fromList [(point axis p, p) | p ← points]
                first i = case Map.lookupGT (point axis i) sorted of
                  Just (_, p) | holds axis i p → Just (snd p)
                  _ → Nothing
             in foldr (\i rest → first i <|> rest) Nothing intervals
          axis : rest →
            let spans i = case (low, high) of
                  (Just from, Just to) → point axis i < from && upperOn axis (snd i) > fst to
                  _ → False
                (across, others) = partition spans intervals
                ordered = sort (map (point axis) points)
                middle = ordered !! (length ordered `div` 2)
                below = filter (\p → point axis p < middle) points
                above = filter (\p → point axis p >= middle) points
                reachesBelow i = point axis i < middle && maybe True (\from → upperOn axis (snd i) > fst from) low
                reachesAbove i = upperOn axis (snd i) > fst middle && maybe True (point axis i <) high
             in sweep across points Nothing Nothing rest
                  <|> sweep points across Nothing Nothing rest
                  <|> sweep (filter reachesBelow others) below low (Just middle) axes
                  <|> sweep (filter reachesAbove others) above (Just middle) high axes

    few items = null (drop 12 items)

areaHolds ∷ Area → TileCoord → Bool
areaHolds (Area (TileCoord x y z) (x1, y1, z1) _) (TileCoord a b c) =
  within x x1 a && within y y1 b && within z z1 c
  where
    within lo hi v = axisValue lo <= axisValue v && axisValue v < hi
