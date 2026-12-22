-- | The retained-replacement overlay behind "Hetoimasia.Terrain.Changes".
--
-- Private to the package: the constructors are reachable only from inside, so a
-- value is always canonical. Per column the overlay is a sorted set of
-- disjoint half-open runs, each holding a 'ChangeRun' value: a source-relative
-- tag or an exact final cell. No two adjacent runs hold equal values, and a
-- column with no run has no entry. A level whose final cell equals its source
-- cell has no run ('retainFinal').
--
-- A value has one of two forms that answer alike and compare equal. The
-- /map/ form is what an edit rewrites. The /packed/ form
-- ("Hetoimasia.Terrain.Internal.Overlay") is what a reader holds: it costs a
-- fixed number of bytes a run and a column. Rewriting a packed value makes a
-- map form.
--
-- State, ownership and lifetime: none. Pure, immutable values.
module Hetoimasia.Terrain.Internal.Changes
  ( Changes
  , Replacement (..)
  , ChangeRun (..)
  , Rewrite (..)
  , emptyChanges
  , packedChanges
  , canonicalRun
  , columnRunList
  , airColumns
  , changeColumns
  , changeRuns
  , changePayloadRuns
  , changeExactRuns
  , columnCount
  , columnKeys
  , Replaced
  , replacedIn
  , replacedSpan
  , assignRange
  , meetReplacement
  , retainFinal
  , isPayloadRun
  , isExactRun
  , maxReplacedCells
  , maxRecipeReplacedCells
  ) where

import Data.Bits ((.&.))
import Data.Int (Int64)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Internal.Cell (Cell (..), Column, Occupant (..), cellOccupant)
import Hetoimasia.Terrain.Internal.Interval (IntervalMap, Span, spanAt)
import Hetoimasia.Terrain.Internal.Overlay
import Hetoimasia.Terrain.Internal.Shape (cornerMaskValue, mkCornerMask)

-- | The most cells one replacement may name over a function source, its source cell counted.
maxReplacedCells ∷ Int
maxReplacedCells = 3

-- | The most over a recipe, whose replacements may need a certificate or a closure, both made for a pair.
maxRecipeReplacedCells ∷ Int
maxRecipeReplacedCells = 2

-- | A rewrite of one level range's retained value.
data Rewrite
  = -- | Leave the level as it is.
    Keep
  | -- | The level now holds this value.
    Set !ChangeRun
  | -- | The level now holds no run and reads the source.
    Clear

-- | The map form: canonical retained runs per column, with the running totals
-- of all runs, of the runs that carry a payload word (a mask or an exact cell)
-- and of the exact ones among those.
data MapChanges = Changes
  { mapColumns ∷ !(Map Column (IntervalMap ChangeRun))
  , mapRuns ∷ !Int
  , mapPayloadRuns ∷ !Int
  , mapExactRuns ∷ !Int
  }
  deriving stock (Eq, Show)

-- | An overlay, in either form.
data Changes
  = Mapped !MapChanges
  | Packed !Overlay

-- | Equal when they hold the same runs, whatever the forms. Neither instance builds a map of a packed value.
instance Eq Changes where
  a == b = changeRuns a == changeRuns b && columnsWithRuns a == columnsWithRuns b

instance Show Changes where
  showsPrec precedence changes = showParen (precedence > 10) (showString "Changes " . showsPrec 11 (columnsWithRuns changes))

-- | Every column's runs, ascending, read where they are.
columnsWithRuns ∷ Changes → [(Column, [(Int64, Int64, ChangeRun)])]
columnsWithRuns changes = [(column, columnRunList changes column) | column ← columnKeys changes]

-- | The fresh-session value: nothing replaced.
emptyChanges ∷ Changes
emptyChanges = Mapped (Changes Map.empty 0 0 0)

-- | A packed overlay as changes.
packedChanges ∷ Overlay → Changes
packedChanges = Packed

