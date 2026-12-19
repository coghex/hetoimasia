-- | Offload and reload: removals survive eviction and reconstruction from the arena's store,
-- and an acknowledged removal leaves nothing of itself in RAM.
module Test.TerrainRuntime.Offload (spec) where

import Control.Concurrent.STM (check)
import Control.Monad (foldM_, forM_)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Usage (..))
import Hetoimasia.Terrain.Cell (zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), decomposeTile)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Query (Run (..))
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Runtime
import Test.Hspec
import Test.TerrainRuntime.Fixtures

-- | Two materials with a boundary on a region seam, an air gap in one column, a buried
-- slope and a column deep below: stone under level 32, soil from 32 to 34, the sky from there.
terrainSpec ∷ GeneratorSpec Ground
terrainSpec =
  groundSpec
    { genLowest = -64
    , genHighest = 34
    , genSkyLevel = const 34
    , genChunk = \(RegionCoord rx ry rz) lx ly → case (rx, ry, rz, lx, ly) of
        (0, 0, -2, 0, 0) → [SolidStretch 2 Stone SaddleNWSE, SolidStretch 30 Stone FullBlock]
        (0, 0, 0, 1, 0) → [AirStretch 2, SolidStretch 30 Stone FullBlock]
        (1, 0, 1, 0, 0) → [SolidStretch 2 Soil SaddleNWSE]
        (_, _, 1, _, _) → [SolidStretch 2 Soil FullBlock]
        _ | rz < 1 → [SolidStretch 32 Stone FullBlock]
          | otherwise → []
    }

-- | What a cell of that ground should hold after the removals listed, worked out from the description above it and not from
-- 'terrainSpec'. The slopes have corner mask 5.
expectedTerrain ∷ [(Integer, Integer, Integer)] → (Integer, Integer, Integer) → Maybe (String, Int)
expectedTerrain removed at'@(x, y, z)
  | at' `elem` removed || z >= 34 = Nothing
  | (x, y) == (1, 0) && z `elem` [0, 1] = Nothing
  | (x, y) == (0, 0) && z `elem` [-64, -63] = Just ("stone", 5)
  | (x, y) == (16, 0) && z `elem` [32, 33] = Just ("soil", 5)
  | z < 32 = Just ("stone", 15)
  | otherwise = Just ("soil", 15)

-- | Every removal below sits in one of these regions; negative coordinates and a
-- deep shaft are among them. All lie between the ground's stated levels, so each holds its
-- chunk, and together they overfill the resident bank.
touched ∷ [RegionCoord]
touched = [region rx 0 rz | rx ← [-3 .. 3], rz ← [-2 .. 1]] <> [region rx (-1) rz | rx ← [-1 .. 2], rz ← [-2 .. 1]]

removals ∷ [(Integer, Integer, Integer)]
removals =
  [ (0, 0, 33), (0, 0, 32), (0, 0, 1), (0, 0, 0)
  , (0, 0, -31), (0, 0, -32), (0, 0, -63), (0, 0, -64)
  , (16, 0, 32), (16, 0, 33), (1, 0, 0), (1, 0, 2 - 1)
  , (-16, 0, 1), (-15, 0, 0), (0, -16, 1), (1, 0, 33)
  ]

-- | Wait until the work the arena's reveal chain goes on with after a load or an edit has run out, the loads it asks for included.
chainEnded ∷ Service → IO ()
chainEnded svc = waitDrain (backedQuiescentSTM svc >>= check >> inspectModelSTM svc >>= check . null . modelJobs)

