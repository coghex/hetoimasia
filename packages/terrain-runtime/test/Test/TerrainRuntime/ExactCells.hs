-- | Cells of four materials in a live function arena, for the examples that read them: no public request can name one, so an entry
-- of a replacement names a marker, an ordinary cell, and the port of the service says which cell the marker stands for
-- ('Hetoimasia.Terrain.Runtime.Backed.Port.exactCell'). The request is admitted, reserved, planned and published as any other, and what
-- the store takes is a cell the kernel's own constructor validated.
module Test.TerrainRuntime.ExactCells
  ( fourCorners
  , marker
  , fundedPort
  , permitting
  , fundedOnly
  , withMore
  , placeCells
  ) where

import Control.DeepSeq (NFData (..))
import Control.Monad (forM_, void)
import qualified Data.Text as Text
import Data.Text (Text)
import Data.Word (Word8)
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), MaterialId, materialIdString, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Generated (GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Runtime
import Hetoimasia.Terrain.Runtime.Backed.Port (ExactPort (..), StoragePort (..))
import Hetoimasia.Terrain.Runtime.Receipt (ReceiptEntry (..), mkOperationId, mkReceiptRequest)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Test.TerrainRuntime.Fixtures (expectSuccess, okOf, tile)
import Text.Read (readMaybe)

named ∷ String → MaterialId
named = either (error . show) id . mkMaterialId

-- | A cell whose four corners hold four materials at four fills. Cells of different numbers, 1 to 4, differ in one corner's fill alone, so
-- they have one shape and the same materials.
fourCorners ∷ Int → Cell
fourCorners n = either (error . show) id (mkCornerCell [(NorthWest, named "ash", PartialCorner n), (NorthEast, named "clay", PartialCorner 5), (SouthEast, named "slate", PartialCorner 9), (SouthWest, named "chalk", PartialCorner 13)])

-- | The ordinary cell a request names for 'fourCorners' of this number.
marker ∷ Int → Cell
marker n = CornerSolid (named ("marker-" <> show n)) (either (error . show) id (mkCornerMask 15))

-- | A port that funds exact corner contents and gives the arenas of the names it accepts the permission to hold them.
permitting ∷ (Text → Bool) → StoragePort → StoragePort
permitting accepts port = port {spExact = ExactPort True (\name → if accepts name then AcceptExactCorners else RefuseExactCorners) (const stands)}
  where
    stands cell = case cell of
      CornerSolid material _ | Just n ← Text.stripPrefix "marker-" (Text.pack (materialIdString material)) >>= readMaybe . Text.unpack → fourCorners n
      _ → cell

-- | Every arena may hold them.
fundedPort ∷ StoragePort → StoragePort
fundedPort = permitting (const True)

-- | The arena's permission without the service's set-aside.
fundedOnly ∷ Bool → StoragePort → StoragePort
fundedOnly funded port = let port' = fundedPort port in port' {spExact = (spExact port') {exactFunded = funded}}

-- | A generator's materials, and those 'fourCorners' and 'marker' name, which its ground never has.
data Also m = Own !m | Extra !Word8
  deriving stock (Eq, Show)

-- | The names of the added materials, in the order of their numbers.
extras ∷ [String]
extras = ["ash", "clay", "slate", "chalk"] <> ["marker-" <> show n | n ← [1 .. 4 ∷ Int]]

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

-- | The same ground of a generator that also holds the materials of 'fourCorners' and 'marker': a replacement names only materials its
-- arena holds.
withMore ∷ GeneratorSpec m → GeneratorSpec (Also m)
withMore spec =
  GeneratorSpec
    { genMaterialName = \case
        Own m → genMaterialName spec m
        Extra n → extras !! fromIntegral n
    , genBelowMaterial = Own (genBelowMaterial spec)
    , genLowest = genLowest spec
    , genHighest = genHighest spec
    , genSkyLevel = genSkyLevel spec
    , genChunk = \region → let chunk = genChunk spec region in \x y → map also (chunk x y)
    }
  where
    also = \case
      AirStretch n → AirStretch n
      SolidStretch n m shape → SolidStretch n (Own m) shape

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
