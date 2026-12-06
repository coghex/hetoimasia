-- | What a value retains, measured on the heap after a major collection ("GHC.Exts.Heap"): the closures
-- reachable from it, the unevaluated ones among them, their bytes, and how many of them are a given
-- constructor. Suite-local: the regional build's examples measure what a build keeps with it, which no
-- public interface can show (a thunk that keeps a region's plan alive answers like the value it becomes).
module Test.TerrainRuntime.Heap
  ( Retained (..)
  , retainedBy
  ) where

import Control.Monad (foldM)
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IntMap
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import GHC.Exts (Any)
import GHC.Exts.Heap (Box (..), GenClosure (..), allClosures, asBox, getBoxedClosureData)
import GHC.Exts.Heap.Closures (closureSize)
import System.Mem (performMajorGC)
import System.Mem.StableName (StableName, eqStableName, hashStableName, makeStableName)

-- | What a value retains.
data Retained = Retained
  { retClosures ∷ !Int
  , retThunks ∷ !Int
  -- ^ Closures not yet evaluated (thunks, applications, selectors).
  , retBytes ∷ !Int
  -- ^ The bytes of every closure reachable, headers included.
  , retConstructors ∷ !(Map String Int)
  -- ^ How many reachable closures each counted constructor has.
  }
  deriving stock (Eq, Show)

-- | Perform a major collection, then walk everything reachable from a value, counting each closure once.
-- A forwarding indirection (what an updated thunk leaves; the collection removes most, not the one of an
-- evaluated top-level value) is neither counted nor stopped at: its target is. Nothing is forced. A
-- closure whose fields "GHC.Exts.Heap" cannot read, a @TVar@ for one, is counted and not entered.
-- Closures of the constructors named in @skip@ are neither counted nor entered (something the caller
-- shares with the value and does not measure, such as a discovery environment); the constructors named
-- in @count@ are counted.
retainedBy ∷ [String] → [String] → a → IO Retained
retainedBy skip count value = do
  performMajorGC
  (_, r) ← go (IntMap.empty, Retained 0 0 0 Map.empty) (asBox value)
  pure r
  where
    go ∷ (IntMap [StableName Any], Retained) → Box → IO (IntMap [StableName Any], Retained)
    go (seen, r) box@(Box x) = do
      -- an indirection's stable name is its target's, so the two are one closure here
      sn ← makeStableName x
      let key = hashStableName sn
      if any (eqStableName sn) (IntMap.findWithDefault [] key seen)
        then pure (seen, r)
        else do
          (target, closure) ← forwarded box
          let seen' = IntMap.insertWith (<>) key [sn] seen
              descend seenNow r' =
                foldM go (seenNow, r' {retClosures = retClosures r' + 1, retBytes = retBytes r' + 8 * closureSize target}) (allClosures closure)
          case closure of
            ConstrClosure {name = con}
              | con `elem` skip → pure (seen', r)
              | otherwise →
                  descend seen' r {retConstructors = if con `elem` count then Map.insertWith (+) con 1 (retConstructors r) else retConstructors r}
            _ → descend seen' r {retThunks = retThunks r + if unevaluated closure then 1 else 0}
    -- the closure a box stands for, past any forwarding indirections
    forwarded ∷ Box → IO (Box, GenClosure Box)
    forwarded box = getBoxedClosureData box >>= \case
      IndClosure {indirectee = next} → forwarded next
      closure@BlackholeClosure {indirectee = next} →
        getBoxedClosureData next >>= \case
          -- still under evaluation: it holds its evaluating thread, not a value
          TSOClosure {} → pure (box, closure)
          BlockingQueueClosure {} → pure (box, closure)
          _ → forwarded next
      closure → pure (box, closure)
    unevaluated = \case
      ThunkClosure {} → True
      APClosure {} → True
      APStackClosure {} → True
      SelectorClosure {} → True
      _ → False
