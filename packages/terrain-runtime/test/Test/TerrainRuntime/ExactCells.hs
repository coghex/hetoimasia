-- | Cells of four materials in a live function arena opened to accept them, for the examples that write and read them.
module Test.TerrainRuntime.ExactCells
  ( fourCorners
  , accepting
  , openAccepting
  , withMore
  , placeCells
  , Many (..)
  , manyName
  , manyMaterials
  ) where

import Control.DeepSeq (NFData (..))
import Control.Monad (forM_, void)
import Data.Text (Text)
import Data.Word (Word8)
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), MaterialId, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Generated (Below (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Receipt (ReceiptEntry (..), mkOperationId, mkReceiptRequest)
import Hetoimasia.Terrain.Shape (Corner (..))
import Test.TerrainRuntime.Fixtures (expectSuccess, groundSpec, okOf, tile)

named ∷ String → MaterialId
named = either (error . show) id . mkMaterialId

-- | A cell whose four corners hold four materials at four fills. Cells of different numbers, 1 to 4, differ in one corner's fill alone, so
-- they have one shape and the same materials.
fourCorners ∷ Int → Cell
fourCorners n = either (error . show) id (mkCornerCell [(NorthWest, named "ash", PartialCorner n), (NorthEast, named "clay", PartialCorner 5), (SouthEast, named "slate", PartialCorner 9), (SouthWest, named "chalk", PartialCorner 13)])

-- | A service that sets aside what arenas opened to accept exact corner contents take.
accepting ∷ Config → Config
accepting config = config {configFundExactCorners = True}

-- | A client with an arena of this name over this ground, opened to accept them.
openAccepting ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Text → GeneratorSpec m → IO (Client, ArenaLease)
openAccepting svc name spec = do
  client ← okOf (registerClient svc)
  lease ← okOf (openGeneratedArenaCorners svc client name spec AcceptExactCorners defaultOpenOptions) >>= await svc >>= expectSuccess
  pure (client, lease)

-- | A generator's materials, and those 'fourCorners' names, which its ground never has.
data Also m = Own !m | Extra !Word8
  deriving stock (Eq, Show)

-- | The names of the added materials, in the order of their numbers.
extras ∷ [String]
extras = ["ash", "clay", "slate", "chalk"]

instance (Bounded m, Enum m) ⇒ Bounded (Also m) where
  minBound = Own minBound
  maxBound = Extra (fromIntegral (length extras) - 1)

instance (Bounded m, Enum m) ⇒ Enum (Also m) where
  fromEnum = \case
    Own m → fromEnum m - fromEnum (minBound ∷ m)
    Extra n → fromEnum (maxBound ∷ m) - fromEnum (minBound ∷ m) + 1 + fromIntegral n
  toEnum i
    | i < own = Own (toEnum (i + fromEnum (minBound ∷ m)))
    | otherwise = Extra (fromIntegral (i - own))
    where
      own = fromEnum (maxBound ∷ m) - fromEnum (minBound ∷ m) + 1
  enumFrom m = map toEnum [fromEnum m .. fromEnum (maxBound ∷ Also m)]
  enumFromThen a b = map toEnum [fromEnum a, fromEnum b .. fromEnum (if fromEnum b >= fromEnum a then maxBound else minBound ∷ Also m)]

instance NFData m ⇒ NFData (Also m) where
  rnf = \case
    Own m → rnf m
    Extra n → rnf n

-- | The same ground of a generator that also holds the materials of 'fourCorners': a replacement names only materials its
-- arena holds.
withMore ∷ GeneratorSpec m → GeneratorSpec (Also m)
withMore spec =
  GeneratorSpec
    { genMaterialName = \case
        Own m → genMaterialName spec m
        Extra n → extras !! fromIntegral n
    , genBelow = Own <$> genBelow spec
    , genLowest = genLowest spec
    , genHighest = genHighest spec
    , genSkyLevel = genSkyLevel spec
    , genChunk = \region → let chunk = genChunk spec region in \x y → map also (chunk x y)
    }
  where
    also = \case
      AirStretch n → AirStretch n
      SolidStretch n m shape → SolidStretch n (Own m) shape

-- | One of the 4,095 materials an arena can declare at most.
newtype Many = Many Int
  deriving newtype (Eq, Enum, NFData)

instance Bounded Many where
  minBound = Many 0
  maxBound = Many 4094

manyName ∷ Many → String
manyName (Many i) = "m" <> show i

-- | The ground of 'groundSpec', of the first of them.
manyMaterials ∷ GeneratorSpec Many
manyMaterials =
  GeneratorSpec
    { genMaterialName = manyName
    , genBelow = BelowBlock minBound
    , genLowest = genLowest groundSpec
    , genHighest = genHighest groundSpec
    , genSkyLevel = genSkyLevel groundSpec
    , genChunk = \at → let chunk = genChunk groundSpec at in \x y → map (\case AirStretch n → AirStretch n; SolidStretch n _ shape → SolidStretch n minBound shape) (chunk x y)
    }

-- | Write these cells, two at a time, each entry with the cell the arena holds there now: the operations are numbered from the first given.
placeCells ∷ Service → ArenaLease → Integer → [((Integer, Integer, Integer), Cell, Cell)] → IO ()
placeCells svc lease first edits = forM_ (zip [first ..] (pairs edits)) $ \(n, now) → do
  arena ← inspectArena svc lease >>= maybe (fail "the arena is not live") pure
  request ← either (fail . show) pure (mkReceiptRequest (viewIncarnation arena) (viewRevision arena) [ReceiptEntry (tile x y z) observed final | ((x, y, z), observed, final) ← now])
  okOf (replaceAt svc lease (maybe (error "not an operation identity") id (mkOperationId n)) request) >>= await svc >>= void . expectSuccess
  where
    pairs = \case
      a : b : rest → [a, b] : pairs rest
      [] → []
      rest → [rest]
