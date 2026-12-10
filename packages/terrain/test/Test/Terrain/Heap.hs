-- | What a value alone keeps alive, measured on the heap after a major collection ("GHC.Exts.Heap"): the bytes of the closures
-- reachable from it and not from a value it shares, and how many of them are unevaluated or functions. Suite-local: the size
-- of a packed chunk is a property of its heap layout, which no public interface shows.
module Test.Terrain.Heap
  ( Reach (..)
  , reachBeside
  ) where

import Control.Exception (evaluate)
import Control.Monad (foldM)
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IntMap
import GHC.Exts (Any)
import GHC.Exts.Heap (Box (..), GenClosure (..), allClosures, asBox, getBoxedClosureData)
import GHC.Exts.Heap.Closures (closureSize)
import System.Mem (performMajorGC)
import System.Mem.StableName (StableName, eqStableName, hashStableName, makeStableName)

-- | What a walk reached.
data Reach = Reach
  { reachBytes ∷ !Int
  -- ^ The bytes of every closure reached, headers included.
  , reachUnevaluated ∷ !Int
  -- ^ Closures not yet evaluated: thunks, applications and selectors.
  , reachFunctions ∷ !Int
  -- ^ Function closures, saturated or partially applied.
  }
  deriving stock (Eq, Show)

type Seen = IntMap [StableName Any]

-- | Evaluate both values to weak head normal form, perform a major collection, walk everything reachable from @shared@, then
-- count what is reachable from @value@ and was not reached from @shared@. Nothing else is forced. A forwarding indirection, or
-- the blackhole an updated thunk leaves, is followed, not counted.
reachBeside ∷ b → a → IO Reach
reachBeside shared value = do
  sharedReady ← evaluate shared
  valueReady ← evaluate value
  performMajorGC
  (seen, _) ← walk (IntMap.empty, Reach 0 0 0) (asBox sharedReady)
  snd <$> walk (seen, Reach 0 0 0) (asBox valueReady)

walk ∷ (Seen, Reach) → Box → IO (Seen, Reach)
walk (seen, r) box = do
  (target@(Box x), closure) ← forwarded box
  name ← makeStableName x
  let key = hashStableName name
  if any (eqStableName name) (IntMap.findWithDefault [] key seen)
    then pure (seen, r)
    else do
      let !counted =
            r
              { reachBytes = reachBytes r + 8 * closureSize target
              , reachUnevaluated = reachUnevaluated r + if unevaluated closure then 1 else 0
              , reachFunctions = reachFunctions r + if function closure then 1 else 0
              }
      foldM walk (IntMap.insertWith (<>) key [name] seen, counted) (allClosures closure)
  where
    forwarded b = getBoxedClosureData b >>= \case
      IndClosure {indirectee = next} → forwarded next
      -- what an updated thunk leaves; no thunk is under evaluation while the walk runs
      BlackholeClosure {indirectee = next} → forwarded next
      closure → pure (b, closure)
    unevaluated = \case
      ThunkClosure {} → True
      APClosure {} → True
      APStackClosure {} → True
      SelectorClosure {} → True
      _ → False
    function = \case
      FunClosure {} → True
      PAPClosure {} → True
      _ → False
