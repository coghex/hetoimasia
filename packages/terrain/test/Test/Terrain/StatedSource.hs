-- | The one builder of a function source from ground stated as data
-- ('StatedGround' of "Test.Terrain.Model"), and that source held with the
-- packed chunks of listed regions, for the reads of "Hetoimasia.Terrain.Query"
-- and the edits of "Hetoimasia.Terrain.Changes".
--
-- The builder reads the data through maps and never through the model's
-- reading of it ('Test.Terrain.Model.statedCell'): the two share no code, so a
-- comparison of the library over this source with the model is a comparison
-- of two readings of the same data.
--
-- It is a domain fixture of this suite, built through the package's public API.
module Test.Terrain.StatedSource
  ( Region
  , regionCoord
  , withStatedSource
  , packedOf
  , withStatedHeld
  ) where

import qualified Data.Map.Strict as Map
import Data.List (find)
import Data.List.NonEmpty (group)
import qualified Data.List.NonEmpty as NonEmpty
import Data.Maybe (fromMaybe)
import Data.Proxy (Proxy (..))
import GHC.TypeLits (SomeNat (..), someNatVal)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Generated
  ( GeneratedShape
  , GeneratedSource
  , Below (..)
  , GeneratorSpec (..)
  , HeldSource
  , PackedChunk
  , Stretch (..)
  , generatedShapeKey
  , holdChunk
  , holding
  , noChunks
  , packChunk
  , withGenerated
  )
import Hetoimasia.Terrain.Shape (cornerMaskValue, keyCorner)
import Test.Terrain.GeneratedFixtures (Wide (..))
import Test.Terrain.Model (StatedGround (..), lowest)

-- | A chunk, by region: X and Y in units of 16 columns, Z in units of 32 levels.
type Region = (Integer, Integer, Integer)

-- | The kernel's coordinate of a region.
regionCoord ∷ Region → RegionCoord
regionCoord (x, y, z) = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

-- | What the continuation makes of the function source that stated ground
-- describes. Its materials are the stated ones in order, its lowest level is at
-- or below every stated cell and the top of the first band (which must be a
-- full block, the material below the lowest level), its highest level and every
-- column's sky level are the stated sky, and its chunk function gives each
-- level the stated cell there or else the band's. It finds a level's band in a
-- map of the bands by their tops, so a ground of many bands packs a chunk in
-- time proportional to its cells, not to its cells times its bands.
withStatedSource ∷ StatedGround → (∀ s. GeneratedSource s → r) → r
withStatedSource ground k = cells `seq` case someNatVal (toInteger (length materials)) of
  Just (SomeNat (_ ∷ Proxy n)) → withGenerated (spec ∷ GeneratorSpec (Wide n)) (\e → error ("the stated ground was refused: " <> show e)) k
  Nothing → error "a stated ground declares no materials"
  where
    materials = statedMaterials ground
    sky = statedSky ground
    bands = statedBands ground
    rockName = case bands of
      (_, name, 15) : _ → name
      _ → error "the first band of stated ground must be a full block"
    -- a cell stated twice would have two meanings (the model reads the first): refused, forced
    -- before the source is handed on, whatever chunks are later read
    cells = Map.fromListWithKey (\c _ _ → error ("a stated cell is given twice: " <> show c)) (statedCells ground)
    -- a band holds the levels below its top that the bands before it do not: the first band whose top is above a level is
    -- the one with the least top above it, and of bands with equal tops the first (the later ones are empty)
    bandTops = Map.fromListWith (\_ earlier → earlier) [(top, (material, mask)) | (top, material, mask) ← bands]
    firstTop = case bands of
      (top, _, _) : _ → top
      [] → sky
    lowestLevel = max lowest (minimum ((sky - 1) : firstTop : [z | ((_, _, z), _) ← statedCells ground]))
    index name = fromMaybe (error ("an undeclared material: " <> name)) (lookup name (zip materials [0 ..]))
    shapeOf mask = fromMaybe (error ("no shape has the corner mask " <> show mask)) (find (\shape → cornerMaskValue (keyCorner (generatedShapeKey shape)) == mask) [minBound .. maxBound ∷ GeneratedShape])
    bandAt z = snd <$> Map.lookupGT z bandTops
    at x y z
      | z < lowestLevel = Just (rockName, 15)
      | z >= sky = Nothing
      | Just value ← Map.lookup (x, y, z) cells = value
      | otherwise = bandAt z
    spec ∷ GeneratorSpec (Wide n)
    spec =
      GeneratorSpec
        { genMaterialName = \(Wide i) → materials !! i
        , genBelow = BelowBlock (Wide (index rockName))
        , genLowest = lowestLevel
        , genHighest = sky
        , genSkyLevel = const sky
        , genChunk = \(RegionCoord rx ry rz) lx ly →
            let x = toInteger rx * 16 + toInteger lx
                y = toInteger ry * 16 + toInteger ly
                base = toInteger rz * 32
             in [ case NonEmpty.head run of
                    Just (material, mask) | mask /= 0 → SolidStretch (fromIntegral (NonEmpty.length run)) (Wide (index material)) (shapeOf mask)
                    _ → AirStretch (fromIntegral (NonEmpty.length run))
                | run ← group [at x y z | z ← [base .. base + 31]]
                ]
        }

-- | One chunk packed, or the failure of the example.
packedOf ∷ GeneratedSource s → Region → PackedChunk s
packedOf source region = either (\e → error ("the chunk " <> show region <> " was refused: " <> show e)) id (packChunk source (regionCoord region))

-- | What the continuation makes of the source that stated ground describes,
-- held with the packed chunks of these regions: the ground the logical reads
-- and the edits of retained changes take. A read that needs a chunk not listed
-- answers that chunk's 'Hetoimasia.Terrain.Generated.GroundFailure'.
withStatedHeld ∷ StatedGround → [Region] → (∀ s. HeldSource s → r) → r
withStatedHeld ground regions k = withStatedSource ground (\source → k (holding source (foldr (holdChunk . packedOf source) noChunks regions)))
