-- | The deterministic random stream of the generated discovery traces ("Test.Terrain.Discovery").
--
-- Every generated value is a pure function of its seed, drawn from a SplitMix64
-- stream, so a failure names the seed that reproduces it and nothing depends on
-- a clock or an ambient random state.
module Test.Terrain.ConnectivityFixtures
  ( R
  , runR
  , below
  ) where

import Data.Bits (shiftR, xor)
import Data.Word (Word64)

-- | A SplitMix64 stream.
newtype Rng = Rng Word64

rng ∷ Int → Rng
rng seed = Rng (fromIntegral seed * 0x9E3779B97F4A7C15 + 0x1234567)

-- | The next 64 bits and the advanced stream.
draw ∷ Rng → (Word64, Rng)
draw (Rng s) = (z2 `xor` (z2 `shiftR` 31), Rng s')
  where
    s' = s + 0x9E3779B97F4A7C15
    z1 = (s' `xor` (s' `shiftR` 30)) * 0xBF58476D1CE4E5B9
    z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94D049BB133111EB

-- | A tiny state monad over the stream.
newtype R a = R (Rng → (a, Rng))

instance Functor R where
  fmap f (R g) = R $ \s → let (a, s') = g s in (f a, s')

instance Applicative R where
  pure a = R (\s → (a, s))
  R f <*> R g = R $ \s → let (h, s') = f s; (a, s'') = g s' in (h a, s'')

instance Monad R where
  R g >>= f = R $ \s → let (a, s') = g s; R h = f a in h s'

runR ∷ R a → Int → a
runR (R f) seed = fst (f (rng seed))

-- | A number in @[0, n)@.
below ∷ Int → R Int
below n = R $ \s → let (w, s') = draw s in (fromIntegral (w `mod` fromIntegral n), s')
