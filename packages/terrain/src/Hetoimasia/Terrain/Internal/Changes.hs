-- | The retained-replacement overlay behind "Hetoimasia.Terrain.Changes".
--
-- Private to the package: the constructor is reachable only from inside, so a
-- value is always canonical. Per column the overlay is a sorted set of
-- disjoint half-open runs keyed by lower level, each holding a 'ChangeRun'
-- value: a source-relative tag or an exact final cell. No two adjacent runs
-- hold equal values, and a column with no run has no entry. A level whose
-- final cell equals its source cell has no run ('retainFinal').
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Changes
  ( Changes (..)
  , Replacement (..)
  , ChangeRun (..)
  , Rewrite (..)
  , emptyChanges
  , replacementRunMap
  , assignRange
  , meetReplacement
  , retainFinal
  , isPayloadRun
  , isExactRun
  ) where

import Data.Bits ((.&.))
import Data.Int (Int64)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Internal.Cell (Cell (..), Column, cellOccupant)
import Hetoimasia.Terrain.Internal.Interval (IntervalMap)
import Hetoimasia.Terrain.Internal.Shape (CornerMask, cornerMaskValue, mkCornerMask)

-- | What a source-relative run does to the levels it covers: makes them air, or
-- limits each solid level to a corner mask. A mask is never zero, since zero is
-- air, and a tag never creates material: a level whose source cell is air stays
-- air under it.
data Replacement
  = ReplaceAir
  | ReplaceMask !CornerMask
  deriving stock (Eq, Show)

-- | What one retained run holds: a source-relative tag, or the exact final cell
-- of every level it covers whatever the source holds there. An exact cell is a
-- solid with a nonzero corner mask when it is a corner solid, never air.
data ChangeRun
  = Tagged !Replacement
  | Exact !Cell
  deriving stock (Eq, Show)

-- | A rewrite of one level range's retained value.
data Rewrite
  = -- | Leave the level as it is.
    Keep
  | -- | The level now holds this value.
    Set !ChangeRun
  | -- | The level now holds no run and reads the source.
    Clear

-- | Canonical retained runs per column, with the running totals of all runs,
-- of the runs that carry a payload word (a mask or an exact cell) and of the
-- exact ones among those.
data Changes = Changes
  { changeColumns ∷ !(Map Column (IntervalMap ChangeRun))
  , changeRuns ∷ !Int
  , changePayloadRuns ∷ !Int
  , changeExactRuns ∷ !Int
  }
  deriving stock (Eq, Show)

-- | The fresh-session value: nothing replaced.
emptyChanges ∷ Changes
emptyChanges = Changes Map.empty 0 0 0

-- | Whether a run carries a payload word: every run but an air tag.
isPayloadRun ∷ ChangeRun → Bool
isPayloadRun (Tagged ReplaceAir) = False
isPayloadRun _ = True

-- | Whether a run holds an exact cell.
isExactRun ∷ ChangeRun → Bool
isExactRun (Exact _) = True
isExactRun _ = False

-- | How a level whose final cell is @final@ is retained over a source cell
-- @source@: no run when the two are equal, the air tag for air, the mask tag
-- for a corner solid of the source's own material at that level, and the exact
-- cell otherwise. One rule for every edit, so equal contents have one form.
retainFinal ∷ Cell → Cell → Rewrite
retainFinal source final
  | final == source = Clear
  | otherwise = case final of
      Air → Set (Tagged ReplaceAir)
      CornerSolid material mask
        | Just (own, _) ← cellOccupant source, own == material → Set (Tagged (ReplaceMask mask))
      _ → Set (Exact final)

-- | A column's runs, as stored: stepping searches this map in place, so
-- building a view of a column copies nothing.
replacementRunMap ∷ Changes → Column → IntervalMap ChangeRun
replacementRunMap changes column = Map.findWithDefault Map.empty column (changeColumns changes)

