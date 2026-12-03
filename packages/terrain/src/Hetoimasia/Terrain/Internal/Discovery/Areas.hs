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
import Data.List (partition, sort, tails)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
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

-- | An area that shares a tile with another, if any does. The areas are cut on whichever axis
-- separates some of them, each side holding those that reach it, so two that share a tile are
-- always on one side together; only a set no axis separates is compared pair by pair.
overlapping ∷ [Area] → Maybe Area
overlapping areas
  | null (drop 8 areas) = pairs
  | otherwise = case separated of
      (below, above) : _ → overlapping below <|> overlapping above
      [] → pairs
  where
    total = length areas
    separated =
      [ (below, above)
      | axis ← [AxisX, AxisY, AxisZ]
      -- the middle of the distinct lower ends, so that many areas sharing one do not hide a cut
      , let ends = Set.toAscList (Set.fromList (map (lowerOn axis) areas))
      , cut : _ ← [drop (length ends `div` 2) ends]
      , let below = filter (\a → lowerOn axis a < cut) areas
            above = filter (\a → upperOn axis a > cut) areas
      , length below < total
      , length above < total
      ]
    pairs = case [b | a : rest ← tails areas, b ← rest, meet a b] of
      b : _ → Just b
      [] → Nothing
    meet a b = and [lowerOn axis a < upperOn axis b && lowerOn axis b < upperOn axis a | axis ← [AxisX, AxisY, AxisZ]]

areaHolds ∷ Area → TileCoord → Bool
areaHolds (Area (TileCoord x y z) (x1, y1, z1) _) (TileCoord a b c) =
  within x x1 a && within y y1 b && within z z1 c
  where
    within lo hi v = axisValue lo <= axisValue v && axisValue v < hi
