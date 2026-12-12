-- | A function source's records in the page-resident store: the processed and wanted chunks, the chunk obligations and the
-- rings, asks and lists of owed members, in their page bytes, and the plans that write them ('planChunk', 'planDiscovery').
--
-- The ground is a small labelled generator stated here cell by cell and built through the kernel's public interface. Every
-- expected answer is a value stated beside it or the answer of the no-store model ('Retained') run over the same chunks. The
-- examples assert outcomes, never an order, a time or a step count.
module Test.TerrainRuntime.Store.FunctionRecords
  ( spec

    -- * The caves of the examples, which the store's bounds read too ("Test.TerrainRuntime.Store.Bounds")
  , Region
  , regionAt
  , caveEnv
  , stageThrough
  , drainThrough
  ) where

import Control.Monad (foldM, forM, forM_)
import Data.Bits ((.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.List (group)
import qualified Data.Set as Set
import Data.Word (Word64, Word8)
import Hetoimasia.Terrain.Cell (Column (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..), packChunk, withGenerated)
import Hetoimasia.Terrain.Pockets (PocketId (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Body (..), Page (..), decodePage, encodePage)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Plan as Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeKey, decodeValue, encodeKey, encodeValue, treeOfKey)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Roots (..), cfgUsablePages, mkStoreConfig)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Test.Hspec
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead, le16', le32', le64', refCrc32c)
import Test.TerrainRuntime.Store.Scenes (envFor, limitsWith, twoOpenings)

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

-- ---------------------------------------------------------------------------
-- The caves

-- | The examples' chunks, by region.
type Region = (Integer, Integer, Integer)

regionAt ∷ Region → RegionCoord
regionAt (x, y, z) = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

-- | The air carved out of the rock, all in the row y 5: a tunnel at level 40 from x 8 to 40 across chunks (0, 0, 1), (1, 0, 1)
-- and (2, 0, 1); a shaft at each end, columns x 8 and x 40, from the floor of those chunks (level 32) up to a second tunnel at
-- level 70 across (0, 0, 2), (1, 0, 2) and (2, 0, 2); a shaft at x 24 from that tunnel up to the open sky of its column, which
-- begins at level 80; and a shaft at x 36 up to the top of (2, 0, 2), level 95. The caves are one cave, hidden until the chunk
-- (1, 0, 2) holding the shaft to the sky is processed. Below the floors of the end shafts, chunks (0, 0, 0) and (2, 0, 0) are
-- solid rock.
caveCells ∷ [(Integer, Integer, Integer)]
caveCells =
  [(x, 5, 40) | x ← [8 .. 40]]
    <> [(8, 5, z) | z ← [32 .. 70]]
    <> [(40, 5, z) | z ← [32 .. 70]]
    <> [(x, 5, 70) | x ← [8 .. 40]]
    <> [(24, 5, z) | z ← [71 .. 79]]
    <> [(36, 5, z) | z ← [71 .. 95]]

-- | The sky level of a column: 80 over the shaft at (24, 5), 110 elsewhere.
skyOf ∷ Integer → Integer → Integer
skyOf x y = if (x, y) == (24, 5) then 80 else 110

-- | The generator, whose one material, the unit, is named stone: rock below level 0, the carved cells and everything from the sky level up air, rock everywhere else up to the
-- highest level, 160.
caveSpec ∷ GeneratorSpec ()
caveSpec =
  GeneratorSpec
    { genMaterialName = const "stone"
    , genBelowMaterial = ()
    , genLowest = 0
    , genHighest = 160
    , genSkyLevel = \(Column x y) → skyOf (toInteger (axisValue x)) (toInteger (axisValue y))
    , genChunk = chunk
    }
  where
    carved = Set.fromList caveCells
    solid x y z = z < 0 || not (z >= skyOf x y || z >= 160 || Set.member (x, y, z) carved)
    chunk (RegionCoord rx ry rz) lx ly =
      let x = toInteger rx * 16 + toInteger lx
          y = toInteger ry * 16 + toInteger ly
          base = toInteger rz * 32
       in [ if rock then SolidStretch (fromIntegral (length levels)) () FullBlock else AirStretch (fromIntegral (length levels))
          | levels@(rock : _) ← group [solid x y z | z ← [base .. base + 31]]
          ]

-- | The six chunks of the caves, the chunk that reaches the sky last.
caveChunks ∷ [Region]
caveChunks = [(0, 0, 1), (1, 0, 1), (2, 0, 1), (0, 0, 2), (2, 0, 2), (1, 0, 2)]

-- | The same chunks in another order, the chunk that reaches the sky first.
otherOrder ∷ [Region]
otherOrder = [(1, 0, 2), (2, 0, 1), (0, 0, 2), (2, 0, 2), (1, 0, 1), (0, 0, 1)]

-- | Solid rock far from the caves, which nothing asks for, and a chunk of open air above every sky level.
farRock, openAir ∷ Region
farRock = (5, 0, 0)
openAir = (5, 0, 4)

-- | Every chunk the examples supply: the caves' chunks and those around them from level 0 to 127, which the queries of the cells on
-- the caves' boundary read, and the two far chunks.
caveGround ∷ [Region]
caveGround = [(x, y, z) | x ← [-1 .. 3], y ← [-1 .. 1], z ← [0 .. 3]] <> [farRock, openAir]

-- | The environment of the caves with these chunks supplied as ground, under limits of a batch of this many updates.
envOf ∷ Integer → [Region] → Env
envOf batch regions =
  withGenerated caveSpec (error . ("the source was refused: " <>) . show) $ \g →
    mkFunctionEnv (limitsWith batch) g (foldr (withChunk . groundChunk g . either (error . show) id . packChunk g . regionAt) noGround regions)

-- | The environment with every chunk supplied, batches of up to 64 updates.
caveEnv ∷ Env
caveEnv = envOf 64 caveGround

-- ---------------------------------------------------------------------------
-- The store and the model

-- | Process a chunk through the store's planner, committing what it plans.
stageThrough ∷ Env → H → Region → Either String H
stageThrough env h region = do
  (p, _, _) ← fillRetry h (\w → planChunk env (hStore h) w (regionAt region))
  case p of
    Planned plan → commitPlan h plan >>= foldHeld
    NoWork → Right h
    other → Left ("processing " <> show region <> ": " <> take 300 (show other))

-- | One discovery batch through the store's planner: the store after it, or nothing when there is no work.
batchThrough ∷ Env → H → Either String (Maybe H)
batchThrough env h = do
  (p, _, _) ← fillRetry h (planDiscovery env (hStore h))
  case p of
    Planned plan → Just <$> (commitPlan h plan >>= foldHeld)
    NoWork → Right Nothing
    other → Left ("a batch: " <> take 300 (show other))

-- | Batches through the store until no obligation remains.
drainThrough ∷ Env → H → Either String H
drainThrough env = go (0 ∷ Int)
  where
    go n h
      | n > 2000 = Left "the store's discovery did not drain"
      | otherwise = batchThrough env h >>= maybe (Right h) (go (n + 1))

-- | Process a chunk in the model.
stageModel ∷ Env → Retained → Region → Either String Retained
stageModel env r region = case stageChunk env (retainedHeader r) (retainedProvider r) (allowanceOf (envLimits env)) (regionAt region) of
  Right (ChunkStaged c) → either (Left . show) Right (applyCandidate c r)
  Right ChunkUnchanged → Right r
  other → Left ("the model processing " <> show region <> ": " <> show other)

-- | One batch in the model, or nothing when there is no work.
batchModel ∷ Env → Retained → Either String (Maybe Retained)
batchModel env r = case stepDiscovery env (retainedHeader r) (retainedProvider r) (allowanceOf (envLimits env)) of
  Right Idle → Right Nothing
  Right (Progress c _) → Just <$> either (Left . show) Right (applyCandidate c r)
  other → Left ("the model's batch: " <> show other)

drainModel ∷ Env → Retained → Either String Retained
drainModel env = go (0 ∷ Int)
  where
    go n r
      | n > 2000 = Left "the model's discovery did not drain"
      | otherwise = batchModel env r >>= maybe (Right r) (go (n + 1))

freshModel ∷ Retained
freshModel = newRetained (ArenaId 1)

-- | Answers through the store, one window kept from each query to the next and filled from the disk as the provider asks.
answersThrough ∷ H → [Provider → Observed a] → Either String [a]
answersThrough h queries = reverse . fst <$> foldM one ([], storeWindow (hStore h)) queries
  where
    one (acc, w) q = (\(a, w') → (a : acc, w')) <$> answerThrough h w q

answerThrough ∷ H → Window → (Provider → Observed a) → Either String (a, Window)
answerThrough h = go (0 ∷ Int)
  where
    go n w q
      | n > 500 = Left "a query did not settle"
      | otherwise = do
          prov ← either (Left . show) Right (providerAt (hStore h) w)
          case observedValue (q prov) of
            Right a → Right (a, w)
            Left (MissingRecord asked) → loadFor h w asked >>= \w' → go (n + 1) w' q
            Left other → Left ("a query through the store: " <> show other)

-- | A provider's own answer through the store, from its committed window, the window filled from the disk as it asks.
fetchThrough ∷ H → (Provider → Fetch a) → Either String (Fetch a)
fetchThrough h q = go (0 ∷ Int) (storeWindow (hStore h))
  where
    go n w
      | n > 500 = Left "a lookup did not settle"
      | otherwise = do
          prov ← either (Left . show) Right (providerAt (hStore h) w)
          case q prov of
            Unavailable asked → loadFor h w asked >>= go (n + 1)
            answer → Right answer

-- | The window with the page a lookup asked for read from the disk.
loadFor ∷ H → Window → Lookup → Either String Window
loadFor h w asked = case missingAt (hStore h) w asked of
  Right (Right (Just p)) → case diskRead (hDisk h) p of
    Nothing → Left ("page not on disk: " <> show p)
    Just bs → either (Left . show) Right (windowInsert (cfgUsablePages (hCfg h)) p bs w)
  other → Left ("a missing record named no page: " <> show (asked, other))

answersModel ∷ Retained → [Provider → Observed a] → Either String [a]
answersModel r = traverse (\q → either (Left . ("a query of the model: " <>) . show) Right (observedValue (q (retainedProvider r))))

-- | The wanted pages of one through a provider-answering function, each page asked from where the one before ended.
wantedPages ∷ (Maybe RegionCoord → Either String WantedPage) → Either String [WantedPage]
wantedPages ask = go (0 ∷ Int) Nothing
  where
    go n from
      | n > 64 = Left "the wanted pages did not end"
      | otherwise = do
          page ← ask from
          case (wantedChunks page, wantedAfter page) of
            ([], _) → Right [page]
            (_, Nothing) → Right [page]
            (_, next) → (page :) <$> go (n + 1) next

-- | Every cell of the six chunks of the caves.
caveTiles ∷ [TileCoord]
caveTiles = [tileAt x y z | x ← [0 .. 47], y ← [0 .. 15], z ← [32 .. 95]]

-- ---------------------------------------------------------------------------
-- Page bytes

-- | A one-entry leaf page of a tree, built from the documented layout alone.
leafPage ∷ Word8 → (ByteString, ByteString) → ByteString
leafPage tree (k, v) =
  let payload = BS.concat [BS.pack [fromIntegral (BS.length k), fromIntegral (BS.length v)], k, v]
      used = 40 + BS.length payload
      header = BS.concat [BC.pack "HTRP", le16' 6, BS.pack [1, tree], le64' 1, le64' 7, le64' 5, BS.pack [0, 0], le16' 1, le16' (fromIntegral used), le16' 0]
      unsealed = BS.concat [header, payload, BS.replicate (4092 - used) 0]
   in BS.append unsealed (le32' (refCrc32c unsealed))

-- | What the page codec makes of a one-entry leaf page.
decodedLeaf ∷ Word8 → (ByteString, ByteString) → Either PageError Page
decodedLeaf tree entry = decodePage ident0 16128 (PageNo 5) (leafPage tree entry)

-- | An order-preserving signed 64-bit field.
bias ∷ Integer → ByteString
bias n = BS.pack [fromIntegral (w `div` (256 ^ i)) | i ← [7, 6 .. 0 ∷ Int]]
  where
    w = fromInteger (n + 2 ^ (63 ∷ Int)) ∷ Word64

spec ∷ Spec
spec = describe "a function source's records in the store" $ do
  it "writes each new key and value in its stated bytes through a page within the 72-byte limit, refuses 73 bytes and one malformed form of each, and plans every new kind" $ do
    let region = RegionCoord 3 (-4) 1
        regionBytes = BS.concat [bias 3, bias (-4), bias 1]
        pocket = PocketNode (PocketId region 31 2 15)
        run = RunNode (columnAt 3 (-4)) 40
        cell = CellNode (columnAt 3 (-4)) 41
        born n = BornNode (Revision n) (tileAt 3 (-4) 41)
        -- a state its updates reach: it settles the bottom, compares north and east, has cleared north and is at the last of the
        -- east wall's 512 cells
        chunkTodo = ChunkTodo region 0x86 0x04 511
        -- each record, the bytes its value takes and its tree's code
        records =
          [ (KeyProcessed region, RecProcessed 63, 1)
          , (KeyWanted region, RecWanted, 1)
          , (KeyLink pocket, RecLink (LinkRoot (Root 1 True)) (Ring Nothing askDown), 11)
          , (KeyLink pocket, RecLink (LinkRoot (Root 3 False)) (Ring (Just run) askUp), 36)
          , (KeyLink run, RecLink (LinkChild pocket) (Ring (Just cell) 0), 55)
          , (KeyLink pocket, RecLink (LinkChild (born 2)) (Ring (Just (born 3)) (askUp .|. askDown)), 68)
          , (KeyTodo 5, RecChunkTodo chunkTodo, 29)
          , (KeyTodo 6, RecOwed (OwnEdit (Todo (tileAt 3 (-4) 41) 3)) pocket, 54)
          , (KeyTodo 7, RecOwed (OwnChunk chunkTodo) (born 2), 62)
          , (KeyTodo 8, RecOwed OwnDone cell, 26)
          ]
        throughPage (key, record) = do
          bytes ← encodePage ident0 (Page (treeOfKey key) 0 (PageNo 5) (Leaf [(encodeKey key, encodeValue emptyPaletteOf record)]))
          Page _ _ _ body ← decodePage ident0 16128 (PageNo 5) bytes
          pure body
        emptyPaletteOf = siPalette ident0
    maxValueBytes `shouldBe` 72
    forM_ records $ \(key, record, len) → do
      let k = encodeKey key
          v = encodeValue emptyPaletteOf record
      (key, BS.length k, BS.length v) `shouldBe` (key, if treeOfKey key == TreeTodo then 8 else 52, len)
      either (Left . show) Right (throughPage (key, record)) `shouldBe` Right (Leaf [(k, v)])
      (decodeKey (treeOfKey key) k, decodeValue emptyPaletteOf key v) `shouldBe` (Just key, Just record)
    -- the longest is a child that names a born parent and a born next, within the limit
    maximum [len | (_, _, len) ← records] `shouldBe` 68
    -- the chunk keys: the tag after every node's, the region and zeros to a node key's length
    encodeKey (KeyProcessed region) `shouldBe` BS.concat [BS.singleton 6, regionBytes, BS.replicate 27 0]
    encodeKey (KeyWanted region) `shouldBe` BS.concat [BS.singleton 7, regionBytes, BS.replicate 27 0]
    -- a link with no next and no ask is the plain root or child, in today's bytes
    encodeValue emptyPaletteOf (linkRecord (LinkRoot (Root 3 True)) noRing) `shouldBe` BS.concat [BS.singleton 0, BS.pack [0, 0, 0, 0, 0, 0, 0, 3], BS.singleton 1]
    encodeValue emptyPaletteOf (linkRecord (LinkChild pocket) noRing) `shouldBe` BS.cons 1 (encodeKey (KeyLink pocket))
    -- a value one byte past the limit is refused by the page codec, encoding and decoding
    let pocketKey = encodeKey (KeyLink pocket)
    encodePage ident0 (Page TreeLinks 0 (PageNo 5) (Leaf [(pocketKey, BS.replicate 73 1)])) `shouldBe` Left (ValueLength 73)
    decodedLeaf 1 (pocketKey, BS.replicate 73 1) `shouldBe` Left (ValueLength 73)
    -- one malformed form of each refused as a malformed page
    let malformed = \case
          Left MalformedValue → True
          Left MalformedKey → True
          _ → False
        child = encodeValue emptyPaletteOf (RecLink (LinkChild pocket) (Ring (Just cell) 0))
        runName = BS.take 25 (encodeKey (KeyLink run))
        cases =
          [ ("an unknown tag of a link", 1, (pocketKey, BS.pack (9 : replicate 10 0)))
          , ("an unknown tag of an obligation", 2, (encodeKey (KeyTodo 5), BS.pack (9 : replicate 28 0)))
          , ("a name of the wrong kind: a source component as a parent", 1, (encodeKey (KeyLink run), BS.concat [BS.singleton 3, BS.take 33 (encodeKey (KeyLink (srcNode 1 2 3))), BS.singleton 0, runName]))
          , ("leftover bytes after a link", 1, (encodeKey (KeyLink run), BS.snoc child 0))
          , ("leftover bytes after a processed chunk", 1, (encodeKey (KeyProcessed region), BS.pack [1, 0]))
          , ("leftover bytes after an owed list's first", 2, (encodeKey (KeyTodo 8), BS.snoc (encodeValue emptyPaletteOf (RecOwed OwnDone cell)) 0))
          , ("an empty want", 1, (encodeKey (KeyWanted region), BS.empty))
          , ("a new-form root with no next and no ask", 1, (pocketKey, BS.concat [BS.singleton 2, BS.pack [0, 0, 0, 0, 0, 0, 0, 1], BS.pack [1, 0]]))
          , ("a new-form child with no next and no ask", 1, (encodeKey (KeyLink run), BS.concat [BS.singleton 3, BS.take 28 pocketKey, BS.singleton 0]))
          , ("an ask on an air run's key", 1, (encodeKey (KeyLink run), BS.concat [BS.singleton 2, BS.pack [0, 0, 0, 0, 0, 0, 0, 1], BS.pack [1, 1]]))
          , ("a processed chunk opening on a face past the six", 1, (encodeKey (KeyProcessed region), BS.singleton 64))
          , ("a chunk obligation with no face", 2, (encodeKey (KeyTodo 5), BS.concat [BS.singleton 1, regionBytes, BS.pack [0, 0, 0, 0]]))
          , ("a chunk obligation comparing and settling its top", 2, (encodeKey (KeyTodo 5), BS.concat [BS.singleton 1, regionBytes, BS.pack [0x41, 0x01], le16' 0]))
          , ("a chunk obligation past its face's cells", 2, (encodeKey (KeyTodo 5), BS.concat [BS.singleton 1, regionBytes, BS.pack [0x01, 0x01], le16' 256]))
          , ("an owed chunk's obligation past its face's cells", 2, (encodeKey (KeyTodo 7), BS.concat [BS.singleton 3, regionBytes, BS.pack [0x01, 0x01], le16' 256, BS.take 28 pocketKey]))
          , ("an owed edit's obligation with no connection finished", 2, (encodeKey (KeyTodo 6), BS.concat [BS.singleton 2, bias 3, bias (-4), bias 41, BS.singleton 0, BS.take 28 pocketKey]))
          , ("a chunk key whose padding is not zero", 1, (BS.snoc (BS.init (encodeKey (KeyWanted region))) 1, BS.singleton 0))
          ]
    forM_ cases $ \(what, tree, entry) → (what ∷ String, malformed (decodedLeaf tree entry)) `shouldBe` (what, True)
    -- in a fresh history the planner refuses none of the new kinds, written or deleted, that names no void a replacement opened
    let cfg = either (error . show) id (mkStoreConfig smallSpec)
        roots0 = storeRoots (hStore (newH smallSpec ident0))
        hdr0 = rHeader roots0
        Authority a c0 k0 st0 = hAuthority hdr0
        next = Authority a c0 k0 (Revision (let Revision n = st0 in n + 1))
        go writes = planDelta cfg ident0 roots0 (uncheckedWindow ident0 0) Plan.Ordinary (Delta (hAuthority hdr0) hdr0 {hAuthority = next} False False 1 writes)
        planned = \case Planned _ → True; _ → False
        bornNamed = \case
          RecLink (LinkChild (BornNode _ _)) _ → True
          RecLink _ (Ring (Just (BornNode _ _)) _) → True
          RecOwed _ (BornNode _ _) → True
          _ → False
    [(key, planned (go [(key, Just record)])) | (key, record, _) ← records, not (bornNamed record)] `shouldBe` [(key, True) | (key, record, _) ← records, not (bornNamed record)]
    -- a write its own reads would refuse is refused before it is written: a void born after the version that names it
    [(key, go [(key, Just record)]) | (key, record, _) ← records, bornNamed record] `shouldBe` [(key, Refused (Invalid UnsupportedRecordKind)) | (key, record, _) ← records, bornNamed record]
    -- and a history that holds a closure holds none of a function source's records, by the rule its reads and its plans share
    [(key, recordAllowed hdr0 {hRebuilt = True} key record) | (key, record, _) ← records] `shouldBe` [(key, False) | (key, _, _) ← records]
    planned (go [(KeyProcessed region, Nothing), (KeyWanted region, Nothing)]) `shouldBe` True
    -- a key of an existing kind that names what no record may keeps its own refusal
    case go [(KeyLink SkyNode, Nothing)] of
      Refused (Invalid (MalformedWrite named)) → named `shouldBe` KeyLink SkyNode
      other → expectationFailure ("a deletion naming open sky: " <> show other)

  it "processes the caves' chunks through planChunk in two orders and drains them through planDiscovery, answering every query as the model does" $ do
    let env = caveEnv
        ends order = do
          h ← foldM (stageThrough env) (newH smallSpec ident0) order >>= drainThrough env
          r ← foldM (stageModel env) freshModel order >>= drainModel env
          Right (h, r)
        cellsOf h = answersThrough h [\p → queryCell env p t | t ← caveTiles]
        wantedOf ask = wantedPages ask
        storeWanted h = wantedOf (\from → fmap fst (answerThrough h (storeWindow (hStore h)) (\p → queryWanted env p from 1)))
        modelWanted r = wantedOf (\from → either (Left . show) Right (observedValue (queryWanted env (retainedProvider r) from 1)))
        states = [(1, 0, 2), (0, 0, 0), farRock]
        floorTiles = [tileAt 8 5 z | z ← [30 .. 72]]
    results ← forM [caveChunks, otherOrder] $ \order → do
      (h, r) ← must (ends order)
      must (checkH h)
      cellsStore ← must (cellsOf h)
      cellsModel ← must (answersModel r [\p → queryCell env p t | t ← caveTiles])
      cellsStore `shouldBe` cellsModel
      wantedStore ← must (storeWanted h)
      wantedStore `shouldBe` either error id (modelWanted r)
      chunkStore ← must (answersThrough h [\p → queryChunk env p (regionAt c) | c ← states])
      chunkStore `shouldBe` either error id (answersModel r [\p → queryChunk env p (regionAt c) | c ← states])
      -- a processed, a wanted and an unrecorded chunk: the solid rock under a shaft's floor is asked for and never processed
      chunkStore `shouldBe` [ChunkProcessed, ChunkWanted, ChunkUnrecorded]
      floors ← must (answersThrough h [\p → queryRemoved env p t | t ← floorTiles])
      floors `shouldBe` either error id (answersModel r [\p → queryRemoved env p t | t ← floorTiles])
      pure (cellsStore, wantedStore)
    case results of
      [(cellsA, wantedA), (cellsB, wantedB)] → do
        cellsA `shouldBe` cellsB
        wantedA `shouldBe` wantedB
        let asked = concatMap wantedChunks wantedA
        -- the pages of one cross from one wanted record to the next, and include the solid rock
        length asked `shouldSatisfy` (>= 2)
        (regionAt (0, 0, 0) `elem` asked, regionAt (2, 0, 0) `elem` asked) `shouldBe` (True, True)
        -- the cave is known through the shaft to the sky
        take 1 [k | (t, k) ← zip caveTiles cellsA, t == tileAt 8 5 32] `shouldBe` [CellKnowledge NoSolid VoidKnown]
      _ → expectationFailure "two orders were expected"

  it "plans no work for solid rock nobody asked for and for a chunk of open air, and the store's version stays" $ do
    let env = caveEnv
        h0 = newH smallSpec ident0
    h1 ← must (foldM (stageThrough env) h0 caveChunks)
    forM_ [h0, h1] $ \h →
      forM_ [farRock, openAir] $ \region → do
        (p, _, _) ← must (fillRetry h (\w → planChunk env (hStore h) w (regionAt region)))
        (region, p) `shouldBe` (region, NoWork)
        staged ← must (stageThrough env h region)
        storeVersion (hStore staged) `shouldBe` storeVersion (hStore h)

  it "names the chunk a plan needs and the neighbour a batch needs while they are not supplied, changing nothing, and goes on once they are to the fully supplied result" $ do
    let full = caveEnv
        without region = envOf 64 (filter (/= region) caveGround)
        sky = (1, 0, 2)
        first = (0, 0, 1)
    -- the fully supplied run: the first chunk drained, the second staged, then the rest and a drain
    let runWith h = do
          a ← stageThrough full h first >>= drainThrough full
          b ← stageThrough full a (1, 0, 1)
          foldM (stageThrough full) b (drop 2 caveChunks) >>= drainThrough full
    expected ← must (runWith (newH smallSpec ident0))
    -- planned against a store from a window, the plan committed: what the store then holds
    let committedFrom h w plan = do
          (p, _, _) ← fillFrom h w plan
          case p of
            Planned pl → commitPlan h pl >>= foldHeld
            other → Left ("a supplied plan: " <> take 300 (show other))
        sameAs a b = do
          ra ← storeRecords a
          rb ← storeRecords b
          if ra == rb then Right () else Left "the plan planned again differs from the plan from the start"
    -- a chunk not supplied: the plan names it, and there is nothing to commit, so the store is the one it was planned against;
    -- planned again against that store and the window it left, with the chunk supplied, it gives what it gives from the start
    let h0 = newH smallSpec ident0
    (p0, w0, _) ← must (fillRetry h0 (\w → planChunk (without sky) (hStore h0) w (regionAt sky)))
    p0 `shouldBe` ChunkNeeded (regionAt sky)
    resumed0 ← must (committedFrom h0 w0 (\w → planChunk full (hStore h0) w (regionAt sky)))
    must (committedFrom h0 (storeWindow (hStore h0)) (\w → planChunk full (hStore h0) w (regionAt sky)) >>= sameAs resumed0)
    -- a batch that compares a face with a processed neighbour not supplied: the plan names the neighbour, and planned again the same way
    -- it gives what it gives from the start
    hA ← must (stageThrough full h0 first >>= drainThrough full)
    hB ← must (stageThrough full hA (1, 0, 1))
    (p1, w1, _) ← must (fillRetry hB (planDiscovery (without first) (hStore hB)))
    p1 `shouldBe` ChunkNeeded (regionAt first)
    resumed1 ← must (committedFrom hB w1 (planDiscovery full (hStore hB)))
    must (committedFrom hB (storeWindow (hStore hB)) (planDiscovery full (hStore hB)) >>= sameAs resumed1)
    -- and from there the drained result is the fully supplied one
    hC ← must (foldM (stageThrough full) resumed1 (drop 2 caveChunks) >>= drainThrough full)
    expectedRecords ← must (storeRecords expected)
    must (compareRecords expectedRecords hC)
    model ← must (foldM (stageModel full) freshModel [first] >>= drainModel full >>= \r → foldM (stageModel full) r (drop 1 caveChunks) >>= drainModel full)
    must (compareRecords (retainedRecords model) hC)

  it "refuses to plan a chunk over a recipe as invalid, changing nothing" $ do
    let env = envFor (limitsWith 64) twoOpenings
        h = newH smallSpec ident0
    (p, _, _) ← must (fillRetry h (\w → planChunk env (hStore h) w (regionAt (0, 0, 0))))
    p `shouldBe` Refused (Invalid Plan.ChunkOverRecipe)

  it "rebuilds knowledge, obligations and owed members equal to the model's from records read back from the pages part-way through the queue" $ do
    -- one update a batch, so the store and the model take the same steps and a list of owed members is seen part-way
    let env = envOf 1 caveGround
        step (h, r) = do
          mh ← batchThrough env h
          mr ← batchModel env r
          case (mh, mr) of
            (Just h', Just r') → Right (Just (h', r'))
            (Nothing, Nothing) → Right Nothing
            other → Left ("the store and the model disagree on the work left: " <> show (fmap (const ()) (fst other), fmap retainedHeader (snd other)))
        walk n s acc
          | n > (2000 ∷ Int) = Left "the discovery did not drain"
          | otherwise = step s >>= maybe (Right (reverse acc)) (\s' → walk (n + 1) s' (s' : acc))
        owing r = not (null [() | (KeyTodo _, RecOwed _ _) ← retainedRecords r])
    h0 ← must (foldM (stageThrough env) (newH smallSpec ident0) caveChunks)
    r0 ← must (foldM (stageModel env) freshModel caveChunks)
    states ← must (walk 0 (h0, r0) [])
    let midQueue = [(h, r) | (h, r) ← states, owing r]
    length midQueue `shouldSatisfy` (> 0)
    forM_ midQueue $ \(h, r) → do
      records ← must (storeRecords h)
      retainedFromRecords (storeHeader (hStore h)) records `shouldBe` Right r
      -- the next record after each key, the last of each kind among them, and after none, through the pages as in the model
      let keys = Nothing : map (Just . fst) (retainedRecords r)
      nexts ← must (traverse (\k → fetchThrough h (\p → fetchNext p k)) keys)
      nexts `shouldBe` map (fetchNext (retainedProvider r)) keys
