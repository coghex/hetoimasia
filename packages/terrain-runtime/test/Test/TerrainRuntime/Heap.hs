-- | What a value retains, measured on the heap after a major collection ("GHC.Exts.Heap"): the closures
-- reachable from it, the unevaluated ones among them, their bytes, and how many of them are a given
-- constructor. Suite-local: the regional build's examples measure what a build keeps with it, which no
-- public interface can show (a thunk that keeps a region's plan alive answers like the value it becomes).
module Test.TerrainRuntime.Heap
  ( Retained (..)
  , retainedBy
  , retainedData
  , retainedDataBeside
  , Root
  , walkOf
  , retainedEach
  , retainedInTurn
  ) where

import Control.Exception (evaluate)
import Control.Monad (foldM)
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IntMap
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import GHC.Exts (Any)
import GHC.Exts.Heap (Box (..), ClosureType (BLOCKING_QUEUE, TSO), GenClosure (..), StgInfoTable (tipe), allClosures, areBoxesEqual, asBox, getBoxedClosureData)
import GHC.Exts.Heap.Closures (closureSize)
import System.Mem (performMajorGC)
import System.Mem.StableName (StableName, eqStableName, hashStableName, makeStableName)

-- | What a value retains.
data Retained = Retained
  { retClosures ∷ !Int
  , retThunks ∷ !Int
  -- ^ Closures not yet evaluated (thunks, applications, selectors, and a thunk still under evaluation).
  , retBytes ∷ !Int
  -- ^ The bytes of every closure reachable, headers included.
  , retConstructors ∷ !(Map String Int)
  -- ^ How many reachable closures each counted constructor has.
  }
  deriving stock (Eq, Show)

-- | A value to walk, with the constructors its walk skips and counts, and whether it skips function closures.
data Root = Root [String] [String] !Bool !Box

-- | A root of a sample, skipping and counting as 'retainedBy' does. Nothing of the value is forced.
walkOf ∷ [String] → [String] → a → Root
walkOf skip count value = Root skip count False (asBox value)

-- | Perform a major collection, then walk everything reachable from a value, counting each closure once.
-- A forwarding indirection (what an updated thunk leaves; the collection removes most, not the one of an
-- evaluated top-level value) is neither counted nor stopped at: its target is. A thunk still under
-- evaluation has no value yet: it is counted, and so is the thread or blocking queue it points to.
-- Nothing is forced, and the figures are complete when they are returned. A closure whose fields "GHC.Exts.Heap" cannot read, a @TVar@ for one, is counted and not entered.
-- Closures of the constructors named in @skip@ are neither counted nor entered (something the caller
-- shares with the value and does not measure, such as a discovery environment); the constructors named
-- in @count@ are counted.
retainedBy ∷ [String] → [String] → a → IO Retained
retainedBy skip count value = performMajorGC >> walk (walkOf skip count value)

-- | 'retainedBy', where a function closure, saturated or partially applied, is neither counted nor entered: the data a value keeps,
-- without the callbacks it holds and what they close over (a host's settlement and its state, say).
retainedData ∷ [String] → [String] → a → IO Retained
retainedData skip count value = performMajorGC >> walk (Root skip count True (asBox value))

-- | 'retainedData' of a value beside one it refers to and does not own (an arena's palette, whose material names an answer refers to):
-- whatever is reachable from @shared@ is neither counted nor entered, so what is counted is what the value alone keeps alive. Both are
-- walked after the one collection. @shared@ is evaluated first and its walk must reach no thunk: an unevaluated one (a selector of a
-- record, say) could reach far beyond the shared value, and what it reached would go uncounted. Beside the figures it returns, for each
-- counted constructor, how many references the walk of the value followed to closures of it: one closure two fields both refer to is
-- counted once in the figures and twice here.
retainedDataBeside ∷ [String] → [String] → b → a → IO (Retained, Map String Int)
retainedDataBeside skip count shared value = do
  ready ← evaluate shared
  performMajorGC
  (seen, claimed, beside, _) ← walkWith (IntMap.empty, []) (Root skip [] True (asBox ready))
  if retThunks beside /= 0
    then fail ("retainedDataBeside: the shared value reaches " <> show (retThunks beside) <> " unevaluated closures")
    else do
      (_, _, r, references) ← walkWith (seen, claimed) (Root skip count True (asBox value))
      pure (r, references)

-- | One sample of several values that are all ready to be read: one major collection, then each walked as
-- 'retainedBy' walks it. A walk forces nothing and each counts on its own, so a closure two roots share is
-- counted in both. Every root's value is held before the collection. A value that is ready only after the
-- caller evaluates something more, or the service moves on, belongs to a later sample.
retainedEach ∷ [Root] → IO [Retained]
retainedEach roots = do
  ready ← mapM evaluate roots
  performMajorGC
  mapM walk ready

-- | One sample of values that belong together: one major collection, then each is walked in turn as 'retainedData' walks it, past
-- everything an earlier one reached. So a closure two of them share is counted once, with the first.
retainedInTurn ∷ [String] → [String] → [Any] → IO [Retained]
retainedInTurn skip count values = do
  ready ← mapM evaluate values
  performMajorGC
  let next (seen, claimed, done) value = (\(seen', claimed', r, _) → (seen', claimed', r : done)) <$> walkWith (seen, claimed) (Root skip count True (asBox value))
  (_, _, figures) ← foldM next (IntMap.empty, [], []) ready
  pure (reverse figures)

-- | The walk of one root, after its sample's collection.
walk ∷ Root → IO Retained
walk root = (\(_, _, r, _) → r) <$> walkWith (IntMap.empty, []) root

-- | The walk of one root, past the closures already seen (by stable name, and the thunks under evaluation by address): they are
-- neither counted nor entered again. Returns what it has seen with them, and the references it followed to each counted constructor.
walkWith ∷ (IntMap [StableName Any], [Box]) → Root → IO (IntMap [StableName Any], [Box], Retained, Map String Int)
walkWith (seen0, claimed0) (Root skip count skipFunctions start) = go (seen0, claimed0, Retained 0 0 0 Map.empty, Map.empty) start
  where
    -- the closures seen by stable name, the thunks under evaluation seen by address, the figures, and the references followed to each
    -- counted constructor
    go ∷ (IntMap [StableName Any], [Box], Retained, Map String Int) → Box → IO (IntMap [StableName Any], [Box], Retained, Map String Int)
    go (seen, claimed, r, refs0) box = do
      (target@(Box x), closure) ← forwarded box
      -- every reference to a counted constructor, whether or not its closure was seen before
      let !refs = case closure of
            ConstrClosure {name = con} | con `elem` count → Map.insertWith (+) con 1 refs0
            _ → refs0
      case closure of
        -- a thunk under evaluation: its stable name is its thread's (or blocking queue's), so only its
        -- address tells the two apart
        BlackholeClosure {} → do
          again ← or <$> mapM (areBoxesEqual target) claimed
          if again then pure (seen, claimed, r, refs) else enter refs seen (target : claimed) target closure
        _ → do
          sn ← makeStableName x
          let key = hashStableName sn
          if any (eqStableName sn) (IntMap.findWithDefault [] key seen)
            then pure (seen, claimed, r, refs)
            else enter refs (IntMap.insertWith (<>) key [sn] seen) claimed target closure
      where
        enter refs seen' claimed' target closure =
          case closure of
            ConstrClosure {name = con}
              | con `elem` skip → pure (seen', claimed', r, refs)
              | otherwise →
                  descend r {retConstructors = if con `elem` count then Map.insertWith (+) con 1 (retConstructors r) else retConstructors r}
            FunClosure {} | skipFunctions → pure (seen', claimed', r, refs)
            PAPClosure {} | skipFunctions → pure (seen', claimed', r, refs)
            _ → descend r {retThunks = retThunks r + if unevaluated closure then 1 else 0}
          where
            -- the figures are made here, at the visit: left lazy, a closure's size would be read whenever the
            -- caller asked, perhaps after it had changed
            descend r' = do
              let !visited = r' {retClosures = retClosures r' + 1, retBytes = retBytes r' + 8 * closureSize target}
              foldM go (seen', claimed', visited, refs) (allClosures closure)
    -- the closure a box stands for, past any forwarding indirections: a blackhole is returned only while
    -- its thunk is under evaluation
    forwarded ∷ Box → IO (Box, GenClosure Box)
    forwarded box = getBoxedClosureData box >>= \case
      IndClosure {indirectee = next} → forwarded next
      closure@BlackholeClosure {indirectee = next} →
        getBoxedClosureData next >>= \held →
          if evaluating held then pure (box, closure) else forwarded next
      closure → pure (box, closure)
    -- what a thunk under evaluation points to; "GHC.Exts.Heap" reads a live thread as unsupported
    evaluating = \case
      TSOClosure {} → True
      BlockingQueueClosure {} → True
      UnsupportedClosure {info = table} → tipe table `elem` [TSO, BLOCKING_QUEUE]
      _ → False
    unevaluated = \case
      ThunkClosure {} → True
      APClosure {} → True
      APStackClosure {} → True
      SelectorClosure {} → True
      BlackholeClosure {} → True
      _ → False
