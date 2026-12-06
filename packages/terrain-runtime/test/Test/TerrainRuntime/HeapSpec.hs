-- | The heap walk ("Test.TerrainRuntime.Heap") against values whose every closure is known: two paths to one
-- node and its leaf, counted once each however the node was reached.
module Test.TerrainRuntime.HeapSpec (spec) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import qualified Data.Map.Strict as Map
import System.Mem (performMajorGC)
import Test.Hspec
import Test.TerrainRuntime.Heap (Retained (..), retainedBy)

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

counted ∷ HeapPair → IO Retained
counted = retainedBy [] ["HeapPair", "HeapNode", "HeapLeaf"]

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

  it "counts an unevaluated node as a thunk and leaves it unevaluated" $ do
    pair ← unforced 5
    first ← counted pair
    again ← counted pair
    (retThunks first, Map.lookup "HeapNode" (retConstructors first)) `shouldBe` (1, Nothing)
    again `shouldBe` first
