-- | The heap walk ("Test.TerrainRuntime.Heap") against values whose every closure is known: two paths to one
-- node and its leaf, counted once each however the node was reached ('spec'), and thunks a gated thread
-- holds under evaluation ('gatedSpec').
module Test.TerrainRuntime.HeapSpec (spec, gatedSpec) where

import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar, tryPutMVar)
import Control.Exception (evaluate)
import Control.Monad (forM_, void)
import qualified Data.Map.Strict as Map
import System.IO.Unsafe (unsafePerformIO)
import System.Mem (performMajorGC)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.Support.Owned (withOwnedThreadOpening)
import Test.TerrainRuntime.Heap (Retained (..), retainedBy, retainedEach, walkOf)

-- Lazy fields, so that no node or leaf is unpacked into what holds it.
data HeapPair = HeapPair HeapNode HeapNode

data HeapNode = HeapNode HeapLeaf

data HeapLeaf = HeapLeaf !Int

nodeOf ∷ Int → HeapNode
-- the leaf is made before the node, so the node holds it evaluated
nodeOf n = let !leaf = HeapLeaf n in HeapNode leaf
{-# NOINLINE nodeOf #-}

-- | A pair whose two fields are one thunk of a node.
unforced ∷ Int → IO HeapPair
unforced n = let node = nodeOf n in evaluate (HeapPair node node)
{-# NOINLINE unforced #-}

-- | The same, the node forced after the pair was made: both fields lead to it through the updated thunk.
lazily ∷ Int → IO HeapPair
lazily n = do
  let node = nodeOf n
  pair ← evaluate (HeapPair node node)
  _ ← evaluate node
  pure pair
{-# NOINLINE lazily #-}

-- | A top-level node: once evaluated it stays behind an indirection no collection removes.
standing ∷ HeapNode
standing = nodeOf 7
{-# NOINLINE standing #-}

-- Wider than the two words of a thunk under evaluation, so that a size read after the value has taken the
-- thunk's place differs from the one read at the visit.
data HeapWide = HeapWide HeapLeaf HeapLeaf HeapLeaf HeapLeaf

data HeapHeld = HeapHeld HeapWide HeapWide HeapWide

-- | A value whose evaluation says it has begun and then waits to be released.
gated ∷ MVar () → MVar () → HeapWide
gated entered release = unsafePerformIO $ do
  putMVar entered ()
  takeMVar release
  pure (let !leaf = HeapLeaf 9 in HeapWide leaf leaf leaf leaf)
{-# NOINLINE gated #-}

-- | A value made from another's, so that evaluating it is under way for as long as the other's is. The
-- fields are reversed so that this cannot compile to the other value itself: evaluating it would then be a
-- tail call, and GHC would squeeze the two thunks into one.
wrapping ∷ HeapWide → HeapWide
wrapping (HeapWide a b c d) = HeapWide d c b a
{-# NOINLINE wrapping #-}

counted ∷ a → IO Retained
counted = retainedBy [] names

names ∷ [String]
names = ["HeapPair", "HeapNode", "HeapLeaf"]

spec ∷ Spec
spec = describe "the heap walk" $ do
  it "counts a shared node and its leaf once each, whether or not indirections lead to them" $ do
    -- the pair's header and two fields, the node's header and one, the leaf's header and its unboxed number
    let expected = Retained 3 0 (8 * (3 + 2 + 2)) (Map.fromList [("HeapPair", 1), ("HeapNode", 1), ("HeapLeaf", 1)])
    fresh ← lazily 3 >>= counted
    collected ← do
      pair ← lazily 3
      performMajorGC
      counted pair
    static ← do
      _ ← evaluate standing
      evaluate (HeapPair standing standing) >>= counted
    forM_ [("walked as forced" ∷ String, fresh), ("walked after a collection", collected), ("through a top-level value", static)] $ \(history, found) →
      (history, found) `shouldBe` (history, expected)

  it "walks each root of one sample on its own, a closure two roots share counted in both" $ do
    let node = nodeOf 11
    pair ← evaluate (HeapPair node node)
    _ ← evaluate node
    found ← retainedEach [walkOf [] names pair, walkOf [] names node]
    found
      `shouldBe` [ Retained 3 0 (8 * (3 + 2 + 2)) (Map.fromList [("HeapPair", 1), ("HeapNode", 1), ("HeapLeaf", 1)])
                 , Retained 2 0 (8 * (2 + 2)) (Map.fromList [("HeapNode", 1), ("HeapLeaf", 1)])
                 ]

  it "counts an unevaluated node as a thunk and leaves it unevaluated" $ do
    pair ← unforced 5
    first ← counted pair
    again ← counted pair
    (retThunks first, Map.lookup "HeapNode" (retConstructors first)) `shouldBe` (1, Nothing)
    again `shouldBe` first

gatedSpec ∷ Spec
gatedSpec = describe "the heap walk" $
  it "counts a thunk under evaluation and its thread once each" $ do
    entered ← newEmptyMVar
    release ← newEmptyMVar
    let inner = gated entered release
        outer = wrapping inner
    -- the outer value first and the inner one twice: two thunks one thread is evaluating
    root ← evaluate (HeapHeld outer inner inner)
    (found, later) ← withOwnedThreadOpening (void (tryPutMVar release ())) (void (evaluate outer)) $ \_ ended → do
      bounded (takeMVar entered)
      found ← counted root >>= evaluate
      -- left as it came back until the thunks have their values and the thread has ended
      later ← counted root
      _ ← tryPutMVar release ()
      bounded ended
      pure (found, later)
    performMajorGC
    later `shouldBe` found
    -- the root, the two thunks and the one thread
    (retClosures found, retThunks found, retConstructors found) `shouldBe` (4, 2, Map.empty)
