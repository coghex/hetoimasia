-- | What the specs of regions and of boundaries share: an edited store over the junction's ground, and the reclaim that accounts for every
-- page afterwards.
module Test.TerrainRuntime.Store.Building
  ( must
  , tile
  , stone
  , slab
  , entriesOf
  , cleaned
  , workedGround
  ) where

import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Cell (mkMaterialId)
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Hspec (expectationFailure)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, slab ∷ Cell
stone = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 15))
slab = CornerSolid (either (error . show) id (mkMaterialId "slab")) (either (error . show) id (mkCornerMask 15))

-- | The request that replaces cells, observing what the reference holds.
entriesOf ∷ Run → [(TileCoord, Cell)] → [CellReplacement]
entriesOf run cells =
  [ CellReplacement t (either (error . show) id (observedValue (queryResolvedCell (runEnv run) (retainedProvider (runRef run)) t))) final
  | (t, final) ← cells
  ]

-- | Reclaim what can be reclaimed, and account for every page afterwards.
cleaned ∷ H → Either String H
cleaned h = do
  (h', _) ← reclaimAll h
  h' <$ checkH h'

-- | The junction after ordinary edits and a certified pair, one edit not yet discovered, with the chunks of these cells supplied as well
-- as its own.
workedGround ∷ [TileCoord] → IO Run
workedGround cells = do
  let run0 = newGroundRun smallSpec (supplying cells junctionGround) 64
  run1 ← must (removeCell run0 (tile 11 9 4))
  (run2, _) ← must (drain run1)
  -- the end of an arm is filled with the rock beside it replaced
  run3 ← must (placeCells run2 (entriesOf run2 [(tile 8 11 4, stone), (tile 9 11 4, slab)])) >>= \case
    Placed run' → pure run'
    other → expectationFailure ("not placed: " <> show other) >> fail "pair"
  must (removeCell run3 (tile 5 7 4))
