-- | What the accounted-bytes constants of the store really retain.
--
-- Every figure a plan's RAM charge, a window bound or the admission is sized from is a constant of bytes. Reasoned from an ENCODED
-- size, it counted the wrong thing whenever the thing retained is a Haskell heap structure (the read facts: 152 charged for 576
-- retained). Each constant is therefore measured against the LARGEST valid instance of what it stands for, forced and held, and
-- counted closure by closure ('walkedOver'): the measured bytes per instance must not exceed what is accounted for it. A reading of
-- the whole process's live heap cannot tell an instance apart from other things that came or went in the process, which a walk of
-- the structure alone does not count. The walk counts everything reachable from the structure, so an input it keeps (a page buffer,
-- a key) is counted whole, except in the hot-node row ('walkedBeyond'), which leaves out the window page buffers its nodes share. The one example that reads the live heap is the range read, which samples while a read is running.
--
-- "Largest valid instance" is a claim about a TYPE, so it is checked, not assumed. A row measures EVERY variant of the type (each
-- constructor, each optional field populated and not, each list at its cap, numbers at the largest magnitude the codec admits: all
-- coordinates are 64-bit and bounded by the codec, so no field is an unbounded integer and none is a bignum; they are built from
-- values near 2^62 so no box is shared the way a small @Int@ is), asserts that EVERY variant is within the accounted figure, and
-- asserts that the variant the row names as the largest is the largest measured. A row's accounted figure is the maximum over its
-- variants with a stated margin.
--
-- A row measures a sample of a few hundred elements. The walk is exact and the structure of none is subtracted, so the bytes per
-- element do not depend on how many there are: a larger sample only averaged out the noise a live-heap reading carried. A size that is
-- itself the claim is kept: the read facts at their ceiling (@nFacts@) in the two single-value checks, the loose list at its cap in the
-- root set, and the range read's three thousand entries.
module Test.TerrainRuntime.Store.Memory (spec) where