-- | The replacement both tags keep: the corners that both leave set. Air is
-- mask zero, so it wins over any mask. Symmetric, associative and idempotent.
meetReplacement ∷ Replacement → Replacement → Replacement
meetReplacement ReplaceAir _ = ReplaceAir
meetReplacement _ ReplaceAir = ReplaceAir
meetReplacement (ReplaceMask a) (ReplaceMask b) =
  case mkCornerMask (cornerMaskValue a .&. cornerMaskValue b) of
    Right mask | cornerMaskValue mask /= 0 → ReplaceMask mask
    _ → ReplaceAir

-- | Rewrite the retained value of every level of @[lo, hi)@ in one column: @f@
-- receives the level's current value ('Nothing' for a level with no run) and
-- returns its rewrite. A run is split at either end of the range, and equal
-- neighbours coalesce, so no unaffected level changes. The work is logarithmic plus the runs and gaps the range meets: the
-- result is built from the affected pieces once, never by reinserting them.
assignRange ∷ Column → Int64 → Int64 → (Maybe ChangeRun → Rewrite) → Changes → Changes
assignRange column lo hi f (Changes columns total payloads exacts) =
  Changes
    (if Map.null updated then Map.delete column columns else Map.insert column updated columns)
    (total - Map.size existing + Map.size updated)
    (payloads - countRuns isPayloadRun existing + countRuns isPayloadRun updated)
    (exacts - countRuns isExactRun existing + countRuns isExactRun updated)
  where
    existing = Map.findWithDefault Map.empty column columns
    updated = Map.union (Map.union (Map.deleteMax keptBelow) rebuilt) (Map.deleteMin keptAbove)

    -- The rewritten pieces, with the run on either side that they may join,
    -- coalesced once in order and built as one map.
    rebuilt =
      Map.fromDistinctAscList
        [ (a, (b, p))
        | (a, b, p) ← coalescePieces (maybe [] (pure . triple) (Map.lookupMax keptBelow) ++ concatMap rewrite (walk lo inRange) ++ maybe [] (pure . triple) (Map.lookupMin keptAbove))
        ]
    triple (a, (b, p)) = (a, b, p)

    -- Only runs from the one before @lo@ to the one at @hi@ can differ, so the
    -- counts are corrected from that neighbourhood alone.
    from = maybe lo fst (Map.lookupLT lo existing)
    countRuns kind = Map.size . Map.filter (kind . snd) . Map.takeWhileAntitone (<= hi) . Map.dropWhileAntitone (< from)

    (below, rest) = Map.spanAntitone (< lo) existing
    (middle, above) = Map.spanAntitone (< hi) rest

    -- The run that straddles @lo@ is the last one starting below it: it keeps
    -- its part below the range, and its part inside joins the runs to rewrite.
    (keptBelow, straddle) = case Map.lookupMax below of
      Just (k, (e, p)) | e > lo → (Map.insert k (lo, p) below, [(lo, e, p)])
      _ → (below, [])
    overlapping = straddle ++ [(s, e, p) | (s, (e, p)) ← Map.toAscList middle]

    -- The last overlapping run may reach past @hi@: the rest stays as it is.
    (inRange, keptAbove) = case reverse overlapping of
      (s, e, p) : earlier | e > hi → (reverse ((s, hi, p) : earlier), Map.insert hi (e, p) above)
      _ → (overlapping, above)

    -- The runs and the gaps between them that tile @[lo, hi)@, in order.
    walk z pieces
      | z >= hi = []
      | otherwise = case pieces of
          (a, b, p) : more
            | a > z → (z, a, Nothing) : (a, b, Just p) : walk b more
            | otherwise → (a, b, Just p) : walk b more
          [] → [(z, hi, Nothing)]

    rewrite (a, b, current) = case f current of
      Keep → [(a, b, p) | p ← maybe [] pure current]
      Set p → [(a, b, p)]
      Clear → []

-- | Merge each run with the next when they touch and carry the same tag. The
-- input is ascending and disjoint.
coalescePieces ∷ [(Int64, Int64, ChangeRun)] → [(Int64, Int64, ChangeRun)]
coalescePieces ((a, b, p) : (c, d, q) : rest)
  | b == c && p == q = coalescePieces ((a, d, p) : rest)
coalescePieces (piece : rest) = piece : coalescePieces rest
coalescePieces [] = []
