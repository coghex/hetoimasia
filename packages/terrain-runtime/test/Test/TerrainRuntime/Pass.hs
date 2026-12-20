-- | The examples of the multi-capability pass's own machinery (#685): the setting and its refusals, the guard that fails a pass
-- running on fewer capabilities than it claims, and the identity of what the pass runs. They run once, in the sequential phase,
-- on one capability; the pass itself is "Test.TerrainRuntime.Concurrent".
module Test.TerrainRuntime.Pass (spec) where

import Control.Concurrent (getNumCapabilities, setNumCapabilities)
import Control.Monad (forM_)
import Data.List (nub, sort, (\\))
import Test.Hspec
import Test.Hspec.Core.Spec (Item (..), SpecTree, Tree (..), runSpecM)
import Test.TerrainRuntime.Capabilities
import qualified Test.TerrainRuntime.Concurrent as Concurrent
import qualified Test.TerrainRuntime.Parallel as Parallel

-- | The path of every example of a spec, as the runner and the lab name it.
examplePaths ∷ Spec → IO [[String]]
examplePaths s = concatMap (walk []) . snd <$> runSpecM s
  where
    walk ∷ [String] → SpecTree () → [[String]]
    walk prefix (Node label children) = concatMap (walk (prefix <> [label])) children
    walk prefix (NodeWithCleanup _ _ children) = concatMap (walk prefix) children
    walk prefix (Leaf item) = [prefix <> [itemRequirement item]]

-- | Every example of the families the pass repeated whole before #975, and those of them declared to run in the first pass only.
-- Read from the table's declarations here, and not through the selection "Test.TerrainRuntime.Concurrent" composes the pass with,
-- so that the two can disagree.
declaredPaths ∷ IO ([[String]], [[String]])
declaredPaths = (,) <$> examplePaths (mapM_ whole Concurrent.entries) <*> examplePaths (mapM_ firstOnly Concurrent.entries)
  where
    whole, firstOnly ∷ Concurrent.Entry → Spec
    whole = \case
      Concurrent.Entry _ (Concurrent.Alone _) _ → pure ()
      Concurrent.Entry _ _ examples → examples
      Concurrent.Split _ _ _ parts → mapM_ wholePart parts
    firstOnly = \case
      Concurrent.Entry _ (Concurrent.Settled _) examples → examples
      Concurrent.Entry {} → pure ()
      Concurrent.Split _ _ _ parts → mapM_ firstOnlyPart parts
    wholePart, firstOnlyPart ∷ Concurrent.Part → Spec
    wholePart = \case
      Concurrent.Repeated examples → examples
      Concurrent.FirstPassOnly examples → examples
      Concurrent.Within family parts → family (mapM_ wholePart parts)
    firstOnlyPart = \case
      Concurrent.Repeated _ → pure ()
      Concurrent.FirstPassOnly examples → examples
      Concurrent.Within family parts → family (mapM_ firstOnlyPart parts)

spec ∷ Spec
spec = describe "The capability setting and guard of the multi-capability pass" $ do
  describe "its capability setting" $ do
    it "is 2 when nothing asks for another count" $
      resolvePass Nothing 1 `shouldBe` Right (PassSetting 2 FromDefault 1)
    it "takes the count the process started with when it is 2 or more, as the lab's -N<k> sets it" $ do
      resolvePass Nothing 4 `shouldBe` Right (PassSetting 4 FromRtsOption 4)
      resolvePass Nothing 2 `shouldBe` Right (PassSetting 2 FromRtsOption 2)
    it "takes the environment's count before the started one" $ do
      resolvePass (Just "3") 4 `shouldBe` Right (PassSetting 3 FromEnvironment 4)
      resolvePass (Just "2") 1 `shouldBe` Right (PassSetting 2 FromEnvironment 1)
    it "refuses a count below 2, an empty or non-numeric text, a sign, a fraction, a space and an absurd count, naming the variable" $
      forM_ ["", "0", "1", "-2", "+2", "2.5", " 2", "2 ", "two", "1025", "99999999"] $ \text →
        case resolvePass (Just text) 1 of
          Left why → why `shouldContain` passEnvironmentVariable
          Right ok → expectationFailure ("accepted " <> show text <> " as " <> show ok)
    it "accepts the bounds, 2 and 1024" $ do
      fmap passRequested (resolvePass (Just "2") 1) `shouldBe` Right 2
      fmap passRequested (resolvePass (Just "1024") 1) `shouldBe` Right 1024
  describe "its guard" $ do
    it "fails the example that lowers the capability count while it runs, and a pass on the count it claims passes" $ do
      let setting = PassSetting 2 FromDefault 1
      inPass setting (getNumCapabilities >>= (`shouldBe` 2))
      inPass setting (setNumCapabilities 1) `shouldThrow` anyException
      setNumCapabilities 1
    it "reports the requested count, its source and the effective count" $ do
      setNumCapabilities 2
      line ← passLine (PassSetting 2 FromRtsOption 4)
      setNumCapabilities 1
      line `shouldContain` "requested=2 (+RTS -N) effective=2 (at start 4,"
  describe "what it runs" $ do
    it "names every module of the sequential order once, with a reason for being in the set or out of it" $ do
      let names = map Concurrent.entryModule Concurrent.entries
      nub names `shouldBe` names
      forM_ Concurrent.entries $ \entry → reasons entry `shouldSatisfy` all (not . null)
    it "runs the concurrent modules' examples, every one under the pass's label and none twice" $ do
      passPaths ← examplePaths (Concurrent.passSpec (PassSetting 2 FromDefault 1))
      (families, firstPassOnly) ← declaredPaths
      -- every declared path is a family's, so that taking them away takes every one
      (firstPassOnly \\ families) `shouldBe` []
      sort passPaths `shouldBe` sort (map (Concurrent.passLabel :) (families \\ firstPassOnly))
      nub passPaths `shouldBe` passPaths
      length passPaths `shouldSatisfy` (> 0)
    it "gives the pass's examples identities that no example of the one-capability order or the parallel group has" $ do
      passPaths ← examplePaths (Concurrent.passSpec (PassSetting 2 FromDefault 1))
      sequentialPaths ← examplePaths Concurrent.sequentialSpec
      parallelPaths ← examplePaths Parallel.spec
      (passPaths \\ (sequentialPaths <> parallelPaths)) `shouldBe` passPaths
      -- every example of the families, repeated or not, runs once in the sequential order and never in the parallel group; what
      -- the pass leaves out has no identity in the pass
      (families, firstPassOnly) ← declaredPaths
      let times path = length . filter (== path)
      forM_ families $ \path → (path, times path sequentialPaths, times path parallelPaths) `shouldBe` (path, 1, 0)
      forM_ firstPassOnly $ \path → (path, times path passPaths + times (Concurrent.passLabel : path) passPaths) `shouldBe` (path, 0)
  where
    reasons = \case
      Concurrent.Entry _ (Concurrent.Concurrent why) _ → [why]
      Concurrent.Entry _ (Concurrent.Settled why) _ → [why]
      Concurrent.Entry _ (Concurrent.Alone why) _ → [why]
      Concurrent.Split _ repeated firstOnly _ → [repeated, firstOnly]
