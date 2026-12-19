-- | A view demand does not say which chunks it asks for: whatever it says, the
-- service's model is given a camera demand that asks for a region's chunk exactly
-- when one of its levels lies between the ground's stated levels. The model has the
-- configured chunk figure, and its minimum budgets with it.
module Test.TerrainRuntime.ViewChunks (spec) where

import Hetoimasia.Terrain.Coordinate (RegionCoord (..), mkLocalCoord)
import Hetoimasia.Terrain.Residency
import Hetoimasia.Terrain.Runtime
import Test.Hspec
import Test.TerrainRuntime.Fixtures

-- | The approved initial limits as a specification, with the packed maximum as their chunk figure.
initialSpec ∷ LimitsSpec
initialSpec =
  LimitsSpec
    { specResidentBytes = 256 * 1048576
    , specEditBytes = 64 * 1048576
    , specStagingBytes = 128 * 1048576
    , specLoadJobs = 128
    , specQueuedCommands = 256
    , specPinsPerView = 2
    , specAgingQuanta = 8
    , specQueryRegions = 257
    , specExtentX = 16
    , specExtentY = 16
    , specExtentZ = 32
    , specHoldRegions = 256
    , specCameraRegions = 16384
    , specChunkBytes = 18008
    }

spec ∷ Spec
spec = describe "A view demand does not say which chunks it asks for" $ do
  it "accepts a view demand that asks for a chunk and reserves what the same demand reserves without the ask" $ do
    let home = RegionCoord 0 0 0
        cover = either (error . show) coverageTile (mkLocalCoord 0 0 0)
        -- every bank's figures once the view's load is running, held at its start
        charged asking = do
          gate ← newDisarmedGate
          withGatedService defaultConfig alwaysAdmitting (\case PointJob _ _ → True; _ → False) gate $ \svc → do
            (client, lease) ← openGround svc "main"
            view ← okOf (openView svc client)
            armGate gate
            given ← okOf (setViewDemand svc view lease [RegionDemand home cover asking])
            receiptAdmitted given `shouldBe` [home]
            awaitReached gate
            m ← inspectModel svc
            ([interestChunk i | i ← modelInterests m], [jobAsksChunk j | j ← modelJobs m]) `shouldBe` ([True], [True])
            pure [(ledgerOccupied l, ledgerReserved l) | b ← allBanks, let l = bankLedger m b]
    asked ← charged True
    unasked ← charged False
    asked `shouldBe` unasked

  it "gives the model the configured chunk figure, and refuses a staging bank at the old minimum after the retained allowance" $ do
    withService defaultConfig $ \svc →
      limitChunkBytes . modelLimits <$> inspectModel svc `shouldReturn` limitChunkBytes (configLimits defaultConfig)
    let old = minimumBytes initialSpec {specChunkBytes = 0} StagingBank
        limits = either (error . show) id (mkLimits initialSpec {specStagingBytes = old + toInteger (configRetainedBytes defaultConfig)})
    withService defaultConfig {configLimits = limits} (\_ → pure ()) `shouldThrow` \case
      ConfigError _ → True
      _ → False
