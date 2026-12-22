-- | The private page codec against independently written bytes.
--
-- The expected bytes are built here from the documented layout with this suite's own
-- helpers and its own bitwise CRC32C ("Test.TerrainRuntime.Store.Reference"); the
-- production encoder is compared to them, and the production decoder is fed pages
-- the production encoder never made: every field wrong in turn, each page re-sealed
-- with a valid checksum so that only the structure can refuse it. The CRC32C is
-- checked against the iSCSI (RFC 3720 appendix B.4) vectors, and shown to be a
-- different function from the PNG CRC-32 the repository's other helpers compute.
module Test.TerrainRuntime.Store.Codec (spec) where

import Control.Monad (foldM, forM_)
import Data.Bits (xor)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.List (sort)
import qualified Data.Map.Strict as Map
import Control.Exception (evaluate)
import Data.Int (Int64)
import System.Timeout (timeout)
import Data.Word (Word64, Word8)
import Data.Bits (shiftR)
import Hetoimasia.Terrain.Cell (Cell (..), CornerFill (..), mkCornerCell, mkMaterialId, MaterialId)
import Hetoimasia.Terrain.Discovery (Area (..), Authority (..), Boundary (..), Header (..), Node (..), ReadSet (..), Record (..), RecordKey (..), Root (..), RunBody (..), RunValue (..), runRecord)
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import Hetoimasia.Terrain.Connectivity (Axis (..), mkComponentKey)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Pockets (PocketId (..))
import Hetoimasia.Terrain.Palette (Palette, emptyPalette, internMaterial, packCell, packedBits)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Crc32c (crc32c)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Page
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import qualified Hetoimasia.Terrain.Discovery as D
import qualified Hetoimasia.Terrain.Discovery.Stored as Stored
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Field (..), fieldRange)
import Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (decodeWork, encodeWork, storableWork)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey, decodeMarkKey, decodeMarkValue, decodeValue, encodeBound, encodeKey, encodeValue, levelMaxExclusive, markKey, markValue, levelMin, retiredKey, storableRecord, treeOfKey, versionKey)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Test.Hspec
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference

-- | An order-preserving signed 64-bit field, from the documented layout.
bias ∷ Integer → ByteString
bias n = be64' (fromInteger (n + 2 ^ (63 ∷ Int)))

-- | A run's value from the documented layout: the upper end, then its payload tag (0 for air).
airV ∷ Integer → ByteString
airV hi = BS.snoc (bias hi) 0

-- | A mask run's value: the upper end, the tag 1 and the mask.
maskV ∷ Integer → Word8 → ByteString
maskV hi m = BS.append (bias hi) (BS.pack [1, m])

-- | The key of a region's mark from the documented layout: the tag 0xFF, the region's three coordinates and zeros to a link key's 52 bytes.
markK ∷ Integer → Integer → Integer → ByteString
markK x y z = BS.concat [BS.singleton 0xFF, bias x, bias y, bias z, BS.replicate 27 0]

