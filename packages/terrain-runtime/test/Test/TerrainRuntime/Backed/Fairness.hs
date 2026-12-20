-- | The session's one mutating transaction is shared (requirements 4 and 7): when one arena's
-- explicit removals and another arena's outstanding internal work want the slot at once, both
-- arenas' work finishes. The example checks eventual progress only, never the turns either arena
-- took.
--
-- Nothing sleeps: the removals are admitted with their hosts not yet eligible, all made eligible
-- at once, and the example waits for their settlements and for the work they leave to run out.
module Test.TerrainRuntime.Backed.Fairness (spec) where

import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM, forM_, unless)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Residency (modelJobs)
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Settlement
import Test.Hspec
import Test.TerrainRuntime.Fixtures hiding (limitsWith)
import Test.TerrainRuntime.Store.Scenes (GroundScene (..), limitsWith, openingA, twoOpeningsGround)

spec ∷ Spec
spec = describe "The mutation slot's fairness" $ do
  -- arena "stream" takes a run of removals, each of which retires pages, so it has reclamation to do;
  -- arena "cave" has discovery obligations its opening left, and the pages that opening retired
  --
  -- THE CAVE'S INTERNAL WORK IS STILL WANTED WHEN THE STREAM'S REMOVALS BECOME ELIGIBLE, BY A HOLD: the
  -- stream's removals are staged first, then the cave is opened, and the owner is held at the commit of
  -- the opening's final removal (the first commit after that removal settled) while every stream host
  -- is made eligible. Every grant and slot step is the owner's, so nothing discharges the work that
  -- commit left owed before the owner chooses again.
  it "finishes another arena's outstanding discovery and one arena's ready removals that want the slot together" $ do
    final ← newHost True
    opened ← newGate
    let held = gatedProbe (const True) opened
        probe = Probe $ \case
          point@(PointCommitted {}) → do
            settled ← readTVarIO (hostSettled final)
            unless (null settled) (probePoint held point)
          _ → pure ()
        changed host = settledOf host >>= \case
          [Succeeded (ARemoved answer)] → removeChangedFlag answer `shouldBe` True
          other → expectationFailure ("a removal settled " <> show other)
    withServiceUsing defaultConfig {configDiscovery = limitsWith 1} alwaysAdmitting probe $ \svc → flip finally (openGate opened) $ do
      client ← okOf (registerClient svc)
      stream ← okOf (openGeneratedArena svc client "stream" groundSpec) >>= await svc >>= expectSuccess
      cave ← okOf (openGeneratedArena svc client "cave" (groundGenerator twoOpeningsGround)) >>= await svc >>= expectSuccess
      -- twelve removals of solid cells in the stream, staged, none eligible yet
      let cells = [(x, 4, 3) | x ← [0 .. 11]]
      hosts ← forM cells $ \(x, y, z) → do
        host ← newHost False
        _ ← okOf (removeWith svc (hostEndpoint svc Nothing host) stream (tile x y z) Nothing)
        pure host
      forM_ hosts $ \host → waitFor (readTVar (hostReady host) >>= \n → check (n >= 1))
      -- the cave's opening; the owner stops at the commit of its final removal
      (fx, fy, fz) : earlier ← pure (reverse openingA)
      forM_ (reverse earlier) $ \(x, y, z) → removeCell' svc cave (tile x y z)
      _ ← okOf (removeWith svc (hostEndpoint svc Nothing final) cave (tile fx fy fz) Nothing)
      awaitReached opened
      atomically (forM_ hosts $ \host → writeTVar (hostEligible host) True)
      openGate opened
      -- the opening's final removal and every stream removal changed their cells
      changed final
      forM_ hosts $ \host → waitFor (readTVar (hostSettled host) >>= \s → check (not (null s)))
      forM_ hosts changed
      -- with no further edits, the cave's discovery runs out: nothing pending, the side branch known void
      waitDrain $ do
        heldStatusSTM svc cave >>= check . (== DiscoveryIdle) . statusDiscovery
        inspectModelSTM svc >>= check . null . modelJobs
      status ← arenaStatus svc cave >>= expectRight
      statusPendingItems status `shouldBe` 0
      answer ← okOf (knowledgeAt svc cave (tile 5 3 5)) >>= await svc >>= expectSuccess
      knowledgeValue answer `shouldBe` D.CellKnowledge D.NoSolid D.VoidKnown
      waitDrain (backedQuiescentSTM svc >>= check >> inspectModelSTM svc >>= check . null . modelJobs)
      settleChecks svc
