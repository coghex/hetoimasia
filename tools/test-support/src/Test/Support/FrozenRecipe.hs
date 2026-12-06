-- | The one way a test suite disables an example whose subject is the frozen terrain recipe: the layered source (layers and
-- patches), the up-front connectivity compile of that source, and the Lua decoding of a definition table.
--
-- 'frozenRecipe' wraps a group or a single example and leaves its name, its path and its body where they are. Every example under
-- it reports as pending with 'frozenRecipeReason' and its body never runs, so a disabled example stays in the tree, keeps
-- compiling and keeps its place in a @--dry-run@ listing. Nothing is deleted or rewritten, and removing the wrapper re-enables the
-- example unchanged.
--
-- It sleeps nowhere, starts no thread and needs @hspec@ alone.
module Test.Support.FrozenRecipe
  ( frozenRecipe
  , frozenRecipeReason
  ) where

import Test.Hspec (SpecWith, before_, pendingWith)

-- | The pending reason every disabled example reports.
frozenRecipeReason ∷ String
frozenRecipeReason = "the terrain recipe is frozen and unsupported; it has no enabled test of its own (#841)"

-- | Makes every example of the given spec pending, before any of its own setup or body runs.
frozenRecipe ∷ SpecWith a → SpecWith a
frozenRecipe = before_ (pendingWith frozenRecipeReason)
