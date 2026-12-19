-- | Small explicit terrain fixtures and request builders.
--
-- Every fixture is built from the public terrain interfaces. Nothing here calls
-- the planner to produce an expectation.
module Test.TerrainRender2D.Fixtures
  ( World (..)
  , flatWorld
  , versions
  , factsOf
  , factsWith
  , setup
  , manualCamera
  , followCamera
  , axis
  , column
  , tileAt
  , allFacings
  , maskNo
  ) where

import qualified Data.Map.Strict as Map
import Hetoimasia.Math.Vector (V2 (..))
import Hetoimasia.Render.TwoD.Metrics (PixelExtent (..), offscreenMetrics)
import Hetoimasia.Render.TwoD.Settings (defaultViewSettings)
import Hetoimasia.Render.TwoD.Snapshot (Viewport (..))
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Changes (Changes, emptyChanges)
import Hetoimasia.Terrain.Coordinate (AxisCoord, TileCoord (..), axisFromInteger, tileCoord)
import Hetoimasia.Terrain.Generated (HeldGround)
import Hetoimasia.Terrain.Render2D.Camera
import Hetoimasia.Terrain.Render2D.Evidence (flatGround)
import Hetoimasia.Terrain.Render2D.Facts
import Hetoimasia.Terrain.Render2D.Projection (ViewSetup (..))
import Hetoimasia.Terrain.Shape (CornerMask, ViewFacing, allViewFacings, mkCornerMask)

-- | A fixture's ground: a function held with no chunk, and the changes stored on it.
data World = World
  { worldGround ∷ !HeldGround
  , worldChanges ∷ !Changes
  }

-- | A checked corner mask, @0..15@.
maskNo ∷ Int → CornerMask
maskNo n = either (error . show) id (mkCornerMask n)

-- | Stone below level 1 everywhere: every column's highest solid cell is 0.
flatWorld ∷ World
flatWorld = World flatGround emptyChanges

versions ∷ Versions
versions = Versions 1 1 1

factsOf ∷ World → TerrainFacts
factsOf (World ground changes) = factsWith ground changes AllKnown

-- | Facts over a ground and its stored changes, with no sky level stated.
factsWith ∷ HeldGround → Changes → Availability → TerrainFacts
factsWith ground = TerrainFacts versions (GeneratedGround ground Map.empty)

-- | A target of the given logical size, equal to its framebuffer.
setup ∷ Int → Int → ViewSetup
setup w h =
  ViewSetup
    { setupMetrics = offscreenMetrics (PixelExtent w h)
    , setupViewport = Viewport (V2 0 0) (V2 (fromIntegral w) (fromIntegral h))
    , setupSettings = defaultViewSettings
    }

axis ∷ Integer → AxisCoord
axis n = either (\e → error ("fixture axis: " <> show e)) id (axisFromInteger n)

column ∷ Integer → Integer → Column
column x y = Column (axis x) (axis y)

tileAt ∷ Integer → Integer → Integer → TileCoord
tileAt x y z = either (\e → error ("fixture tile: " <> show e)) id (tileCoord x y z)

-- | A camera on a column in manual mode at an exact level, reference at the
-- level's top plane.
manualCamera ∷ Integer → Integer → Integer → CameraState
manualCamera x y level =
  case newCamera defaultCameraConfig (axis x) (axis y) (axis level) of
    Left e → error (show e)
    Right camera → case applyCommand defaultCameraConfig (factsOf flatWorld) (SelectSlice (axis level)) camera of
      Left e → error (show e)
      Right step → stepCamera step

-- | A following camera that has adopted the surface of the facts it is given.
followCamera ∷ TerrainFacts → Integer → Integer → CameraState
followCamera facts x y =
  case newCamera defaultCameraConfig (axis x) (axis y) (axis 0) of
    Left e → error (show e)
    Right camera → either (\e → error (show e)) stepCamera (refollow defaultCameraConfig facts camera)

allFacings ∷ [ViewFacing]
allFacings = allViewFacings