-- | The map form of a value: itself, or one built from a packed overlay.
mapped ∷ Changes → MapChanges
mapped (Mapped form) = form
mapped (Packed overlay) =
  Changes
    (Map.fromDistinctAscList [(column, columnMap overlay i) | (i, column) ← zip [0 ..] (overlayColumns overlay)])
    (overlayRunCount overlay)
    (overlayPayloadCount overlay)
    (overlayExactCount overlay)

columnMap ∷ Overlay → Int → IntervalMap ChangeRun
columnMap overlay i = Map.fromDistinctAscList [(lo, (hi, run)) | (lo, hi, run) ← overlayColumnRuns overlay i]

-- | Every column's runs as maps. A packed value builds them: an edit's and a client's question, never a reader's.
changeColumns ∷ Changes → Map Column (IntervalMap ChangeRun)
changeColumns = mapColumns . mapped

changeRuns, changePayloadRuns, changeExactRuns, columnCount ∷ Changes → Int
changeRuns = \case
  Mapped form → mapRuns form
  Packed overlay → overlayRunCount overlay
changePayloadRuns = \case
  Mapped form → mapPayloadRuns form
  Packed overlay → overlayPayloadCount overlay
changeExactRuns = \case
  Mapped form → mapExactRuns form
  Packed overlay → overlayExactCount overlay
columnCount = \case
  Mapped form → Map.size (mapColumns form)
  Packed overlay → overlayColumnCount overlay

-- | The columns that hold a run, ascending.
columnKeys ∷ Changes → [Column]
columnKeys = \case
  Mapped form → Map.keys (mapColumns form)
  Packed overlay → overlayColumns overlay

-- | One column's runs, ascending, read from either form where they are: a packed value builds no map for it.
columnRunList ∷ Changes → Column → [(Int64, Int64, ChangeRun)]
columnRunList changes column = case replacedIn changes column of
  ReplacedMap runs → [(lo, hi, run) | (lo, (hi, run)) ← Map.toAscList runs]
  ReplacedPacked overlay i → overlayColumnRuns overlay i

-- | The columns that hold an air run, ascending, in either form without building the other.
airColumns ∷ Changes → [Column]
airColumns = \case
  Mapped form → [column | (column, runs) ← Map.toAscList (mapColumns form), any ((== Tagged ReplaceAir) . snd) runs]
  Packed overlay → overlayAirColumns overlay

-- | One column's runs as stepping searches them: in place in either form, so
-- building a view of a column copies nothing.
data Replaced
  = ReplacedMap !(IntervalMap ChangeRun)
  | ReplacedPacked !Overlay !Int

replacedIn ∷ Changes → Column → Replaced
replacedIn changes column = case changes of
  Mapped form → ReplacedMap (Map.findWithDefault Map.empty column (mapColumns form))
  Packed overlay → maybe (ReplacedMap Map.empty) (ReplacedPacked overlay) (overlayFind overlay column)

-- | The run or gap around a level.
replacedSpan ∷ Replaced → Int64 → Span ChangeRun
replacedSpan = \case
  ReplacedMap runs → spanAt runs
  ReplacedPacked overlay i → overlaySpan overlay i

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
-- cell otherwise, exact corner contents always among them. One rule for every
-- edit, so equal contents have one form.
retainFinal ∷ Cell → Cell → Rewrite
retainFinal source final
  | final == source = Clear
  | otherwise = case final of
      Air → Set (Tagged ReplaceAir)
      CornerSolid material mask
        | Just (UniformMaterial own, _) ← cellOccupant source, own == material → Set (Tagged (ReplaceMask mask))
      _ → Set (Exact final)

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
assignRange column lo hi f changes =
  Mapped $
    Changes
      (if Map.null updated then Map.delete column columns else Map.insert column updated columns)
      (total - Map.size existing + Map.size updated)
      (payloads - countRuns isPayloadRun existing + countRuns isPayloadRun updated)
      (exacts - countRuns isExactRun existing + countRuns isExactRun updated)
  where
    Changes columns total payloads exacts = mapped changes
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
