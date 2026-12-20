-- | A regional build driven directly over a scene's function ('Hetoimasia.Terrain.Runtime.Backed.Regional.startGeneratedBuild'), given
-- what it asks for as the arena's owner gives it: the packed chunks of the part it is in, put in memory when it waits for them, and the
-- environment holding that part's chunks analysed, for the one step it takes with them.
--
-- NOTHING IS GIVEN UNASKED, AND NO WAIT IS SIMPLY TRIED AGAIN: a chunk the scene does not hold fails the example, and so does a build that
-- waits again for what it has just been stepped with.
module Test.TerrainRuntime.Store.GroundBuild
  ( Supply
  , startOver
  , stepOver
  , finishOver
  ) where

import Control.Concurrent.STM
import Control.Monad (forM_, when)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Runtime.Backed.Backend (Closing (..))
import Hetoimasia.Terrain.Runtime.Backed.RegionCopy (RegionCopy)
import Hetoimasia.Terrain.Runtime.Backed.Regional (BProgress (..), Build, buildAsk, buildInHand, buildRegionsDone, startGeneratedBuild, stepBuildWith)
import Hetoimasia.Terrain.Runtime.Backed.Txn (Io)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (Store)
import Test.TerrainRuntime.Store.Scenes (GroundScene (..))

-- | What a build over a scene is given.
data Supply = Supply
  { supplyChunk ∷ RegionCoord → IO ()
  -- ^ Put a chunk of the scene in the memory the build looks in.
  , supplyAnalysed ∷ [RegionCoord] → IO D.Env
  -- ^ The environment that holds these chunks analysed, each of them in memory.
  }

-- | Pin a store's committed version and begin building regions over a scene, with no chunk in memory.
startOver ∷ D.DiscoveryLimits → GroundScene → Store → [RegionCoord] → IO (Store, Build, Supply)
startOver limits (GroundScene {groundSource = source, groundChunks = chunks}) store regions = do
  inMemory ← newTVarIO Map.empty
  (pinned, build) ← either (fail . show) pure (startGeneratedBuild store limits source (\region → Map.lookup region <$> readTVar inMemory) regions)
  let chunkOf region@(RegionCoord x y z) = maybe (fail ("the build asks for the chunk of " <> show region <> ", which the scene does not hold")) pure (Map.lookup (toInteger x, toInteger y, toInteger z) chunks)
      analysed region = readTVarIO inMemory >>= maybe (fail ("the chunk of " <> show region <> " is in hand and not in memory")) (pure . D.groundChunk source) . Map.lookup region
  pure
    ( pinned
    , build
    , Supply
        { supplyChunk = \region → chunkOf region >>= atomically . modifyTVar' inMemory . Map.insert region
        , supplyAnalysed = \part → D.mkFunctionEnvWithSkies limits source [] . foldr D.withChunk D.noGround <$> mapM analysed part
        }
    )

-- | Take one quantum of the build with the chunks of the part it is in, its wait for them met: a build that waits is stepped again only by
-- the next call. A quantum that ends where it began, waiting for what it was given, fails.
stepOver ∷ Supply → Io → Closing → Store → Build → IO (Build, BProgress)
stepOver supply io closing pinned build = do
  forM_ (buildAsk build) (supplyChunk supply)
  env ← case buildInHand build of
    [] → pure Nothing
    part → Just <$> supplyAnalysed supply part
  (next, progress) ← stepBuildWith env io closing pinned build
  case progress of
    BWaits → when (place next == place build) (fail ("the build waits for what it has: " <> show (place build)))
    _ → pure ()
  pure (next, progress)
  where
    place b = (buildRegionsDone b, buildAsk b, buildInHand b)

-- | Run a build that has begun to its end, through its every wait.
finishOver ∷ Supply → Io → Store → Build → IO [(RegionCoord, RegionCopy)]
finishOver supply io pinned build = do
  (next, progress) ← stepOver supply io OwnerRunning pinned build
  let on = finishOver supply io pinned next
  case progress of
    BMore → on
    BWaits → on
    BBlocked wait → atomically wait >> on
    BDone copies → pure copies
    BNoted handling → fail ("a page failed: " <> show handling)
    BPressed busy → fail ("pressed " <> show busy)
    BNeedsChunk region → fail ("an evaluation named the chunk of " <> show region <> ", which its part does not ask for")
    BEdited {} → fail "an edited probe"
    BFailed handling → fail ("failed " <> show handling)
    BDrained → fail "drained"