spec ∷ Spec
spec = describe "Offload and reload" $ do
  it "keeps every retained removal across repeated eviction and reconstruction" $
    withService (tightGroundConfig (2, 1, 2) 2 4096) $ \svc → do
      client <- okOf (registerClient svc)
      lease <- okOf (openGeneratedArena svc client "deep" terrainSpec) >>= await svc >>= expectSuccess
      -- every cell of 'localCells' of a region (the tight extent's cells), read as two columns of two levels
      let checkRegion done revision (RegionCoord rx ry rz) = forM_ [toInteger rx * 16 + lx | lx ← [0, 1]] $ \cx → do
            let cy = toInteger ry * 16
                lo = toInteger rz * 32
            found <- okOf (columnAt svc lease (column cx cy) (range lo (lo + 2))) >>= await svc >>= expectSuccess
            columnRevision found `shouldBe` Revision revision
            [ (cz, cellMaterial (runCell run)) | run ← columnAnswerRuns found, cz ← [zRangeLo (runRange run) .. zRangeHi (runRange run) - 1]]
              `shouldBe` [(cz, expectedTerrain done (cx, cy, cz)) | cz ← [lo, lo + 1]]
          removeAndCheck revision (n, at) = do
            let (x, y, z) = at
                earlier = take n removals
                done = take (n + 1) removals
                wasSolid = expectedTerrain earlier at /= Nothing
            answer <- removeCell' svc lease (tile x y z)
            -- Removing a cell that was air already (the authored gap) changes nothing.
            let revision' = if wasSolid then revision + 1 else revision
            (removeChangedFlag answer, removeRevision answer) `shouldBe` (wasSolid, Revision revision')
            -- The chain loads the chunks across the faces a removal on a chunk's side opens; over a full bank that takes
            -- regions, and a read of one being released is refused as busy.
            chainEnded svc
            -- Every cell of every touched region agrees with the independent model (as on the baseline;
            -- every removal is one of these cells).
            forM_ touched (checkRegion done revision')
            pure revision'
      foldM_ removeAndCheck 0 (zip [0 ..] removals)
      model <- inspectModel svc
      -- Eviction happened: fewer regions are resident than were touched.
      length (modelRegions model) `shouldSatisfy` (< length touched)
      -- The removals are in the arena's store and nothing of them is retained in RAM.
      view <- inspectArena svc lease >>= maybe (fail "arena vanished") pure
      usLiveBytes (viewUsage view) `shouldSatisfy` (> 0)
      [arenaRetainedBytes a | a ← modelArenas model] `shouldBe` [0]
      settleChecks svc

  it "removes an air cell as a no-op and a slope as a whole cell, leaving neighbours alone" $
    withService defaultConfig $ \svc → do
      client <- okOf (registerClient svc)
      lease <- okOf (openGeneratedArena svc client "slopes" terrainSpec) >>= await svc >>= expectSuccess
      -- Level 100 is air above the soil.
      air <- removeCell' svc lease (tile 0 0 100)
      air `shouldSatisfy` \a → not (removeChangedFlag a) && removeRevision a == Revision 0
      -- A slope (shape 5) at (16, 0, 32) goes entirely; its sloped neighbour above stays.
      slope <- removeCell' svc lease (tile 16 0 32)
      (removeChangedFlag slope, removeRevision slope) `shouldBe` (True, Revision 1)
      removed <- readCell svc lease (tile 16 0 32)
      cellIs removed `shouldBe` True
      above <- readCell svc lease (tile 16 0 33)
      cellMaterial (cellValue above) `shouldBe` Just ("soil", 5)
      beside <- readCell svc lease (tile 17 0 32)
      cellMaterial (cellValue beside) `shouldBe` expectedTerrain [] (17, 0, 32)
      -- Removing it again is a no-op at the same revision.
      again <- removeCell' svc lease (tile 16 0 32)
      (removeChangedFlag again, removeRevision again) `shouldBe` (False, Revision 1)
      settleChecks svc

  it "keeps nothing of an acknowledged removal in RAM: its region is a cache again at once, and eviction and reload reconstruct it from the store" $
    withService (tightGroundConfig (2, 1, 2) 2 4096) $ \svc → do
      client <- okOf (registerClient svc)
      lease <- okOf (openGeneratedArena svc client "transfer" terrainSpec) >>= await svc >>= expectSuccess
      let (held, _) = decomposeTile (tile 0 0 33)
      _ <- removeCell' svc lease (tile 0 0 33)
      -- The removal is backed when it is acknowledged: its region is not dirty and no transfer
      -- is pending, so its detail can be evicted like any cache.
      model <- inspectModel svc
      [(regionDirty r, regionHandoff r) | r ← modelRegions model, regionCoord r == held] `shouldBe` [(False, Nothing)]
      [arenaRetainedBytes a | a ← modelArenas model] `shouldBe` [0]
      -- The chunks the reveal chain loads across the faces the removal opened are in before the pressure begins.
      chainEnded svc
      -- Pressure evicts the region; reading it again reconstructs the removal from the store. Nothing
      -- of a removal is retained in RAM, so a region holds only what its reads covered: reads of
      -- distinct regions continue until the bank must give it up (it is evicted within the bound).
      let others = [(x, y, z) | z ← [0, -32, 32], y ← [0, 16, -16], x ← [16, 32, -16, 48, -32], (x, y, z) /= (0, 0, 32)]
          press [] = pure False
          press ((x, y, z) : rest) = do
            _ <- readCell svc lease (tile x y z)
            resident <- any ((== held) . regionCoord) . modelRegions <$> inspectModel svc
            if resident then press rest else pure True
      evicted <- press others
      -- (a failure shows the region's record: why it is still resident)
      pressured <- inspectModel svc
      (evicted, [r | r ← modelRegions pressured, regionCoord r == held]) `shouldBe` (True, [])
      found <- readCell svc lease (tile 0 0 33)
      cellIs found `shouldBe` True
      settleChecks svc
