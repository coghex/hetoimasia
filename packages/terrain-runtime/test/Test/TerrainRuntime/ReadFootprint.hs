-- | What the service's own record of a settled, untaken read keeps on the heap, beside what that record is charged. Suite-local
-- and sequential: a heap reading is valid on one capability only.
--
-- The boundary is the record the service holds for the request: its host's endpoint, the answer the endpoint was given and the
-- constants every record shares are not counted. A regional snapshot's borrow is charged on its own and is no part of the record.
module Test.TerrainRuntime.ReadFootprint (spec) where

import Control.Concurrent.STM
import Control.Exception (evaluate, finally)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Residency (limitHoldRegions)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import System.Mem (performMajorGC)
import Test.Hspec
import Test.TerrainRuntime.Fixtures
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)
import Test.TerrainRuntime.Output (printLine)
import Test.TerrainRuntime.Usage (usageSTM)

spec ∷ Spec
spec = describe "A settled read's record, untaken" $
  it "keeps no more on the heap than it is charged, for each kind of read" $ do
    let cap = limitHoldRegions (configLimits defaultConfig)
        -- the last figure of a row is the regions its record demands of the model, and the one before it the record's charge:
        -- 128 bytes and 32 for each region demanded, or the fixed record of a regional snapshot, which demands none
        rows =
          [ ("cell", \svc ep lease → cellWith svc ep lease (tile 3 3 0), 160, 1)
          , ("column of one region", \svc ep lease → columnWith svc ep lease (column 3 3) (range 0 8), 160, 1)
          , ("column of four regions", \svc ep lease → columnWith svc ep lease (column 3 3) (range (-40) 40), 256, 4)
          , ("surface", \svc ep lease → surfaceWith svc ep lease (column 3 3), 160, 1)
          , ("knowledge", \svc ep lease → knowledgeWith svc ep lease (tile 3 3 0), 160, 1)
          , ("regional snapshot of " <> show cap <> " regions", \svc ep lease → regionsWith svc ep lease (regions cap), 160, 0)
          ]
    found ← mapM measured rows
    -- every row that is over its charge named at once
    [row | row@(_, held, charged) ← found, held > charged] `shouldBe` []
  where
    regions cap = [region (toInteger i) 0 0 | i ← [0 .. cap - 1]] ∷ [RegionCoord]
    -- the default bank cannot reserve a snapshot of the default cap's regions: this one can, so the cap is what is measured
    funded = defaultConfig {configRetainedBytes = configRetainedBytes defaultConfig + regionSnapshotReservation (fromIntegral (limitHoldRegions (configLimits defaultConfig)))}

    measured (name, submit, charged, demanded) = do
      loads ← newIORef (0 ∷ Int)
      let counting = Probe $ \case
            PointJob {} → atomicModifyIORef' loads (\n → (n + 1, ()))
            _ → pure ()
      withServiceUsing funded alwaysAdmitting counting $ \svc → do
        (_, lease) ← openMain svc "main"
        (endpoint, box) ← arrivalEndpoint
        request ← okOf (submit svc endpoint lease)
        -- settled and not taken: the settlement, the record and what the service says it holds, read in one transaction
        (settlement, found, held, disagreed) ← waitFor $ do
          settlement ← readTMVar box
          (,,,) settlement <$> inspectRequestSTM svc request <*> inspectCensusSTM svc <*> usageSTM svc
        case settlement of
          Succeeded _ → pure ()
          other → expectationFailure (name <> " settled as " <> show other)
        record ← maybe (fail (name <> ": no untaken record")) (evaluate . snd) found
        -- collected first: until then an evaluated field can sit behind an indirection, which the walk takes for its target and so
        -- does not enter
        performMajorGC
        walked ← retainedBy ["Endpoint", "Done", "False", "True", "[]", "Nothing"] [] record
        printLine (name <> ": untaken record " <> show (retBytes walked) <> " B against " <> show charged <> " B charged")
        retThunks walked `shouldBe` 0
        -- the service still says how many regions the request demands, and its account agrees with the model's
        [(censusRegions r, censusSettled r) | r ← censusRequests held] `shouldBe` [(demanded, True)]
        disagreed `shouldBe` []
        inspectInvariants svc >>= (`shouldBe` [])
        -- a read of a region with no resident detail was served by loading it
        readIORef loads >>= (`shouldSatisfy` if demanded == 0 then (== 0) else (>= demanded))
        let takes = atomically (takeSTM svc request) >>= (`shouldBe` Taken)
        case settlement of
          Succeeded (ARegions borrow) → do
            -- taken, the borrow is its holder's to release: released on every exit, or the service could never close
            (takes >> atomically (borrowHeldSTM svc request) >>= (`shouldBe` False)) `finally` releaseRegionBorrow svc borrow
            -- and one retired untaken is released with its request
            atStart ← bankHeld svc
            (discarding, discarded) ← arrivalEndpoint
            untaken ← okOf (submit svc discarding lease)
            _ ← waitFor (readTMVar discarded)
            atomically (borrowHeldSTM svc untaken) >>= (`shouldBe` True)
            retire svc untaken
            atomically (borrowHeldSTM svc untaken) >>= (`shouldBe` False)
            bankHeld svc >>= (`shouldBe` atStart)
          _ → takes
        settleChecks svc
        pure (name, retBytes walked, charged)

    bankHeld ∷ Service → IO [(String, Integer)]
    bankHeld svc = do
      rows ← inspectLimits svc
      pure [(limitRowName r, toInteger (limitRowCounted r)) | r ← rows, limitRowName r == "retained bank"]