-- | A page, built from the documented layout alone.
buildPage ∷ Word64 → Word64 → Word64 → Word8 → Word8 → Word8 → Int → ByteString → ByteString
buildPage arena source no kind tree level count payload =
  let used = 40 + BS.length payload
      header =
        BS.concat
          [ BC.pack "HTRP"
          , le16' 8
          , BS.pack [kind, tree]
          , le64' arena
          , le64' source
          , le64' no
          , BS.pack [level, 0]
          , le16' (fromIntegral count)
          , le16' (fromIntegral used)
          , le16' 0
          ]
      unsealed = BS.concat [header, payload, BS.replicate (4092 - used) 0]
   in BS.append unsealed (le32' (refCrc32c unsealed))

leafPayload ∷ [(ByteString, ByteString)] → ByteString
leafPayload es = BS.concat [BS.concat [BS.pack [fromIntegral (BS.length k), fromIntegral (BS.length v)], k, v] | (k, v) ← es]

-- | Re-seal a mutated page with a valid checksum.
reseal ∷ ByteString → ByteString
reseal bs = let body = BS.take 4092 bs in BS.append body (le32' (refCrc32c body))

mutate ∷ Int → (Word8 → Word8) → ByteString → ByteString
mutate i f bs = BS.concat [BS.take i bs, BS.singleton (f (BS.index bs i)), BS.drop (i + 1) bs]

setBytes ∷ Int → ByteString → ByteString → ByteString
setBytes i new bs = BS.concat [BS.take i bs, new, BS.drop (i + BS.length new) bs]

total ∷ Word64
total = 16128

-- | The key of a retirement entry: its namespace tag and the version.
vkey ∷ Word64 → ByteString
vkey n = BS.cons 0 (be64' n)

decode ∷ ByteString → Either PageError Page
decode = decodePage ident0 total (PageNo 0)

-- | A valid one-entry runs leaf, page 0, arena 1, source 7.
runPage ∷ ByteString
runPage = buildPage 1 7 0 1 0 0 1 (leafPayload [(BS.concat [bias 3, bias (-4), bias 5], airV 9)])

-- | One more record names each boundary: a code of the boundary's kind and axis (0 to 2 for what a record holds, 3 to 5 for what it
-- names), the coordinate, and the change of the count.
boundChanges ∷ [(Word8, Integer)] → [(ByteString, ByteString)]
boundChanges bs = sort [(BS.cons code (bias v), le32' 1) | (code, v) ← bs]

-- | The boundaries of the run of 'runPage': both ends of its column and of its levels.
runBounds ∷ [(Word8, Integer)]
runBounds = [(0, 3), (0, 4), (1, -4), (1, -3), (2, 5), (2, 9)]

-- | Every place a number of a row of the table is stored in: whether a page, or the control record of a build, reads back with the number there. A
-- row of the page's own framing has no record to be whole with at each of its ends, so there it is whether the page is refused for that number.
holding ∷ Palette → Field → [Integer → Bool]
holding palette field = case field of
  FormatVersion → [\n → framed (setBytes 4 (le16' (fromInteger n)) runPage) (\case UnsupportedVersion _ → True; _ → False)]
  PageKind → [\n → framed (mutate 6 (const (fromInteger n)) runPage) (\case UnsupportedKind _ → True; _ → False)]
  TreeCode → [\n → framed (mutate 7 (const (fromInteger n)) runPage) (\case UnsupportedTree _ → True; _ → False)]
  LeafLevel → [\n → framed (mutate 32 (const (fromInteger n)) runPage) (\case BadLevel _ → True; _ → False)]
  InnerLevel → [\n → reads' (buildPage 1 7 5 2 0 (fromInteger n) 1 (child run 9))]
  UsedBytes → [\n → framed (setBytes 36 (le16' (fromInteger n)) runPage) (\case BadUsedBytes _ → True; _ → False)]
  EntryCount → [\n → framed (setBytes 34 (le16' (fromInteger n)) runPage) (\case BadCount _ → True; _ → False)]
  KeyBytes → [\n → framed (mutate 40 (const (fromInteger n)) runPage) (\case KeyLength _ → True; _ → False)]
  ValueBytes → [\n → framed (mutate 41 (const (fromInteger n)) runPage) (\case ValueLength _ → True; _ → False)]
  Level →
    [ \n → leaf 0 (BS.concat [bias 0, bias 0, bias n]) (airV top)
    , \n → leaf 0 (BS.concat [bias n, bias 0, bias 0]) (airV top)
    , \n → leaf 1 (BS.concat [BS.singleton 1, bias 0, bias 0, bias n, BS.replicate 27 0]) aRoot
    , \n → leaf 2 (be64' 1) (BS.concat [bias 0, bias 0, bias n, BS.singleton 0])
    , \n → parts 0 (BS.concat [bias 0, bias 0, bias n])
    , \n → parts order (areaKey n)
    ]
  LevelEnd → [\n → leaf order (BS.cons 2 (bias n)) (be64' 1), \n → parts order (BS.cons 2 (bias n))]
  Version →
    [ \n → leaf 4 (versionKey (fromInteger n)) (BS.concat [be64' 1, le16' 1, le16' 0])
    , \n → parts 4 (versionKey (fromInteger n))
    , \n → leaf 4 (retiredKey (PageNo 1)) (be64' (fromInteger n))
    , \n → reads' (buildPage 1 7 5 3 4 0 1 (le64' (fromInteger n) <> le64' 1))
    ]
  ListedPages → [\n → leaf 4 (versionKey 1) (BS.concat [be64' 1, le16' (fromInteger n), le16' 0])]
  DonePages → [\n → leaf 4 (versionKey 1) (BS.concat [be64' 1, le16' (fromIntegral maxListPages), le16' (fromInteger n)])]
  ExtentPages → [\n → leaf 3 (be64' 0) (be64' (fromInteger n))]
  PageNumber →
    [ \n → leaf 3 (be64' (fromInteger n)) (be64' 1)
    , \n → leaf 4 (versionKey 1) (BS.concat [be64' (fromInteger n), le16' 1, le16' 0])
    , \n → leaf 4 (retiredKey (PageNo (fromInteger n))) (be64' 1)
    , \n → reads' (buildPage 1 7 5 2 0 1 1 (child run (fromInteger n)))
    , \n → reads' (buildPage 1 7 5 3 4 0 1 (le64' 1 <> le64' (fromInteger n)))
    , \n → leaf work (BS.cons 9 (be64' (fromInteger n))) (BS.replicate 4 0)
    , \n → parts 3 (be64' (fromInteger n))
    , \n → parts 4 (retiredKey (PageNo (fromInteger n)))
    , \n → parts work (BS.cons 9 (be64' (fromInteger n)))
    , \n → parts work (BS.cons 10 (be64' (fromInteger n)))
    ]
  NameRevision →
    [ \n → leaf 1 (BS.concat [BS.singleton 3, be64' (fromInteger n), bias 0, bias 0, bias 0, BS.replicate 19 0]) aRoot
    , \n → leaf 1 (BS.concat [BS.singleton 4, be64' (fromInteger n), bias 0, bias 0, bias 0, BS.replicate 19 0]) aRoot
    , \n → leaf order (BS.cons 0x10 (BS.concat [bias 0, bias 0, bias 0])) (BS.concat [bias 1, bias 1, bias 1, be64' (fromInteger n), bias 0, bias 0, bias 0, BS.singleton 0])
    ]
  CornerMask → [leaf 0 run . maskV 9 . fromInteger]
  PackedCell → [\n → control (\bs → setBytes 57 (BS.drop 1 (le32Be (fromInteger n))) bs) id]
  CornerLanes → [\n → either (const False) (const True) (decodePage ident0 {siPalette = palette, siExactCorners = AcceptExactCorners} total (PageNo 0) (buildPage 1 7 0 1 0 0 1 (leafPayload [(run, BS.concat [bias 9, BS.singleton 4, be64' (fromInteger n)])])))]
  AreaGroup → [\n → leaf order (BS.pack [8, fromInteger n, 0, 0, 0, 0, 0, 0, 0]) (be64' 1), \n → parts order (BS.pack [8, fromInteger n, 0, 0, 0, 0, 0, 0, 0])]
  AreaClass → [\n → parts order (classKey n), \n → leaf order (classKey n) (BS.concat [bias 1, bias 1, bias (if n < 1 then 1 else 8 ^ (n - 1) + 1)])]
  CellBlock → [\n → parts order (areaKey (n * 512)), \n → parts order (blockKey n), \n → leaf order (areaKey (n * 512)) (BS.concat [bias 1, bias 1, bias (n * 512 + 1)])]
  BlockCell → [\n → parts order (cellKey n)]
  DoneEdges → [\n → leaf 2 (be64' 1) (BS.concat [bias 0, bias 0, bias 0, BS.singleton (fromInteger n)])]
  ClassMembers → [\n → leaf 1 (BS.concat [BS.singleton 1, bias 0, bias 0, bias 0, BS.replicate 27 0]) (BS.concat [BS.singleton 0, be64' (fromInteger n), BS.singleton 0])]
  BoundaryCount → [\n → leaf order (BS.cons 2 (bias 0)) (be64' (fromInteger n)), \n → leaf order (BS.pack [8, 0, 0, 0, 0, 0, 0, 0, 0]) (be64' (fromInteger n))]
  BoundaryChange → [\n → leaf held (BS.cons 2 (bias 0)) (le32' (fromInteger n))]
  RegionColumn → [\n → leaf 1 (markK n 0 0) BS.empty, \n → leaf 1 (markK 0 n 0) BS.empty, \n → parts 1 (markK n 0 0), \n → parts 1 (markK 0 n 0)]
  RegionLevel → [\n → leaf 1 (markK 0 0 n) BS.empty, \n → parts 1 (markK 0 0 n)]
  CountedLinks → [\n → leaf work (BS.concat [BS.pack [5, 1], bias 0, bias 0, bias 0, BS.replicate 27 0]) (be64' (fromInteger n))]
  ProgressChunk → [\n → leaf work (BS.cons 0 (be64' (fromInteger n))) (BS.replicate 64 0)]
  QueuePlace → [\n → leaf work (BS.cons 3 (be64' (fromInteger n))) (BS.concat [bias 0, bias 0, bias 0]), \n → at (Stored.Walk 0 (fromInteger n) 0), \n → at (Stored.Seed 0 0 (fromInteger n))]
  RequestCells → [\n → control id (\p → p {Stored.progressEntries = replicate (fromInteger n) asked})]
  RequestEntry → [\n → at (Stored.Seed (fromInteger n) 0 0)]
  CellOrFace → [\n → at (Stored.Seed 0 (fromInteger n) 0), \n → at (Stored.Label (Stored.BoxKey 0 0 0) 0 0 (fromInteger n))]
  BoxFace → [\n → at (Stored.Walk 0 0 (fromInteger n))]
  SourceMember → [\n → at (Stored.SourceCheck aName Nothing (fromInteger n) Nothing)]
  PrivateBytes → [\n → control id (\p → p {Stored.progressBytes = fromInteger n})]
  GrownBytes → [\n → control id (\p → p {Stored.progressGrown = fromInteger n})]
  OutputBytes → [\n → control id (\p → p {Stored.progressDelta = fromInteger n})]
  Outputs → [\n → control id (\p → p {Stored.progressWrites = fromInteger n})]
  ChangedCells → [\n → control id (\p → p {Stored.progressChanged = fromInteger n})]
  GainedClasses → [\n → control id (\p → p {Stored.progressGained = fromInteger n})]
  FinishedObligations → [\n → control id (\p → p {Stored.progressConsumed = fromInteger n})]
  -- the numbers of three-cell work, in a store that takes it
  FunctionFragment → [\n → open' (BS.cons 11 (be64' (fromInteger n))) (BS.replicate 64 0)]
  FunctionCells → [\n → threeCells (setBytes 32 (byte n))]
  FunctionChanged → [\n → decodeFunctionControl palette (threeWith (fromInteger n) (byte n <> BS.singleton 1) (BS.pack [2, 0])) /= Nothing]
  FunctionOutputs → [\n → threeCells (setBytes 154 (byte n))]
  FunctionPlace → [\n → decodeFunctionControl palette (threeWith 3 (BS.pack [3, 15]) (BS.cons 1 (byte n))) /= Nothing]
  AnyNumber → [\n → leaf 2 (be64' (fromInteger n)) (BS.concat [bias 0, bias 0, bias 0, BS.singleton 0]), \n → control id (\p → p {Stored.progressDigest = fromInteger n}), at . Stored.Todos . fromInteger]
  Expected → [\n → either (const False) (const True) (decodePage ident0 {siSource = fromInteger n} total (PageNo 0) (buildPage 1 (fromInteger n) 0 1 0 0 1 (leafPayload [(run, airV 9)])))]
  where
    byte n = BS.singleton (fromInteger n)
    open' k v = either (const False) (const True) (decodePage ident0 {siPalette = palette, siExactCorners = AcceptExactCorners} (2 ^ (51 ∷ Int)) (PageNo 5) (buildPage 1 7 5 1 work 0 1 (leafPayload [(k, v)])))
    threeCells change = decodeFunctionControl palette (change (threeWith 3 (BS.pack [3, 1]) (BS.pack [2, 0]))) /= Nothing
    top = 2 ^ (62 ∷ Int)
    run = BS.concat [bias 0, bias 0, bias 5]
    -- an area of one tile at a level: its group, block and class of cells, the cell within the block, and its lower end
    areaKey n = BS.concat [BS.pack [9, 0, 0, 0], bias 0, bias 0, bias (n `div` 512), BS.pack [0, 0, 0, 0, 0, 0, 0], be16 (n `mod` 512), bias 0, bias 0, bias n]
    -- the first cell of a block, with the lower end held within its own range
    blockKey n = BS.concat [BS.pack [9, 0, 0, 0], bias 0, bias 0, bias n, BS.replicate 9 0, bias 0, bias 0, bias (max (negate (2 ^ (62 ∷ Int))) (min (2 ^ (62 ∷ Int) - 1) (n * 512)))]
    -- the same entry, with the number of the cell in its block alone changed beside the level, and an area of a size class on one axis
    cellKey n = BS.concat [BS.pack [9, 0, 0, 0], bias 0, bias 0, bias 0, BS.pack [0, 0, 0, 0, 0, 0, 0], be16 n, bias 0, bias 0, bias n]
    classKey n = BS.concat [BS.pack [9, 0, 0, fromInteger (n `div` 3)], bias 0, bias 0, bias 0, BS.pack [0, 0, fromInteger n], BS.replicate 6 0, bias 0, bias 0, bias 0]
    be16 n = BS.pack [fromInteger (n `div` 256), fromInteger (n `mod` 256)]
    aRoot = BS.concat [BS.singleton 0, be64' 1, BS.singleton 0]
    aName = RunNode (columnAt 0 0) 0
    (order, held, work) = (treeCode TreeOrder, treeCode TreePending, treeCode TreeWork)
    child k n = BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64' n, le32' 0]
    -- the greatest page space there is
    page = decodePage ident0 (2 ^ (51 ∷ Int)) (PageNo 5)
    reads' bs = either (const False) (const True) (page bs)
    leaf tree k v = reads' (buildPage 1 7 5 1 tree 0 1 (leafPayload [(k, v)]))
    -- the same key where an internal page has it as a separator
    parts tree k = reads' (buildPage 1 7 5 2 tree 1 1 (child k 9))
    framed bs own = either (not . own) (const True) (decode (reseal bs))
    le32Be n = BS.reverse (le32' n)
    at phase = control id (\p → p {Stored.progressPhase = phase})
    control = controlReads palette

-- | Whether a build's control record, its fields and then its bytes changed, reads back. Its request replaces air by air.
controlReads ∷ Palette → (ByteString → ByteString) → (Stored.ClosureProgress → Stored.ClosureProgress) → Bool
controlReads palette bytes fields = decodeWork palette D.WorkProgress (bytes written) /= Nothing
  where
    record = fields (Stored.ClosureProgress (Authority (ArenaId 1) (Revision 1) (Revision 0) (Revision 1)) [asked] Stored.Complete 480 0 0 0 0 0 0 0 0)
    written = BS.concat [v | (_, Just v) ← encodeWork palette D.WorkProgress (Just (Stored.WorkState record))]

-- | A control record of three-cell work from the documented layout: a request of three tiles, so many of whose cells change from air to the full
-- solid of the first material, the counts of changed cells and of outputs, and where the work is.
threeWith ∷ Int → ByteString → ByteString → ByteString
threeWith changed counts place = BS.take 192 (BS.concat [authority, BS.singleton 3, BS.concat [cellAt i | i ← [0, 1, 2]], counts, BS.replicate 4 0, bias 0, BS.singleton 0, place, BS.replicate 22 0])
  where
    authority = BS.concat [be64' 1, be64' 1, be64' 0, be64' 1]
    cellAt i = BS.concat [bias (toInteger i), bias 0, bias 0, be64' 0, if i < changed then BS.pack [0, 1, 0, 1, 0, 1, 0, 1] else be64' 0]

asked ∷ CellReplacement
asked = CellReplacement (TileCoord zero zero zero) Air Air
  where
    zero = either (error . show) id (axisFromInteger 0)

spec ∷ Spec
spec = describe "the private page codec against independent bytes" $ do
  describe "CRC32C" $ do
    it "matches the iSCSI vectors (RFC 3720, appendix B.4) and the standard check value" $ do
      crc32c (BS.replicate 32 0) `shouldBe` 0x8A9136AA
      crc32c (BS.replicate 32 0xFF) `shouldBe` 0x62A8AB43
      crc32c (BS.pack [0 .. 31]) `shouldBe` 0x46DD794E
      crc32c (BS.pack [31, 30 .. 0]) `shouldBe` 0x113FDB5C
      crc32c (BC.pack "123456789") `shouldBe` 0xE3069283
      crc32c BS.empty `shouldBe` 0
    it "is not the CRC-32 of PNG and zlib, which gives 0xCBF43926 for the same text" $ do
      crc32c (BC.pack "123456789") `shouldNotBe` 0xCBF43926
    it "agrees with the independent bitwise implementation on generated buffers" $
      forM_ [1 .. 40 ∷ Word64] $ \seed → do
        let (len, g) = below 5000 (mkRng seed)
            bytes = fst (foldl (\(acc, gg) _ → let (w, g') = nextWord gg in (BS.snoc acc (fromIntegral w), g')) (BS.empty, g) [1 .. len])
        crc32c bytes `shouldBe` refCrc32c bytes
  describe "independently written pages" $ do
    it "encodes a one-run leaf to exactly the documented bytes" $ do
      let page = Page TreeRuns 0 (PageNo 0) (Leaf [(BS.concat [bias 3, bias (-4), bias 5], airV 9)])
      encodePage ident0 page `shouldBe` Right runPage
      BS.length runPage `shouldBe` 4096
      -- header fields at their documented offsets
      BS.take 4 runPage `shouldBe` BC.pack "HTRP"
      getLe16' runPage 4 `shouldBe` 8
      (BS.index runPage 6, BS.index runPage 7, BS.index runPage 32) `shouldBe` (1, 0, 0)
      (getLe64' runPage 8, getLe64' runPage 16, getLe64' runPage 24) `shouldBe` (1, 7, 0)
      (getLe16' runPage 34, getLe16' runPage 36) `shouldBe` (1, 40 + 2 + 24 + 9)
      getLe32' runPage 4092 `shouldBe` refCrc32c (BS.take 4092 runPage)
    it "is what the planner writes for that record, and decodes back to it" $ do
      let h0 = newH smallSpec ident0
          d = deltaFor (hStore h0) True False 1 [(runKey 3 (-4) 5, Just (runRec 9))]
      Right (Planned plan) ← pure (fillPlan h0 d Ordinary)
      plPages plan `shouldBe` [(PageNo 0, runPage), (PageNo 1, buildPage 1 7 1 1 6 0 6 (leafPayload (boundChanges runBounds)))]
      decode runPage `shouldBe` Right (Page TreeRuns 0 (PageNo 0) (Leaf [(BS.concat [bias 3, bias (-4), bias 5], airV 9)]))
    it "writes every record kind in the documented key and value bytes and keeps them apart by tree" $ do
      let h0 = newH smallSpec ident0
          srcKey = srcNodeWith
          ws =
            [ (runKey 3 (-4) 5, Just (runRec 9))
            , (KeyLink srcKey, Just (rootRec 5 True))
            , (KeyLink (RunNode (columnAt 3 (-4)) 5), Just (RecChild srcKey))
            , (KeyTodo 77, Just (todoRec 1 2 3 4))
            ]
          d = deltaFor (hStore h0) True False 1 ws
      Right (Planned plan) ← pure (fillPlan h0 d Ordinary)
      let srcBytes = BS.concat [BS.singleton 0, bias 1, bias 2, bias 3, BS.pack [1], bias (-7), BS.replicate 9 0, BS.pack [1], bias 10]
          runNode = BS.concat [BS.singleton 1, bias 3, bias (-4), bias 5, BS.replicate 27 0]
          linkLeaf = leafPayload (sort [(srcBytes, BS.concat [BS.singleton 0, be64' 5, BS.singleton 1]), (runNode, BS.cons 1 srcBytes)])
          todoLeaf = leafPayload [(be64' 77, BS.concat [bias 1, bias 2, bias 3, BS.singleton 4])]
          expected =
            [ (PageNo 0, runPage)
            , (PageNo 1, buildPage 1 7 1 1 1 0 2 linkLeaf)
            , (PageNo 2, buildPage 1 7 2 1 2 0 1 todoLeaf)
            , (PageNo 3, buildPage 1 7 3 1 6 0 16 (leafPayload (boundChanges (runBounds <> [(3, -7), (3, -6), (5, 10), (5, 11), (3, 3), (3, 4), (4, -4), (4, -3), (5, 5), (5, 6)]))))
            ]
      plPages plan `shouldBe` expected
      BS.length srcBytes `shouldBe` 52
      forM_ expected $ \(p, bs) → either (const False) (const True) (decodePage ident0 total p bs) `shouldBe` True
    it "orders key bytes exactly as the logical keys, across negative and extreme coordinates" $ do
      let top' = 2 ^ (62 ∷ Int) - 1
          bot = negate (2 ^ (62 ∷ Int))
          runs = [runKey x y lo | x ← [bot, -1, 0, 1, top'], y ← [bot, 0, top'], lo ← [bot, -5, 0, 7, top' - 1]]
          todos = [KeyTodo n | n ← [0, 1, 255, 256, maxBound]]
          links = [KeyLink (srcNodeWith), KeyLink (RunNode (columnAt 0 0) 0), KeyLink (RunNode (columnAt 0 0) (-1)), KeyLink (RunNode (columnAt (-1) 5) 3)]
      forM_ [runs, todos, links] $ \ks →
        map snd (sort [(encodeKey k, k) | k ← ks]) `shouldBe` sort ks
  describe "a region's mark" $
    it "is a 52-byte key of the tag 0xFF that a leaf and an internal page both hold for a supported region, with an empty value and nothing else" $ do
      let ok = either (const False) (const True)
          page = decodePage ident0 total (PageNo 5)
          asLeaf k v = ok (page (buildPage 1 7 5 1 1 0 1 (leafPayload [(k, v)])))
          asSeparator k = ok (page (buildPage 1 7 5 2 1 1 1 (BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64' 9, le32' 0])))
          wide = 2 ^ (58 ∷ Int)
          high = 2 ^ (57 ∷ Int)
          supported = [(0, 0, 0), (-1, -1, -1), (wide - 1, wide - 1, high - 1), (negate wide, negate wide, negate high)]
          unsupported = [(wide, 0, 0), (0, wide, 0), (0, 0, high), (negate wide - 1, 0, 0), (0, negate wide - 1, 0), (0, 0, negate high - 1)]
          here = markK 0 0 0
      -- a supported region is a key both where a leaf holds it and where an internal page separates by it
      [(asLeaf (markK x y z) BS.empty, asSeparator (markK x y z)) | (x, y, z) ← supported] `shouldBe` replicate 4 (True, True)
      -- a mark carries no value
      [asLeaf here v | v ← [BS.pack [0], BS.pack [1], le16' 1]] `shouldBe` [False, False, False]
      -- a region with a cell that is no tile is refused in both places
      [(asLeaf (markK x y z) BS.empty, asSeparator (markK x y z)) | (x, y, z) ← unsupported] `shouldBe` replicate 6 (False, False)
      -- so is a key of another length, or a nonzero byte in the padding after the coordinates
      let malformed = [BS.take 51 here, BS.snoc here 0, BS.concat [BS.take 51 here, BS.singleton 1], BS.concat [BS.take 25 here, BS.singleton 1, BS.drop 26 here]]
      [(asLeaf k BS.empty, asSeparator k) | k ← malformed] `shouldBe` replicate 4 (False, False)
      -- the key sorts after every key of a node
      [BS.cons t (BS.replicate 51 0xFF) < here | t ← [0 .. 4]] `shouldBe` replicate 5 True
      -- the store's own codec agrees with the layout and round-trips a mark
      markKey (RegionCoord 3 (-4) 5) `shouldBe` markK 3 (-4) 5
      decodeMarkKey (markK 3 (-4) 5) `shouldBe` Just (RegionCoord 3 (-4) 5)
      (decodeMarkValue markValue, BS.null markValue) `shouldBe` (Just (), True)
      map decodeMarkKey malformed `shouldBe` replicate 4 Nothing
  describe "boundary-sized valid encodings" $ do
    it "fills a page to exactly its payload and refuses one byte more" $ do
      let entry k = (BS.concat [BS.singleton 1, bias 0, bias 0, bias (fromIntegral k), BS.replicate 27 0], BS.concat [BS.singleton 0, be64' 1, BS.singleton 0])
          mk n = [entry (i ∷ Int) | i ← [1 .. n]]
          fits n = encodePage ident0 (Page TreeLinks 0 (PageNo 0) (Leaf (mk n)))
          perEntry = 2 + 52 + 10
      -- 62 entries of 64 bytes take 3,968 of the 4,052 payload bytes; one longer entry fills the rest
      let n = 4052 `div` perEntry - 1
      either (const False) (const True) (fits n) `shouldBe` True
      let full = mk n ++ [(BS.concat [BS.singleton 1, bias 0, bias 0, bias 99999, BS.replicate 27 0], BS.replicate (4052 - n * perEntry - 2 - 52) 0xAB)]
      bodyBytes (Leaf full) `shouldBe` 4052
      either (const False) (const True) (encodePage ident0 (Page TreeLinks 0 (PageNo 0) (Leaf (sortOn' full)))) `shouldBe` True
      encodePage ident0 (Page TreeLinks 0 (PageNo 0) (Leaf (full ++ [(BS.pack [9], BS.empty)]))) `shouldBe` Left (EntryTooLarge 4055)
    it "encodes the longest key and value (a three-parameter component key against a component parent) and the largest list" $ do
      let key = BS.concat [BS.singleton 0, bias 1, bias 2, bias 3, BS.pack [1], bias 5, BS.pack [1], bias 6, BS.pack [1], bias 7]
          child = BS.cons 1 (BS.concat [BS.singleton 0, bias 9, bias 9, bias 9, BS.pack [1], bias 5, BS.pack [1], bias 6, BS.pack [1], bias 7])
          ok = buildPage 1 7 0 1 1 0 1 (leafPayload [(key, child)])
      (BS.length key, BS.length child) `shouldBe` (52, 53)
      encodePage ident0 (Page TreeLinks 0 (PageNo 0) (Leaf [(key, child)])) `shouldBe` Right ok
      either (const False) (const True) (decode ok) `shouldBe` True
      -- a component that is its own parent is a malformed value, whatever its checksum
      decode (buildPage 1 7 0 1 1 0 1 (leafPayload [(key, BS.cons 1 key)])) `shouldBe` Left MalformedValue
      let list = Page TreeRetire 0 (PageNo 0) (List 1 [PageNo i | i ← [1 .. fromIntegral maxListPages]])
      maxListPages `shouldBe` 505
      either (const False) (const True) (encodePage ident0 list) `shouldBe` True
      either (const False) (const True) (encodePage ident0 (Page TreeRetire 0 (PageNo 0) (List 1 [PageNo i | i ← [1 .. 506]]))) `shouldBe` False
  describe "decode refusals (a valid checksum never rescues a malformed page)" $ do
    it "refuses a short, oversized or empty buffer before reading it" $ do
      decode (BS.take 4095 runPage) `shouldBe` Left (ShortPage 4095)
      decode BS.empty `shouldBe` Left (ShortPage 0)
      decode (BS.snoc runPage 0) `shouldBe` Left (OversizedPage 4097)
      decode (BS.replicate 100000 0) `shouldBe` Left (OversizedPage 100000)
    it "refuses a flipped bit anywhere in the page" $
      forM_ [0 .. 4095] $ \i → case decode (mutate i (`xor` 1) runPage) of
        Left (BadChecksum _ _) → pure ()
        other → expectationFailure ("byte " <> show i <> ": " <> show other)
    it "refuses each header field wrong in turn, with the checksum recomputed" $ do
      let check ∷ String → ByteString → PageError → Expectation
          check name bs e = (name, decode (reseal bs)) `shouldBe` (name, Left e)
      check "magic" (mutate 0 (+ 1) runPage) BadMagic
      -- version 8 replaces version 7 for every page: the old version and an unknown one are refused, with no reader of either
      forM_ [0, 1, 2, 3, 4, 5, 6, 7, 9, 65535] $ \v → check ("version " <> show v) (setBytes 4 (le16' v) runPage) (UnsupportedVersion v)
      -- the suite's own parser reads the documented layout the same way: version 8, and the old version 7 refused
      either Left (const (Right ())) (parsePage 1 7 runPage) `shouldBe` Right ()
      either Left (const (Right ())) (parsePage 1 7 (reseal (setBytes 4 (le16' 7) runPage))) `shouldBe` Left "version"
      check "kind" (mutate 6 (const 9) runPage) (UnsupportedKind 9)
      check "kind zero" (mutate 6 (const 0) runPage) (UnsupportedKind 0)
      check "tree" (mutate 7 (const 9) runPage) (UnsupportedTree 9)
      check "arena" (setBytes 8 (le64' 2) runPage) WrongArena
      check "source" (setBytes 16 (le64' 8) runPage) WrongSource
      check "page number" (setBytes 24 (le64' 5) runPage) (WrongPageNumber (PageNo 0) (PageNo 5))
      check "reserved byte 33" (mutate 33 (const 1) runPage) NonZeroReserved
      check "reserved bytes 38" (mutate 38 (const 1) runPage) NonZeroReserved
      check "leaf level" (mutate 32 (const 1) runPage) (BadLevel 1)
      check "count zero" (setBytes 34 (le16' 0) runPage) (BadCount 0)
      check "payload end below the header" (setBytes 36 (le16' 39) runPage) (BadUsedBytes 39)
      check "payload end past the checksum" (setBytes 36 (le16' 4093) runPage) (BadUsedBytes 4093)
      check "padding" (mutate 3000 (const 1) runPage) NonZeroPadding
      check "count beyond the entries" (setBytes 34 (le16' 2) runPage) (BadLength 0)
      check "payload end short of the entry" (setBytes 36 (le16' 70) runPage) NonZeroPadding
    it "refuses each entry wrong in turn" $ do
      let leaf t es = buildPage 1 7 0 1 t 0 (length es) (leafPayload es)
          dec = decodePage ident0 total (PageNo 0)
          key = BS.concat [bias 0, bias 0, bias 5]
          val = airV 9
      dec (leaf 0 [(BS.empty, val)]) `shouldBe` Left (KeyLength 0)
      dec (leaf 0 [(BS.replicate 65 1, val)]) `shouldBe` Left (KeyLength 65)
      -- no key, and no entry, is smaller than what a page's charges are sized from
      dec (leaf 0 [(BS.replicate (minKeyBytes - 1) 1, val)]) `shouldBe` Left (KeyLength (minKeyBytes - 1))
      dec (leaf 0 [(BS.replicate minKeyBytes 1, BS.replicate (minEntryBytes - 3 - minKeyBytes) 1)]) `shouldBe` Left (ValueLength (minEntryBytes - 3 - minKeyBytes))
      dec (leaf 0 [(key, BS.replicate (maxValueBytes + 1) 1)]) `shouldBe` Left (ValueLength (maxValueBytes + 1))
      -- a boundary lies in the world or is its exclusive end, so a search for the next one can step past any
      let bound c = encodeBound Content AxisX c
      forM_ [(treeCode TreeOrder, be64' 1), (treeCode TreePending, le32' 1)] $ \(t, count) → do
        dec (leaf t [(bound (fromInteger levelMaxExclusive), count)]) `shouldSatisfy` either (const False) (const True)
        [dec (leaf t [(bound c, count)]) | c ← [maxBound, fromInteger levelMaxExclusive + 1, minBound]] `shouldBe` replicate 3 (Left MalformedKey)
      dec (leaf 0 [(BS.append key (BS.pack [1]), val)]) `shouldBe` Left MalformedKey
      dec (leaf 0 [(key, BS.append val (BS.pack [1]))]) `shouldBe` Left MalformedValue
      -- interval: lo >= hi, hi beyond the top level
      dec (leaf 0 [(key, airV 5)]) `shouldBe` Left MalformedValue
      dec (leaf 0 [(key, airV 4)]) `shouldBe` Left MalformedValue
      dec (leaf 0 [(key, airV (2 ^ (62 ∷ Int) + 1))]) `shouldBe` Left MalformedValue
      -- a column outside the supported range
      dec (leaf 0 [(BS.concat [bias (2 ^ (62 ∷ Int)), bias 0, bias 5], val)]) `shouldBe` Left MalformedKey
      -- key order, duplicates and adjacent runs of one column (which must be coalesced)
      let k2 = BS.concat [bias 0, bias 0, bias 20]
      dec (leaf 0 [(k2, airV 25), (key, val)]) `shouldBe` Left KeyOrder
      dec (leaf 0 [(key, val), (key, val)]) `shouldBe` Left KeyOrder
      -- touching air runs are legal on the page (two voids after a replacement); the reader checks them against the header
      either (const False) (const True) (dec (leaf 0 [(key, airV 20), (k2, airV 25)])) `shouldBe` True
      either (const False) (const True) (dec (leaf 0 [(key, airV 19), (k2, airV 25)])) `shouldBe` True
      -- links
      let src = BS.concat [BS.singleton 0, bias 1, bias 2, bias 3, BS.replicate 27 0]
      either (const False) (const True) (dec (leaf 1 [(src, BS.concat [BS.singleton 0, be64' 1, BS.singleton 0])])) `shouldBe` True
      dec (leaf 1 [(src, BS.concat [BS.singleton 0, be64' 0, BS.singleton 0])]) `shouldBe` Left MalformedValue
      dec (leaf 1 [(src, BS.concat [BS.singleton 0, be64' 1, BS.singleton 2])]) `shouldBe` Left MalformedValue
      dec (leaf 1 [(src, BS.cons 1 src)]) `shouldBe` Left MalformedValue
      dec (leaf 1 [(BS.concat [BS.singleton 0, bias 1, bias 2, bias 3, BS.pack [2], BS.replicate 26 0], BS.concat [BS.singleton 0, be64' 1, BS.singleton 0])]) `shouldBe` Left MalformedKey
      dec (leaf 1 [(BS.concat [BS.singleton 0, bias 1, bias 2, bias 3, BS.pack [0, 0, 0, 0, 0, 0, 0, 0, 1], BS.replicate 18 0], BS.concat [BS.singleton 0, be64' 1, BS.singleton 0])]) `shouldBe` Left MalformedKey
      -- parameters are listed in axis order by construction; a present parameter out of range is refused
      dec (leaf 1 [(BS.concat [BS.singleton 0, bias 1, bias 2, bias 3, BS.pack [1], bias (2 ^ (62 ∷ Int)), BS.replicate 18 0], BS.concat [BS.singleton 0, be64' 1, BS.singleton 0])]) `shouldBe` Left MalformedKey
      -- todo
      let tile = BS.concat [bias 1, bias 2, bias 3]
      either (const False) (const True) (dec (leaf 2 [(be64' 1, BS.snoc tile 1)])) `shouldBe` True
      -- a closure finishes an obligation with 0 checks; whether a history may hold one is its header's rule
      either (const False) (const True) (dec (leaf 2 [(be64' 1, BS.snoc tile 0)])) `shouldBe` True
      dec (leaf 2 [(be64' 1, BS.snoc tile 7)]) `shouldBe` Left MalformedValue
      dec (leaf 2 [(be64' 1, tile)]) `shouldBe` Left MalformedValue
      -- free extents: a positive length inside the page space, coalesced
      dec (leaf 3 [(be64' 10, be64' 5)]) `shouldBe` Right (Page TreeFree 0 (PageNo 0) (Leaf [(be64' 10, be64' 5)]))
      dec (leaf 3 [(be64' 10, be64' 0)]) `shouldBe` Left MalformedValue
      dec (leaf 3 [(be64' (total - 2), be64' 3)]) `shouldBe` Left MalformedValue
      dec (leaf 3 [(be64' maxBound, be64' 2)]) `shouldBe` Left MalformedValue
      dec (leaf 3 [(be64' 10, be64' 5), (be64' 15, be64' 1)]) `shouldBe` Left KeyOrder
      dec (leaf 3 [(be64' 10, be64' 7), (be64' 15, be64' 1)]) `shouldBe` Left KeyOrder
      -- retirement entries (keys: the tag 0x00 and the version)
      dec (leaf 4 [(vkey 3, BS.concat [be64' 9, le16' 4, le16' 1])]) `shouldBe` Right (Page TreeRetire 0 (PageNo 0) (Leaf [(vkey 3, BS.concat [be64' 9, le16' 4, le16' 1])]))
      dec (leaf 4 [(vkey 0, BS.concat [be64' 9, le16' 4, le16' 1])]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(vkey 3, BS.concat [be64' 9, le16' 0, le16' 0])]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(vkey 3, BS.concat [be64' 9, le16' 4, le16' 4])]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(vkey 3, BS.concat [be64' 9, le16' 507, le16' 0])]) `shouldBe` Left MalformedValue
      -- of several faults the page is refused for the order of its keys, then for an entry in itself, then for its neighbours
      dec (leaf 0 [(k2, airV 25), (key, BS.snoc val 1)]) `shouldBe` Left KeyOrder
      dec (leaf 3 [(be64' 10, be64' 7), (be64' 15, be64' 1), (be64' 20, be64' 0)]) `shouldBe` Left MalformedValue
      -- the check that keeps no entry refuses the same page, and says what a whole one is
      let check = checkPage ident0 total (PageNo 0)
          two = [(key, airV 19), (k2, airV 25)]
      check (leaf 0 (reverse two)) `shouldBe` Left KeyOrder
      check (leaf 0 two) `shouldBe` Right (PageHead TreeRuns 0 (PageNo 0) LeafShape 2 (BS.length (leafPayload two)))
      dec (leaf 4 [(vkey 3, BS.concat [be64' total, le16' 4, le16' 0])]) `shouldBe` Left MalformedValue
    it "refuses an entry whose declared lengths run past the payload, in a leaf and in an internal page" $ do
      let dec = decodePage ident0 total (PageNo 0)
      -- a leaf entry claiming a 60-byte value with one byte left; an internal entry claiming a 24-byte key and no child
      dec (buildPage 1 7 0 1 0 0 1 (BS.pack [8, 60, 7])) `shouldBe` Left (BadLength 3)
      dec (buildPage 1 7 0 2 0 1 1 (BS.concat [BS.singleton 24, BS.replicate 14 1])) `shouldBe` Left (BadLength 15)
    it "refuses each field of a retired-page index entry wrong in turn, and an internal page's key lengths" $ do
      let leaf t es = buildPage 1 7 0 1 t 0 (length es) (leafPayload es)
          dec = decodePage ident0 total (PageNo 0)
          marked p = BS.cons 0xFF (be64' p)
          ver = be64' 7
          entry = (vkey 3, BS.concat [be64' 9, le16' 4, le16' 1])
      -- an index entry after a version entry is a well-formed leaf
      either (const False) (const True) (dec (leaf 4 [entry, (marked 5, ver)])) `shouldBe` True
      dec (leaf 4 [(BS.cons 0xFE (be64' 5), ver)]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(BS.cons 0 (be64' 5), ver)]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(marked total, ver)]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(marked 5, be64' 0)]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(marked 5, BS.take 7 ver)]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(marked 5, BS.snoc ver 0)]) `shouldBe` Left MalformedValue
      dec (leaf 4 [(marked 6, ver), (marked 5, ver)]) `shouldBe` Left KeyOrder
      -- an internal page's separator lengths are checked before it is sliced
      let innerRaw kl = buildPage 1 7 0 2 0 1 1 (BS.concat [BS.singleton kl, BS.replicate (fromIntegral kl) 1, le64' 5, le32' 0])
      dec (innerRaw 0) `shouldBe` Left (KeyLength 0)
      dec (innerRaw 65) `shouldBe` Left (KeyLength 65)
    it "refuses internal and list pages with bad references, levels or order" $ do
      let inner lvl es = buildPage 1 7 0 2 0 lvl (length es) (BS.concat [BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64' c, le32' 0] | (k, c) ← es])
          list ps = buildPage 1 7 0 3 4 0 (length ps) (BS.concat (le64' 3 : map le64' ps))
          dec = decodePage ident0 total (PageNo 0)
          k1 = encodeKey (runKey 0 0 1)
          k2 = encodeKey (runKey 0 0 2)
      either (const False) (const True) (dec (inner 1 [(k1, 5), (k2, 6)])) `shouldBe` True
      dec (inner 1 [(k1, 0)]) `shouldBe` Left (BadReference (PageNo 0))
      dec (inner 1 [(k1, total)]) `shouldBe` Left (BadReference (PageNo total))
      dec (inner 1 [(k1, maxBound)]) `shouldBe` Left (BadReference (PageNo maxBound))
      dec (inner 0 [(k1, 5)]) `shouldBe` Left (BadLevel 0)
      dec (inner 8 [(k1, 5)]) `shouldBe` Left (BadLevel 8)
      dec (inner 1 [(k2, 5), (k1, 6)]) `shouldBe` Left KeyOrder
      dec (inner 1 [(k1, 5), (k1, 6)]) `shouldBe` Left KeyOrder
      -- a separator must be a key of its own tree: a re-sealed internal page whose separator no decoder
      -- of that tree accepts would make a descent skip records that exist
      let innerOf t lvl es = buildPage 1 7 0 2 t lvl (length es) (BS.concat [BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64' c, le32' 0] | (k, c) ← es])
          badSeparators ∷ [(String, Word8, ByteString)]
          badSeparators =
            [ ("runs: 24 bytes of 0xFF", 0, BS.replicate 24 0xFF)
            , ("runs: too short", 0, BS.replicate 9 1)
            , ("links: a tag that is neither", 1, BS.cons 7 (BS.replicate 51 0))
            , ("todo: not eight bytes", 2, BS.replicate 9 1)
            , ("free: not eight bytes", 3, BS.replicate 9 1)
            , ("retire: nine bytes with a tag that is neither", 4, BS.replicate 9 1)
            , ("retire: eight bytes (the key an entry had before it was tagged)", 4, be64' 3)
            ]
      forM_ badSeparators $ \(what, t, k) → (what, dec (innerOf t 1 [(k, 5)])) `shouldBe` (what, Left MalformedKey)
      -- and the separators of each tree's own keys are accepted
      either (const False) (const True) (dec (innerOf 0 1 [(encodeKey (runKey 0 0 5), 5)])) `shouldBe` True
      either (const False) (const True) (dec (innerOf 3 1 [(be64' 5, 5)])) `shouldBe` True
      either (const False) (const True) (dec (innerOf 4 1 [(vkey 3, 5), (BS.cons 0xFF (be64' 5), 6)])) `shouldBe` True
      either (const False) (const True) (dec (list [3, 4, 9])) `shouldBe` True
      dec (list [4, 3]) `shouldBe` Left KeyOrder
      dec (list [3, 3]) `shouldBe` Left KeyOrder
      dec (list [0]) `shouldBe` Left (BadReference (PageNo 0))
      dec (list [total]) `shouldBe` Left (BadReference (PageNo total))
      dec (buildPage 1 7 0 3 0 0 1 (BS.concat [le64' 3, le64' 5])) `shouldBe` Left (BadLevel 0)
      -- a list is stamped with the version of the entry that names it: never zero, and the payload is the stamp and the pages
      dec (buildPage 1 7 0 3 4 0 2 (BS.concat [le64' 0, le64' 3, le64' 4])) `shouldBe` Left MalformedValue
      dec (buildPage 1 7 0 3 4 0 2 (BS.concat [le64' 3, le64' 4])) `shouldBe` Left (BadLength 16)
      dec (list [3, 4]) `shouldBe` Right (Page TreeRetire 0 (PageNo 0) (List 3 [PageNo 3, PageNo 4]))
  describe "structures that could loop" $ do
    it "stops a cyclic or level-violating tree instead of following it" $ do
      let pageNo n = PageNo n
          inner lvl no child crc = buildPage 1 7 no 2 0 lvl 1 (BS.concat [BS.singleton 24, BS.concat [bias 0, bias 0, bias 0], le64' child, le32' crc])
          -- an internal entry records the checksum of its child: the first hop is recorded truly, the second (back to
          -- the first page) cannot be, and is never followed
          q = inner 1 6 5 0
          p = inner 1 5 6 (getLe32' q 4092)
          add win no bs = either (error . show) id (windowInsert total (pageNo no) bs win)
          w = add (add (uncheckedWindow ident0 0) 5 p) 6 q
      case runM (lookupKey TreeRuns (Just (Disk (pageNo 5))) (BS.concat [bias 0, bias 0, bias 0])) (newEdit 0 w) of
        Left (Bad (BadLevel 1) (PageNo 6)) → pure ()
        other → expectationFailure ("a cycle was not stopped: " <> either show (const "answered") other)
      -- a child that violates its parent's bounds is refused too
      let leafAt no k = buildPage 1 7 no 1 0 0 1 (leafPayload [(k, airV 9)])
          leaf6 = leafAt 6 (BS.concat [bias 0, bias 0, bias 0])
          parent = buildPage 1 7 5 2 0 1 1 (BS.concat [BS.singleton 24, BS.concat [bias 5, bias 5, bias 5], le64' 6, le32' (getLe32' leaf6 4092)])
          w2 = add (add (uncheckedWindow ident0 0) 5 parent) 6 leaf6
      case runM (lookupKey TreeRuns (Just (Disk (pageNo 5))) (BS.concat [bias 5, bias 5, bias 5])) (newEdit 0 w2) of
        Left (Bad KeyOrder (PageNo 6)) → pure ()
        other → expectationFailure ("bounds not enforced: " <> either show (const "answered") other)
      -- a missing page is pending, never an absent key
      case runM (lookupKey TreeRuns (Just (Disk (pageNo 5))) (BS.concat [bias 5, bias 5, bias 5])) (newEdit 0 (add (uncheckedWindow ident0 0) 5 parent)) of
        Left (Need (PageNo 6)) → pure ()
        other → expectationFailure ("a missing page must be pending: " <> either show (const "answered") other)
  describe "a child against its parent" $ do
    it "refuses a child of another tree and a child whose keys reach the parent's upper separator" $ do
      let add win no bs = either (error . show) id (windowInsert total (PageNo no) bs win)
          runKeyBytes lo = BS.concat [bias 0, bias 0, bias lo]
          inner no cs = buildPage 1 7 no 2 0 1 (length cs) (BS.concat [BS.concat [BS.singleton 24, k, le64' c, le32' (getLe32' cb 4092)] | (k, (c, cb)) ← cs])
          sepL = runKeyBytes 1000
          sepR = runKeyBytes 5000
          -- a runs parent whose child is a leaf of the links tree
          linksLeaf = buildPage 1 7 6 1 1 0 1 (leafPayload [(BS.concat [BS.singleton 1, bias 0, bias 0, bias 1000, BS.replicate 27 0], BS.concat [BS.singleton 0, be64' 1, BS.singleton 0])])
          wOther = add (add (uncheckedWindow ident0 0) 5 (inner 5 [(sepL, (6, linksLeaf))])) 6 linksLeaf
      case runM (lookupKey TreeRuns (Just (Disk (PageNo 5))) sepL) (newEdit 0 wOther) of
        Left (Bad KindMismatch (PageNo 6)) → pure ()
        other → expectationFailure ("a child of another tree was followed: " <> either show (const "answered") other)
      -- the left child holds a key at the right separator, which belongs to the right child
      let leafKeys no ks = buildPage 1 7 no 1 0 0 (length ks) (leafPayload [(k, airV (lo + 1)) | (k, lo) ← ks])
          left = leafKeys 6 [(runKeyBytes 1000, 1000), (runKeyBytes 5000, 5000)]
          right = leafKeys 7 [(runKeyBytes 5000, 5000)]
          wBound = add (add (add (uncheckedWindow ident0 0) 5 (inner 5 [(sepL, (6, left)), (sepR, (7, right))])) 6 left) 7 right
      case runM (lookupKey TreeRuns (Just (Disk (PageNo 5))) sepL) (newEdit 0 wBound) of
        Left (Bad KeyOrder (PageNo 6)) → pure ()
        other → expectationFailure ("a child reaching the upper separator was followed: " <> either show (const "answered") other)
  describe "a child's checksum" $ do
    it "refuses a child whose page carries another checksum than its parent records, also for a page that was just loaded through another pointer" $ do
      let add win no bs = either (error . show) id (windowInsert total (PageNo no) bs win)
          runKeyBytes lo = BS.concat [bias 0, bias 0, bias lo]
          sepL = runKeyBytes 1000
          sepR = runKeyBytes 5000
          leaf6 = buildPage 1 7 6 1 0 0 1 (leafPayload [(runKeyBytes 1000, airV 1001)])
          good = getLe32' leaf6 4092
          entry k crc = BS.concat [BS.singleton 24, k, le64' 6, le32' crc]
          parentOf crcs = buildPage 1 7 5 2 0 1 (length crcs) (BS.concat [entry k crc | (k, crc) ← crcs])
          wOnly crcs = add (add (uncheckedWindow ident0 0) 5 (parentOf crcs)) 6 leaf6
          lookupWith crcs = runM (lookupKey TreeRuns (Just (Disk (PageNo 5))) sepL) (newEdit 0 (wOnly crcs))
      -- the checksum the parent records is the page's: it is followed
      case lookupWith [(sepL, good)] of
        Right (Just _, _) → pure ()
        other → expectationFailure ("a child with its recorded checksum was refused: " <> either show (const "answered another way") other)
      -- another checksum: the same page, another version of it
      case lookupWith [(sepL, good + 1)] of
        Left (Bad (ChildChecksum want have) (PageNo 6)) → (want, have) `shouldBe` (good + 1, good)
        other → expectationFailure ("a child with another checksum was followed: " <> either show (const "answered") other)
      -- a page already loaded through a pointer that records its checksum is not taken from the cache for a pointer that records another
      let twice = lookupKey TreeRuns (Just (Disk (PageNo 5))) sepL >> lookupKey TreeRuns (Just (Disk (PageNo 5))) sepR
      case runM twice (newEdit 0 (wOnly [(sepL, good), (sepR, good + 7)])) of
        Left (Bad (ChildChecksum want have) (PageNo 6)) → (want, have) `shouldBe` (good + 7, good)
        other → expectationFailure ("a cached page was used for a pointer that records another checksum: " <> either show (const "answered") other)
    it "refuses an under-full child however the page was obtained: cold, and hot after it was loaded as a root in the same plan" $ do
      -- a page first loaded as a ROOT (exempt from the minimum fill) and still hot when a parent names it as a child is the same page in
      -- another role. The hot cache is keyed by page number, so the role-dependent check must not live only in the decoding branch.
      let add win no bs = either (error . show) id (windowInsert total (PageNo no) bs win)
          runKeyBytes lo = BS.concat [bias 0, bias 0, bias lo]
          sepL = runKeyBytes 1000
          small6 = buildPage 1 7 6 1 0 0 1 (leafPayload [(sepL, airV 1001)])
          crc6 = getLe32' small6 4092
          parent = buildPage 1 7 5 2 0 1 1 (BS.concat [BS.singleton 24, sepL, le64' 6, le32' crc6])
          crc5 = getLe32' parent 4092
          -- both pages are roots of this window (a pinned version's root and the committed one), each with its published checksum
          trusted = windowTrust [(PageNo 5, crc5), (PageNo 6, crc6)] (add (add (emptyWindow ident0 0) 5 parent) 6 small6)
          viaParent = lookupKey TreeRuns (Just (Disk (PageNo 5))) sepL
          asRoot = lookupKey TreeRuns (Just (Disk (PageNo 6))) sepL
      -- cold: refused as under-full
      case runM viaParent (newEdit 0 trusted) of
        Left (Bad (UnderFull _) (PageNo 6)) → pure ()
        other → expectationFailure ("a cold under-full child was not refused: " <> either show (const "answered") other)
      -- the page read as the root first is a legal root
      case runM asRoot (newEdit 0 trusted) of
        Right (Just _, _) → pure ()
        other → expectationFailure ("an under-full ROOT was refused: " <> either show (const "answered another way") other)
      -- hot: loaded as a root, then reached as a child in the same plan, is refused alike
      case runM (asRoot >> viaParent) (newEdit 0 trusted) of
        Left (Bad (UnderFull _) (PageNo 6)) → pure ()
        other → expectationFailure ("a hot under-full child was accepted: " <> either show (const "answered") other)
    it "refuses a root with no recorded checksum in every production window, and reads it only through the test-only unchecked window" $ do
      let add win no bs = either (error . show) id (windowInsert total (PageNo no) bs win)
          runKeyBytes lo = BS.concat [bias 0, bias 0, bias lo]
          sepL = runKeyBytes 1000
          -- a child of a production window holds at least a quarter of a payload: 30 entries of 34 bytes
          leaf6 = buildPage 1 7 6 1 0 0 30 (leafPayload [(runKeyBytes (1000 + 10 * i), airV (1003 + 10 * i)) | i ← [0 .. 29]])
          good = getLe32' leaf6 4092
          parent = buildPage 1 7 5 2 0 1 1 (BS.concat [BS.singleton 24, sepL, le64' 6, le32' good])
          fill w = add (add w 5 parent) 6 leaf6
          lookupIn w = runM (lookupKey TreeRuns (Just (Disk (PageNo 5))) sepL) (newEdit 0 (fill w))
          production = emptyWindow ident0 0
          rootCrc = getLe32' parent 4092
      -- a window that holds no checksum for the root refuses it
      case lookupIn production of
        Left (Bad RootChecksumMissing (PageNo 5)) → pure ()
        other → expectationFailure ("a root with no recorded checksum was read: " <> either show (const "answered") other)
      -- the checksum the root record publishes for it makes the same window read it
      case lookupIn (windowTrust [(PageNo 5, rootCrc)] production) of
        Right (Just _, _) → pure ()
        other → expectationFailure ("a root with its recorded checksum was refused: " <> either show (const "answered another way") other)
      -- another checksum for it is refused as such
      case lookupIn (windowTrust [(PageNo 5, rootCrc + 1)] production) of
        Left (Bad (ChildChecksum want have) (PageNo 5)) → (want, have) `shouldBe` (rootCrc + 1, rootCrc)
        other → expectationFailure ("a root with another checksum was read: " <> either show (const "answered") other)
      -- only the test-only constructor reads a root no record names
      case lookupIn (uncheckedWindow ident0 0) of
        Right (Just _, _) → pure ()
        other → expectationFailure ("the unchecked test window refused a root: " <> either show (const "answered another way") other)
  describe "rebalancing" $ do
    it "refuses a root collapse that would follow a cycle or a child of the wrong level" $ do
      let runKeyBytes lo = BS.concat [bias 0, bias 0, bias lo]
          sepL = runKeyBytes 1000
          sepR = runKeyBytes 5000
          inner no lvl cs = buildPage 1 7 no 2 0 lvl (length' cs) (BS.concat [BS.concat [BS.singleton 24, k, le64' c, le32' crc] | (k, c, crc) ← cs])
          length' = fromIntegral . length
          crcOf = (`getLe32'` 4092)
          add win no bs = either (error . show) id (windowInsert total (PageNo no) bs win)
          -- the left subtree holds one entry; the right one is a two-page cycle of level-1 pages (the
          -- record of the checksum of the page the cycle comes back to cannot be true, and is never followed)
          leaf = buildPage 1 7 4 1 0 0 1 (leafPayload [(runKeyBytes 1000, airV 1001)])
          leftInner = inner 1 1 [(sepL, 4, crcOf leaf)]
          cycB = inner 5 1 [(sepR, 2, 0)]
          cycA = inner 2 1 [(sepR, 5, crcOf cycB)]
          root = inner 3 2 [(sepL, 1, crcOf leftInner), (sepR, 2, crcOf cycA)]
          w = foldl (\acc (no, bs) → add acc no bs) (uncheckedWindow ident0 0) [(3, root), (1, leftInner), (4, leaf), (2, cycA), (5, cycB)]
      -- the deletion empties the left subtree, leaving a one-child root whose collapse reaches the cycle
      -- (a generous wall-clock guard turns a regression that loops into a failure, not a hang)
      outcome ← timeout 20000000 (evaluate (either Left (const (Right ())) (runM (deleteKey TreeRuns (Just (Disk (PageNo 3))) (runKeyBytes 1000)) (newEdit 1000000 w))))
      case outcome of
        Nothing → expectationFailure "the collapse did not terminate"
        Just (Left (Bad (BadLevel _) _)) → pure ()
        Just (Left err) → expectationFailure ("a different refusal: " <> show err)
        Just (Right ()) → expectationFailure "the collapse was not refused: a plan was produced"
    it "refuses a run node whose level is outside the supported coordinate range, in keys and in parent values" $ do
      let col = columnAt 3 (-4)
          limit = 4611686018427387904 ∷ Int64
          bad = [limit, maxBound, negate limit - 1]
          good = [limit - 1, 0, negate limit]
      forM_ bad $ \lo → do
        decodeKey TreeLinks (encodeKey (KeyLink (RunNode col lo))) `shouldBe` Nothing
        decodeKey TreeRuns (encodeKey (runKey 3 (-4) (toInteger lo))) `shouldBe` Nothing
        decodeValue plainCells (KeyLink srcNodeWith) (encodeValue plainCells (RecChild (RunNode col lo))) `shouldBe` Nothing
      forM_ good $ \lo → do
        decodeKey TreeLinks (encodeKey (KeyLink (RunNode col lo))) `shouldBe` Just (KeyLink (RunNode col lo))
        decodeValue plainCells (KeyLink srcNodeWith) (encodeValue plainCells (RecChild (RunNode col lo))) `shouldBe` Just (RecChild (RunNode col lo))
      levelMin `shouldBe` negate (2 ^ (62 ∷ Int))
      levelMaxExclusive `shouldBe` 2 ^ (62 ∷ Int)

    it "refuses a sibling whose keys break its parent's separators before merging it into a new page" $ do
      let runKeyBytes lo = BS.concat [bias 0, bias 0, bias lo]
          entries from = [(runKeyBytes lo, airV (lo + 1)) | lo ← [from, from + 10 .. from + 10 * 28]]
          -- a left leaf of 29 runs (just over the under-full threshold, so one deletion
          -- under-fills it) and a right leaf whose keys lie BELOW its separator
          left = buildPage 1 7 1 1 0 0 29 (leafPayload (entries 1000))
          right = buildPage 1 7 2 1 0 0 29 (leafPayload (entries 100))
          sepLeft = runKeyBytes 1000
          sepRight = runKeyBytes 5000
          parent = buildPage 1 7 3 2 0 1 2 (BS.concat [BS.concat [BS.singleton 24, k, le64' c, le32' (getLe32' cb 4092)] | (k, (c, cb)) ← [(sepLeft, (1, left)), (sepRight, (2, right))]])
          add win no bs = either (error . show) id (windowInsert total (PageNo no) bs win)
          w = add (add (add (uncheckedWindow ident0 0) 3 parent) 1 left) 2 right
      -- an ordinary lookup already refuses the malformed sibling
      case runM (lookupKey TreeRuns (Just (Disk (PageNo 3))) (runKeyBytes 5000)) (newEdit 0 w) of
        Left (Bad KeyOrder (PageNo 2)) → pure ()
        other → expectationFailure ("lookup: " <> either show (const "answered") other)
      -- and so must the deletion that would merge it
      case runM (deleteKey TreeRuns (Just (Disk (PageNo 3))) (runKeyBytes 1000)) (newEdit 1000000 w) of
        Left (Bad KeyOrder (PageNo 2)) → pure ()
        other → expectationFailure ("a malformed sibling was merged: " <> either show (const "a plan was produced") other)
  describe "the range table" $
    it "decodes a value at each end of every row and refuses one just outside, whatever the page's checksum" $ do
      palette ← either (fail . show) pure (foldM (\p i → snd <$> internMaterial (either (error . show) id (mkMaterialId ("m" <> show (i ∷ Int)))) p) emptyPalette [1 .. 4095])
      let wrong =
            [ (field, n, i)
            | field ← [minBound .. maxBound]
            , let (lo, hi) = fieldRange field
            , (n, ok) ← [(lo, True), (hi, True)] <> [(n, False) | hi - lo + 1 < 2 ^ (64 ∷ Int), n ← [lo - 1, hi + 1]]
            , (i, reads') ← zip [0 ∷ Int ..] (holding palette field)
            , reads' n /= ok
            ]
      wrong `shouldBe` []
  it "refuses a number the store's size, its palette or the other end of its entry does not allow" $ do
    let reads' tree k v = either (const False) (const True) (decodePage ident0 100 (PageNo 5) (buildPage 1 7 5 1 tree 0 1 (leafPayload [(k, v)])))
        run = BS.concat [bias 0, bias 0, bias 5]
        retires page pages done = reads' 4 (versionKey 1) (BS.concat [be64' page, le16' pages, le16' done])
        area upper = reads' (treeCode TreeOrder) (BS.cons 0x10 (BS.concat [bias 0, bias 0, bias 0])) (BS.concat [bias 1, bias 1, bias upper, be64' 1, bias 0, bias 0, bias 0, BS.singleton 0])
        request palette = controlReads palette id (\p → p {Stored.progressEntries = [asked {replaceFinal = CornerSolid (material 1) (either (error . show) id (mkCornerMask 15))}]})
        material ∷ Int → MaterialId
        material i = either (error . show) id (mkMaterialId ("m" <> show i))
    assigned ← either (fail . show) (pure . snd) (internMaterial (material 1) emptyPalette)
    -- the last page of the store, and the one after it
    [reads' 3 (be64' 99) (be64' 1), reads' 3 (be64' 99) (be64' 2)] `shouldBe` [True, False]
    [retires 99 1 0, retires 100 1 0] `shouldBe` [True, False]
    [reads' (treeCode TreeWork) (BS.cons 9 (be64' n)) (BS.replicate 4 0) | n ← [99, 100]] `shouldBe` [True, False]
    -- and where an internal page has it as a separator, over a child there is
    let parts tree k = either (const False) (const True) (decodePage ident0 100 (PageNo 5) (buildPage 1 7 5 2 tree 1 1 (BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64' 9, le32' 0])))
    [[parts 3 (be64' n), parts 4 (retiredKey (PageNo n)), parts (treeCode TreeWork) (BS.cons 9 (be64' n)), parts (treeCode TreeWork) (BS.cons 10 (be64' n))] | n ← [99, 100]] `shouldBe` [replicate 4 True, replicate 4 False]
    [request assigned, request emptyPalette] `shouldBe` [True, False]
    [reads' 0 run (airV 6), reads' 0 run (airV 5)] `shouldBe` [True, False]
    [retires 1 2 1, retires 1 2 2] `shouldBe` [True, False]
    [area 1, area 0] `shouldBe` [True, False]
  describe "the private work of three cells over function ground" $ do
    let name i = "m" <> show (i ∷ Int)
        material i = either (error . show) id (mkMaterialId (name i))
        palette = either (error . show) id (foldM (\p i → snd <$> internMaterial (material i) p) emptyPalette [1 .. 4095])
        identOpen = ident0 {siPalette = palette, siExactCorners = AcceptExactCorners}
        cells = storeCells identOpen
        corners cs = either (error . show) id (mkCornerCell cs)
        full i = corners [(c, material i, FullCorner) | c ← [NorthWest, NorthEast, SouthEast, SouthWest]]
        -- the last material a palette holds at the fullest partial fill in every corner, and one full corner beside a partial one
        widest = corners [(c, material 4095, PartialCorner 15) | c ← [NorthWest, NorthEast, SouthEast, SouthWest]]
        mixed = corners [(NorthWest, material 1, FullCorner), (NorthEast, material 4095, PartialCorner 15), (SouthWest, material 2, PartialCorner 1)]
        far = 2 ^ (62 ∷ Int) - 1
        tiles = [tileAt (-(2 ^ (62 ∷ Int))) far (-5), tileAt 0 0 0, tileAt 0 0 1]
        request = [CellReplacement t observed final | (t, (observed, final)) ← zip tiles [(Air, widest), (mixed, Air), (full 2, mixed)]]
        lanes = [BS.replicate 8 0, BS.concat (replicate 4 (BS.pack [0xFF, 0xFF])), BS.pack [0x10, 0x02, 0, 0, 0xFF, 0xFF, 0, 1], BS.replicate 8 0, BS.concat (replicate 4 (BS.pack [0, 2])), BS.pack [0x10, 0x02, 0, 0, 0xFF, 0xFF, 0, 1]]
        requestBytes' = BS.concat ([BS.singleton 3] <> concat [[bias x, bias y, bias z, BS.concat (take 2 (drop (2 * i) lanes))] | (i, (x, y, z)) ← zip [0 ..] [(-(2 ^ (62 ∷ Int)), far, -5), (0, 0, 0), (0, 0, 1)]])
        base = Authority (ArenaId 1) (Revision 9) (Revision 4) (Revision maxBound)
        control = FunctionControl base request 15 0xA1B2C3D4 (-77) True (WritingOutput 14)
        controlBytes' = BS.concat [be64' 1, be64' 9, be64' 4, be64' maxBound, requestBytes', BS.pack [3, 15], le32' 0xA1B2C3D4, bias (-77), BS.pack [1, 1, 14]]
        padded = BS.append controlBytes' (BS.replicate 22 0)
        page es = Page TreeWork 0 (PageNo 0) (Leaf es)
        read' = decodeFunctionControl palette
        pocket = PocketNode (PocketId (RegionCoord (-3) 7 (-1)) 31 2 15)
        born = BornNode (Revision 3) (tileAt 1 2 3)
        region = RegionCoord (-3) 7 (-1)
    it "writes a widest request and its control record as documented, and reads both back at every place the work can be" $ do
      (BS.length requestBytes', BS.length controlBytes', functionControlBytes, functionFragments * 64) `shouldBe` (121, 170, 170, 192)
      packFunctionRequest palette request `shouldBe` Just requestBytes'
      encodeFunctionControl palette control `shouldBe` Just [(BS.cons 11 (be64' (fromIntegral i)), BS.take 64 (BS.drop (64 * i) padded)) | i ← [0 .. 2]]
      forM_ ([ClearingRun 0, ClearingRun 14, WritingOutput 0, FunctionComplete]) $ \stage →
        (read' . BS.concat . map snd =<< encodeFunctionControl palette control {functionStage = stage}) `shouldBe` Just control {functionStage = stage}
      -- one fill apart is another request, and another control record
      let other = [e {replaceFinal = if replaceFinal e == widest then corners [(c, material 4095, PartialCorner (if c == NorthWest then 14 else 15)) | c ← [NorthWest, NorthEast, SouthEast, SouthWest]] else replaceFinal e} | e ← request]
      (packFunctionRequest palette other /= Just requestBytes', (BS.length <$> packFunctionRequest palette other)) `shouldBe` (True, Just 121)
    it "writes no request of another number of tiles, of one tile twice, out of tile order, or of a cell the palette does not assign" $ do
      let strange = CornerSolid (either (error . show) id (mkMaterialId "ice")) (either (error . show) id (mkCornerMask 15))
      map (packFunctionRequest palette) [[], take 2 request, cycle request, request <> take 1 request, reverse request, take 2 request <> drop 1 (take 2 request), [e {replaceFinal = strange} | e ← request]] `shouldBe` replicate 7 Nothing
    it "refuses a control record whose bytes no writer makes" $ do
      let at i bs = setBytes i bs padded
          refused =
            [ ("two tiles" ∷ String, at 32 (BS.singleton 2))
            , ("one tile twice", at 73 (BS.take 24 (BS.drop 33 padded)))
            , ("a fill with no material", at 57 (be64' 0x1000))
            , ("a count of changed cells that is not the request's", at 153 (BS.singleton 2))
            , ("no output", at 154 (BS.singleton 0))
            , ("sixteen outputs", at 154 (BS.singleton 16))
            , ("a flag of two", at 167 (BS.singleton 2))
            , ("another stage", at 168 (BS.singleton 3))
            , ("a place past the outputs", at 154 (BS.singleton 14))
            , ("complete at a place", at 168 (BS.singleton 2))
            , ("padding", at 191 (BS.singleton 1))
            , ("a fragment short", BS.take 128 padded)
            , ("a fragment over", padded <> BS.replicate 64 0)
            ]
      read' padded `shouldBe` Just control
      [what | (what, bs) ← refused, read' bs /= Nothing] `shouldBe` []
    it "writes every kind of output under its own tree's key, a deletion apart from every record, and refuses the kinds function ground has none of" $ do
      let under tree k = BS.concat [BS.pack [12, tree], k]
          key = runKey 3 (-4) 5
          run = RecRunWith 6 (RunValue (BodyExact widest) (Just pocket))
          runBytes = BS.concat [bias 6, BS.singleton 4, BS.replicate 8 0xFF, BS.singleton 5, bias (-3), bias 7, bias (-1), BS.pack [31, 2, 15], BS.replicate 24 0]
          link tag' = BS.concat [BS.singleton tag', bias (-3), bias 7, bias (-1), BS.replicate 27 0]
          outputs =
            [ (OutputRecord key (Just run), (under 0 (encodeKey key), BS.cons 1 runBytes))
            , (OutputRecord key Nothing, (under 0 (encodeKey key), BS.replicate 4 0))
            , (OutputRecord (KeyLink born) (Just (RecChild pocket)), (under 1 (encodeKey (KeyLink born)), BS.cons 1 (encodeValue cells (RecChild pocket))))
            , (OutputRecord (KeyProcessed region) Nothing, (under 1 (link 6), BS.replicate 4 0))
            , (OutputRecord (KeyWanted region) (Just RecWanted), (under 1 (link 7), BS.pack [1, 0]))
            , (OutputMark region, (under 1 (markK (-3) 7 (-1)), BS.singleton 1))
            , (OutputRecord (KeyTodo 9) (Just (todoRec 1 2 3 1)), (under 2 (be64' 9), BS.concat [BS.singleton 1, bias 1, bias 2, bias 3, BS.singleton 1]))
            ]
      forM_ outputs $ \(output, (k, v)) → do
        (output, encodeFunctionOutput cells output) `shouldBe` (output, Just (k, v))
        (output, decodeFunctionOutput cells k v) `shouldBe` (output, Just output)
        (output, BS.length k <= maxKeyBytes, BS.length v <= maxValueBytes) `shouldBe` (output, True, True)
      let area = KeyArea (tileAt 0 0 0)
          bad =
            [ (under 0 (link 6), BS.replicate 4 0) -- a chunk's key in the runs
            , (under 3 (encodeKey area), BS.replicate 4 0) -- a closure's area
            , (under 1 (encodeKey (KeyLink srcNodeWith)), BS.replicate 4 0) -- a recipe's void
            , (under 2 (BS.take 7 (be64' 9)), BS.replicate 4 0)
            , (under 1 (markK (-3) 7 (-1)), BS.replicate 4 0) -- a mark deleted
            , (under 1 (markK (-3) 7 (-1)), BS.pack [1, 0]) -- a mark that says something
            , (under 0 (encodeKey key), BS.cons 2 runBytes)
            , (under 0 (encodeKey key), BS.append runBytes (BS.singleton 0))
            , (under 0 (encodeKey key), BS.cons 1 (setBytes 9 (BS.pack [0x10, 0]) runBytes)) -- a fill with no material
            , (under 0 (encodeKey key), BS.singleton 0)
            -- a value that names a recipe's void under a key that does not: a run's origin and a component's parent
            , (under 0 (encodeKey key), BS.cons 1 (encodeValue cells (RecRunWith 6 (RunValue (BodyExact widest) (Just srcNodeWith)))))
            , (under 1 (encodeKey (KeyLink born)), BS.cons 1 (encodeValue cells (RecChild srcNodeWith)))
            ]
      [(k, v) | (k, v) ← bad, decodeFunctionOutput cells k v /= Nothing] `shouldBe` []
      map (encodeFunctionOutput cells) [OutputRecord area Nothing, OutputRecord (KeyLink srcNodeWith) Nothing, OutputRecord key (Just (RecRun 5)), OutputRecord key (Just (RecRunWith 6 (RunValue (BodyExact widest) (Just srcNodeWith)))), OutputRecord (KeyLink born) (Just (RecChild srcNodeWith))] `shouldBe` replicate 5 Nothing
    it "is read from a page of a store that takes exact corner contents alone: in any other its keys and entries are malformed" $ do
      let entry' output = maybe (error "no entry") id (encodeFunctionOutput cells output)
          es = maybe (error "no control record") id (encodeFunctionControl palette control) <> [entry' (OutputRecord (runKey 3 (-4) 5) Nothing), entry' (OutputMark region)]
          pageOf ident tree = encodePage ident tree >>= decodePage ident total (PageNo 0)
          bytesOf = either (error . show) id (encodePage identOpen (page es))
          inner k = buildPage 1 7 0 2 (treeCode TreeWork) 1 1 (BS.concat [BS.singleton (fromIntegral (BS.length k)), k, le64' 9, le32' 0])
      pageOf identOpen (page es) `shouldBe` Right (page es)
      decodePage identOpen {siExactCorners = RefuseExactCorners} total (PageNo 0) bytesOf `shouldBe` Left MalformedValue
      [either (const False) (const True) (decodePage ident total (PageNo 0) (inner k)) | ident ← [identOpen, identOpen {siExactCorners = RefuseExactCorners}], (k, _) ← es] `shouldBe` replicate 5 True <> replicate 5 False
      -- one page at a time, a fragment's padding is still checked, and a fragment twice is a page out of order
      let raw entries' = decodePage identOpen total (PageNo 0) (buildPage 1 7 0 1 (treeCode TreeWork) 0 (length entries') (leafPayload entries'))
          fragments = take 3 es
      raw fragments `shouldBe` Right (page fragments)
      raw [(k, if i == 2 then setBytes 63 (BS.singleton 1) v else v) | (i, (k, v)) ← zip [0 ∷ Int ..] fragments] `shouldBe` Left MalformedValue
      raw (take 1 fragments <> fragments) `shouldBe` Left KeyOrder
  describe "a run being rebuilt" $
    it "is refused in a control record when it is exact air, as in a committed run, while a request for air is read" $ do
      let solid = BodyExact (CornerSolid (either (error . show) id (mkMaterialId "m1")) (either (error . show) id (mkCornerMask 15)))
          open body = \p → p {Stored.progressPhase = Stored.Runs Nothing (Just (Stored.Open (columnAt 0 0) 0 1 (Stored.PieceRun (RunValue body Nothing))))}
      palette ← either (fail . show) (pure . snd) (internMaterial (either (error . show) id (mkMaterialId "m1")) emptyPalette)
      controlReads palette id (open (BodyExact Air)) `shouldBe` False
      controlReads palette id (open solid) `shouldBe` True
      controlReads palette id id `shouldBe` True
  describe "what a closure writes" $ do
    it "reads back as it was written: an area, a name a closure gave and a finished obligation" $ do
      let col = columnAt 3 (-4)
          rebuilt = RebuiltNode (Revision 1) (TileCoord (axis 0) (axis 0) (axis 0)) True
          axis = either (error . show) id . axisFromInteger
          storable (key, record) =
            decodeKey (treeOfKey key) (encodeKey key) == Just key
              && decodeValue plainCells key (encodeValue plainCells record) == Just record
          closure =
            [ (KeyArea (TileCoord (axis 0) (axis 0) (axis 0)), RecArea (1, 1, 1) rebuilt)
            , (KeyLink rebuilt, rootRec 1 True)
            , (KeyLink (CellNode col 0), RecChild rebuilt)
            , (runKey 0 0 1, runRecord 2 (RunValue BodyAir (Just rebuilt)))
            , (KeyTodo 0, todoRec 0 0 0 0)
            ]
      filter (not . storable) closure `shouldBe` []
  describe "a present record never encodes to an empty value (an absent read fact IS the empty packed value)" $ do
    -- A window holds a read fact packed: the encoded key and value, and an ABSENT answer (no such record, no such run) as the EMPTY
    -- value. That is only sound while no present record encodes to nothing, so this is pinned over every Record constructor at its
    -- edges, and through the window itself: present and absent answers come back as they went in, whatever their bytes.
    let col = columnAt 3 (-4)
        axis = either (error . show) id . axisFromInteger
        mask n = either (error . show) id (mkCornerMask n)
        nodes = [srcNode 0 0 0, srcNode 1 (-1) 5, srcNode 300 (-300) 70000, RunNode col minBound, RunNode col 0, RunNode col maxBound, CellNode col minBound, CellNode col 0, CellNode col maxBound]
        records =
          [RecRun v | v ← [minBound, -1, 0, 1, maxBound]]
            <> [RecMaskRun v m | v ← [minBound, 1, maxBound], m ← [mask 1, mask 15]]
            <> [rootRec n k | n ← [0, 1, maxBound], k ← [False, True]]
            <> [RecChild n | n ← nodes]
            <> [todoRec x y z d | (x, y, z) ← [(0, 0, 0), (-5, 7, 300)], d ← [0, 1, 255]]
        keys = [runKey 0 0 1, runKey 3 (-4) 0] <> map KeyLink nodes <> [KeyTodo 0, KeyTodo maxBound]
    it "encodes every constructor, at its edges, to at least one byte, and the empty value decodes under no key" $ do
      forM_ records $ \r → (r, BS.null (encodeValue plainCells r)) `shouldBe` (r, False)
      forM_ keys $ \k → decodeValue plainCells k BS.empty `shouldBe` Nothing
    it "returns a present and an absent record through the window as it went in" $ do
      let recKey = KeyLink (srcNode 1 1 1)
          w = windowCheckpoint (factsOf (Fingerprint ident0 1 [] []) [] (ReadSet [(recKey, Just r) | r ← [childRec (srcNode 2 2 2)]] [] [] [] [] [])) (emptyWindow ident0 1)
          wAbsent = windowCheckpoint (factsOf (Fingerprint ident0 1 [] []) [] (ReadSet [(recKey, Nothing)] [] [] [] [] [])) (emptyWindow ident0 1)
      windowReadRecord recKey w `shouldBe` Just (Just (childRec (srcNode 2 2 2)))
      windowReadRecord recKey wAbsent `shouldBe` Just Nothing
      windowReadRecord (KeyLink (srcNode 9 9 9)) w `shouldBe` Nothing
    it "charges the widest answer of every lookup no more than the figure a plan's reads are sized from, and that figure is the widest" $ do
      let wide = srcNode 300 (-300) 70000
          rebuilt = RebuiltNode (Revision maxBound) (TileCoord (axis 1) (axis 2) (axis 3)) True
          at = TileCoord (axis 1) (axis 2) (axis 3)
          bytes reads' = packedReadsBytes (packReads plainCells reads')
          shapes =
            [ ReadSet [(KeyLink wide, Just (RecChild wide))] [] [] [] [] []
            , ReadSet [(KeyTodo maxBound, Just (todoRec 1 2 3 255))] [] [] [] [] []
            , ReadSet [] [] [(at, Just (Area at (9, 9, 9) rebuilt))] [] [] []
            , ReadSet [] [] [] [(Just (KeyLink wide), Just (KeyLink rebuilt, RecChild wide))] [] []
            , ReadSet [] [] [] [(Just (KeyLink wide), Just (KeyLink pocket, D.RecLink (D.LinkChild (born 1)) (D.Ring (Just (born 2)) D.askUp)))] [] []
            , ReadSet [] [] [] [] [((Content, AxisX, True, maxBound), Just maxBound)] []
            ]
          pocket = PocketNode (PocketId (RegionCoord 0 0 0) 0 0 0)
          born n = BornNode (Revision maxBound) (TileCoord (axis n) (axis 2) (axis 3))
      maximum (map bytes shapes) `shouldBe` recordFactBytes
    it "keeps one entry for a lookup of an area: the answer replaces how far the lookup had got" $ do
      let at = TileCoord (axis 1) (axis 2) (axis 3)
          fp = Fingerprint ident0 1 [] []
          part = windowCheckpoint (Facts fp [] (withAreaProgress at (BS.pack [1, 2, 3]) noReadFacts)) (emptyWindow ident0 1)
          whole = windowCheckpoint (factsOf fp [] (ReadSet [] [] [(at, Nothing)] [] [] [])) part
      (windowReadFactCount part, windowAreaProgress at part, windowReadArea at part) `shouldBe` (1, Just (BS.pack [1, 2, 3]), Nothing)
      (windowReadFactCount whole, windowAreaProgress at whole, windowReadArea at whole) `shouldBe` (1, Nothing, Just Nothing)
  describe "the tagged runs and the narrowed cell's void of the first formats" $ do
    let col = columnAt 3 (-4)
        mask n = either (error . show) id (mkCornerMask n)
        key = BS.concat [bias 0, bias 0, bias 5]
        k2 = BS.concat [bias 0, bias 0, bias 20]
        dec t es = decodePage ident0 total (PageNo 0) (buildPage 1 7 0 1 t 0 (length es) (leafPayload es))
        accepted = either (const False) (const True)
    it "writes a mask run in the documented bytes (upper end, the tag 1, the mask) and reads every mask back" $ do
      forM_ [1 .. 15] $ \m →
        forM_ [7, 2 ^ (62 ∷ Int)] $ \hi → do
          encodeValue plainCells (RecMaskRun hi (mask m)) `shouldBe` BS.append (bias (toInteger hi)) (BS.pack [1, fromIntegral m])
          decodeValue plainCells (runKey 3 (-4) 0) (encodeValue plainCells (RecMaskRun hi (mask m))) `shouldBe` Just (RecMaskRun hi (mask m))
      encodeValue plainCells (RecRun 7) `shouldBe` airV 7
    it "round-trips the void of a narrowed cell, as a key and as a child, in the documented bytes" $ do
      encodeKey (KeyLink (CellNode col 5)) `shouldBe` BS.concat [BS.singleton 2, bias 3, bias (-4), bias 5, BS.replicate 27 0]
      decodeKey TreeLinks (encodeKey (KeyLink (CellNode col 5))) `shouldBe` Just (KeyLink (CellNode col 5))
      decodeValue plainCells (KeyLink (RunNode col 0)) (encodeValue plainCells (RecChild (CellNode col 0))) `shouldBe` Just (RecChild (CellNode col 0))
      decodeValue plainCells (KeyLink (CellNode col 0)) (encodeValue plainCells (RecChild (CellNode col 0))) `shouldBe` Nothing
    it "refuses a malformed payload: a zero or out-of-range mask, an unknown tag, a missing or surplus byte" $ do
      let bad v = dec 0 [(key, v)] `shouldBe` Left MalformedValue
      bad (maskV 9 0)
      bad (maskV 9 16)
      bad (maskV 9 255)
      bad (BS.append (bias 9) (BS.pack [2, 1]))
      bad (BS.append (bias 9) (BS.pack [255]))
      bad (BS.append (bias 9) (BS.pack [1]))
      bad (BS.append (bias 9) (BS.pack [0, 1]))
      bad (BS.append (maskV 9 3) (BS.pack [0]))
      bad (maskV 5 3)
      bad (maskV (2 ^ (62 ∷ Int) + 1) 3)
    it "accepts touching runs of different payloads and refuses touching masks of the same one" $ do
      accepted (dec 0 [(key, airV 20), (k2, maskV 25 5)]) `shouldBe` True
      accepted (dec 0 [(key, maskV 20 5), (k2, airV 25)]) `shouldBe` True
      accepted (dec 0 [(key, maskV 20 5), (k2, maskV 25 6)]) `shouldBe` True
      dec 0 [(key, maskV 20 5), (k2, maskV 25 5)] `shouldBe` Left KeyOrder
      accepted (dec 0 [(key, airV 20), (k2, airV 25)]) `shouldBe` True
      -- a gap between equal payloads is legal, and an overlap is refused whatever the payloads
      accepted (dec 0 [(key, maskV 19 5), (k2, maskV 25 5)]) `shouldBe` True
      dec 0 [(key, maskV 21 5), (k2, maskV 25 6)] `shouldBe` Left KeyOrder
      dec 0 [(key, airV 21), (k2, maskV 25 5)] `shouldBe` Left KeyOrder
    it "keeps alternating tags at every level of a column legal, and the pages decode to the records they hold" $ do
      let level n = (BS.concat [bias 0, bias 0, bias n], if even n then airV (n + 1) else maskV (n + 1) 5)
          levels = [level n | n ← [0 .. 30]]
      accepted (dec 0 levels) `shouldBe` True
    it "reads a mask run back through a floor read as the tag it was written with" $ do
      let h0 = newH smallSpec ident0
          d = deltaFor (hStore h0) True False 1 [(runKey 3 (-4) 5, Just (RecMaskRun 9 (mask 5)))]
      Right (Planned plan) ← pure (fillPlan h0 d Ordinary)
      take 1 (plPages plan) `shouldBe` [(PageNo 0, buildPage 1 7 0 1 0 0 1 (leafPayload [(BS.concat [bias 3, bias (-4), bias 5], maskV 9 5)]))]
  describe "revision and version arithmetic" $ do
    it "refuses a revision or version that would wrap, and a delta that names another authority" $ do
      let cfg = either (error . show) id (mkStoreConfig smallSpec)
          roots0 = storeRoots (hStore (newH smallSpec ident0))
          at c k st = roots0 {rHeader = (rHeader roots0) {hAuthority = Authority (ArenaId 1) (Revision c) (Revision k) (Revision st)}}
          store r = storeFromRoots cfg ident0 r
          plan r terrain knowledge =
            let s = store r
                hdr = storeHeader s
                Authority a (Revision c) (Revision k) (Revision st) = hAuthority hdr
                nextA = Authority a (Revision (if terrain then c + 1 else c)) (Revision (if knowledge then k + 1 else k)) (Revision (st + 1))
                d = Delta (hAuthority hdr) hdr {hAuthority = nextA} terrain knowledge 1 [(runKey 0 0 1, Just (runRec 3))]
             in planDelta cfg ident0 r (uncheckedWindow ident0 (rVersion r)) Ordinary d
          is' want p = p `shouldSatisfy` (\x → case x of Refused y → y == want; _ → False)
      is' (Invalid RevisionArithmetic) (plan (at maxBound 0 0) True False)
      is' (Invalid RevisionArithmetic) (plan (at 0 maxBound 0) False True)
      is' (Invalid RevisionArithmetic) (plan (at 0 0 maxBound) False False)
      -- unchanged revisions at their limit do not wrap and the plan proceeds
      plan (at maxBound maxBound 5) False False `shouldSatisfy` (\x → case x of Planned _ → True; _ → False)
      is' (Invalid VersionArithmetic) (plan roots0 {rVersion = maxBound} True False)
      -- a delta that names another incarnation, another base or inconsistent revisions
      let s0 = store roots0
          hdr0 = storeHeader s0
          Authority _ c0 k0 st0 = hAuthority hdr0
          w = [(runKey 0 0 1, Just (runRec 3))]
          other = Authority (ArenaId 9) c0 k0 st0
          stale = Authority (ArenaId 1) (Revision 5) k0 st0
          wrong = Authority (ArenaId 1) c0 k0 (Revision 5)
          go d = planDelta cfg ident0 roots0 (uncheckedWindow ident0 0) Ordinary d
      is' (Invalid ForeignArena) (go (Delta other hdr0 True False 1 w))
      is' (Stale (StaleAuthority stale (hAuthority hdr0))) (go (Delta stale hdr0 True False 1 w))
      is' (Invalid InconsistentRevisions) (go (Delta (hAuthority hdr0) hdr0 {hAuthority = wrong} True False 1 w))
      is' (Invalid InconsistentRevisions) (go (Delta (hAuthority hdr0) hdr0 True False 1 w))
      is' (Invalid (TooManyUpdates 65)) (go (Delta (hAuthority hdr0) hdr0 True False 65 w))
      is' (Stale (StaleWindow 3 0)) (planDelta cfg ident0 roots0 (uncheckedWindow ident0 3) Ordinary (Delta (hAuthority hdr0) hdr0 True False 1 w))
      _ ← pure (Map.empty ∷ Map.Map Int Int)
      pure ()
  describe "exact runs and the voids a replacement names" $ do
    let col = columnAt 3 (-4)
        material n = either (error . show) id (mkMaterialId n)
        pal = either (error . show) snd (internMaterial (material "slab") . snd =<< internMaterial (material "stone") emptyPalette)
        mask n = either (error . show) id (mkCornerMask n)
        stoneSide = CornerSolid (material "stone") (mask 12)
        slabCorner = CornerSolid (material "slab") (mask 9)
        born = BornNode (Revision 3) (tileAt 1 2 3)
        srcFull = srcNodeWith
        origins = [Nothing, Just (RunNode col 0), Just (CellNode col 4), Just born, Just srcFull]
        bodies = [BodyAir, BodyMask (mask 12), BodyExact stoneSide, BodyExact slabCorner, BodySource]
        -- a run that names a node covers one level unless it is air, and a run that only names a node does name one
        runsOf = [RecRunWith (hiOf body origin) (RunValue body origin) | body ← bodies, origin ← origins, not (plain body origin), body /= BodySource || origin /= Nothing]
        hiOf body origin = if body == BodyAir || origin == Nothing then 9 else 6
        plain body origin = origin == Nothing && (body == BodyAir || body == BodyMask (mask 12))
        key = runKey 3 (-4) 5
        cells = storeCells identPal
        -- the same palette in a function source's store, which takes exact corner contents
        identOpen = identPal {siExactCorners = AcceptExactCorners}
        open = storeCells identOpen
        corners cs = either (error . show) id (mkCornerCell [(corner, material name, fill) | (corner, name, fill) ← cs])
        -- a full stone, a partial slab, nothing and a partial stone, clockwise from the north-west, and its lanes as documented
        mixed = corners [(NorthWest, "stone", FullCorner), (NorthEast, "slab", PartialCorner 3), (SouthWest, "stone", PartialCorner 15)]
        mixedBytes = BS.pack [4, 0xf0, 0x01, 0x00, 0x00, 0x30, 0x02, 0x00, 0x01]
        identPal = StoreIdentity (ArenaId 1) 7 pal RefuseExactCorners
    it "round-trips every body with every origin, in at most the bytes a value may hold, and the plain runs keep their documented bytes" $ do
      forM_ runsOf $ \r → do
        let bytes = encodeValue cells r
        (r, BS.length bytes <= maxValueBytes) `shouldBe` (r, True)
        (r, decodeValue cells key bytes) `shouldBe` (r, Just r)
        (r, storableRecord cells r) `shouldBe` (r, True)
      -- the widest run value: an exact cell that names a source component
      BS.length (encodeValue cells (RecRunWith 9 (RunValue (BodyExact slabCorner) (Just srcFull)))) `shouldBe` 64
      encodeValue cells (RecRun 7) `shouldBe` airV 7
      encodeValue cells (RecMaskRun 7 (mask 12)) `shouldBe` maskV 7 12
    it "writes an exact cell as the tag 2 and the palette's three bytes, and the void a run names after it" $ do
      let packed = either (error . show) packedBits (packCell pal stoneSide)
          cellBytes = BS.pack [fromIntegral (packed `shiftR` 16), fromIntegral (packed `shiftR` 8), fromIntegral packed]
      encodeValue cells (RecRunWith 9 (RunValue (BodyExact stoneSide) Nothing)) `shouldBe` BS.concat [bias 9, BS.singleton 2, cellBytes]
      encodeValue cells (RecRunWith 9 (RunValue (BodyExact stoneSide) (Just (RunNode col 0)))) `shouldBe` BS.concat [bias 9, BS.singleton 2, cellBytes, encodeKey (KeyLink (RunNode col 0))]
      encodeValue cells (RecRunWith 9 (RunValue BodySource Nothing)) `shouldBe` BS.append (bias 9) (BS.singleton 3)
    it "writes exact corner contents as the tag 4 and four lanes in a store that takes them, and refuses them in every other and in a build's private records" $ do
      let plainRun = RecRunWith 9 (RunValue (BodyExact mixed) Nothing)
          pocket = PocketNode (PocketId (RegionCoord (-3) 7 (-1)) 31 2 15)
          widest = RecRunWith 6 (RunValue (BodyExact mixed) (Just pocket))
          leaf v = buildPage 1 7 0 1 0 0 1 (leafPayload [(encodeKey key, v)])
      encodeValue open plainRun `shouldBe` BS.append (bias 9) mixedBytes
      -- the widest run value: exact corner contents that name a void, here a pocket
      encodeValue open widest `shouldBe` BS.concat [bias 6, mixedBytes, BS.singleton 5, bias (-3), bias 7, bias (-1), BS.pack [31, 2, 15], BS.replicate 24 0]
      BS.length (encodeValue open widest) `shouldBe` 69
      forM_ [plainRun, widest] $ \r → do
        let page = Page TreeRuns 0 (PageNo 0) (Leaf [(encodeKey key, encodeValue open r)])
        decodeValue open key (encodeValue open r) `shouldBe` Just r
        (encodePage identOpen page >>= decodePage identOpen total (PageNo 0)) `shouldBe` Right page
        -- the same bytes in a store that refuses them are malformed, whatever their checksum, and the record has no form there
        decodePage identPal total (PageNo 0) (leaf (encodeValue open r)) `shouldBe` Left MalformedValue
        (storableRecord open r, storableRecord cells r, decodeValue cells key (encodeValue cells r)) `shouldBe` (True, False, Nothing)
      -- what a cell of one material holds keeps the bytes it has in every store
      forM_ runsOf $ \r → encodeValue open r `shouldBe` encodeValue cells r
      -- a build's private records take none, as an output or as a cell of its request, and one is never read as a deletion
      let output = D.WorkOutput key
          state cell = Stored.WorkState (Stored.ClosureProgress (Authority (ArenaId 1) (Revision 1) (Revision 0) (Revision 1)) [CellReplacement (tileAt 0 0 0) cell Air] Stored.Complete 480 0 0 0 0 0 0 0 0)
          written k record = BS.concat [v | (_, Just v) ← encodeWork pal k (Just record)]
      map (storableWork pal) [Stored.WorkWrites (Just plainRun), state mixed] `shouldBe` [False, False]
      map (storableWork pal) [Stored.WorkWrites Nothing, Stored.WorkWrites (Just (RecRunWith 9 (RunValue (BodyExact stoneSide) Nothing))), state stoneSide] `shouldBe` [True, True, True]
      decodeWork pal output (written output (Stored.WorkWrites (Just plainRun))) `shouldBe` Nothing
      decodeWork pal output (encodeValue open plainRun) `shouldBe` Nothing
      decodeWork pal D.WorkProgress (written D.WorkProgress (state mixed)) `shouldBe` Nothing
    it "refuses corner lanes that are no cell of tag 4: a fill with no material, an index the palette does not assign, no corner, a cell of tag 2, a wrong length" $ do
      let value lanes = BS.concat [bias 6, BS.singleton 4, lanes]
          bad v = (v, decodeValue open key v) `shouldBe` (v, Nothing)
      mapM_ (bad . value . BS.pack)
        [ [0, 0, 0, 0, 0, 0, 0x10, 0x00]
        , [0xf0, 0x01, 0x10, 0x00, 0x30, 0x02, 0x00, 0x01]
        , [0, 0, 0, 0, 0, 0, 0x10, 0x03]
        , replicate 8 0
        , [0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01]
        , [0, 0, 0, 0, 0, 0, 0x00, 0x02]
        ]
      let whole = BS.append (bias 6) mixedBytes
      mapM_ bad [BS.init whole, BS.snoc whole 0, BS.append whole (BS.take 51 (encodeKey (KeyLink srcFull))), BS.concat [bias 9, mixedBytes, encodeKey (KeyLink srcFull)]]
      decodeValue open key whole `shouldBe` Just (RecRunWith 6 (RunValue (BodyExact mixed) Nothing))
    it "writes a pocket of a function source as the tag 5, its region and its first cell, in a key, a child and a run's origin" $ do
      let pocket = PocketNode (PocketId (RegionCoord (-3) 7 (-1)) 31 2 15)
          bytes = BS.concat [BS.singleton 5, bias (-3), bias 7, bias (-1), BS.pack [31, 2, 15], BS.replicate 24 0]
      encodeKey (KeyLink pocket) `shouldBe` bytes
      BS.length bytes `shouldBe` 52
      decodeKey TreeLinks bytes `shouldBe` Just (KeyLink pocket)
      -- a nonzero pad byte is refused
      decodeKey TreeLinks (BS.snoc (BS.init bytes) 1) `shouldBe` Nothing
      decodeValue cells (KeyLink (RunNode col 7)) (encodeValue cells (RecChild pocket)) `shouldBe` Just (RecChild pocket)
      decodeValue cells (KeyLink pocket) (encodeValue cells (RecChild born)) `shouldBe` Just (RecChild born)
      let origin = RecRunWith 6 (RunValue (BodyExact stoneSide) (Just pocket))
      decodeValue cells key (encodeValue cells origin) `shouldBe` Just origin
      -- an exact cell naming a pocket fits the bytes a value may hold
      (BS.length (encodeValue cells origin) <= maxValueBytes) `shouldBe` True
    it "refuses a pocket whose first cell is outside its chunk or whose region is outside the supported tiles, in a key, a child and a run's origin" $ do
      let named region level y x = BS.concat [BS.singleton 5, BS.concat (map bias region), BS.pack [level, y, x], BS.replicate 24 0]
          far = 2 ^ (58 ∷ Int)
          bad = [named [0, 0, 0] 32 0 0, named [0, 0, 0] 0 16 0, named [0, 0, 0] 0 0 16, named [far, 0, 0] 0 0 0, named [0, negate far - 1, 0] 0 0 0, named [0, 0, 2 ^ (57 ∷ Int)] 0 0 0]
      forM_ bad $ \k → do
        (k, decodeKey TreeLinks k) `shouldBe` (k, Nothing)
        (k, decodeValue cells (KeyLink (RunNode col 7)) (BS.cons 1 k)) `shouldBe` (k, Nothing)
        (k, decodeValue cells key (BS.append (encodeValue cells (RecRunWith 6 (RunValue (BodyExact stoneSide) Nothing))) k)) `shouldBe` (k, Nothing)
      -- the same bytes at the edges that are inside decode
      forM_ [named [0, 0, 0] 31 15 15, named [far - 1, negate far, 2 ^ (57 ∷ Int) - 1] 0 0 0] $ \k → fmap (const ()) (decodeKey TreeLinks k) `shouldBe` Just ()
      -- open sky is never a record: no value naming it is storable
      storableRecord cells (RecChild SkyNode) `shouldBe` False
      storableRecord cells (RecRunWith 9 (RunValue BodyAir (Just SkyNode))) `shouldBe` False
    it "orders pocket keys after every other node and among themselves as their names, across negative and positive regions" $ do
      let pockets = [PocketNode (PocketId (RegionCoord rx ry rz) l y x) | rx ← [-2, 0, 3], ry ← [-1, 1], rz ← [-4, 0, 2], (l, y, x) ← [(0, 0, 0), (0, 0, 15), (0, 15, 0), (31, 0, 0)]]
          others = [RunNode col 9, CellNode col 9, srcFull, born]
          keys = map KeyLink (others <> pockets)
      map snd (sort [(encodeKey k, k) | k ← keys]) `shouldBe` sort keys
      -- every name has its own bytes
      length (nubOrd' (map encodeKey keys)) `shouldBe` length keys
    it "writes a born void as the tag 3, its revision and its cell, and orders it after every other node" $ do
      encodeKey (KeyLink born) `shouldBe` BS.concat [BS.singleton 3, be64' 3, BS.concat [bias 1, bias 2, bias 3], BS.replicate 19 0]
      -- padded to a source node's width, so link keys have two lengths only, and the padding is zero
      BS.length (encodeKey (KeyLink born)) `shouldBe` BS.length (encodeKey (KeyLink srcFull))
      decodeKey TreeLinks (BS.snoc (BS.init (encodeKey (KeyLink born))) 1) `shouldBe` Nothing
      decodeKey TreeLinks (encodeKey (KeyLink born)) `shouldBe` Just (KeyLink born)
      forM_ [RunNode col 9, CellNode col 9, srcNodeWith] $ \other → (encodeKey (KeyLink other) < encodeKey (KeyLink born)) `shouldBe` True
      (encodeKey (KeyLink (BornNode (Revision 3) (tileAt 1 2 3))) < encodeKey (KeyLink (BornNode (Revision 4) (tileAt 0 0 0)))) `shouldBe` True
      decodeValue cells (KeyLink (RunNode col 7)) (encodeValue cells (RecChild born)) `shouldBe` Just (RecChild born)
    it "refuses every word of the retired side family at palette index 1, in a run and in a work record, and keeps the same bits with the tag set" $ do
      -- the stone corner of mask 12 is the three bytes 01 00 1C; with the tag clear those are the retired side words 0x10 to 0x1F
      let stoneBits = BS.pack [0x01, 0x00, 0x1c]
          legacy w bytes = let (ahead, rest) = BS.breakSubstring stoneBits bytes in BS.concat [ahead, BS.pack [0x00, 0x00, w], BS.drop 3 rest]
          run = encodeValue cells (RecRunWith 9 (RunValue (BodyExact stoneSide) Nothing))
          fullStone = CornerSolid (material "stone") (mask 15)
          record cell = Stored.ClosureProgress (Authority (ArenaId 1) (Revision 1) (Revision 0) (Revision 1)) [CellReplacement (tileAt 0 0 0) cell Air] Stored.Complete 480 0 0 0 0 0 0 0 0
          work cell = BS.concat [v | (_, Just v) ← encodeWork pal D.WorkProgress (Just (Stored.WorkState (record cell)))]
      BS.isInfixOf stoneBits run `shouldBe` True
      BS.isInfixOf stoneBits (work stoneSide) `shouldBe` True
      decodeValue cells key run `shouldBe` Just (RecRunWith 9 (RunValue (BodyExact stoneSide) Nothing))
      decodeWork pal D.WorkProgress (work stoneSide) `shouldBe` Just (Stored.WorkState (record stoneSide))
      forM_ [0x10 .. 0x1f] $ \w → do
        decodeValue cells key (legacy w run) `shouldBe` Nothing
        decodeWork pal D.WorkProgress (legacy w (work stoneSide)) `shouldBe` Nothing
      -- mask 15 is the highest word of the family's range with the tag set, and it is a corner
      decodeValue cells key (encodeValue cells (RecRunWith 9 (RunValue (BodyExact fullStone) Nothing))) `shouldBe` Just (RecRunWith 9 (RunValue (BodyExact fullStone) Nothing))
      BS.isInfixOf (BS.pack [0x01, 0x00, 0x1f]) (encodeValue cells (RecRunWith 9 (RunValue (BodyExact fullStone) Nothing))) `shouldBe` True
      -- and a stored request cell holds those same three bytes, at the position the mask 12 cell held: only the cell's bytes differ
      let fullBits = BS.pack [0x01, 0x00, 0x1f]
          (leading, trailing) = BS.breakSubstring stoneBits (work stoneSide)
      work fullStone `shouldBe` BS.concat [leading, fullBits, BS.drop 3 trailing]
      decodeWork pal D.WorkProgress (BS.concat [leading, fullBits, BS.drop 3 trailing]) `shouldBe` Just (Stored.WorkState (record fullStone))
    it "refuses what no run holds: a cell of a material the palette does not assign, air, a bare tag, a malformed cell or origin" $ do
      let other = CornerSolid (material "ice") (mask 12)
          exact c = RecRunWith 9 (RunValue (BodyExact c) Nothing)
          bad v = decodeValue cells key v `shouldBe` Nothing
      storableRecord cells (exact other) `shouldBe` False
      storableRecord cells (exact Air) `shouldBe` False
      decodeValue cells key (encodeValue cells (exact other)) `shouldBe` Nothing
      -- an index the palette does not assign, a non-canonical air, a corner of mask zero, bits above the corner tag
      bad (BS.concat [bias 9, BS.pack [2, 0x01, 0x00, 0x3f]])
      bad (BS.concat [bias 9, BS.pack [2, 0, 0, 0]])
      bad (BS.concat [bias 9, BS.pack [2, 0x01, 0x00, 0x00]])
      bad (BS.concat [bias 9, BS.pack [2, 0x02, 0x00, 0x10]])
      -- a tag this store does not take, one past the last, a missing cell, a mask of zero or past 15, a surplus byte that is not a node, a truncated node
      bad (BS.append (bias 9) mixedBytes)
      bad (BS.concat [bias 9, BS.singleton 5])
      bad (BS.concat [bias 9, BS.pack [2, 0, 0]])
      bad (maskV 9 0)
      bad (maskV 9 16)
      bad (BS.snoc (airV 9) 7)
      bad (BS.append (airV 9) (BS.take 20 (encodeKey (KeyLink (RunNode col 0)))))
      -- a run the model cannot hold: only a node names a void and it names one, a run that names a node covers one level unless it is air
      bad (BS.append (bias 6) (BS.singleton 3))
      bad (BS.concat [bias 9, BS.singleton 3, encodeKey (KeyLink (RunNode col 0))])
      bad (BS.concat [bias 9, BS.pack [1, 12], encodeKey (KeyLink (RunNode col 0))])
      bad (encodeValue cells (RecRunWith 9 (RunValue (BodyExact stoneSide) (Just born))))
      decodeValue cells key (encodeValue cells (RecRunWith 9 (RunValue BodyAir (Just born)))) `shouldBe` Just (RecRunWith 9 (RunValue BodyAir (Just born)))
    it "joins touching runs only where the model does: runs of one value that name no void, and air runs that name one void" $ do
      let leaf rs = buildPage 1 7 0 1 0 0 (length rs) (leafPayload [(BS.concat [bias 3, bias (-4), bias lo], encodeValue cells r) | (lo, r) ← rs])
          decPal = decodePage identPal total (PageNo 0)
          exactAt hi o = RecRunWith hi (RunValue (BodyExact stoneSide) o)
          airAt hi o = RecRunWith hi (RunValue BodyAir (Just o))
          accepted' = either (const False) (const True)
          void = RunNode col 0
      -- two cells, or one cell and two voids: different runs, valid
      accepted' (decPal (leaf [(5, exactAt 6 (Just void)), (6, exactAt 7 (Just (CellNode col 6)))])) `shouldBe` True
      accepted' (decPal (leaf [(5, exactAt 6 Nothing), (6, exactAt 7 (Just (CellNode col 6)))])) `shouldBe` True
      accepted' (decPal (leaf [(5, exactAt 6 Nothing), (6, RecRunWith 8 (RunValue (BodyExact slabCorner) Nothing))])) `shouldBe` True
      -- two partial fills of one known void: each covers one level, so they stay two runs and are valid (the model keeps them apart)
      accepted' (decPal (leaf [(5, exactAt 6 (Just void)), (6, exactAt 7 (Just void))])) `shouldBe` True
      -- one cell and no void: one run left unjoined
      decPal (leaf [(5, exactAt 6 Nothing), (6, exactAt 8 Nothing)]) `shouldBe` Left KeyOrder
      -- exact corner contents join by the same rule: runs that differ in one corner's fill alone stay two, equal ones are one left unjoined
      let refilled = corners [(NorthWest, "stone", FullCorner), (NorthEast, "slab", PartialCorner 4), (SouthWest, "stone", PartialCorner 15)]
          ofCorners cs = decodePage identOpen total (PageNo 0) (buildPage 1 7 0 1 0 0 (length cs) (leafPayload [(BS.concat [bias 3, bias (-4), bias lo], encodeValue open (RecRunWith hi (RunValue (BodyExact c) Nothing))) | (lo, hi, c) ← cs]))
      accepted' (ofCorners [(5, 6, mixed), (6, 8, refilled)]) `shouldBe` True
      ofCorners [(5, 6, mixed), (6, 8, mixed)] `shouldBe` Left KeyOrder
      -- two air runs that name one void are one run, and two that name different voids are not
      decPal (leaf [(5, airAt 6 void), (6, airAt 8 void)]) `shouldBe` Left KeyOrder
      accepted' (decPal (leaf [(5, airAt 6 void), (6, airAt 8 (CellNode col 6))])) `shouldBe` True
      -- overlapping runs are refused whatever they hold
      decPal (leaf [(5, exactAt 7 Nothing), (6, RecRunWith 8 (RunValue (BodyExact slabCorner) Nothing))]) `shouldBe` Left KeyOrder
      -- a page that names an index the arena's palette does not assign is a malformed value, whatever its checksum says
      decodePage ident0 total (PageNo 0) (leaf [(5, exactAt 6 Nothing)]) `shouldBe` Left MalformedValue
    it "refuses a write of an exact cell the palette does not assign, with a typed result and nothing written" $ do
      let cfg = either (error . show) id (mkStoreConfig smallSpec)
          roots0 = storeRoots (hStore (newH smallSpec identPal))
          hdr0 = rHeader roots0
          Authority a c0 k0 st0 = hAuthority hdr0
          next = Authority a (Revision (let Revision n = c0 in n + 1)) k0 (Revision (let Revision n = st0 in n + 1))
          go writes = planDelta cfg identPal roots0 (uncheckedWindow identPal 0) Ordinary (Delta (hAuthority hdr0) hdr0 {hAuthority = next, hReplaced = True} True False 1 writes)
          refused p = p `shouldSatisfy` (\x → case x of Refused (Invalid UnsupportedRecordKind) → True; _ → False)
          planned p = p `shouldSatisfy` (\x → case x of Planned _ → True; _ → False)
          -- the delta's header holds content revision c0 + 1: a void born then is one its reads accept, one born after is not
          Revision c1 = authContent next
          bornAt n = BornNode (Revision n) (tileAt 1 2 3)
          rebuilt = RebuiltNode (Revision c1) (tileAt 1 2 3) True
          h0 = newH smallSpec identPal
          -- a write its reads would refuse is refused through a commit too, and leaves the store's version and roots as they were
          unchanged writes = case commitDelta h0 Ordinary (Delta (hAuthority hdr0) hdr0 {hAuthority = next, hReplaced = True} True False 1 writes) of
            Right (h', Refusal' (Invalid UnsupportedRecordKind)) → (storeVersion (hStore h'), storeRoots (hStore h')) `shouldBe` (storeVersion (hStore h0), storeRoots (hStore h0))
            other → expectationFailure ("not refused: " <> show (fmap snd other))
      planned (go [(KeyRun col 5, Just (RecRunWith 6 (RunValue (BodyExact stoneSide) (Just (bornAt c1)))))])
      planned (go [(KeyLink (bornAt c1), Just (RecRoot (Root 1 True)))])
      refused (go [(KeyRun col 5, Just (RecRunWith 9 (RunValue (BodyExact (CornerSolid (material "ice") (mask 12))) Nothing)))])
      -- exact corner contents are planned by the store that takes them alone, and there too only of materials the palette assigns; a window of
      -- the one is refused by the other
      let holds cell = [(KeyRun col 5, Just (RecRunWith 9 (RunValue (BodyExact cell) Nothing)))]
          goOpen window = planDelta cfg identOpen roots0 window Ordinary . Delta (hAuthority hdr0) hdr0 {hAuthority = next, hReplaced = True} True False 1
      refused (go (holds mixed)) >> unchanged (holds mixed)
      planned (goOpen (uncheckedWindow identOpen 0) (holds mixed))
      refused (goOpen (uncheckedWindow identOpen 0) (holds (corners [(NorthWest, "ice", PartialCorner 1)])))
      -- nor of a history only a recipe has: a run naming a compiled component's void, or any after a closure
      refused (goOpen (uncheckedWindow identOpen 0) [(KeyRun col 5, Just (RecRunWith 6 (RunValue (BodyExact mixed) (Just srcFull))))])
      [recordAllowed hdr0 {hAuthority = next, hReplaced = True, hRebuilt = closed} key (RecRunWith 6 (RunValue (BodyExact cell) Nothing)) | closed ← [False, True], cell ← [stoneSide, mixed]] `shouldBe` [True, True, True, False]
      goOpen (uncheckedWindow identPal 0) (holds mixed) `shouldBe` Refused (Stale ForeignWindow)
      -- every write is held to the rule its reads hold records to, whatever its kind: a run naming a later-born void, a link key of a
      -- later-born void, and a run naming a rebuilt node in a history that holds no closure
      forM_
        [ [(KeyRun col 5, Just (RecRunWith 6 (RunValue (BodyExact stoneSide) (Just (bornAt (c1 + 1))))))]
        , [(KeyLink (bornAt (c1 + 1)), Just (RecRoot (Root 1 True)))]
        , [(KeyRun col 5, Just (RecRunWith 6 (RunValue (BodyExact stoneSide) (Just rebuilt))))]
        ]
        $ \writes → refused (go writes) >> unchanged writes
    it "refuses a header that says its history holds a closure, even with no write" $ do
      let cfg = either (error . show) id (mkStoreConfig smallSpec)
          roots0 = storeRoots (hStore (newH smallSpec identPal))
          hdr0 = rHeader roots0
          Authority a c0 k0 st0 = hAuthority hdr0
          next = Authority a (Revision (let Revision n = c0 in n + 1)) k0 (Revision (let Revision n = st0 in n + 1))
          go header = planDelta cfg identPal roots0 (uncheckedWindow identPal 0) Ordinary (Delta (hAuthority hdr0) header True False 1 [])
          refused p = p `shouldSatisfy` (\x → case x of Refused (Invalid UnsupportedRecordKind) → True; _ → False)
      refused (go hdr0 {hAuthority = next, hRebuilt = True})
      refused (go hdr0 {hAuthority = next, hConsumed = 1})
    it "returns a present and an absent answer of every kind of lookup through the window as they went in" $ do
      let recKey = KeyLink (srcNode 1 1 1)
          floors =
            [ ((col, 0), Just (fromInteger levelMin, fromInteger levelMaxExclusive, RunValue BodyAir Nothing))
            , ((col, 1), Just (0, 1, RunValue (BodyExact stoneSide) (Just (RunNode col 0))))
            , ((col, 2), Nothing)
            , ((col, 4), Just (-3, 8, RunValue (BodyMask (mask 1)) Nothing))
            , ((col, 5), Just (2, 3, RunValue (BodyExact slabCorner) (Just srcFull)))
            , ((col, 6), Just (2, 3, RunValue BodySource (Just born)))
            ]
          made = RebuiltNode (Revision 3) (tileAt 1 2 3) True
          area = Area (tileAt 1 2 3) (4, 5, 6) made
          areas = [(tileAt 2 3 4, Just area), (tileAt 9 9 9, Nothing)]
          nexts =
            [ (Nothing, Just (KeyRun col 5, RecRunWith 6 (RunValue (BodyExact stoneSide) (Just srcFull))))
            , (Just (KeyRun col 5), Just (KeyLink srcFull, RecChild made))
            , (Just (KeyTodo 4), Just (KeyArea (tileAt 1 2 3), RecArea (4, 5, 6) made))
            , (Just (KeyArea (tileAt 1 2 3)), Nothing)
            ]
          bounds = [((kind, axis, up, v), a) | kind ← [Content, Name], axis ← [AxisX, AxisZ], (up, v, a) ← [(True, -4, Just 7), (False, -4, Just (-9)), (True, 7, Nothing)]]
          facts = factsOf (Fingerprint identPal 1 [] []) [] (ReadSet [(recKey, Nothing)] floors areas nexts bounds [])
          wAbsent = windowCheckpoint facts (emptyWindow identPal 1)
          wOther = windowCheckpoint facts (emptyWindow ident0 1)
      forM_ floors $ \(q, a) → windowReadFloor q wAbsent `shouldBe` Just a
      windowReadFloor (col, 3) wAbsent `shouldBe` Nothing
      forM_ areas $ \(t, a) → windowReadArea t wAbsent `shouldBe` Just a
      forM_ nexts $ \(k, a) → windowReadNext k wAbsent `shouldBe` Just a
      forM_ bounds $ \((kind, axis, up, v), a) → windowReadBound kind axis up v wAbsent `shouldBe` Just a
      windowReadArea (tileAt 1 1 1) wAbsent `shouldBe` Nothing
      -- a window made for another palette does not know an answer it cannot read back
      windowReadFloor (col, 1) wOther `shouldBe` Nothing
  where
    srcNodeWith = SrcNode (maybe (error "key") id (mkComponentKey (tileAt 1 2 3) [(AxisX, ax (-7)), (AxisZ, ax 10)]))
    ax = either (error . show) id . axisFromInteger
    sortOn' = sort

nubOrd' ∷ Ord a ⇒ [a] → [a]
nubOrd' = Map.keys . Map.fromList . map (\a → (a, ()))