import Test.TerrainRuntime.Output (printLine)
import Control.Exception (evaluate)
import Control.Monad (foldM, forM_, unless)
import qualified Data.ByteString as BS
import Data.ByteString.Short (toShort)
import qualified Data.ByteString.Short as SBS
import Data.List (isPrefixOf, maximumBy)
import qualified Data.IntMap.Strict as IntMap
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Ord (comparing)
import qualified Data.Set as Set
import Data.Int (Int64)
import Data.Word (Word64)
import GHC.Stats (RTSStats (..), GCDetails (..), getRTSStats)
import Hetoimasia.Terrain.Connectivity (Axis (..), ComponentKey, keyParameters, mkComponentKey)
import Hetoimasia.Terrain.Coordinate (AxisCoord, RegionCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Discovery (Authority (..), Boundary (..), ClosureTaken, Header (..), Link (..), Ring (..), WorkFetch (..), WorkKey (..), WorkProvider (..), askUp, closureOpen, closureOutput, takenAfter, takenWrites, Node (..), ReadSet (..), Record (..), RecordKey (..), Root (..), RunBody (..), RunValue (..), Todo (..), headerBytes, maxBatchUpdates, runRecord, worstEdgeReads)
import Hetoimasia.Terrain.Pockets (PocketId (..))
import Hetoimasia.Terrain.Discovery.Stored (ClosureProgress (..), Phase (Complete), WorkRecord (..))
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), MaterialId, mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Shape (Corner (..), CornerMask, mkCornerMask)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Page
import Hetoimasia.Terrain.Runtime.Store.Admission (worstTransactionCharge)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (PageState (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (RamCharge (..), fingerprintOf, worstChargeWith)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (encodeWorkKey, PrivatePage (..), privatePageKey, privatePageMark)
import System.IO.Unsafe (unsafePerformIO)
import System.Mem (performMajorGC)
import Test.Hspec
import Test.TerrainRuntime.Heap (Retained (..), retainedEach, walkOf)
import Test.TerrainRuntime.Isolation (assertSequential)
import Test.TerrainRuntime.Store.Depth (lazily)
import Test.TerrainRuntime.Store.Harness

live ∷ IO Word64
live = assertSequential "a live-heap reading" >> performMajorGC >> performMajorGC >> (gcdetails_live_bytes . gc <$> getRTSStats)

-- | The bytes one element of a structure retains, counted closure by closure ('retainedEach'): what is reachable from the structure of
-- @n@ elements beyond what is reachable from the same structure of none (its fixed part), divided by @n@. The structure is built from
-- the given inputs, which are forced all the way down first (a page's bytes included), and is read through @force@, which evaluates
-- everything the structure is to be measured as holding. Each closure is counted once, so a value two places share is one copy and a
-- second copy shows. The walk counts everything reachable from the structure, an input it keeps (a page buffer, a key) whole;
-- nothing else in the process is counted.
--
-- A walk counts a closure not yet evaluated as the computation and what it captured, not as the value it becomes, so a measured
-- structure must hold no such closure ('noUnevaluated'): the fixture forces what production holds evaluated. The first argument names
-- what is measured, for a failure.
walkedOver ∷ String → Int → [a] → (a → Int) → ([a] → IO b) → (b → IO Int) → IO Double
walkedOver label n inputs sizeOf build force = do
  _ ← evaluate (sum (map sizeOf inputs))
  filled ← built inputs
  fixed ← built []
  -- one sample of the two: its collection removes the indirections the evaluation left, which are not part of what is retained
  walked ← retainedEach [walkOf [] [] filled, walkOf [] [] fixed]
  -- the inputs stay alive to here, so that nothing of them is collected between the construction and the sample
  _ ← evaluate (length inputs)
  case walked of
    [full, none] → do
      noUnevaluated label "the structure of its elements" (retThunks full)
      noUnevaluated label "the structure of none" (retThunks none)
      pure (fromIntegral (retBytes full - retBytes none) / fromIntegral n)
    _ → fail "a walk of two structures did not answer for two"
  where
    built is = do
      structure ← build is >>= evaluate
      _ ← force structure
      pure structure
{-# NOINLINE walkedOver #-}

-- | 'walkedOver' for a structure built from the numbers @1 .. n@ by a pure function and read by a pure one.
walkedPer ∷ String → Int → ([Int] → a) → (a → Int) → IO Double
walkedPer label n build force = walkedOver label n [1 .. n] id (pure . build) (evaluate . force)

-- | 'walkedOver' for a structure built from page buffers a window holds, which leaves those buffers out. The fixture holds the buffers
-- (@kept@ of each input, forced) outside the measured structure, as the window does; what is counted is what the structure reaches
-- beyond what the buffers alone reach: the walk of the structure together with the buffers, less the walk of the buffers alone, for
-- the structure of @n@ and of none. A buffer the structure shares with them is not counted; a slice's own header, a number or a
-- list cell of the structure, and a copy of the bytes the structure makes, are. Everything is taken in one sample. The closures not
-- yet evaluated are counted on the structure itself, populated and empty, by a walk of its own: a count taken off a walk with the
-- buffers could hide one that both reach.
walkedBeyond ∷ String → Int → [a] → (a → Int) → (a → BS.ByteString) → ([a] → IO b) → (b → IO Int) → IO Double
walkedBeyond label n inputs sizeOf kept build force = do
  _ ← evaluate (sum (map sizeOf inputs))
  let buffers = map kept inputs
  -- the buffers alone, evaluated down to the buffer: nothing of the inputs (a page number beside a buffer) is reachable from them
  _ ← evaluate (sum (map BS.length buffers))
  filled ← built inputs
  fixed ← built []
  walked ← retainedEach [walkOf [] [] (filled, buffers), walkOf [] [] buffers, walkOf [] [] (fixed, [] ∷ [BS.ByteString]), walkOf [] [] ([] ∷ [BS.ByteString]), walkOf [] [] filled, walkOf [] [] fixed]
  case walked of
    [together, held, none, nothing, itself, itselfNone] → do
      noUnevaluated label "the structure of its elements" (retThunks itself)
      noUnevaluated label "the structure of none" (retThunks itselfNone)
      pure (fromIntegral ((retBytes together - retBytes held) - (retBytes none - retBytes nothing)) / fromIntegral n)
    _ → fail "a walk of four values did not answer for four"
  where
    built is = do
      structure ← build is >>= evaluate
      _ ← force structure
      pure structure
{-# NOINLINE walkedBeyond #-}

-- | The bytes of one whole value, counted closure by closure: nothing is taken off, for the value is compared with a bound on the
-- whole of it.
walkedWhole ∷ String → IO a → (a → IO Int) → IO Int
walkedWhole label build force = do
  value ← build >>= evaluate
  _ ← force value
  walked ← retainedEach [walkOf [] [] value]
  case walked of
    [one] → noUnevaluated label "the value" (retThunks one) >> pure (retBytes one)
    _ → fail "a walk of one value did not answer for one"
{-# NOINLINE walkedWhole #-}

-- | Fails, naming what was measured and how many, when a walk reached closures not yet evaluated.
noUnevaluated ∷ String → String → Int → IO ()
noUnevaluated label what n =
  unless (n == 0) (fail (label <> ": the walk of " <> what <> " reached " <> show n <> " closure(s) not yet evaluated; the fixture must force what production holds evaluated"))

-- | How many entries a range read passed, and the live heap at its 900th and its 2,900th.
data Passed = Passed !Int !Word64 !Word64

passing ∷ Passed → BS.ByteString → BS.ByteString → Either Stop Passed
passing (Passed n early late) _ _ = Right $! Passed (n + 1) (if n == 900 then liveAt n else early) (if n == 2900 then liveAt n else late)

-- | The live heap at an entry of a pure read.
liveAt ∷ Int → Word64
liveAt n = unsafePerformIO (evaluate n >> live)
{-# NOINLINE liveAt #-}

-- | One variant of what a row stands for, and the bytes one instance of it retains.
data Variant = Variant {varName ∷ String, varMeasured ∷ Double, varBudget ∷ Maybe Int}

-- | One accounted constant: what it stands for, what its LARGEST valid instance is and why (from the type), the variant that must
-- measure largest, the bytes accounted for one instance, and every variant measured. A row that names no largest variant holds
-- instances that are all the same size within a stated spread.
data Row = Row
  { rowName ∷ String
  , rowLargest ∷ String
  , rowExpect ∷ Maybe String
  , rowAccounted ∷ Int
  , rowVariants ∷ [Variant]
  }

rowMax ∷ Row → Variant
rowMax r = maximumBy (comparing varMeasured) (rowVariants r)

-- ---------------------------------------------------------------------------
-- Values at the largest magnitude, all distinct

-- | A number near the top of the coordinate range (@2^62 - 1@), distinct for each @i@.
big ∷ Int → Integer
big i = 4611686018427387903 - 11 * toInteger i

axisAt ∷ Int → AxisCoord
axisAt i = either (error . show) id (axisFromInteger (big i))

-- | A source component key with the first @p@ of its three optional coordinates populated.
compKey ∷ Int → Int → ComponentKey
compKey p i = fromMaybe (error "component key") (mkComponentKey (tileAt (big i) (big (i + 1)) (big (i + 2))) (take p [(AxisX, axisAt (i + 3)), (AxisY, axisAt (i + 4)), (AxisZ, axisAt (i + 5))]))

runNode ∷ Int → Node
runNode i = RunNode (columnAt (big i) (big (i + 1))) (fromInteger (big (i + 2)))

-- | The void of a narrowed cell, named like a run node.
bornNode ∷ Int → Node
bornNode i = BornNode (Revision (fromInteger (big i))) (tileAt (big i) (big (i + 1)) (big (i + 2)))

cellNode ∷ Int → Node
cellNode i = CellNode (columnAt (big i) (big (i + 1))) (fromInteger (big (i + 2)))

-- | A corner mask from 1 to 15 by the number, so that both a one-bit and a four-bit mask are held.
maskOf ∷ Int → CornerMask
maskOf i = either (error . show) id (mkCornerMask (1 + i `mod` 15))

-- | The palette of the arena the widest records name: one material, as a palette of a source with one material holds it, and the identity
-- of a store made for it.
memPalette ∷ Palette
memPalette = either (error . show) snd (internMaterial memMaterial emptyPalette)

memIdent ∷ StoreIdentity
memIdent = ident0 {siPalette = memPalette, siExactCorners = AcceptExactCorners}

-- | The cells of its records: a function source's, which take exact corner contents.
memCells ∷ RunCells
memCells = storeCells memIdent

-- | The material of the arena's palette, which every decoded cell shares: a decoded run holds the palette's own identifier, never a copy.
memMaterial ∷ MaterialId
memMaterial = either (error . show) id (mkMaterialId "stone")

-- | A decoded exact cell of its own (a corner solid, which no side value is wider than), as a read of the pages builds one, sharing the palette's material.
cellOf ∷ Int → Cell
cellOf i = CornerSolid memMaterial (maskOf i)

-- | A decoded cell of exact contents of its own with all four corners partial, the largest cell a run holds: every lane and every fill a closure
-- of its own, as a read of the pages builds them, sharing the palette's material. ('rem', not 'mod', whose branch for zero would be a constant
-- fill the compiler shares between the cells, which would then measure smaller.)
exactCellOf ∷ Int → Cell
exactCellOf i = either (error . show) id (mkCornerCell [(corner, memMaterial, PartialCorner (1 + (i + n) `rem` 15)) | (n, corner) ← zip [0 ..] [NorthWest, NorthEast, SouthEast, SouthWest]])

-- | One level of an exact cell that names a void, the origin evaluated whole, as a decoded one is.
namingRun ∷ (Int → Cell) → (Int → Node) → Int → RunValue
namingRun cellAt nodeAt i = RunValue (BodyExact (cellAt i)) (Just $! (let n = nodeAt (i + 9) in length (show n) `seq` n))

-- | The widest runs a history can hold: an exact cell over a source component's void, a recipe's, and four partial corners over a void
-- of a function source's, which has no source component.
widestRecipeRun, widestRun ∷ Int → RunValue
widestRecipeRun = namingRun cellOf (SrcNode . compKey 3)
widestRun = namingRun exactCellOf pocketNode

-- | A pocket's void, its region's coordinates of its own.
pocketNode ∷ Int → Node
pocketNode i = PocketNode (PocketId (RegionCoord (region 1) (region 2) (region 3)) (part 32) (part 16) (part 15))
  where
    region n = fromInteger (big (i + n) `div` 64)
    part n = fromIntegral (i `mod` n)

-- | The cell of the widest exact run without a number of its own.
memCell ∷ Cell
memCell = cellOf 3

-- | A floor answer of either tag, at the largest ends: a run of at least one level (@lo < hi@), as the core accepts one.
-- | A floor answer as the provider gives it.
floorRunAnswer ∷ Int → (Int64, Int64, RunValue)
floorRunAnswer i = (fromInteger (big (i + 1)), fromInteger (big i), RunValue (if odd (i `div` 2) then BodyMask (maskOf i) else BodyAir) Nothing)

-- | The record the core keeps beside a floor answer: the run the answer names, under the key of its lower end.
floorRecord ∷ (Int64, Int64, RunValue) → Record
floorRecord (_, hi, run) = runRecord hi run

-- | Every kind of record key, and every kind of record, as a function of a distinct number.
keyKinds ∷ [(String, Int → RecordKey)]
keyKinds =
  [("run key", \i → runKey (big i) (big (i + 1)) (big (i + 2)))]
    <> [("source-node key, " <> show p <> " parameters", \i → KeyLink (SrcNode (compKey p i))) | p ← [0 .. 3]]
    <> [ ("run-node key", \i → KeyLink (runNode i))
       , ("cell-node key", \i → KeyLink (cellNode i))
       , ("born-node key", \i → KeyLink (bornNode i))
       , ("todo key", \i → KeyTodo (fromInteger (big i)))
       ]

recordKinds ∷ [(String, Int → Record)]
recordKinds =
  [ ("run", \i → RecRun (fromInteger (big i)))
  , ("mask run", \i → RecMaskRun (fromInteger (big i)) (maskOf i))
  , ("root", \i → RecRoot (Root (fromInteger (big i)) True))
  ]
    <> [("child, source node, " <> show p <> " parameters", \i → RecChild (SrcNode (compKey p (i + 7)))) | p ← [0 .. 3]]
    <> [ ("child, run node", \i → RecChild (runNode (i + 7)))
       , ("child, cell node", \i → RecChild (cellNode (i + 7)))
       , ("child, born node", \i → RecChild (bornNode (i + 7)))
       , ("exact run", \i → RecRunWith (fromInteger (big i)) (RunValue (BodyExact memCell) Nothing))
       -- a run that names a node covers one level, which is the extent of the key these pairs are made under ('runKey' of the same number)
       , ("exact run naming a source node, 3 parameters", \i → RecRunWith (fromInteger (big (i + 2)) + 1) (RunValue (BodyExact (cellOf i)) (Just (SrcNode (compKey 3 (i + 9))))))
       , ("four partial corners", \i → RecRunWith (fromInteger (big i)) (RunValue (BodyExact (exactCellOf i)) Nothing))
       , ("four partial corners naming a pocket", \i → RecRunWith (fromInteger (big (i + 2)) + 1) (widestRun i))
       , ("four partial corners naming a born void", \i → RecRunWith (fromInteger (big (i + 2)) + 1) (namingRun exactCellOf bornNode i))
       , ("source run naming a born void", \i → RecRunWith (fromInteger (big (i + 2)) + 1) (RunValue BodySource (Just (bornNode (i + 9)))))
       , ("todo", \i → RecTodo (Todo (tileAt (big i) (big (i + 1)) (big (i + 2))) 6))
       ]

-- | The pairings of a key kind and a record kind a plan can hold: those the planner itself accepts (it checks every write by encoding
-- it and decoding it under its key).
validPairs ∷ [(String, Int → RecordKey, Int → Record)]
validPairs =
  [ (kn <> " with " <> rn, kf, rf)
  | (kn, kf) ← keyKinds
  , (rn, rf) ← recordKinds
  , decodeValue memCells (kf 1) (encodeValue memCells (rf 1)) == Just (rf 1)
  ]

-- | Forces every field of a key and a record (the encoders read all of them).
recordWeight ∷ (RecordKey, Maybe Record) → Int
recordWeight (k, v) = BS.length (encodeKey k) + maybe 0 (BS.length . encodeValue memCells) v

-- ---------------------------------------------------------------------------
-- The densest valid pages, from the encoders

spec ∷ Spec
spec = describe "the accounted-bytes constants against what is retained (forced live heap, every variant of the largest valid instance)" $ do
  let total = 10000000
      -- endless supplies of VALID entries of each tree, ascending: the same encoders a store writes with
      runsSupply = [(encodeKey (runKey 0 0 (100 * toInteger i)), encodeValue memCells (runRec (100 * toInteger i + 3))) | i ← [1 ∷ Int ..]]
      linksSrcSupply = [(encodeKey (linkKey (srcNode (toInteger i) 1 1)), encodeValue memCells (rootRec (fromIntegral i) True)) | i ← [1 ∷ Int ..]]
      linksChildSupply = [(encodeKey (linkKey (srcNode (toInteger i) 1 1)), encodeValue memCells (childRec (srcNode 3 (toInteger i) 1))) | i ← [1 ∷ Int ..]]
      todoSupply = [(encodeKey (todoKey (fromIntegral i)), encodeValue memCells (todoRec 1 2 3 1)) | i ← [1 ∷ Int ..]]
      freeSupply = [(be64 (fromIntegral (2 * i)), be64 1) | i ← [1 ∷ Int ..]]
      retireEntrySupply = [encodeRetire (fromIntegral i) (Retire (PageNo 7) 3 1) | i ← [1 ∷ Int ..]]
      retirePageSupply = [(retiredKey (PageNo (fromIntegral i)), be64 5) | i ← [1 ∷ Int ..]]
      -- (tree, kind, supply)
      treeSupplies =
        [ (TreeRuns, "runs", runsSupply)
        , (TreeLinks, "links, source keys, roots", linksSrcSupply)
        , (TreeLinks, "links, source keys, children", linksChildSupply)
        , (TreeTodo, "todo", todoSupply)
        , (TreeFree, "free", freeSupply)
        , (TreeRetire, "retire, entries", retireEntrySupply)
        , (TreeRetire, "retire, retired pages", retirePageSupply)
        , (TreeWork, "a build's pages", [(privatePageKey PageMade (PageNo (fromIntegral i)), privatePageMark) | i ← [1 ∷ Int ..]])
        , (TreeOrder, "order, boundaries", [(encodeBound Content AxisX (fromIntegral i), encodeBoundCount 3) | i ← [1 ∷ Int ..]])
        , (TreePending, "held boundary changes", [(encodeBound Content AxisX (fromIntegral i), encodeBoundChange 3) | i ← [1 ∷ Int ..]])
        ]
      -- the pages a store holds, leaf and internal: the held boundary changes are one leaf
      pageShapes =
        [ (tree, nm, sup, inner)
        | (tree, nm, sup) ← treeSupplies
        , inner ← [False, True]
        , not inner || (tree /= TreePending && (tree /= TreeLinks || nm == "links, source keys, children"))
        ]
      -- a dense page of a shape at any page number. 'denseBodyOf' searches for the body by encoding, and the body does not
      -- depend on the page number, so it is bound before the number: apply the first three arguments once per shape
      densePage tree inner supply =
        let level = if inner then 1 else 0
            body = denseBodyOf tree inner (take 400 supply)
         in \pno → either (error . show) id (encodePage ident0 (Page tree level (PageNo pno) body))
      entriesOf bs = either (error . show) (\pg → case pgBody pg of Leaf es → length es; Inner es → length es; List _ ps → length ps) (decodePage ident0 total (PageNo 1) bs)
      nFacts = maxReadFactBytes `div` recordFactBytes
      -- the separately numbered pages of a shape whose parsed nodes are walked
      hotPages = 16 ∷ Int
  rows ← runIO $ do
    -- WINDOW PAGE: a validated 4,096-byte buffer; what the page says does not change what a window keeps. The walk counts the window's own
    -- 4,096-byte copy of each page ('windowInsert' copies the bytes it is given) with the map entry that holds it; the caller's buffer
    -- is outside what the window retains
    mPage ← lazily "Memory.mPage" $ sequence
      [ do
          let page = densePage tree inner sup
              pages = [(fromIntegral i, page (fromIntegral i)) | i ← ints 200]
          v ← walkedOver ("Memory.mPage: " <> (nm <> (if inner then ", internal" else ", leaf"))) 200 pages (BS.length . snd) (\ps → pure (foldl' (\w (p, bs) → either (error . show) id (windowInsert total (PageNo p) bs w)) (emptyWindow ident0 0) ps)) (\w → evaluate (windowSize w + windowPayloadBytes w))
          pure (Variant (nm <> (if inner then ", internal" else ", leaf")) v Nothing)
      | (tree, nm, sup, inner) ← pageShapes
      ]
    -- PROBE: a map entry, the tag and level, and the first key of the page it classifies: the longest key a valid page holds is the
    -- links tree's 52 bytes, and the bound a page could carry at all is 'maxKeyBytes' (64), measured as well
    mProbe ← lazily "Memory.mProbe" $ sequence
      [ do
          v ← walkedOver ("Memory.mProbe: " <> nm) 400 (ints 400) id (\is → pure (Map.fromList [(PageNo (fromIntegral i), mk i) | i ← is])) (\m → evaluate (Map.size m + sum [case pr of ProbeTree _ l k → l + SBS.length k; ProbeList w → fromIntegral w; ProbeNone → 0 | pr ← Map.elems m]))
          pure (Variant nm v Nothing)
      | (nm, mk) ←
          [ ("key of " <> show len <> " bytes", \i → ProbeTree TreeLinks 3 (toShort (BS.pack [fromIntegral (i + j) | j ← [1 .. len]]))) | len ← [8, 24, 25, 52, maxKeyBytes]
          ]
            <> [("retirement list", \i → ProbeList (fromIntegral i * 4096)), ("nothing a store could read", const ProbeNone)]
      ]
    -- READ FACT, PACKED: the encoded key and value in one map entry. The values a valid fact holds: a record of every kind, the floor
    -- answer (17 bytes, of either tag), an absent answer (empty); and the bound itself: a 64-byte key with a 72-byte value, which no valid record reaches
    mFact ← lazily "Memory.mFact" $ sequence $
      [ do
          v ← walkedOver ("Memory.mFact: " <> nm) 400 (ints 400) id (\is → pure (windowCheckpoint (factsOf (Fingerprint memIdent 1 [] []) [] (ReadSet [(kf i, Just (rf i)) | i ← is] [] [] [] [] [])) (emptyWindow memIdent 1))) (\w → evaluate (windowReadFactCount w))
          -- each variant against ITS OWN charge: its key and value lengths and the fixed entry overhead
          pure (Variant nm v (Just (BS.length (encodeKey (kf 1)) + BS.length (encodeValue memCells (rf 1)) + readFactOverheadBytes)))
      | (nm, kf, rf) ← validPairs
      ]
        <> [ do
               v ← walkedOver ("Memory.mFact: " <> "floor answer (17 bytes, an air or a mask run) or absent") 400 (ints 400) id (\is → pure (windowCheckpoint (factsOf (Fingerprint memIdent 1 [] []) [] (ReadSet [] [((columnAt (big i) (big (i + 1)), fromInteger (big (i + 2))), if odd i then Just (floorRunAnswer i) else Nothing) | i ← is] [] [] [] [])) (emptyWindow memIdent 1))) (\w → evaluate (windowReadFactCount w))
               pure (Variant "floor answer (17 bytes, an air or a mask run) or absent" v (Just (BS.length (encodeKey (runKey 1 1 1)) + 17 + readFactOverheadBytes)))
           , do
               -- the widest floor answer: one level of four partial corners that names a pocket, held in BOTH maps as a plan holds it (the record the
               -- answer was read from and the floor answer, which repeats its value after its lower end), the material the palette's own
               let widest = widestRun
                   column' i = columnAt (big i) (big (i + 1))
                   lowEnd i = fromInteger (big (i + 2)) ∷ Int64
                   record i = RecRunWith (lowEnd i + 1) (widest i)
                   facts is = ReadSet [(KeyRun (column' i) (lowEnd i), Just (record i)) | i ← is] [((column' i, lowEnd i), Just (lowEnd i, lowEnd i + 1, widest i)) | i ← is] [] [] [] []
               v ← walkedOver ("Memory.mFact: " <> "an exact floor answer with the widest origin, through both maps (a 77-byte floor value)") 400 (ints 400) id (\is → pure (windowCheckpoint (factsOf (Fingerprint memIdent 1 [] []) [] (facts is)) (emptyWindow memIdent 1))) (\w → evaluate (windowReadFactCount w))
               let keyBytes' = BS.length (encodeKey (runKey 1 1 1))
                   recordBytes' = BS.length (encodeValue memCells (record 1))
               -- charged beside each other: the record fact and the floor fact (a lower end and the same encoded value)
               pure (Variant "an exact floor answer with the widest origin, through both maps (a 77-byte floor value)" v (Just ((keyBytes' + recordBytes' + readFactOverheadBytes) + (keyBytes' + 8 + recordBytes' + readFactOverheadBytes))))
           , do
               -- the largest answer a window keeps: the link after a link, the widest link value (a function source's child that names a born
               -- parent and a born next, with an ask)
               let link i = KeyLink (SrcNode (compKey 3 i))
                   pocket i = KeyLink (PocketNode (PocketId (RegionCoord 0 0 (fromIntegral i)) 0 0 0))
                   born i = BornNode (Revision (fromIntegral i + 2 ^ (40 ∷ Int))) (tileAt (toInteger i) 2 3)
                   widest i = RecLink (LinkChild (born i)) (Ring (Just (born (i + 7))) askUp)
               v ← walkedOver ("Memory.mFact: " <> "the link after a link, with the widest link (the largest answer)") 400 (ints 400) id (\is → pure (windowCheckpoint (factsOf (Fingerprint memIdent 1 [] []) [] (ReadSet [] [] [] [(Just (link i), Just (pocket i, widest i)) | i ← is] [] [])) (emptyWindow memIdent 1))) (\w → evaluate (windowReadFactCount w))
               pure (Variant "the link after a link, with the widest link (the largest answer)" v (Just recordFactBytes))
           , do
               v ← walkedOver ("Memory.mFact: " <> "the bound: a 64-byte key with a 72-byte value (not reachable by a valid record)") 400 (ints 400) id (\is → pure (Map.fromList [(toShort (BS.append (be64 (fromIntegral i)) (BS.pack [fromIntegral (i + j) | j ← [1 .. maxKeyBytes - 8]])), toShort (BS.pack [fromIntegral (i + j + 3) | j ← [1 .. maxValueBytes]])) | i ← is])) (\m → evaluate (Map.size m))
               pure (Variant "the bound: a 64-byte key with a 72-byte value (not reachable by a valid record)" v (Just (maxKeyBytes + maxValueBytes + readFactOverheadBytes)))
           ]
    -- PROOF FACT: a member of the window's set of proofs; every constructor, the largest carries a version and a page
    mProof ← lazily "Memory.mProof" $ sequence $
      [ do
          v ← walkedOver ("Memory.mProof: " <> nm) 400 (ints 400) id (\is → pure (Set.fromList [mk i | i ← is])) (\st → evaluate (Set.foldl' (\acc f → acc + factWeight f) (0 ∷ Int) st))
          pure (Variant nm v Nothing)
      | (nm, mk) ←
          [ ("unreachable", \i → FactUnreachable (PageNo (fromInteger (big i))))
          , ("retirable", \i → FactRetirable (PageNo (fromInteger (big i))))
          , ("gone (version and page)", \i → FactGone (fromInteger (big i)) (PageNo (fromInteger (big (i + 1)))))
          , ("not indexed", \i → FactNotIndexed (PageNo (fromInteger (big i))))
          , ("a reduced chunk", \i → FactChunk i)
          , ("out of (a page, what would own it and its root)", \i → FactOutOf (PageNo (fromInteger (big i))) ByPath (PageNo (fromInteger (big (i + 1)))))
          ]
      ]
    -- MEMOS AND COMPLETED PROOFS: an edit's memo of a neighbouring chain holds its bounds by value, measured at each length of key a tree holds
    -- (the allocator's 8, the retirement tree's 9, the longest a record tree has), both bounds present, against the figure 'factBytesOf' accounts for
    -- it; and the facts of completed pages, one each, with the units of their proofs dropped (measured BEFORE the facts are read: a lazily filtered
    -- list would hold the units until something forced it)
    mMemo ← lazily "Memory.mMemo" $ sequence $
      [ do
          v ← walkedPer ("Memory.mMemo: " <> ("memo of a chain, bounds of " <> show len <> " bytes")) 400 (\is → Set.fromList [memoOf len i | i ← is]) (Set.foldl' (\acc f → acc + factWeight f) (0 ∷ Int))
          pure (Variant ("memo of a chain, bounds of " <> show len <> " bytes") v (Just (factBytesOf (memoOf len 1))))
      | len ← [8, retireKeyBytes, maxKeyBytes]
      ]
        -- a memo the window carries and an edit uses again is held ONCE by both: the edit keeps the window's value, not the copy the lookup
        -- built to ask for it (measured with the window and the edit alive together, the asking copies dropped)
        <> [ do
               v ← walkedPer ("Memory.mMemo: " <> "memos a window carries and an edit has used, held together (one copy of each)") 400 sharedMemos (\(w, e) → windowFactCount w + length (editFacts e))
               -- against what the PRODUCTION ledger charges for the same structures: the window's set entry and the edit's list cell of each
               pure (Variant "memos a window carries and an edit has used, held together (one copy of each)" v (Just (editHeldMemoBytes (snd (sharedMemos [1])))))
           ]
        -- the bounds are slices of a 4 KiB page buffer when the memo is made: the memo copies them (and forces the copies), so it keeps nothing
        -- of the buffer, measured with the buffers dropped and the bounds NOT read before the measurement
        <> [ do
               v ← walkedPer ("Memory.mMemo: " <> "memo made from slices of page buffers, the buffers dropped (bounds not read)") 400 (Set.fromList . map slicedMemo) (Set.foldl' (\acc f → acc + pageOf f) (0 ∷ Int))
               pure (Variant "memo made from slices of page buffers, the buffers dropped (bounds not read)" v (Just (factBytesOf (memoOf retireKeyBytes 1))))
           ]
        <> [ do
               v ← walkedPer ("Memory.mMemo: " <> "the proofs of completed pages: one fact each, their 16 root units dropped (read before the facts are forced)") 400 (foldl' (\e i → recordProof (FactUnreachable (PageNo (fromInteger (big i)))) (PageNo (fromInteger (big i))) (foldl' (\e' r → recordFact (FactOutOf (PageNo (fromInteger (big i))) ByPath (PageNo (fromInteger (big (i + r))))) e') e [1 .. 16])) (newEdit 0 (emptyWindow memIdent 1))) editFreshBytes
               pure (Variant "the proofs of completed pages: one fact each, their 16 root units dropped (read before the facts are forced)" v (Just (factBytes + 24)))
           ]
    -- LISTS AND SETS OF PAGE NUMBERS: the replaced pages of an edit are a set, the supply and the loose pages are lists
    mCell ← lazily "Memory.mCell" $ sequence
      [ do
          v ← walkedOver ("Memory.mCell: " <> "a list of page numbers (supply, loose pages)") 400 (ints 400) id (\is → pure (map (\i → PageNo (fromInteger (big i))) is)) (\ps → evaluate (foldl' (\acc (PageNo q) → acc + fromIntegral q) (0 ∷ Int) ps))
          pure (Variant "a list of page numbers (supply, loose pages)" v Nothing)
      , do
          v ← walkedOver ("Memory.mCell: " <> "a set of page numbers (the replaced pages of an edit)") 400 (ints 400) id (\is → pure (Set.fromList (map (\i → PageNo (fromInteger (big i))) is))) (\st → evaluate (Set.foldl' (\acc (PageNo q) → acc + fromIntegral q) (0 ∷ Int) st))
          pure (Variant "a set of page numbers (the replaced pages of an edit)" v Nothing)
      ]
    -- ROOT SET: every root present, the largest header, five checksums and the loose list at its cap (every cell a distinct number)
    mRoots ← lazily "Memory.mRoots" $ sequence
      [ do
          v ← walkedOver ("Memory.mRoots: " <> nm) 100 (ints 100) id (\is → pure [rootsOf full loose i | i ← is]) (\rs → evaluate (sum (map rootsWeight rs)))
          pure (Variant nm v Nothing)
      | (nm, full, loose) ←
          [ ("every root present, header at its largest, every checksum, loose list at its cap", True, looseCap)
          , ("no root present, loose list at its cap", False, looseCap)
          , ("every root present, loose list empty", True, 0)
          ]
      ]
    -- READER PIN: the entry of the map of readers (a key and the pins), every pinned root and checksum present
    mPin ← lazily "Memory.mPin" $ sequence
      [ do
          v ← walkedOver ("Memory.mPin: " <> nm) 400 (ints 400) id (\is → pure (Map.fromList [(fromIntegral (big i) ∷ Word64, pinRecord full i) | i ← is])) (\m → evaluate (sum [fromIntegral (pinVersion p) + sum [fromIntegral c | (_, c) ← pinTrust p] | p ← Map.elems m]))
          pure (Variant nm v Nothing)
      | (nm, full) ← [("every record root pinned with its checksum", True), ("no root pinned", False)]
      ]
    -- TYPED WRITE: a plan holds the candidate's list, the map the planner builds to canonicalise it and the canonical list, all at once;
    -- every pairing of key and record it accepts is measured, and the populated source-node key and child is the largest
    mWrite ← lazily "Memory.mWrite" $ sequence
      [ do
          v ← walkedOver ("Memory.mWrite: " <> nm) 400 (ints 400) id (\is → pure (writesOf kf rf is)) (\(ws, m, canon) → evaluate (sum (map recordWeight canon) + Map.size m + length ws))
          pure (Variant nm v Nothing)
      | (nm, kf, rf) ← validPairs
      ]
    -- HOT NODE: a node parsed and held by an edit, the densest valid page of every tree and kind, leaf and internal. A node parsed from
    -- disk is built from a page buffer the plan's window holds for the plan's life, and its keys and values are slices of it; the window's
    -- buffers are charged by 'ramDecodedCopies' (the plan's @windowB@), so counting one in each node would charge it twice. The walk
    -- therefore leaves out the page buffers the nodes share with the window pages (the fixture holds them outside the measured
    -- structure, as the window does) and counts everything else reachable from the nodes: the slices' own headers, the entry lists, the
    -- pairs, the page numbers, and a copy of a buffer should a node make one. The nodes of a shape are independent and equally dense, so
    -- 'hotPages' of them are a sample: what they share is divided by fewer of them, so a smaller sample never understates a node.
    mHot ← lazily "Memory.mHot" $ sequence
      [ do
          let sup' = take 400 sup
              bs0 = densePage tree inner sup' 1
              pages = [(fromIntegral i, densePage tree inner sup' (fromIntegral i)) | i ← ints hotPages]
          v ← walkedBeyond ("Memory.mHot: " <> (nm <> (if inner then ", internal, " else ", leaf, ") <> show (entriesOf bs0) <> " entries")) hotPages pages (BS.length . snd) snd (\bufs → pure [(PageNo pno, either (error . show) id (decodePage ident0 total (PageNo pno) bs >>= parsedNode)) | (pno, bs) ← bufs]) (\ns → evaluate (sum [parsedNodeWeight n | (_, n) ← ns]))
          pure (Variant (nm <> (if inner then ", internal, " else ", leaf, ") <> show (entriesOf bs0) <> " entries") v Nothing)
      | (tree, nm, sup, inner) ← pageShapes
      ]
    -- PAGE STATE: an entry of the active transaction's map; the states are nullary, so every one costs the same
    mState ← lazily "Memory.mState" $ sequence
      [ do
          v ← walkedOver ("Memory.mState: " <> nm) 400 (ints 400) id (\is → pure (Map.fromList [(PageNo (fromInteger (big i)), st) | i ← is])) (\m → evaluate (Map.size m))
          pure (Variant nm v Nothing)
      | (nm, st) ← [("staged", PsStaged), ("in flight", PsInFlight), ("written", PsWritten), ("failed", PsFailed)]
      ]
    -- OVERLAY PAGE: a new page held packed, its payload plus what holds it (the two map entries, the packed record, the byte string);
    -- a leaf packs to its page payload, an internal page packs each entry one byte larger, so the shortest separator gives the most
    mOverlay ← lazily "Memory.mOverlay" $ sequence
      [ do
          let node = parsedNodeOf tree inner (take 400 sup)
              acc = packedBytes node
          v ← walkedOver ("Memory.mOverlay: " <> (nm <> (if inner then ", internal, " else ", leaf, ") <> show (acc - overlayOverheadBytes) <> " packed payload bytes")) 400 (ints 400) id (\is → pure (OverlayPair (IntMap.fromList [(i, packParsedNode i node) | i ← is]) (IntMap.fromList [(i, acc + i `mod` 3) | i ← is]))) (\(OverlayPair a b) → evaluate (sum (map storedPayload (IntMap.elems a)) + sum (IntMap.elems b)))
          pure (Variant (nm <> (if inner then ", internal, " else ", leaf, ") <> show (acc - overlayOverheadBytes) <> " packed payload bytes") v (Just acc))
      | (tree, nm, sup) ← [t | t@(tr, _, _) ← treeSupplies, tr `elem` [TreeFree, TreeRetire, TreeRuns]]
      , inner ← [False, True]
      ]
    -- WRITTEN PAGE: the plan's list of encoded pages, each a page number and a pinned 4,096-byte buffer; every kind of page it writes.
    -- The walk counts each buffer whole, as the list keeps it
    mWritten ← lazily "Memory.mWritten" $ sequence
      [ do
          v ← walkedOver ("Memory.mWritten: " <> nm) 400 (ints 400) id (\is → pure [(PageNo (fromIntegral i), mk i) | i ← is]) (\ps → evaluate (sum [fromIntegral q + BS.length b | (PageNo q, b) ← ps]))
          pure (Variant nm v Nothing)
      | (nm, mk) ←
          [ ("tree page, leaf (runs, densest)", let page = densePage TreeRuns False runsSupply in page . fromIntegral)
          , ("tree page, internal (free, densest)", let page = densePage TreeFree True freeSupply in page . fromIntegral)
          , ("retirement list page at its cap", \i → either (error . show) id (encodePage ident0 (Page TreeRetire 0 (PageNo (fromIntegral i)) (List (fromIntegral i) [PageNo (fromIntegral (i * 600 + j)) | j ← [1 .. maxListPages]]))))
          ]
      ]
    -- FACTS VALUE: what the caller holds between a Checkpoint and windowCheckpoint. The read facts are packed AT CREATION, so nothing typed
    -- is in it; the proof facts are a LIST there (not the window's Set); the fingerprint holds the roots and the pinned versions
    mFacts ← lazily "Memory.mFacts" $ sequence
      [ do
          v ← walkedOver ("Memory.mFacts: " <> "N packed read facts, the largest kind (the link after a link, with the widest link)") 400 (ints 400) id (\is → pure (factsOf (Fingerprint memIdent 1 [] []) [] (ReadSet [] [] [] (map widestFact is) [] []))) (\fx → evaluate (factsRetainedBytes fx))
          pure (Variant "N packed read facts, the largest kind (the link after a link, with the widest link)" v (Just recordFactBytes))
      , do
          v ← walkedOver ("Memory.mFacts: " <> "N proof facts, a list (the largest constructor)") 400 (ints 400) id (\is → pure (factsOf (Fingerprint memIdent 1 [] []) [FactOutOf (PageNo (fromInteger (big i))) ByPath (PageNo (fromInteger (big (i + 1)))) | i ← is] (ReadSet [] [] [] [] [] []))) (\fx → evaluate (factsRetainedBytes fx))
          pure (Variant "N proof facts, a list (the largest constructor)" v (Just factBytes))
      , do
          v ← walkedOver ("Memory.mFacts: " <> "the fingerprint of a live build with every reader on a version of its own") 200 (ints 200) id (\is → pure (map worstFingerprint is)) (\fs → evaluate (sum [fromIntegral ver + sum [fromIntegral n + fromIntegral c | (PageNo n, c) ← rs] + sum [fromIntegral v' + sum [fromIntegral n + fromIntegral c | (PageNo n, c) ← ps] | (v', ps) ← pins] | Fingerprint _ ver rs pins ← fs]))
          pure (Variant "the fingerprint of a live build with every reader on a version of its own" v (Just fingerprintBytes))
      ]
    -- TYPED READ IN FLIGHT: what #661 holds while a read phase runs: the record read (as Haskell values), the map it keeps it in and the
    -- ascending list it is handed over as, all alive together
    mTypedRead ← lazily "Memory.mTypedRead" $ sequence $
      [ do
          v ← walkedOver ("Memory.mTypedRead: " <> nm) 400 (ints 400) id (\is → pure (typedReadsOf kf rf is)) (\(m, l) → evaluate (sum (map recordWeight l) + Map.size m))
          pure (Variant nm v Nothing)
      | (nm, kf, rf) ← validPairs
      ]
        <> [ do
               v ← walkedOver ("Memory.mTypedRead: " <> ("floor query that found " <> nm <> " (the floor map's answer and the run's record, each with its list)")) 400 (ints 400) id (\is → pure (floorReadsOf payload is)) (evaluate . floorReadWeight)
               pure (Variant ("floor query that found " <> nm <> " (the floor map's answer and the run's record, each with its list)") v Nothing)
           | (nm, payload) ← [("an air run", const (RunValue BodyAir Nothing)), ("a mask run", \i → RunValue (BodyMask (maskOf i)) Nothing)]
           ]
        <> [ do
               -- the widest floor answer a store that refuses exact corner contents holds: one level of an exact cell that names a source node, in the
               -- floor map and as its record, each with its
               -- list, every entry with a cell of its own and the palette's material shared
               v ← walkedOver ("Memory.mTypedRead: " <> "floor query that found an exact cell naming a source node (both maps, each with its list)") 400 (ints 400) id (\is → pure (floorReadsOfRun widestRecipeRun is)) (evaluate . floorReadWeightExact)
               pure (Variant "floor query that found an exact cell naming a source node (both maps, each with its list)" v Nothing)
           , do
               -- and the widest of a function source's store: four partial corners that name a pocket
               v ← walkedOver "Memory.mTypedRead: floor query, four partial corners naming a pocket" 400 (ints 400) id (\is → pure (floorReadsOfRun widestRun is)) (evaluate . floorReadWeightExact)
               pure (Variant "floor query that found four partial corners naming a pocket (both maps, each with its list)" v Nothing)
           , do
               v ← walkedOver "Memory.mTypedRead: floor query, four partial corners naming a born void" 400 (ints 400) id (\is → pure (floorReadsOfRun (namingRun exactCellOf bornNode) is)) (evaluate . floorReadWeightExact)
               pure (Variant "floor query that found four partial corners naming a born void (both maps, each with its list)" v Nothing)
           ]
        <> [ do
               v ← walkedOver ("Memory.mTypedRead: " <> "floor query with no run below the level (the absent answer, measured apart)") 400 (ints 400) id (\is → pure (let m = Map.fromList [((columnAt (big i) (big (i + 1)), fromInteger (big (i + 2)) ∷ Int64), Nothing ∷ Maybe (Int64, Int64, RunValue)) | i ← is] in (m, Map.toAscList m))) (\(m, l) → evaluate (Map.size m + length l + floorLevels l))
               pure (Variant "floor query with no run below the level (the absent answer, measured apart)" v Nothing)
           ]
    -- DISCOVERY HEADER: the always-resident control record (an authority and three counters), every field at its largest
    mHeader ← lazily "Memory.mHeader" (walkedOver "Memory.mHeader: header" 400 (ints 400) id (\is → pure [headerOf i | i ← is]) (\hs → evaluate (sum [fromIntegral (hHead h) + fromIntegral (hTail h) + hBytes h | h ← hs])))
    pure
      [ Row "window page (buffer + map entry)" "a 4,096-byte validated buffer whatever the page says: every tree, leaf and internal, measured; they differ by no more than their map entry" Nothing windowPageBytes mPage
      , Row "probe (map entry + key)" "the longest key a valid page holds is 52 bytes (the links tree); the bound a page could carry is 64 (maxKeyBytes), measured too" (Just "key of 64 bytes") probeBytes mProbe
      , Row "read fact, packed (key + value + entry)" "the longest valid key (52) with the longest valid value (68, a function source's child that names a born parent and a born next); encoded, so the optional coordinates of the typed form do not matter; the bound (64 + 72) is measured too" Nothing recordFactBytes mFact
      , Row "proof fact in a Set" "the constructor with the most fields: a page, what would own it and its root" (Just "out of (a page, what would own it and its root)") factBytes mProof
      , Row "memo of a neighbouring chain, and the facts of completed proofs" "a memo holds the bounds of a chain by value: the longest key a record tree holds (64 bytes) at both ends; the facts of a completed page's proof are one each" (Just "memo of a chain, bounds of 64 bytes") (factBytesOf (memoOf maxKeyBytes 1)) mMemo
      , Row "page-number list cell (supply, loose pages)" "a cons cell and a boxed number" Nothing pageListCellBytes (take 1 mCell)
      , Row "page-number set element (the replaced pages of an edit)" "a map node, the boxed number and the pointers" Nothing pageSetElemBytes (drop 1 mCell)
      , Row "root set at the loose cap" "every Maybe root present, the header at its largest, five checksums, the loose list at its cap of 1,024 distinct pages" (Just "every root present, header at its largest, every checksum, loose list at its cap") rootRecordBytes mRoots
      , Row "reader pin (map entry + pins)" "every record root pinned with its checksum, and the pinned version's header" (Just "every record root pinned with its checksum") readerRecordBytes mPin
      , Row "typed write (key + record, the candidate's list, the planner's map and its canonical list)" "a source-node key and a source-node child, each with all three optional coordinates populated: the key and the value are the two largest constructors of their types" (Just "source-node key, 3 parameters with child, source node, 3 parameters") writeRetainedBytes mWrite
      , Row "parsed node in the hot set (with its list cell, tuple and page number)" "the densest valid page of any tree: 270 boundary changes fill a leaf of the pending tree; the table prints every tree and kind; the window page buffers the nodes slice are left out, for 'ramDecodedCopies' charges them" Nothing hotNodeBytes mHot
      , Row "page-state map entry of the active transaction" "every state is nullary: one cost" Nothing pageStateEntryBytes mState
      , Row "overlay page (packed payload + what holds it)" "a leaf packs to its page payload; an internal page packs each entry one byte larger, so the shortest separator gives the most entries" Nothing overlayPageWorstBytes mOverlay
      , Row "written page (the plan's list entry: cons, tuple, page number, pinned buffer)" "a 4,096-byte pinned buffer whatever the page says; tree leaf, internal and list page measured" Nothing writtenPageBytes mWritten
      , Row "a Facts value (the caller's continuation: fingerprint, proof facts as a list, packed read facts)" "N packed reads at the largest kind, N proof facts of the largest constructor, the worst fingerprint (16 pinned versions of 3 roots)" Nothing recordFactBytes mFacts
      , Row "typed read in flight (record + map entry + list cell, #661's read set during a read phase)" "a floor answer that found one level of an exact cell naming a source node with all three optional coordinates populated, in the floor map and as its record, each in its list (a cell of its own for every entry, the palette's material shared)" (Just "floor query that found an exact cell naming a source node (both maps, each with its list)") typedReadBytes mTypedRead
      , Row "discovery header record" "an authority and three counters, all at their largest" Nothing headerBytes [Variant "header" mHeader Nothing]
      ]
  it "TABLE: every accounted constant, its largest valid instance and why, every variant measured against the accounted figure" $ do
    forM_ rows $ \r → do
      printLine ("MEMORY " <> rowName r <> " [accounted " <> show (rowAccounted r) <> " B]: largest valid instance: " <> rowLargest r)
      forM_ (rowVariants r) $ \v → printLine ("MEMORY   variant " <> varName v <> ": " <> show (round (varMeasured v) ∷ Int) <> " B")
      let m = varMeasured (rowMax r)
          acc = fromIntegral (fromMaybe (rowAccounted r) (varBudget (rowMax r))) ∷ Double
      printLine ("MEMORY   -> largest measured: " <> varName (rowMax r) <> " at " <> show (round m ∷ Int) <> " B of " <> show (round acc ∷ Int) <> " accounted (margin " <> show (round (acc - m) ∷ Int) <> " B, " <> show (round (100 * (acc - m) / m) ∷ Int) <> " %)")
    -- the constants that are LEDGER terms, not retained structures: no object of the store stands behind them
    printLine "MEMORY ledger terms (no store heap structure): ramPagePins (16 per window page), ramContinuation (1,024 + 8 per window page), the 4,096-byte scratch, descriptorRecordBytes (queued I/O descriptors of the admission)"
  forM_ rows $ \r → do
    it ("every variant retains no more than it is charged: " <> rowName r) $
      forM_ (rowVariants r) $ \v → (varName v, varMeasured v, varMeasured v <= fromIntegral (fromMaybe (rowAccounted r) (varBudget v))) `shouldBe` (varName v, varMeasured v, True)
    case rowExpect r of
      Nothing → pure ()
      Just nm → it ("the variant named the largest is the largest measured: " <> rowName r) $ do
        let named = [varMeasured v | v ← rowVariants r, varName v == nm]
        -- within two bytes of the maximum: measurement noise is a few bytes
        case named of
          [] → expectationFailure ("no variant named " <> nm)
          (m : _) → all (\o → m >= o - 2) (map varMeasured (rowVariants r)) `shouldBe` True
  it "a window page and a written page each retain the 4,096-byte buffer they keep: every variant walks to at least a page" $
    forM_ [(varName v, varMeasured v >= fromIntegral pageSize) | r ← rows, any (`isPrefixOf` rowName r) ["window page", "written page"], v ← rowVariants r] $ \(nm, kept) →
      (nm, kept) `shouldBe` (nm, True)
  it "the populated variants of a typed write are really populated: three optional coordinates in the key and in the child" $ do
    let key = compKey 3 1
        node = SrcNode key
    length (keyParameters key) `shouldBe` 3
    node `shouldBe` SrcNode (compKey 3 1)
    (length (keyParameters (compKey 0 1)), length (keyParameters (compKey 2 1))) `shouldBe` (0, 2)
    -- and a value near the top of the range is a value, not a small shared Int: the coordinates differ in every variant
    (big 1 > 4000000000000000000, big 1 /= big 2) `shouldBe` (True, True)
  it "the shortest key any tree holds is minKeyBytes (the densest internal page, and so the largest overlay page, follows from it)" $ do
    let lengths = [BS.length (encodeKey (todoKey 5)), BS.length (fst (encodeFree 5 1)), BS.length (versionKey 5), BS.length (retiredKey (PageNo 5)), BS.length (encodeKey (runKey 1 1 1)), BS.length (encodeKey (linkKey (srcNode 1 1 1)))]
          <> [BS.length (fst (areaEntries (tileAt 1 1 1) (3, 3, 3))), BS.length (encodeBound Content AxisX 1), BS.length (encodeWorkKey WorkProgress), BS.length (privatePageKey PageMade (PageNo 1))]
    minimum lengths `shouldBe` minKeyBytes
    maxPackedPayloadBytes `shouldBe` pagePayloadBytes + pagePayloadBytes `div` (1 + minKeyBytes + innerEntryTail)
  it "the worst overlay of a plan dominates the largest packed page, for every plan that writes up to a transaction's pages" $ do
    overlayPageWorstBytes `shouldBe` overlayNodeBytes maxPackedPayloadBytes
    overlayWorstFor maxTxnPages `shouldBe` maxTxnPages * overlayNodeBytes maxPackedPayloadBytes
    (overlayBudgetRecord >= overlayWorstFor maxTxnPages, overlayBudgetBookkeeping >= overlayWorstFor bookkeepingReserve) `shouldBe` (True, True)
    -- and it is checked against what the measured variants really pack to, not against its own definition
    let packed = [b | r ← rows, take 12 (rowName r) == "overlay page", v ← rowVariants r, Just b ← [varBudget v]]
    (length packed > 0, all (<= overlayPageWorstBytes) packed) `shouldBe` (True, True)
  it "a plan's I/O charge is the MEASURED written page for every page it writes (not the 4,096 bytes of the buffer)" $ do
    case [r | r ← rows, take 12 (rowName r) == "written page"] of
      [r] → do
        let m = ceiling (varMeasured (rowMax r)) ∷ Int
        (ramIoBuffers (worstChargeWith maxTxnPages 0 0) >= maxTxnPages * m, ramIoBuffers (worstChargeWith maxTxnPages 0 0) `div` maxTxnPages) `shouldBe` (True, writtenPageBytes)
        -- and the budget a plan's pages are charged from is the same one the admission's accounts are sized from
        ramIoBuffers worstTransactionCharge `shouldBe` maxTxnPages * writtenPageBytes
      other → expectationFailure ("expected one written-page row, found " <> show (length other))
  it "the read phase in flight fits: the typed reads at the cap, a full window, the packed facts at their ceiling and the fixed records are within a plan's RAM, at the MEASURED typed read" $ do
    case [r | r ← rows, take 13 (rowName r) == "typed read in"] of
      [r] → do
        let m = ceiling (varMeasured (rowMax r)) ∷ Int
            -- restated here from the raw figures, independent of the derivation: the typed reads, a full window and its probes, the packed
            -- facts at their ceiling, the proof facts and the memos of a replayed read phase, the writes staging holds (192 at writeRetainedBytes) and
            -- the fixed records
            peak n = n * m + maxWindowBytes + worstOwnershipBytes + maxReadFactBytes + maxProofFacts * factBytes + maxMemoBytes + 3 * maxBatchUpdates * writeRetainedBytes + readPhaseFixedBytes
        -- a removal or a narrowing reads at most maxEditReads, a unit of discovery worstEdgeReads, a batch the cap; each fits
        forM_ [worstEdgeReads, maxEditReads, maxTypedReads] $ \n → (n, peak n <= txnRamLimit) `shouldBe` (n, True)
        -- and the cap is above what a removal or one inspection can read, so it is never what refuses them
        (maxTypedReads >= maxEditReads, maxTypedReads >= worstEdgeReads) `shouldBe` (True, True)
        -- the cap is the largest the ACCOUNTED typed read allows: one more read at the accounted figure would not fit
        let fixed = maxWindowBytes + worstOwnershipBytes + maxReadFactBytes + maxProofFacts * factBytes + maxMemoBytes + 3 * maxBatchUpdates * writeRetainedBytes + readPhaseFixedBytes
        (maxTypedReads * typedReadBytes + fixed <= txnRamLimit, (maxTypedReads + 1) * typedReadBytes + fixed > txnRamLimit) `shouldBe` (True, True)
      other → expectationFailure ("expected one typed-read row, found " <> show (length other))
  it "a Facts value of N read facts and N proof facts retains no more than factsRetainedBytes says (measured on one value, accounted on another)" $ do
    let mkFacts salt = factsOf (worstFingerprint salt) [FactGone (fromInteger (big (i + salt))) (PageNo (fromInteger (big (i + salt + 1)))) | i ← [1 .. maxProofFacts]] (ReadSet [] [] [] [widestFact (i + salt) | i ← ints nFacts] [] [])
    -- the whole value, counted closure by closure: everything reachable from it, nothing taken off
    -- the fingerprint's lists are lazy: its roots, versions and checksums are forced (as the fingerprint row forces them), so the walk
    -- counts what they are and not the thunks that make them
    measured ← walkedWhole "a Facts value of N read facts and N proof facts" (pure (mkFacts 1)) (\fx@(Facts (Fingerprint _ ver rs pins) proofs _) → evaluate (factsRetainedBytes fx + fromIntegral ver + sum [fromIntegral n + fromIntegral c | (PageNo n, c) ← rs] + sum [fromIntegral v' + sum [fromIntegral n + fromIntegral c | (PageNo n, c) ← ps] | (v', ps) ← pins] + sum (map factWeight proofs)))
    let accounted = factsRetainedBytes (mkFacts 100000)
    printLine ("MEMORY a Facts value of " <> show nFacts <> " read facts and " <> show maxProofFacts <> " proof facts: retains " <> show measured <> " B, accounted " <> show accounted <> " B")
    (measured <= accounted, accounted <= maxReadFactBytes + maxProofFacts * factBytes + fingerprintBytes) `shouldBe` (True, True)
  it "a range read holds none of the entries it has passed: between two thousand of them the live heap grows by less than a parsed node" $ do
    let tree = foldM (\root (k, v) → insertKey TreeRuns root k v) Nothing [(encodeKey (runKey 0 0 (100 * toInteger i)), encodeValue memCells (runRec (100 * toInteger i + 3))) | i ← [1 .. 3000 ∷ Int]]
    case runM (tree >>= \root → foldKeys TreeRuns root False BS.empty Nothing maxBound passing (Passed 0 0 0)) (newEdit maxBound (emptyWindow ident0 0)) of
      Right (Passed n early late, _) → do
        n `shouldBe` 3000
        printLine ("MEMORY a range read between its 900th and its 2,900th entry: " <> show (toInteger late - toInteger early) <> " B")
        toInteger late - toInteger early `shouldSatisfy` (< toInteger hotNodeBytes)
      Left why → expectationFailure (show why)
  it "the read facts at their ceiling retain no more than the ceiling: N of them, near maxReadFactBytes, in total" $ do
    -- the checkpointed window, counted closure by closure as a whole (its fixed part included)
    mTotal ← lazily "Memory.mTotal" (walkedWhole "the read facts at their ceiling" (pure (windowCheckpoint (factsOf (Fingerprint memIdent 1 [] []) [] (ReadSet [] [] [] (map widestFact (ints nFacts)) [] [])) (emptyWindow memIdent 1))) (\w → evaluate (windowReadFactCount w)))
    printLine ("MEMORY read facts at the ceiling: " <> show nFacts <> " facts retain " <> show mTotal <> " B of " <> show maxReadFactBytes)
    (mTotal <= maxReadFactBytes) `shouldBe` True
    unless (nFacts > 0) (expectationFailure "no facts")
  where
    ints n = [1 .. n] ∷ [Int]
    -- the largest read fact of any kind, charged 'recordFactBytes': the link after a link, the answer a function source's child that
    -- names a born parent and a born next (68 bytes), distinct for each number
    widestFact i =
      let bornAt j = BornNode (Revision (fromIntegral j + 2 ^ (40 ∷ Int))) (tileAt (toInteger j) 2 3)
       in (Just (KeyLink (SrcNode (compKey 3 i))), Just (KeyLink (PocketNode (PocketId (RegionCoord 0 0 (fromIntegral i)) 0 0 0)), RecLink (LinkChild (bornAt i)) (Ring (Just (bornAt (i + 7))) askUp)))
    -- a live build, with every reader on a version of its own
    worstFingerprint salt = fingerprintOf ident0 (rootsOf True salt 0) [pinRecord True (salt + 100 * q) | q ← [1 .. maxReaders]]
    -- what the floor lookups of the core retain when they SUCCEED, one for each number with the given payload: the answer in its floor
    -- map (under the column and a level in the run) and the run it names in its record map (under its own key, the column and the lower
    -- end), and both maps again as the ascending lists the read set is handed over as, all alive together
    floorReadsOf payload is =
      let runs = [(columnAt (big i) (big (i + 2)), (lo, hi, payload i)) | i ← is, let (lo, hi, _) = floorRunAnswer i]
          floors = Map.fromList [((col, hi - 1), Just run) | (col, run@(_, hi, _)) ← runs]
          cache = Map.fromList [(KeyRun col lo, Just (floorRecord run)) | (col, run@(lo, _, _)) ← runs]
       in (floors, cache, Map.toAscList floors, Map.toAscList cache)
    -- the level each floor query was asked at (the second part of its key), which a lookup evaluates and a comparison of columns alone does not
    floorLevels floorList = sum [fromIntegral lvl | ((_, lvl), _) ← floorList]
    floorReadsOfRun widest is =
      let lowEnd i = fromInteger (big (i + 2)) ∷ Int64
          runs = [(columnAt (big i) (big (i + 2)), (lowEnd i, lowEnd i + 1, widest i), i) | i ← is]
          floors = Map.fromList [((col, hi - 1), Just run) | (col, run@(_, hi, _), _) ← runs]
          cache = Map.fromList [(KeyRun col lo, Just (RecRunWith hi value)) | (col, (lo, hi, value), _) ← runs]
       in (floors, cache, Map.toAscList floors, Map.toAscList cache)
    floorReadWeightExact (floors, cache, floorList, cacheList) =
      Map.size floors + Map.size cache + length floorList + length cacheList + floorLevels floorList
        + sum [fromIntegral lo + fromIntegral hi + BS.length (encodeValue memCells (RecRunWith hi value)) | (_, Just (lo, hi, value)) ← floorList]
        + sum (map recordWeight cacheList)
    -- forces every field the lookup holds: the ends, the mask (a lazy field would measure as a thunk), the run record's bytes
    floorReadWeight (floors, cache, floorList, cacheList) =
      Map.size floors + Map.size cache + length floorList + length cacheList + floorLevels floorList
        + sum [fromIntegral lo + fromIntegral hi + BS.length (encodeValue memCells (runRecord hi p)) | (_, Just (lo, hi, p)) ← floorList]
        + sum (map recordWeight cacheList)
    typedReadsOf kf rf is =
      let m = Map.fromList [(kf i, Just (rf i)) | i ← is]
       in (m, Map.toAscList m)
    writesOf kf rf is =
      let ws = [(kf i, Just (rf i)) | i ← is]
          m = Map.fromList ws
          canon = Map.toAscList m
       in (ws, m, canon)
    factWeight f = case f of
      FactUnreachable (PageNo p) → fromIntegral p
      FactRetirable (PageNo p) → fromIntegral p
      FactReleasable (PageNo p) → fromIntegral p
      FactGone v (PageNo p) → fromIntegral (v + p)
      FactOutOf (PageNo a) owner (PageNo b) → (if owner == ByPath then 0 else 1) + fromIntegral (a + b)
      FactNotIndexed (PageNo p) → fromIntegral p
      FactChunk n → n
      FactEdge _ side (PageNo p) crc lo hi lvl → fromEnum side + fromIntegral p + fromIntegral crc + maybe 0 SBS.length lo + maybe 0 SBS.length hi + lvl
    -- a window that carries the memos of the given numbers, and an edit over it that has used each again through a fresh copy of the lookup
    sharedMemos is =
      let w = windowCheckpoint (Facts (Fingerprint memIdent 1 [] []) [memoOf retireKeyBytes i | i ← is] noReadFacts) (emptyWindow memIdent 1)
       in (w, foldl' (\e i → useMemo (memoOf retireKeyBytes i) e) (newEdit 0 w) is)
    page4k i = BS.pack [fromIntegral (i + j) | j ← [1 .. pageSize]]
    -- a memo made as a lookup makes it: from two slices of a page that is already loaded (the page is allocated and both slices
    -- evaluated before the memo is made, so a memo that kept either slice would keep the page)
    slicedMemo i =
      let !page = page4k i
          !lo = BS.take retireKeyBytes (BS.drop 100 page)
          !hi = BS.take retireKeyBytes (BS.drop 2000 page)
       in edgeFact TreeRetire True (PageNo (fromInteger (big i))) (fromIntegral i) (Just lo) (Just hi) (Just 1)
    pageOf f = case f of
      FactEdge _ _ (PageNo p) _ _ _ _ → fromIntegral p
      _ → 0
    memoOf len i =
      FactEdge TreeRuns (even i) (PageNo (fromInteger (big i))) (fromIntegral i) (Just (toShort (BS.pack [fromIntegral (i + j) | j ← [1 .. len]]))) (Just (toShort (BS.pack [fromIntegral (i + j + 7) | j ← [1 .. len]]))) (i `mod` 8)
    -- the build asks for three cells of function ground, the widest request there is
    rootsOf full loose i =
      let pg k = if full then Just (PageNo (fromInteger (big (i + k)))) else Nothing
       in Roots
            { rVersion = fromInteger (big i)
            , rRuns = pg 1
            , rLinks = pg 2
            , rTodo = pg 3
            , rFree = pg 4
            , rRetire = pg 5
            , rOrder = pg 15
            , rPending = pg 16
            , rHeld = fromInteger (big i)
            , rFinished = fromInteger (big (i + 6))
            , rWork = pg 17
            , rPrivate = if full then Building (SBS.pack [fromIntegral (i + k) | k ← [1 .. 121]]) (pinRecord True i) (Just (Writing i (takenOne i))) else NoBuild
            , rHeader = headerOf i
            , rHw = fromInteger (big (i + 6))
            , rFreePages = fromInteger (big (i + 7))
            , rLivePages = fromInteger (big (i + 8))
            , rRetiredPages = fromInteger (big (i + 9))
            , rLoose = [PageNo (fromInteger (big (i * 2000 + j))) | j ← [1 .. loose]]
            , rRootCrcs = rootCrcs (if full then [(t, fromInteger (big (i + k))) | (k, t) ← zip [10 ..] allTrees] else [])
            }
    -- a cursor past the one write of a finished preparation
    takenOne ∷ Int → ClosureTaken
    takenOne i =
      let hdr = headerOf i
          finished = ClosureProgress (hAuthority hdr) [] Complete 0 0 0 1 0 0 0 0 0
          output = (WorkOutput (KeyLink (SrcNode (compKey 3 i))), WorkWrites Nothing)
          private = WorkProvider (const (WorkFound (WorkState finished))) (const (WorkFound output))
       in case closureOpen hdr private >>= closureOutput hdr private . snd of
            Right (Just (_, taken)) → taken
            other → error (show other)
    privateWeight = \case
      Building request p taken → SBS.length request + length [() | t ← allTrees, Just _ ← [pinRootOf t p]] + hBytes (pinHeader p) + maybe 0 (\case Opening → 0; Clearing n t → n + takenWrites t; Writing n t → n + takenWrites t + maybe 0 (BS.length . encodeKey) (takenAfter t)) taken
      _ → 0
    rootsWeight r = privateWeight (rPrivate r) + fromIntegral (rVersion r) + sum [fromIntegral q | PageNo q ← rLoose r] + sum [fromIntegral c | (_, c) ← crcList (rRootCrcs r)] + sum [1 + fromIntegral q | Just (PageNo q) ← map (rootOf r) allTrees] + hBytes (rHeader r) + fromIntegral (hHead (rHeader r))
    headerOf i = Header (Authority (ArenaId (fromInteger (big i))) (Revision (fromInteger (big (i + 1)))) (Revision (fromInteger (big (i + 2)))) (Revision (fromInteger (big (i + 3))))) (fromInteger (big (i + 4))) (fromInteger (big (i + 5))) (fromInteger (big (i + 6))) False False (fromInteger (big (i + 7)))
    pinRecord full i =
      Pins
        { pinVersion = fromInteger (big i)
        , pinRunsRef = pinned full i 1
        , pinLinksRef = pinned full i 2
        , pinTodoRef = pinned full i 3
        , pinOrderRef = pinned full i 4
        , pinPendingRef = pinned full i 5
        , pinHw = fromInteger (big (i + 8))
        , pinHeader = Header (Authority (ArenaId (fromInteger (big i))) (Revision (fromInteger (big (i + 1)))) (Revision (fromInteger (big (i + 2)))) (Revision (fromInteger (big (i + 3))))) (fromInteger (big (i + 4))) (fromInteger (big (i + 5))) (fromInteger (big (i + 6))) True True (fromInteger (big (i + 7)))
        , pinFinished = fromInteger (big (i + 9))
        }
    pinned full i k = if full then RootRef (PageNo (fromInteger (big (i + k)))) (fromInteger (big (i + k + 5))) else NoRoot
    parsedNodeOf tree inner sup = either (error . show) id (parsedNode (Page tree (if inner then 1 else 0) (PageNo 1) (denseBodyOf tree inner sup)))

data OverlayPair = OverlayPair !(IntMap.IntMap Stored) !(IntMap.IntMap Int)

-- | The densest valid body of a page of a tree from an endless supply of its valid entries (or separators, for an internal page):
-- the most entries that encode.
denseBodyOf ∷ TreeId → Bool → [(BS.ByteString, BS.ByteString)] → Body
denseBodyOf tree inner sup = case [b | n ← [length sup, length sup - 1 .. 1], let b = bodyOf n, Right _ ← [encodePage ident0 (Page tree (if inner then 1 else 0) (PageNo 1) b)]] of
  (b : _) → b
  [] → error "no dense body encodes"
  where
    bodyOf n
      | inner = Inner [(k, Child (PageNo (3000000 + fromIntegral j)) (fromIntegral j)) | (j, (k, _)) ← zip [1 ∷ Int ..] (take n sup)]
      | otherwise = Leaf (take n sup)
