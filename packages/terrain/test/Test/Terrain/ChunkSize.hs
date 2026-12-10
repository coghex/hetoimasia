-- | Examples for the size of a packed chunk of a function source: what its packed form keeps alive on the heap, against the
-- charge 'packedChunkBytes' states and the maximum 'maxPackedChunkBytes'.
--
-- The heap is read after a major collection ("Test.Terrain.Heap"), on one capability, with the source's declared materials
-- excluded: every chunk of a source shares them. Each fixture's heap bytes and charge are printed, for the record of a change
-- that moves them; the examples assert only the bounds.
module Test.Terrain.ChunkSize (spec) where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.Kind (Type)
import Hetoimasia.Terrain.Cell (materialIdString)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Generated
import Test.Hspec
import Test.Terrain.GeneratedFixtures
import Test.Terrain.Heap (Reach (..), reachBeside)

spec ∷ Spec
spec = describe "The size of a packed chunk" $ do
  it "charges each fixture at least the bytes its packed chunk alone keeps alive, at most the maximum, and equal neighbouring stretches as one run" $ do
    onOneCapability
    forM_ packedFixtures $ \fx → do
      (bytes, charge) ← measured fx (\chunk reach → (reachBytes reach, packedChunkBytes chunk))
      putStrLn (fxName fx <> ": " <> show bytes <> " bytes on the heap, charged " <> show charge)
      (fxName fx, bytes, charge) `shouldSatisfy` (\(_, b, c) → b <= c && c <= maxPackedChunkBytes)
    -- solid rock given as 32 equal stretches of one level a column: one run a column, as when given as one stretch
    let split = (gSpec solidRock) {genChunk = \(RegionCoord _ _ rz) _ _ → if rz == 0 then replicate 32 (SolidStretch 1 Stone FullBlock) else []}
    withSource split (\g → packedChunkBytes (pack g (0, 0, 0))) `shouldBe` onFixture (fixtureOf solidRock (0, 0, 0)) (\g → packedChunkBytes (pack g (0, 0, 0)))

  it "states a maximum of at most 20,480 bytes, which the chunk of 32 runs a column is charged" $ do
    maxPackedChunkBytes `shouldSatisfy` (<= 20480)
    onFixture manyRuns (\g → packedChunkBytes (pack g (fxRegion manyRuns))) `shouldBe` maxPackedChunkBytes

  it "reaches no unevaluated closure and no function from a packed chunk, so nothing it holds can raise when forced" $ do
    onOneCapability
    forM_ packedFixtures $ \fx → do
      found ← measured fx (\_ reach → (reachUnevaluated reach, reachFunctions reach))
      (fxName fx, found) `shouldBe` (fxName fx, (0, 0))

-- | The heap measurements run on one capability.
onOneCapability ∷ IO ()
onOneCapability = getNumCapabilities >>= (`shouldBe` 1)

-- | A fixture's chunk, packed, and what is reachable from it beside its source's declared materials, read by @k@.
measured ∷ Fixture → (∀ (s ∷ Type). PackedChunk s → Reach → a) → IO a
measured fx k = onFixture fx $ \g → do
  let materials = generatedMaterials g
      chunk = pack g (fxRegion fx)
  _ ← evaluate (sum (map (length . materialIdString) materials))
  k chunk <$> reachBeside materials chunk
