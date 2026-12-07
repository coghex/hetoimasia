-- | Closures prepared through the page-resident store: a cut that may seal is built in private pages beside the committed records, a
-- bounded step at a time, and replaces them in one switch.
--
-- The oracle is the in-memory staging of the same request ('stageClosure') from the same records.
module Test.TerrainRuntime.Store.Closure (spec) where

import Hetoimasia.Terrain.Cell (Cell (Air), mkColumn)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Control.Monad (foldM, forM_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import System.IO.Unsafe (unsafePerformIO)
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Data.List (isInfixOf, stripPrefix, tails)
import Data.Traversable (for)
import Data.Maybe (catMaybes, isJust, listToMaybe)
import Hetoimasia.Terrain.Connectivity (Axis (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord (..), axisValue, tileCoord)
import Hetoimasia.Terrain.Discovery hiding (Ordinary, Pending)
import Hetoimasia.Terrain.Discovery.Stored
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather (gatherPinLimit)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), TreeId (TreeOrder, TreePending, TreeRuns, TreeWork), StoreIdentity (siArena, siPalette, siSource))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Body (Inner, Leaf), Child (..), Page (..), decodePage, encodePage)
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (Failure (FailBusy))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Protocol as Protocol
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Field (..), fieldRange)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (biased, decodeKey, decodeRetiredPage, encodeBoundChange, encodeBoundCount)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Pins (pinHeader), pinRootOf, Private (..), Taking (..), Roots (rFreePages, rHeader, rHw, rLinks, rLivePages, rOrder, rPending, rPrivate, rRetire, rRuns, rWork), cfgUsablePages, maxTypedReads, maxClaimPages, maxWindowBytes, mkStoreConfig, reservePages, txnRamLimit)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (PrivatePage (..), decodeWork, decodeWorkKey, encodeWork, encodeWorkKey, privatePageKey, privatePageMark)
import qualified Data.Map.Strict as Map
import Test.Hspec hiding (after)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (TreeWalk (twPages), diskRead, diskWrite, walkTree)
import Test.TerrainRuntime.Store.Building
import Test.TerrainRuntime.Store.Scenes
import Hetoimasia.Terrain.Source (LayerSpec (..), PatchSpec (..), CellSpec (..), SourceSpec (..))

-- | What a lookup answers through a window that is given only the pages the store names for it, one at a time, from none. Anything but a
-- lookup the store can serve is an error: an answer from no page at all (every tree asked here exists), or one it names no page for.
lookedUp ∷ H → (Window → Either String (Either (Either IntegrityWhy (Maybe PageNo)) a)) → Either String a
lookedUp h = lookedUpFrom (storeWindow (hStore h)) h

lookedUpFrom ∷ Window → H → (Window → Either String (Either (Either IntegrityWhy (Maybe PageNo)) a)) → Either String a
lookedUpFrom w0 h ask = go w0 (0 ∷ Int)
  where
    go w n
      | n > gatherPinLimit = Left "a lookup did not settle"
      | otherwise =
          ask w >>= \case
            Right answer
              | n == 0 → Left "a lookup answered before any page was supplied"
              | otherwise → Right answer
            Left (Right (Just p)) | Just bytes ← diskRead (hDisk h) p → either (Left . show) (\w' → go w' (n + 1)) (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
            Left other → Left ("no page was named: " <> show other)

-- | A lookup of the committed records through such a window.
fromRecords ∷ (Provider → Fetch a) → H → Either String (Maybe a)
fromRecords f h = lookedUp h $ \w → do
  prov ← either (Left . show) Right (providerAt (hStore h) w)
  case f prov of
    Found a → Right (Right (Just a))
    Absent → Right (Right Nothing)
    Unavailable missing → either (Left . show) (Right . Left) (missingAt (hStore h) w missing)

-- | A lookup of the records a reader pins.
fromPin ∷ ReaderToken → (Provider → Fetch a) → H → Either String (Maybe a)
fromPin token f h = do
  w0 ← either (Left . show) Right (readerWindow (hStore h) token)
  lookedUpFrom w0 h $ \w → do
    prov ← either (Left . show) Right (readerProviderFor (hStore h) token w)
    case f prov of
      Found a → Right (Right (Just a))
      Absent → Right (Right Nothing)
      Unavailable missing → either (Left . show) (Right . Left) (readerMissing (hStore h) token w missing)

-- | Every leaf of the tree under a root that has an entry the change is for, with the first such entry changed.
changedLeaves ∷ H → Maybe PageNo → ((BS.ByteString, BS.ByteString) → Maybe (BS.ByteString, BS.ByteString)) → [Page]
changedLeaves h root change =
  [ page {pgBody = Leaf (take i es <> [e] <> drop (i + 1) es)}
  | n ← twPages (walkTree arena (siSource (hIdent h)) (diskRead (hDisk h)) ((\(PageNo p) → p) <$> root))
  , Just (Right page@(Page _ _ _ (Leaf es))) ← [decodePage (hIdent h) (cfgUsablePages (hCfg h)) (PageNo n) <$> diskRead (hDisk h) (PageNo n)]
  , (i, e) : _ ← [[(i, e) | (i, old) ← zip [0 ..] es, Just e ← [change old]]]
  ]
  where
    ArenaId arena = siArena (hIdent h)

-- | The store with one of those pages changed on the disk, and that page's own checksum alone made to agree.
changedAlone ∷ H → Maybe PageNo → ((BS.ByteString, BS.ByteString) → Maybe (BS.ByteString, BS.ByteString)) → [H]
changedAlone h root change = [h {hDisk = diskWrite (pgNo page) bytes (hDisk h)} | page ← changedLeaves h root change, Right bytes ← [encodePage (hIdent h) page]]

-- | A lookup of the private records through such a window.
fromWork ∷ (WorkProvider → WorkFetch a) → H → Either String (Maybe a)
fromWork f h = lookedUp h $ \w → case f (workFor w (storeRoots (hStore h))) of
  WorkFound a → Right (Right (Just a))
  WorkAbsent → Right (Right Nothing)
  WorkUnavailable key → Right (Left (missingWork w (storeRoots (hStore h)) key))

-- | Store records, in edits that change terrain.
storingAll ∷ H → [(RecordKey, Record)] → IO H
storingAll h writes = case splitAt 40 writes of
  ([], _) → pure h
  (now, later) → must (commitDelta h Ordinary (deltaFor (hStore h) True False 1 (map (fmap Just) now)) >>= \case (h', Committed _) → Right h'; (_, other) → Left (take 300 (show other))) >>= (`storingAll` later)

-- | The area of a tile as a reader that may hold so many pages reads it, and whether it ever dropped the pages it had.
areaWithin ∷ Int → H → TileCoord → Either String (Maybe Area, Bool)
areaWithin pages h at = do
  (token, s) ← either (Left . show) Right (acquireReader (hStore h))
  let go w n dropped
        | n > (400 ∷ Int) = Left "a lookup did not settle"
        | otherwise = do
            prov ← either (Left . show) Right (readerProviderFor s token w)
            case fetchArea prov at of
              Found a → Right (Just a, dropped)
              Absent → Right (Nothing, dropped)
              Unavailable asked
                | windowSize w >= pages → either (Left . show) (maybe (Left ("no page of the window was of use: " <> show (at, n, fmap BS.unpack (windowAreaProgress at w), readerMissing s token w asked))) (\w' → go w' (n + 1) True)) (readerCheckpoint s token w [asked])
                | otherwise → case readerMissing s token w asked of
                    Right (Right (Just p)) | Just bytes ← diskRead (hDisk h) p → either (Left . show) (\w' → go w' (n + 1) dropped) (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
                    other → Left ("no page was named: " <> show other)
  w0 ← either (Left . show) Right (readerWindow s token)
  go w0 0 False

-- | The class an area of the closure names.
closureNode ∷ Run → Node
closureNode cut = maybe (error "no area") id (listToMaybe [n | (KeyArea _, RecArea _ n) ← retainedRecords (runRef cut)])

-- | A hundred shapes of area, each in twelve places.
hundredShapes ∷ Node → [(RecordKey, Record)]
hundredShapes node = [(KeyArea (tile (shapeX i) (5000 * k) 20), RecArea (fromInteger (shapeX i + a), fromInteger (5000 * k + b), fromInteger (20 + c)) node) | (i, (a, b, c)) ← zip [0 ..] [(a, b, c) | a ← sizes, b ← sizes, c ← take 4 sizes], k ← [0 .. 11]]
  where
    sizes = [1, 8, 64, 512, 4096] ∷ [Integer]

shapeX ∷ Integer → Integer
shapeX i = 10000 + 5000 * i

-- | The committed area of a tile, the pages the lookup asked for, and how far it had got when it last waited for one.
areaWalked ∷ H → TileCoord → Window → Either String (Maybe Area, [PageNo], Maybe BS.ByteString)
areaWalked h = areaWalkedBy h (either (Left . show) Right . providerAt s) (\w → either (Left . show) Right . missingAt s w)
  where
    s = hStore h

-- | The same through a reader.
areaPinned ∷ H → ReaderToken → TileCoord → Window → Either String (Maybe Area, [PageNo], Maybe BS.ByteString)
areaPinned h token = areaWalkedBy h (either (Left . show) Right . readerProviderFor s token) (\w → either (Left . show) Right . readerMissing s token w)
  where
    s = hStore h

areaWalkedBy ∷ H → (Window → Either String Provider) → (Window → Lookup → Either String (Either IntegrityWhy (Maybe PageNo))) → TileCoord → Window → Either String (Maybe Area, [PageNo], Maybe BS.ByteString)
areaWalkedBy h provided missing at = go [] Nothing
  where
    s = hStore h
    go asked got w = do
      prov ← provided w
      case fetchArea prov at of
        Found a → Right (Just a, reverse asked, got)
        Absent → Right (Nothing, reverse asked, got)
        Unavailable key → missing w key >>= \case
          Right (Just p) | length asked < 400, Just bytes ← diskRead (hDisk h) p → do
            w' ← either (Left . show) Right (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
            go (p : asked) (maybe got Just (areaProgress w (storeHeader s) (committedRoot s) at)) w'
          other → Left ("no page was named: " <> show other)

-- | The areas a range read of the order gives, from a key below every area.
areasFrom ∷ H → RangeStart → Either String [RecordKey]
areasFrom h start = lookedUp h $ \w → case rangeRecords w (storeHeader (hStore h)) (committedRoot (hStore h)) TreeOrder start 256 of
  Left (Need p) → Right (Left (Right (Just p)))
  Left why → Left (show why)
  Right rs → Right (Right (map fst rs))

-- | Store private records as they are given, whatever they say.
privately ∷ H → [(BS.ByteString, Maybe BS.ByteString)] → Either String H
privately h es =
  fillWith h (planPreparation standardBounds (hCfg h) (hIdent h) (storeRoots (hStore h)) [] Ordinary (Preparation CandidateKept es Nothing [])) >>= \case
    (Planned plan, _, _) → commitChecked h plan
    (other, _, _) → Left (take 300 (show other))

-- | A build with its control record changed.
withControl ∷ (ClosureProgress → ClosureProgress) → H → IO H
withControl f h =
  must (fromWork (`workRecord` WorkProgress) h) >>= \case
    Just (WorkState p) → must (privately h (encodeWork (siPalette (hIdent h)) WorkProgress (Just (WorkState (f p)))))
    other → fail ("no control record: " <> show other)

-- | A plan's commit, and the counts of the regions of the version it publishes against the oracle (a store whose runs a test laid out by hand
-- carries none), so that a later fold cannot hide a wrong intermediate count.
commitChecked ∷ H → Plan → Either String H
commitChecked h plan = commitPlan h plan >>= \h' → checkRegionsH h' >> Right h'

-- | Edits that no maintenance follows, until it owes boundary changes.
crowd ∷ Env → H → [TileCoord] → Either String H
crowd env h (t : rest) | not (upkeepOwed (hStore h)) = edit env h t >>= \h' → crowd env h' rest
crowd _ h _ = Right h

edit ∷ Env → H → TileCoord → Either String H
edit env h t =
  fillWith h (\w → planRemoval env (hStore h) w t) >>= \case
    (Planned plan, _, _) → commitChecked h plan
    (other, _, _) → Left (take 300 (show other))

-- | A change held that is within its bound, but past what the leaf has room for.
forgeHeld ∷ H → Either String H
forgeHeld h = do
  p ← maybe (Left "no changes are held") Right (rPending (storeRoots (hStore h)))
  bytes ← maybe (Left "no page") Right (diskRead (hDisk h) p)
  either (Left . show) Right (decodePage (hIdent h) (cfgUsablePages (hCfg h)) p bytes) >>= \case
    page@(Page _ _ _ (Leaf ((k, _) : es))) → forgePage h p page {pgBody = Leaf ((k, encodeBoundChange (fromInteger (snd (fieldRange BoundaryChange)))) : es)}
    _ → Left "not a leaf"

-- | The least and the greatest bytes a build's private records have.
privateRange ∷ (Int, Int)
privateRange = let (lo, hi) = fieldRange PrivateBytes in (fromInteger lo, fromInteger hi)

beforeAll' ∷ RecordKey
beforeAll' = KeyArea (tile (-4000) (-4000) 0)

spec ∷ Spec
spec = describe "closures through the page-resident store" $ do
  it "seals a doorway: the stored records and header equal the in-memory staging's" $ do
    (run, _) ← seal brisk (newRun smallSpec (rooms [3]) 64) [(tile 5 3 2, stone)]
    storeHeader (hStore (runH run)) `shouldSatisfy` hRebuilt
  it "cuts a junction while a reader is pinned, losing the builder in a root walk, in the index of areas and while the outputs are applied" $ do
    run ← worked
    (tok, pinned) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
    let held = retainedRecords (runRef run)
        reading h = readAll h tok
    (sealed, places) ← seal slow run {runH = (runH run) {hStore = pinned}} [(tile 8 8 4, stone)]
    (any inRootWalk places, any inIndexBuild places, length [() | Applying n ← places, n > 0] > 1) `shouldBe` (True, True, True)
    -- the reader's version is untouched by the switch and by any cleanup that runs while it is held
    waiting' ← must (cleaned (runH sealed))
    fmap Map.fromList (reading waiting') `shouldBe` Right (Map.fromList held)
    leftOver waiting' `shouldSatisfy` (\(p, _, _) → p /= NoBuild)
    -- its pages are given back after the release
    let (_, released) = releaseReader tok (hStore waiting')
    after ← must (cleaned waiting' {hStore = released})
    leftOver after `shouldBe` (NoBuild, Nothing, 0)
    must (compareRecords (retainedRecords (runRef sealed)) after)
    -- a second cut meets the areas the first one wrote, and discovery goes on from there
    (again, _) ← seal slow sealed {runH = after} [(tile 10 8 4, stone)]
    (drained, _) ← must (drain again)
    must (compareKnowledge drained [tile x 8 4 | x ← [5 .. 11]])
  it "joins a run to the one above it, an output at a time: every step can be read back" $ do
    run ← worked
    (above, _) ← seal slow run [(tile 8 8 5, stone)]
    ready ← must (cleaned (runH above))
    (joined, places) ← seal slow above {runH = ready} [(tile 8 8 4, stone)]
    length [() | Applying _ ← places] `shouldSatisfy` (> 1)
    [upper | (KeyRun col 4, RecRunWith upper _) ← retainedRecords (runRef joined), Right col == mkColumn 8 8] `shouldBe` [6]
  it "rewrites the runs of more than 192 regions through the steps of one closure, each version's counts exact, and a reader pinned before it still answers as it did" $ do
    -- a shaft of 220 regions in the rock, a pocket beside it in each of 200 of them, and a cut across it: the closure names every pocket's run anew
    let shaft =
          Scene "tall shaft" . SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] $
            [PatchSpec 8 8 0 (32 * 220) SpecAir]
        pockets = [tile 9 8 (32 * k + 1) | k ← [0 .. 199]]
        regions = [RegionCoord 0 0 (fromInteger k) | k ← [0 .. 199]]
        removeAll run (i, t) = removeCell run t >>= \run' → if i `mod` 16 == (15 ∷ Int) then fst <$> drain run' else Right run'
        countsAt h tok = mapM (regionCountAt h tok) regions
    dug ← must (foldM removeAll (newRun smallSpec shaft 64) (zip [0 ..] pockets))
    dug2 ← must (fst <$> drain dug)
    (tok, s1) ← either (fail . show) pure (acquireReader (hStore (runH dug2)))
    let pinned = (runH dug2) {hStore = s1}
    must (countsAt pinned tok) `shouldReturn` replicate 200 (Just 1)
    (after, places) ← seal brisk dug2 {runH = pinned} [(tile 8 8 (32 * 100 + 5), stone)]
    -- the runs of the pockets were rewritten: more of them than one step may write counts for
    let pocketRuns run = Map.fromList [(k, r) | (k@(KeyRun col _), r) ← retainedRecords (runRef run), col == either (error . show) id (mkColumn 9 8)]
        rewritten = length [() | (k, r) ← Map.toList (pocketRuns after), Map.lookup k (pocketRuns dug2) /= Just r]
    rewritten `shouldSatisfy` (> 192)
    length places `shouldSatisfy` (> 1)
    must (checkH (runH after))
    -- the reader pinned before still counts what it did; the committed version counts the one cell the cut filled, in its own region
    must (countsAt (runH after) tok) `shouldReturn` replicate 200 (Just 1)
    (tok', s2) ← either (fail . show) pure (acquireReader (hStore (runH after)))
    must (countsAt ((runH after) {hStore = s2}) tok') `shouldReturn` (replicate 100 (Just 1) <> [Just 2] <> replicate 99 (Just 1))
  it "abandons a build: the records and the pending work are as they were, its pages are given back, and the same cut can begin again" $ do
    run ← worked
    let env = runEnv run
        entries = entriesOf run [(tile 8 8 4, stone)]
    halfway ← must (begin run entries >>= until' inIndexBuild env)
    ended ← must (fillWith halfway (planAbandon (hStore halfway)) >>= \case (Planned plan, _, _) → committed halfway plan; (other, _, _) → Left (take 300 (show other)))
    maintenanceOwed (hStore ended) `shouldBe` True
    after ← must (cleaned ended)
    (leftOver after, maintenanceOwed (hStore after)) `shouldBe` ((NoBuild, Nothing, 0), False)
    must (compareRecords (retainedRecords (runRef run)) after)
    comparable (storeHeader (hStore after)) `shouldBe` comparable (retainedHeader (runRef run))
    _ ← seal brisk run {runH = after} [(tile 8 8 4, stone)]
    pure ()
  it "ends a build that an ordinary edit overtakes: the edit's version stands with its pending work, and the build's pages are given back" $ do
    run ← worked
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    edited ← must (removeCell run {runH = halfway} (tile 8 12 4))
    let h = runH edited
    planBuildStep (runEnv run) (hStore h) (storeWindow (hStore h)) `shouldBe` BuildEnded
    after ← must (cleaned h)
    leftOver after `shouldBe` (NoBuild, Nothing, 0)
    must (compareRecords (retainedRecords (runRef edited)) after)
    comparable (storeHeader (hStore after)) `shouldBe` comparable (retainedHeader (runRef edited))
    pendingObligations (storeHeader (hStore after)) `shouldSatisfy` (> 0)

  it "publishes a cut whose steps are planned through a reader's window of the version they start from" $ do
    run ← worked
    let -- whether the candidate's held changes had a root of their own at any step
        go apart n h
          | n > (4000 ∷ Int) = Left "the build did not finish"
          | otherwise = do
              (token, pinned) ← either (Left . show) Right (acquireReader (hStore h))
              window ← either (Left . show) Right (readerWindow pinned token)
              let own = case rPrivate (storeRoots pinned) of
                    Building _ next (Just _) | Just p ← pinRootOf TreePending next → Just p /= committedRoot pinned TreePending
                    _ → False
              stepFrom window slow (runEnv run) h {hStore = pinned} >>= \case
                Nothing → Right (apart, h)
                Just (h', _) → go (apart || own) (n + 1) h' {hStore = snd (releaseReader token (hStore h'))}
    (apart, done) ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= go False 0)
    apart `shouldBe` True
    (sealed, _) ← seal brisk run [(tile 8 8 4, stone)]
    must (compareRecords (retainedRecords (runRef sealed)) done)
  it "leaves the owner the finished obligations to clear when a closure finished the last one, and no edit follows" $ do
    (known, _) ← worked >>= must . drain
    dug ← must (removeCell known (tile 10 9 4))
    (sealed, _) ← seal brisk dug [(tile 8 8 4, stone)]
    let hdr = storeHeader (hStore (runH sealed))
    (pendingObligations hdr, hConsumed hdr > 0) `shouldBe` (0, True)
    discoveryOwed (hStore (runH sealed)) `shouldBe` True
    (cleared, _) ← must (drain sealed)
    let after = storeHeader (hStore (runH cleared))
    (hConsumed after, hHead after == hTail after, hBytes after < hBytes hdr) `shouldBe` (0, True, True)
    discoveryOwed (hStore (runH cleared)) `shouldBe` False
  it "says that a reader holds the pages a switch replaced, when only it does: after the release they are given back and the next cut begins" $ do
    run ← worked
    ready ← must (cleaned (runH run))
    (tok, pinned) ← must (either (Left . show) Right (acquireReader (hStore ready)))
    (cut, _) ← seal brisk run {runH = ready {hStore = pinned}} [(tile 8 8 4, stone)]
    (held, _, _) ← must (fillWith (runH cut) (planMaintenance (hStore (runH cut))))
    -- nothing is retired: the switch's pages are all that is left to give back
    (\(_, _, n) → n) (leftOver (runH cut)) `shouldBe` 0
    held `shouldSatisfy` \case BlockedByReader _ _ → True; _ → False
    let (_, released) = releaseReader tok (hStore (runH cut))
    after ← must (cleaned (runH cut) {hStore = released})
    _ ← seal brisk cut {runH = after} [(tile 10 8 4, stone)]
    pure ()
  it "answers every lookup from the pages it names, exactly as the in-memory provider does, never as absent without them" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let h = runH cut
        prov = retainedProvider (runRef cut)
        tiles = [tile x y z | x ← [3 .. 13], y ← [3 .. 13], z ← [0 .. 9]]
        keys = map fst (retainedRecords (runRef cut))
        value = \case Found a → Just a; _ → Nothing
        same ∷ (Eq a, Show a) ⇒ [(Provider → Fetch a)] → Expectation
        same fs = sequence_ [fromRecords f h `shouldBe` Right (value (f prov)) | f ← fs]
    same [\p → fetchArea p t | t ← tiles]
    same [\p → fetchNext p k | k ← Nothing : map Just keys]
    same [\p → fetchRecord p k | k ← keys]
    same [\p → fetchBound p kind axis up v | kind ← [Content, Name], axis ← [AxisX, AxisY, AxisZ], up ← [True, False], v ← [-1 .. 14]]
    -- a range of areas begins and ends with an area, whatever else the order holds
    let areasOf = [k | k@(KeyArea _) ← keys]
    areasOf `shouldSatisfy` (not . null)
    map (areasFrom h) [RangeFloor beforeAll', RangeFrom beforeAll'] `shouldBe` [Right areasOf, Right areasOf]
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inIndexBuild (runEnv run))
    let above from = must (fromWork (\w → workAbove w from) halfway)
        chain from = above from >>= maybe (pure []) (\(k, v) → ((k, v) :) <$> chain k)
    records ← chain WorkProgress
    records `shouldSatisfy` (not . null)
    sequence_ [fromWork (\w → workRecord w k) halfway `shouldBe` Right (Just v) | (k, v) ← records]
    -- the record above another waits for no page that only the other's own lookup reads
    let total = cfgUsablePages (hCfg halfway)
        supply ps = must (foldM (\w p → maybe (Left "no such page") (\bytes → either (Left . show) Right (windowInsert total p bytes w)) (diskRead (hDisk halfway) p)) (storeWindow (hStore halfway)) ps)
        waitsFor k ps = supply ps >>= \w → case workAbove (workFor w (storeRoots (hStore halfway))) k of
          WorkUnavailable asked → either (fail . show) (maybe (fail "no page was named") (\p → waitsFor k (p : ps))) (missingWork w (storeRoots (hStore halfway)) asked)
          _ → pure ps
    sequence_
      [ do
          ps ← waitsFor k []
          answered ← mapM (\p → (\w → case workAbove (workFor w (storeRoots (hStore halfway))) k of WorkUnavailable _ → False; _ → True) <$> supply (filter (/= p) ps)) ps
          answered `shouldSatisfy` (not . or)
      | k ← WorkProgress : map fst records
      ]
    fromWork (\w → workRecord w (WorkCount (RunNode (either (error . show) id (mkColumn 99 99)) 99))) halfway `shouldBe` Right Nothing

  it "answers a boundary from the order and the changes carried beside it: unavailable without the changes, and past a boundary they removed" $ do
    -- every second cell of a column, until maintenance has folded some of their boundaries, and then the cells between
    run ← worked
    column ← must (foldM removeCell run [tile 30 30 (-2 * z) | z ← [1 .. 50]])
    edited ← must (foldM removeCell column [tile 30 30 (-2 * z - 1) | z ← [1 .. 12] <> [38 .. 49]])
    let h = runH edited
        s = hStore h
        value = \case Found a → Just a; _ → Nothing
        supply ps = must (foldM (\w p → maybe (Left "no such page") (either (Left . show) Right . \bytes → windowInsert (cfgUsablePages (hCfg h)) p bytes w) (diskRead (hDisk h) p)) (storeWindow s) ps)
        asks = [(kind, axis, up, v) | kind ← [Content, Name], (axis, vs) ← [(AxisX, [29 .. 32]), (AxisY, [29 .. 32]), (AxisZ, [-104 .. 2])], up ← [True, False], v ← vs]
        bound (kind, axis, up, v) p = fetchBound p kind axis up v
        waits (kind, axis, up, v) w = missingAt s w (LookupBound kind axis up v)
        -- the pages a lookup asks for, one at a time, until it answers
        pagesFor q ps = supply ps >>= \w → must (either (Left . show) Right (providerAt s w)) >>= \prov → case bound q prov of
          Unavailable _ → either (fail . show) (either (fail . show) (maybe (fail "no page was named") (\p → pagesFor q (p : ps)))) (waits q w)
          _ → pure ps
        orderAlone w = providerFor w (storeHeader s) (\t → if t == TreePending then Nothing else committedRoot s t)
    held ← maybe (fail "nothing is carried") pure (committedRoot s TreePending)
    passed ← fmap or . for asks $ \q → do
      ps ← pagesFor q []
      full ← supply ps
      merged ← must (either (Left . show) Right (providerAt s full))
      value (bound q merged) `shouldBe` value (bound q (retainedProvider (runRef edited)))
      without ← supply (filter (/= held) ps)
      (held `elem` ps, waits q without) `shouldBe` (True, Right (Right (Just held)))
      pure (maybe False ((/= value (bound q merged)) . Just) (value (bound q (orderAlone full))))
    passed `shouldBe` True

  it "answers a component's readers and a class query from the committed closure as the in-memory provider does" $ do
    run ← worked
    -- the component of the junction's arms, as the untouched source names it
    component ← case observedValue (queryCellClass (runEnv run) (retainedProvider (newRetained (ArenaId 1))) (tile 5 8 4)) of
      Right (Just (SrcNode key)) → pure key
      other → expectationFailure ("no source component: " <> show other) >> fail "component"
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    (cutAgain, _) ← do
      ready ← must (cleaned (runH cut))
      seal brisk cut {runH = ready} [(tile 10 8 4, stone)]
    let env = runEnv cutAgain
        ref = runRef cutAgain
        h = runH cutAgain
        through' ∷ (Eq a, Show a) ⇒ (Provider → Observed a) → Expectation
        through' q = knowledgeThrough h q `shouldBe` either (Left . show) Right (observedValue (q (retainedProvider ref)))
    through' (\p → queryComponentParts env p component)
    through' (\p → queryComponentKnown env p component)
    through' (\p → queryKnownBoundary env p component boundaryStart)
    through' (\p → queryObligation env (storeHeader (hStore h)) p (hHead (storeHeader (hStore h))))
    sequence_ [through' (\p → queryCellClass env p t) | t ← [tile x 8 4 | x ← [5 .. 11]]]
    node ← case observedValue (queryCellClass env (retainedProvider ref) (tile 5 8 4)) of
      Right (Just n) → pure n
      other → expectationFailure ("no class: " <> show other) >> fail "class"
    through' (\p → queryNodeClass env p node)

  it "answers for a component whose last empty cell is filled as the in-memory provider does: it has no parts left" $ do
    let pocket = Scene "pocket" (SourceSpec ["stone", "slab"] [CornerLayerSpec Nothing Nothing "stone" 15] [PatchSpec 8 8 4 5 SpecAir])
        hole = tile 8 8 4
        run = newRun smallSpec pocket 64
    key ← case observedValue (queryCellClass (runEnv run) (retainedProvider (runRef run)) hole) of
      Right (Just (SrcNode key)) → pure key
      other → fail ("no source component: " <> show other)
    (filled, _) ← seal brisk run [(hole, stone)]
    let parts p = queryComponentParts (runEnv filled) p key
    observedValue (parts (retainedProvider (runRef filled))) `shouldBe` Right []
    knowledgeThrough (runH filled) parts `shouldBe` Right []
    must (compareKnowledge filled [tile x y z | x ← [7 .. 9], y ← [7 .. 9], z ← [3 .. 5]])

  it "folds boundary changes and gives back a build's pages in smaller batches when the first would write more than the allowance" $ do
    run ← worked
    let spread = [tile (20 + 37 * i `mod` 1999) (61 * i `mod` 1999) 4 | i ← [1 ..]]
        planned h bounds = fillRetry h (planMaintenanceWith bounds (hStore h)) >>= \case
          (Planned plan, _, _) → Right plan
          (other, _, _) → Left (take 300 (show other))
        emptied bounds n h
          | n > (4000 ∷ Int) = Left "maintenance did not end"
          | not (maintenanceOwed (hStore h)) = Right h
          | otherwise = planned h bounds >>= commitChecked h >>= emptied bounds (n + 1)
    many ← must (foldM (\h t → edit (runEnv run) h t >>= foldHeld) (runH run) (take 120 spread))
    full ← must (crowd (runEnv run) many (drop 120 spread))
    upkeepOwed (hStore full) `shouldBe` True
    -- the first batch would write more than the allowance, and a smaller one fits
    let wide = either (const 0) (mPagesWritten . plMeasure) (planned full standardBounds)
    wide `shouldSatisfy` (> 1)
    let tight = standardBounds {bdPages = wide - 1}
    after ← must (emptied tight 0 full)
    maintenanceOwed (hStore after) `shouldBe` False
    must (checkH after)
    -- an order of boundaries alone holds no area
    areasFrom after (RangeFloor beforeAll') `shouldBe` Right []
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    ended ← must (fillWith halfway (planAbandon (hStore halfway)) >>= \case (Planned plan, _, _) → committed halfway plan; (other, _, _) → Left (take 300 (show other)))
    cleared ← must (emptied tight 0 ended)
    leftOver cleared `shouldBe` (NoBuild, Nothing, 0)
    must (compareRecords (retainedRecords (runRef run)) cleared)

  it "finishes a cut under one 64 KiB step less of window and memory, its steps taking less on" $ do
    run ← worked
    _ ← seal (Pace standardBounds {bdWindowBytes = maxWindowBytes - 64 * 1024, bdRamBytes = txnRamLimit - 64 * 1024} 0) run [(tile 8 8 4, stone)]
    _ ← seal (Pace standardBounds {bdPages = 80} 0) run [(tile 8 8 4, stone)]
    pure ()

  it "makes one unit in a step of the smallest size, and finishes a cut under the pages the largest of those steps writes" $ do
    run ← worked
    let env = runEnv run
        entries = entriesOf run [(tile 8 8 4, stone)]
        hdr = retainedHeader (runRef run)
        prov = retainedProvider (runRef run)
        phaseOf backing = case workRecord (backingProvider backing) WorkProgress of
          WorkFound (WorkState p) → Right (progressPhase p)
          other → Left (show other)
        units backing = case stepClosureWithin 1 env hdr prov (backingProvider backing) (allowanceOf (envLimits env)) of
          (Right (ClosureAdvanced writes), _) → applyWork writes backing : units (applyWork writes backing)
          _ → []
    begun ← case beginClosure env hdr prov (allowanceOf (envLimits env)) entries of
      Right (ClosureBegun writes) → pure (applyWork writes emptyBacking)
      other → fail ("no preparation began: " <> take 200 (show other))
    (_, places, plans) ← must (begin run entries >>= finish (Pace standardBounds 6) env)
    expected ← must (mapM phaseOf (begun : units begun))
    [p | Closing p ← places] `shouldBe` expected
    let most = maximum (map (mPagesWritten . plMeasure) plans)
    _ ← seal (Pace standardBounds {bdPages = most} 0) run [(tile 8 8 4, stone)]
    pure ()

  it "keeps the runs cleared so far when the window is full before the control record is read again" $ do
    run ← worked
    complete ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' (== Closing Complete) (runEnv run))
    -- so many queued boxes lie between its control record and its outputs that the two are in different leaves
    let boxes = concat [encodeWork (siPalette (hIdent complete)) (WorkQueue (100000 + i)) (Just (WorkWaiting (BoxKey 0 0 0))) | i ← [1 .. 600]]
        inParts es = case splitAt 100 es of ([], _) → []; (part, rest) → part : inParts rest
        planned bounds state w = case planBuildStepWith bounds (runEnv run) (hStore state) w of BuildBy p → p; BuildExhausted _ p → p; BuildEnded → NoWork
        cursor state = case rPrivate (storeRoots (hStore state)) of Building _ next (Just (Clearing _ t)) → Just (pinHeader next, t); _ → Nothing
        -- the windows a step passes through from none, as its pages are supplied
        windows state w = w : case planned standardBounds state w of
          Pending p | Just bytes ← diskRead (hDisk state) p, Right w' ← windowInsert (cfgUsablePages (hCfg state)) p bytes w → windows state w'
          _ → []
        holdsRun state (hdr, t) w = case closureOutput hdr (workFor w (storeRoots (hStore state))) t of Right (Just ((KeyRun _ _, _), _)) → True; _ → False
    h ← must (foldM privately complete (inParts boxes))
    -- the builder is lost after each output, so every step goes on from a cursor and an empty window
    let following state = either (const Nothing) id (step (Pace standardBounds 6) (runEnv run) state)
        resumed = [(state, at) | Just state ← takeWhile isJust (iterate (>>= following) (following h)), Just at ← [cursor state]]
        full = [planned standardBounds {bdWindowPages = windowSize w} state w | (state, at) ← resumed, w ← windows state (storeWindow (hStore state)), holdsRun state at w]
    length full `shouldSatisfy` (> 2)
    [why | Refused why ← full] `shouldBe` []

  it "lets an edit through while a build is live whose proofs of ownership meet a full window, one lookup at a time" $ do
    run ← worked
    started ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    -- the build answers for so many pages that the marks of each kind fill leaves of their own
    let marks = [(privatePageKey kind (PageNo (cfgUsablePages (hCfg started) - i)), Just privatePageMark) | kind ← [minBound .. maxBound], i ← [1 .. 600]]
        inParts es = case splitAt 100 es of ([], _) → []; (part, rest) → part : inParts rest
    halfway ← must (foldM privately started (inParts marks))
    let total = cfgUsablePages (hCfg halfway)
        fetch p = maybe BS.empty id (diskRead (hDisk halfway) p)
        -- an edit through a window of so many pages, with the facts its checkpoints carried
        drive n = go (storeWindow (hStore halfway)) [] (0 ∷ Int)
          where
            bounds = standardBounds {bdWindowPages = n}
            go w carried k
              | k > 20000 = Left "planning did not settle"
              | otherwise = case planRemovalWith bounds (runEnv run) (hStore halfway) w (tile 2 2 4) of
                  Pending p → either (Left . show) (\w' → go w' carried (k + 1)) (windowInsert total p (fetch p) w)
                  PendingProbes ps → go (foldl (\w' p → windowProbe total p (fetch p) w') w ps) carried (k + 1)
                  Checkpoint facts@(Facts _ fs _) → go (windowCheckpoint facts w) (fs <> carried) (k + 1)
                  Planned plan → Right (plan, carried)
                  other → Left (take 300 (show other))
        narrowest n = if n > 2 && either (const False) (const True) (drive (n - 1)) then narrowest (n - 1) else n
        wide = (\(_, w, _) → windowSize w) <$> fillWith halfway (\w → planRemoval (runEnv run) (hStore halfway) w (tile 2 2 4))
    pages ← narrowest <$> must wide
    (plan, carried) ← must (drive pages)
    -- a page was proven out of the build's marks one at a time, with a checkpoint between
    [() | FactOutOf _ owner _ ← carried, owner `elem` [ByRetired, ByMade, ByReplaced]] `shouldSatisfy` (not . null)
    _ ← must (commitChecked halfway plan)
    pure ()

  it "refuses to switch to a candidate whose control record miscounts its bytes or its gaining classes, though its outputs are whole" $ do
    run ← worked
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' (== Closing Complete) (runEnv run))
    let s = hStore halfway
    let changed f = withControl f halfway
        refusal h' = fmap snd (runOut brisk (runEnv run) h')
    storeVersion s `shouldSatisfy` (> 0)
    forM_ [\p → p {progressGrown = progressGrown p - 64}, \p → p {progressGained = if progressGained p == 0 then 1 else 0}] $ \f →
      changed f >>= (`shouldSatisfy` either (const False) ("RecordsContradict" `isInfixOf`)) . refusal
  it "refuses to switch to a build that says it is complete before the cells it was asked for are written: a held reader and a fresh one see the version there was" $ do
    run ← worked
    let env = runEnv run
        records = Map.fromList (retainedRecords (runRef run))
    (token, pinned) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
    started ← must (begin run {runH = (runH run) {hStore = pinned}} (entriesOf run [(tile 8 8 4, stone)]))
    indexing ← must (until' inIndexBuild env started)
    forM_ [started, indexing] $ \h → do
      (left, why) ← withControl (\p → p {progressPhase = Complete}) h >>= must . runOut brisk env
      why `shouldSatisfy` isInfixOf "RecordsContradict TreeWork"
      fmap Map.fromList (readAll left token) `shouldBe` Right records
      must (compareRecords (Map.toList records) left)
      comparable (storeHeader (hStore left)) `shouldBe` comparable (retainedHeader (runRef run))

  it "refuses to switch to a build whose stored request is not the one it began with: the committed cells and revisions stay as they were" $ do
    run ← worked
    started ← must (begin run (entriesOf run [(tile 8 8 4, stone)]))
    (left, why) ← withControl (\p → p {progressEntries = [e {replaceFinal = slab} | e ← progressEntries p]}) started >>= must . runOut brisk (runEnv run)
    why `shouldSatisfy` isInfixOf "RecordsContradict"
    must (compareRecords (retainedRecords (runRef run)) left)
    comparable (storeHeader (hStore left)) `shouldBe` comparable (retainedHeader (runRef run))
  it "refuses a publication that may read fewer records than one of its steps can, and publishes with that many" $ do
    run ← worked
    let reading n = Pace standardBounds {bdMaxReads = n} 0
        -- from no page at all, and with no page asked for
        refused h = [why | n ← [0, publicationReads - 1], BuildBy (Refused why) ← [planBuildStepWith standardBounds {bdMaxReads = n} (runEnv run) (hStore h) (storeWindow (hStore h))], ("CapacityBlocked CapacityReads " <> show publicationReads <> " " <> show n) `isInfixOf` show why]
    -- before its first output, and with every output taken
    complete ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' (== Closing Complete) (runEnv run))
    refused complete `shouldSatisfy` ((== 2) . length)
    beforeLast run complete >>= \h → refused h `shouldSatisfy` ((== 2) . length)
    -- with that many it ends as it does with the standard allowance
    (least, _, _) ← must (finish (reading publicationReads) (runEnv run) complete)
    (most, _, _) ← must (finish brisk (runEnv run) complete)
    must (storeRecords most) >>= \records → must (compareRecords records least)
    storeHeader (hStore least) `shouldBe` storeHeader (hStore most)
  it "never needs more reads than the least allowance there is" $
    case mkDiscoveryLimits (limitsSpec 64) {specInspectedRecords = 1} of
      Left (LimitBelowProgress FieldInspectedRecords _ least) → do
        publicationReads `shouldBe` closureStepUnits + candidateOpenReads
        toInteger publicationReads `shouldSatisfy` (<= min least (toInteger maxTypedReads))
      other → expectationFailure ("accepted: " <> either show (const "limits") other)
  it "refuses exact air wherever a run is decoded, though every checksum agrees, and completes a build whose request holds air" $ do
    run ← worked
    let entries = entriesOf run [(tile 8 8 4, stone)]
        ArenaId arena = siArena (hIdent (runH run))
        -- an exact cell's three bytes follow the run's end and its tag
        emptied v = BS.take 9 v <> BS.replicate 3 0 <> BS.drop 12 v
        exact v = BS.length v >= 12 && BS.index v 8 == 2
        leavesOf h root = [(PageNo n, page, es) | n ← twPages (walkTree arena (siSource (hIdent h)) (diskRead (hDisk h)) ((\(PageNo p) → p) <$> root (storeRoots (hStore h)))), Just (Right page@(Page _ _ _ (Leaf es))) ← [decodePage (hIdent h) (cfgUsablePages (hCfg h)) (PageNo n) <$> diskRead (hDisk h) (PageNo n)]]
        forged h root isRun = case [(at, page {pgBody = Leaf [(k', if k' == k then emptied v' else v') | (k', v') ← es]}, k) | (at, page, es) ← leavesOf h root, (k, v) ← es, isRun k, exact v] of
          (at, page, k) : _ → (,k) <$> must (forgePage h at page)
          [] → fail "no exact run"
    map replaceObserved entries `shouldSatisfy` elem Air
    complete ← must (begin run entries >>= until' (== Closing Complete) (runEnv run))
    -- a committed run
    (committedRun, key) ← forged (runH run) rRuns (const True)
    case decodeKey TreeRuns key of
      Just (KeyRun col lo) → either id (const "an answer") (fromRecords (\p → fetchFloorRun p col lo) committedRun) `shouldSatisfy` isInfixOf "MalformedValue"
      other → expectationFailure ("not a run: " <> show other)
    -- an output of a build
    (output, _) ← forged complete rWork (\k → case decodeWorkKey k of Just (WorkOutput (KeyRun _ _)) → True; _ → False)
    (_, refusedOutput) ← must (runOut brisk (runEnv run) output)
    refusedOutput `shouldSatisfy` isInfixOf "MalformedValue"
    -- the run a build is at
    let at cell = withControl (\p → p {progressPhase = Runs Nothing (Just (Open (columnAt 8 8) 4 5 (PieceRun (RunValue (BodyExact cell) Nothing))))}) complete
        control = fromWork (`workRecord` WorkProgress)
    at stone >>= \h → control h `shouldSatisfy` either (const False) isJust
    at Air >>= \h → control h `shouldSatisfy` either (isInfixOf "RecordsContradict TreeWork") (const False)
    -- the build itself goes on from its stored request alone
    (done, _, _) ← must (finish brisk (runEnv run) complete)
    placeOf done `shouldBe` Right Ended
  it "plans every step of a publication over a backing that answers each lookup once and refuses it after" $ do
    run ← worked
    forM_ (requests run) $ \entries → do
      complete ← must (begin run entries >>= until' (== Closing Complete) (runEnv run))
      let go ∷ Int → H → Expectation
          go n h
            | n > 4000 = expectationFailure "the publication did not end"
            | placeOf h == Right Ended = pure ()
            | otherwise = do
                let planned through records w = case planBuildStepThrough through records standardBounds (runEnv run) (hStore h) w of
                      BuildBy p → p
                      BuildExhausted _ p → p
                      BuildEnded → NoWork
                (_, full, _) ← must (fillFrom h (storeWindow (hStore h)) (planned id id))
                asked ← newIORef []
                case planned (onceWork asked) (onceRecords asked) full of
                  Planned plan → do
                    made ← length <$> readIORef asked
                    made `shouldSatisfy` (<= publicationReads)
                    must (committed h plan) >>= go (n + 1)
                  other → expectationFailure ("not planned: " <> take 400 (show other))
      go 0 complete
  it "refuses a control record whose bytes no build can hold, before it adds to them" $ do
    run ← worked
    started ← must (begin run (entriesOf run [(tile 8 8 4, stone)]))
    forM_ [maxBound, snd privateRange + 1, fst privateRange - 1] $ \bytes →
      (withControl (\p → p {progressBytes = bytes}) started >>= must . runOut brisk (runEnv run) >>= \(_, why) → why `shouldSatisfy` isInfixOf "RecordsContradict TreeWork")
  it "refuses to give back a page that a retirement entry names, while a switched build a reader pins still claims it" $ do
    run ← worked
    edited ← must (edit (runEnv run) (runH run) (tile 8 12 4))
    let roots = storeRoots (hStore edited)
        ArenaId arena = siArena (hIdent edited)
        total = cfgUsablePages (hCfg edited)
        retired = [PageNo pg | n ← twPages (walkTree arena (siSource (hIdent edited)) (diskRead (hDisk edited)) ((\(PageNo p) → p) <$> rRetire roots)), Just (Right (Page _ _ _ (Leaf es))) ← [decodePage (hIdent edited) total (PageNo n) <$> diskRead (hDisk edited) (PageNo n)], (k, v) ← es, Just (pg, _) ← [decodeRetiredPage total k v]]
    (_, pinned) ← must (either (Left . show) Right (acquireReader (hStore edited)))
    started ← must (begin run {runH = edited {hStore = pinned}} (entriesOf run [(tile 8 8 4, stone)]))
    (switched, _, _) ← must (finish brisk (runEnv run) started)
    claimed ← must (privately switched [(privatePageKey PageReplaced pg, Just privatePageMark) | pg ← retired])
    (planned, _, _) ← must (fillWith claimed (planMaintenance (hStore claimed)))
    planned `shouldSatisfy` \case Refused (Integrity (RetiredPageLive pg)) → pg `elem` retired; _ → False

  it "refuses a stored count of the order, or a change held for one, that is above its bound, and an addition that would pass it" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    -- the first changes held are to boundaries the order already counts
    let env = runEnv cut
        spread from = [tile (20 + 37 * i `mod` 1999) (61 * i `mod` 1999) 4 | i ← [from ..]]
    full ← must (crowd env (runH cut) (spread 1) >>= foldHeld >>= \h → crowd env h (spread 1000))
    let ArenaId arena = siArena (hIdent full)
        -- every leaf of a tree, its values changed
        forge = forgeAll full
        forgeAll h0 root change = foldM raise h0 (twPages (walkTree arena (siSource (hIdent h0)) (diskRead (hDisk h0)) ((\(PageNo p) → p) <$> root (storeRoots (hStore h0)))))
          where
            raise h n = case decodePage (hIdent h) (cfgUsablePages (hCfg h)) (PageNo n) <$> diskRead (hDisk h) (PageNo n) of
              Just (Right page@(Page _ _ _ (Leaf es))) → forgePage h (PageNo n) page {pgBody = Leaf [(k, change k v) | (k, v) ← es]}
              _ → Right h
        -- the order's counts have the keys of nine bytes
        most = fromInteger (snd (fieldRange BoundaryCount))
        counting n k v = if BS.length k == 9 then encodeBoundCount n else v
        maintained h = (\(planned, _, _) → planned) <$> fillWith h (planMaintenance (hStore h))
    greatest ← must (forge rOrder (counting most))
    above ← must (forge rOrder (counting (most + 1)))
    wrapping ← must (forge rOrder (counting maxBound))
    changed ← must (forge rPending (\_ _ → encodeBoundChange maxBound))
    maintained greatest `shouldBe` Right (Refused (Integrity (RecordsContradict TreeOrder)))
    map maintained [above, wrapping, changed] `shouldSatisfy` all (either (isInfixOf "MalformedValue") (const False))
    -- nor is a lookup answered from one
    map (fromRecords (\prov → fetchBound prov Content AxisZ True 5)) [above, wrapping, changed] `shouldSatisfy` all (either (isInfixOf "MalformedValue") (const False))
    -- a change no edit left there would take the room of the next edit, which maintenance does not owe
    ready ← must (foldHeld full)
    crowded ← must (forgeHeld ready)
    either id (const "an edit") (edit env crowded (tile 1500 1500 4)) `shouldSatisfy` isInfixOf "MalformedValue"
    -- nor is a count at its bound answered with a change held for it
    risen ← must (forge rOrder (counting most) >>= \h → forgeAll h rPending (\_ _ → encodeBoundChange 1))
    [either id (const "") (fromRecords (\prov → fetchBound prov Content AxisZ up v) risen) | up ← [True, False], v ← [0 .. 9]] `shouldSatisfy` any (isInfixOf "TreeOrder")
    -- the changes held are one leaf
    at ← maybe (fail "no changes are held") pure (rPending (storeRoots (hStore ready)))
    let deeper = \case Page t _ n (Leaf es@((k, _) : (k', _) : _)) → Page t 1 n (Inner [(k, Child at 0), (k', Child (PageNo 9) (fromIntegral (length es)))]); page → page
    page ← must (maybe (Left "no page") Right (diskRead (hDisk ready) at) >>= either (Left . show) Right . decodePage (hIdent ready) (cfgUsablePages (hCfg ready)) at)
    tall ← must (forgePage ready at (deeper page))
    either id (const "an edit") (edit env tall (tile 1500 1500 4)) `shouldSatisfy` isInfixOf "BadLevel"
    -- the areas of a shape: one more like one there is
    let hdr = storeHeader (hStore greatest)
        Authority a (Revision c) k (Revision st) = hAuthority hdr
        next = hdr {hAuthority = Authority a (Revision (c + 1)) k (Revision (st + 1))}
    (lower, (x1, y1, z1), node) ← maybe (fail "no area") pure (listToMaybe [(lower, upper, node) | (KeyArea lower, RecArea upper node) ← retainedRecords (runRef cut)])
    let TileCoord x y z = lower
        beside = either (error . show) id (tileCoord (toInteger' x - 4096) (toInteger' y) (toInteger' z))
    (_, outcome) ← must (commitDelta greatest Ordinary (Delta (hAuthority hdr) next True False 1 [(KeyArea beside, Just (RecArea (x1 - 4096, y1, z1) node))]))
    show outcome `shouldSatisfy` isInfixOf "RecordsContradict TreeOrder"

  it "refuses a page changed on the disk, though every checksum on the disk agrees with it: the root's is kept in memory" $ do
    run ← worked
    built ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    let roots = storeRoots (hStore built)
        stepped h = either id (const "a step") (step brisk (runEnv run) h)
        shorter page = case pgBody page of Leaf es → page {pgBody = Leaf (init es)}; _ → page
        ArenaId arena = siArena (hIdent built)
        leaves = [(PageNo n, page) | n ← twPages (walkTree arena (siSource (hIdent built)) (diskRead (hDisk built)) ((\(PageNo p) → p) <$> rWork roots)), Just (Right page@(Page _ _ _ (Leaf (_ : _ : _)))) ← [decodePage (hIdent built) (cfgUsablePages (hCfg built)) (PageNo n) <$> diskRead (hDisk built) (PageNo n)]]
    (at, page) ← maybe (fail "no private records") pure (listToMaybe leaves)
    forged ← must (forgePage built at (shorter page))
    stepped forged {hStore = hStore built} `shouldSatisfy` isInfixOf "ChildChecksum"

  it "refuses a page of the order, the changes held or a build's records that is changed alone: a committed read, a read through a pin and a resumed step never answer from it" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    -- the reader's roots are no longer the committed ones
    (token, pinned) ← must (either (Left . show) Right (acquireReader (hStore (runH cut))))
    edited ← must (crowd (runEnv cut) ((runH cut) {hStore = pinned}) [tile 8 12 4, tile 300 300 4])
    let pins = storeRoots (hStore (runH cut))
        areas = [lower | (KeyArea lower, _) ← retainedRecords (runRef cut)]
        -- a count one more, a class known or not, a change one more
        counted (k, v)
          | BS.length k == 9, BS.index k 0 < 6 = Just (k, BS.snoc (BS.init v) (BS.last v + 1))
          | BS.length k == 25 = Just (k, BS.snoc (BS.init v) (1 - BS.last v))
          | otherwise = Nothing
        held (k, v) = Just (k, BS.cons (if BS.head v == 255 then 1 else BS.head v + 1) (BS.tail v))
        shown ∷ Show a ⇒ Fetch a → Fetch String
        shown = \case Found a → Found (show a); Absent → Absent; Unavailable missing → Unavailable missing
        asks = [shown . (`fetchArea` lower) | lower ← areas] <> [\prov → shown (fetchBound prov kind axis up v) | kind ← [Content, Name], axis ← [AxisX, AxisY, AxisZ], up ← [True, False], v ← [0, 5, 9]]
        judged whole reading forged =
          [ (reading ask whole, reading ask f) | f ← forged, ask ← asks ]
        -- what it answered before, or refused for the page's checksum; and some are
        sound pairs = all (\(was, now) → now == was || either (isInfixOf "ChildChecksum") (const False) now) pairs && any (\(was, now) → now /= was) pairs
        roots = storeRoots (hStore edited)
    [sound (judged edited fromRecords (changedAlone edited (root roots) change)) | (root, change) ← [(rOrder, counted), (rPending, held)]] `shouldBe` [True, True]
    [sound (judged edited (fromPin token) (changedAlone edited (root pins) change)) | (root, change) ← [(rOrder, counted), (rPending, held)]] `shouldBe` [True, True]
    -- every step reads the control record
    built ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    let control (k, v) = if decodeWorkKey k == Just WorkProgress then Just (k, BS.cons (BS.head v + 1) (BS.tail v)) else Nothing
        resumed = [either id (const "a step") (step brisk (runEnv run) h) | h ← changedAlone built (rWork (storeRoots (hStore built))) control]
    resumed `shouldSatisfy` \answers → not (null answers) && all (isInfixOf "ChildChecksum") answers

  it "refuses a step that cannot hold one unit with what it needs, and one the disk has no room for: the records and the pending work are as they were, and the build's pages are given back" $ do
    roomy ← worked
    let abandoned h = must (fillWith h (planAbandon (hStore h)) >>= \case (Planned plan, _, _) → committed h plan; (other, _, _) → Left (take 300 (show other)))
        given run ended = do
          must (compareRecords (retainedRecords (runRef run)) ended)
          after ← must (cleaned ended)
          leftOver after `shouldBe` (NoBuild, Nothing, 0)
          must (compareRecords (retainedRecords (runRef run)) after)
          comparable (storeHeader (hStore after)) `shouldBe` comparable (retainedHeader (runRef run))
    let begun run = must (begin run (entriesOf run [(tile 8 8 4, stone)]))
    (halfway, why) ← begun roomy >>= must . runOut (Pace standardBounds {bdPages = 3} 0) (runEnv roomy)
    (_, short) ← begun roomy >>= must . runOut (Pace standardBounds {bdReserve = 1, bdReserveMax = 1} 6) (runEnv roomy)
    -- the refusal says what the unit needs and what it may have
    let figures name from = [(need', limit) | Just rest ← map (stripPrefix name) (tails from), [(need', rest')] ← [reads rest ∷ [(Int, String)]], [(limit, _)] ← [reads rest' ∷ [(Int, String)]]]
    figures "TxnPagesExceeded " why `shouldSatisfy` \case [(need', 3)] → need' > 3; _ → False
    figures "BookkeepingExceeded " short `shouldSatisfy` \case [(need', 1)] → need' > 1; _ → False
    abandoned halfway >>= given roomy
    -- a step, whatever its size, that asks for more pages than the backing has
    let boundless = Pace standardBounds {bdReserve = fromIntegral (cfgUsablePages (hCfg (runH roomy)))} 0
    applying ← begun roomy >>= must . until' (\case Applying n → n > 0; _ → False) (runEnv roomy)
    (ended, full, tighter) ← must (exhaust boundless (runEnv roomy) applying)
    full `shouldSatisfy` \case DiskFull wanted free kept → wanted + kept > free; _ → False
    given roomy ended
    -- the same end, refused for what it needs when its own allowance is a byte short
    tighter `shouldSatisfy` \case BuildBy (Refused (Capacity (TxnRamExceeded need' limit))) → need' == limit + 1; _ → False

  it "tells the caller of a second closure that one is being prepared, as something to wait for" $ do
    run ← worked
    let entries = entriesOf run [(tile 8 8 4, stone)]
    live ← must (begin run entries)
    must (placeUnplanned live (\w → planClosure (runEnv run) (hStore live) w entries)) >>= \case
      PlacedBy refused → case snd (Protocol.advance (Protocol.newDriver (hStore live) (const refused))) of
        Protocol.Refuse why failure → (why, failure) `shouldBe` (Capacity BuildActive, FailBusy)
        _ → expectationFailure ("the driver did not refuse: " <> take 300 (show refused))
      other → expectationFailure ("the second closure was not refused: " <> take 300 (show other))

  it "halves a step too big for the room left on the disk: what fits is committed, and the same build goes on from it to its end" $ do
    run ← worked
    let cells = [(tile 8 8 4, stone)]
        env = runEnv run
        roomyCfg = hCfg (runH run)
        -- a step planned and committed without the suite's scan of every page, whose owners the forged pages have none of
        advance h = case planBuildStepWith standardBounds env (hStore h) (storeWindow (hStore h)) of
          BuildEnded → Right Nothing
          _ →
            fillFrom h (storeWindow (hStore h)) (\w → case planBuildStepWith standardBounds env (hStore h) w of BuildBy planned → planned; BuildExhausted _ planned → planned; BuildEnded → NoWork) >>= \case
              (Planned plan, _, _) → Just <$> commitChecked h plan
              (other, _, _) → Left ("a step was not planned: " <> take 300 (show other))
        toEnd n h
          | n > (4000 ∷ Int) = Left "the build did not end"
          | otherwise = advance h >>= maybe (Right h) (toEnd (n + 1))
        live h = case rPrivate (storeRoots (hStore h)) of Building {} → True; _ → False
        claimed = mClaimed . plMeasure
        -- the states of the build, each with what a full step claims, and the places it stands at, a full step leaves it at, and the
        -- largest smaller step that claims less does
        steps h = stepPlan brisk env h >>= \case
          Just (next, full) | live next → do
            halves ← catMaybes <$> traverse (\n → stepPlan (Pace standardBounds n) env h) [1 .. 6]
            places ← traverse placeOf (h : next : take 1 [part | (part, plan) ← halves, claimed plan < claimed full])
            ((places, (h, next, claimed full)) :) <$> steps next
          _ → Right []
        -- the same store with room, beside the reserve, for one page less than the full step claims; the used pages are live ones
        near h claim = do
          let roots0 = storeRoots (hStore h)
              extra = fromIntegral maxClaimPages
              roots = roots0 {rHw = rHw roots0 + extra, rLivePages = rLivePages roots0 + extra}
              usable = toInteger (rHw roots) + toInteger reservePages + toInteger claim - 1 - toInteger (rFreePages roots)
              bytes = 64 * 1024 * 1024
          cfg ← either (Left . show) Right (mkStoreConfig (specOf bytes (Just (bytes - usable * 4096))))
          pure h {hStore = storeFromRoots cfg (hIdent h) roots, hCfg = cfg}
    (whole, _) ← seal brisk run cells
    begun ← must (begin run (entriesOf run cells))
    found ← must (steps begun)
    (standing, next, claim) ← case [x | ([from, to, part], x) ← found, from /= to, from /= part, part /= to] of
      x : _ → pure x
      [] → fail "no smaller step of the build claims less than a full one"
    tight ← must (near standing claim)
    halved ← must (advance tight >>= maybe (Left "the build had ended") Right)
    -- the step goes on with the build, where it was ended for want of room
    (if live halved then "the build goes on" else "the build was discarded") `shouldBe` ("the build goes on" ∷ String)
    [from, part, full] ← must (traverse placeOf [standing, halved, next])
    (part == from, part == full) `shouldBe` (False, False)
    -- with room again it ends as it would have
    done ← must (toEnd 0 halved {hStore = storeFromRoots roomyCfg (hIdent halved) (storeRoots (hStore halved)), hCfg = roomyCfg})
    must (compareRecords (retainedRecords (runRef whole)) done)
    comparable (storeHeader (hStore done)) `shouldBe` comparable (retainedHeader (runRef whole))

  it "goes on with a cut that maintenance ran beside, to the records it would have had" $ do
    run ← worked
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]) >>= until' inRootWalk (runEnv run))
    kept ← must (cleaned halfway)
    (done, _, _) ← must (finish brisk (runEnv run) kept)
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    must (compareRecords (retainedRecords (runRef cut)) done)
    after ← must (cleaned done)
    leftOver after `shouldBe` (NoBuild, Nothing, 0)

  it "reads back every private record and every place a build can be at, and keeps the order of their keys" $ do
    let palette = siPalette (identFor junction)
        -- the last coordinate of a tile
        far = 2 ^ (62 ∷ Int) - 1 ∷ Int64
        box = BoxKey far far far
        outside = BoxKey 0 maxBound 0
        at = tile 1 2 3
        node = RebuiltNode (Revision maxBound) at True
        area = Area at (far, far, far) node
        link = KeyLink node
        column = either (error . show) id (mkColumn 1 2)
        piece = PieceRun (RunValue (BodyExact stone) (Just node))
        phases =
          [ Seed 1 6 (top QueuePlace), Walk (top QueuePlace) (top QueuePlace) 5, Scan (Just box), Label box (top QueuePlace) (top QueuePlace) 6, OldAreas (Just (KeyArea at)), DeadArea area box, ProbeArea area box, SplitArea area box
          , NewAreas (Just box) (Just area), Runs (Just (column, far)) (Just (Open column (far - 1) far piece)), Runs Nothing (Just (Open column 0 1 (PieceAir node))), Todos maxBound, Roots (Just node)
          , Links (Just link), SourceCheck node (Just link) (top SourceMember) (Just box), Counts (Just node), Complete
          ]
        two = [CellReplacement at stone slab, CellReplacement (tile 1 2 4) slab stone]
        base = Authority (ArenaId maxBound) (Revision maxBound) (Revision maxBound) (Revision maxBound)
        states = [(WorkProgress, WorkState (ClosureProgress base two p (top PrivateBytes) (top GrownBytes) (top OutputBytes) (top Outputs) (top ChangedCells) (top GainedClasses) maxBound maxBound (top FinishedObligations))) | p ← phases]
        others =
          [ (WorkBox box, WorkMember (Just box)), (WorkBox box, WorkMember Nothing), (WorkColumn far (-1) 0, WorkMark), (WorkQueue (top QueuePlace), WorkWaiting box), (WorkClass box, WorkCounted (Tally True False))
          , (WorkCount node, WorkNumber (top CountedLinks)), (WorkDissolved node, WorkMark), (WorkGain box, WorkMark), (WorkOutput link, WorkWrites (Just (RecRoot (Root 1 True))))
          , (WorkOutput (KeyArea at), WorkWrites (Just (RecArea (9, 9, 9) node))), (WorkOutput (KeyTodo 4), WorkWrites Nothing)
          ]
        top ∷ Num a ⇒ Field → a
        top = fromInteger . snd . fieldRange
        back (key, value) = decodeWork palette key (BS.concat [bytes | (_, Just bytes) ← encodeWork palette key (Just value)])
    map back (states <> others) `shouldBe` map (Just . snd) (states <> others)
    -- a place no step can be at is no progress
    let placed p = WorkState (ClosureProgress base two p (fst privateRange) 0 0 0 0 0 0 0 0)
    map (\p → back (WorkProgress, placed p)) [Seed 3 0 0, Seed 0 7 0, Walk 0 0 6, Label box 0 0 7, Scan (Just outside), Runs Nothing (Just (Open column 1 1 piece))] `shouldBe` replicate 6 Nothing
    -- nor is a figure that counts what cannot be fewer than none
    map (\change → back (WorkProgress, WorkState (change (ClosureProgress base two Complete (fst privateRange) 0 0 0 0 0 0 0 0)))) [\p → p {progressWrites = -1}, \p → p {progressBytes = 0}, \p → p {progressBytes = maxBound}, \p → p {progressGrown = minBound}] `shouldBe` replicate 4 Nothing
    -- nor is a queue whose end is before its head, or a count no history can hold
    map back [(WorkProgress, placed (Walk 2 1 0)), (WorkCount node, WorkNumber maxBound)] `shouldBe` [Nothing, Nothing]
    -- nor is a box outside the world one a build has
    map back [(WorkQueue 0, WorkWaiting outside), (WorkBox box, WorkMember (Just outside))] `shouldBe` [Nothing, Nothing]
    let keys = map fst others
    map (decodeWorkKey . encodeWorkKey) keys `shouldBe` map Just keys
    [compare (encodeWorkKey a) (encodeWorkKey b) | a ← keys, b ← keys] `shouldBe` [compare a b | a ← keys, b ← keys]

  it "finds the area of a tile within the pages one reader may pin, where areas of a hundred shapes lie together" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let at i k = tile (shapeX i) (5000 * k) 20
    h ← storingAll (runH cut) (hundredShapes (closureNode cut))
    sequence_ [fromRecords (\p → fetchArea p (at i 3)) h `shouldSatisfy` either (const False) (maybe False ((== at i 3) . areaLower)) | i ← [0, 10 .. 90]]
    fromRecords (\p → fetchArea p (tile (shapeX 58 - 1) 5 25)) h `shouldBe` Right Nothing
    -- a reader of fewer pages than the lookup reads goes on from where it was
    within ← must (mapM (areaWithin 20 h) ([at i 3 | i ← [0, 10 .. 90]] <> [tile (shapeX 58 - 1) 5 25]))
    map (fmap areaLower . fst) within `shouldBe` (map (\i → Just (at i 3)) [0, 10 .. 90] <> [Nothing])
    map snd within `shouldSatisfy` or

  it "finds the area of a tile where areas fill a cell of their class, within the pages one reader may pin" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let node = closureNode cut
        -- areas of nine tiles a side, with a tile between two of them
        at i j k = tile (64000 + 10 * i) (10 * j) (64 + 10 * k)
        dense = [(KeyArea (at i j k), RecArea (fromInteger (64009 + 10 * i), fromInteger (10 * j + 9), fromInteger (73 + 10 * k)) node) | i ← [0 .. 6], j ← [0 .. 6], k ← [0 .. 6]]
    h ← storingAll (runH cut) dense
    [areaLower <$> found | i ← [0 .. 6], Right found ← [fromRecords (\p → fetchArea p (at i i i)) h]] `shouldBe` [Just (at i i i) | i ← [0 .. 6]]
    fromRecords (\p → fetchArea p (tile 64009 0 64)) h `shouldBe` Right Nothing
    within ← must (mapM (areaWithin 20 h) [at 6 6 6, tile 64009 0 64])
    map (fmap areaLower . fst) within `shouldBe` [Just (at 6 6 6), Nothing]

  it "does not go on from how far an area lookup got in other roots: the answer and the pages it asks for are a fresh window's" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let at = tile (shapeX 58 - 1) 5 25
    old ← storingAll (runH cut) (hundredShapes (closureNode cut))
    (held, _, got) ← must (areaWalked old at (storeWindow (hStore old)))
    new ← storingAll old [(KeyArea at, RecArea (fromInteger (shapeX 58), 6, 26) (closureNode cut))]
    let carried = windowCheckpoint (Facts (fingerprintOf (hIdent old) (storeRoots (hStore old)) []) [] (maybe id (withAreaProgress at) got noReadFacts)) (storeWindow (hStore new))
    (held, isJust got) `shouldBe` (Nothing, True)
    (fresh, freshPages, _) ← must (areaWalked new at (storeWindow (hStore new)))
    (resumed, resumedPages, _) ← must (areaWalked new at carried)
    (areaLower <$> fresh, freshPages == []) `shouldBe` (Just at, False)
    (resumed, resumedPages) `shouldBe` (fresh, freshPages)

  it "asks for the pages a fresh window would when a reader retries with how far a lookup got in another version, whose order is the same" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let at = tile (shapeX 58 - 1) 5 25
    old ← storingAll (runH cut) (hundredShapes (closureNode cut))
    (_, _, got) ← must (areaWalked old at (storeWindow (hStore old)))
    -- maintenance publishes another version and leaves the order as it was
    new ← must (fillWith old (planMaintenance (hStore old)) >>= \case (Planned plan, _, _) → commitChecked old plan; (other, _, _) → Left (take 300 (show other)))
    (rOrder (storeRoots (hStore new)) == rOrder (storeRoots (hStore old)), storeVersion (hStore new) > storeVersion (hStore old), isJust got) `shouldBe` (True, True, True)
    (token, held) ← must (either (Left . show) Right (acquireReader (hStore new)))
    let pinned = new {hStore = held}
    fresh ← must (either (Left . show) Right (readerWindow held token))
    let carried = windowCheckpoint (Facts (fingerprintOf (hIdent old) (storeRoots (hStore old)) []) [] (maybe id (withAreaProgress at) got noReadFacts)) fresh
    (found, pages, _) ← must (areaPinned pinned token at fresh)
    (resumed, resumedPages, _) ← must (areaPinned pinned token at carried)
    (resumed, resumedPages) `shouldBe` (found, pages)

  it "reports records and headers that break the rules of a history with a closure at the read that meets them, never as absent" $ do
    run ← worked
    (cut, _) ← seal brisk run [(tile 8 8 4, stone)]
    let env = runEnv cut
        h = runH cut
        ref = runRef cut
        hdr = storeHeader (hStore h)
        Authority a (Revision c) k (Revision st) = hAuthority hdr
        next = hdr {hAuthority = Authority a (Revision (c + 1)) k (Revision (st + 1))}
        -- an edit that stores what it is given, whatever it says
        storing writes = must (commitDelta h Ordinary (Delta (hAuthority hdr) next True False 1 writes) >>= \case (h', Committed _) → Right h'; (_, other) → Left (show other))
        areas = [(lower, upper, node) | (KeyArea lower, RecArea upper node) ← retainedRecords ref]
        refused what = either (isInfixOf what) (const False)
    (lower@(TileCoord x y z), (x1, y1, z1), node) ← maybe (fail "no area") pure (listToMaybe areas)
    let inside p = fromRecords (\prov → fetchArea prov lower) p
        under = either (error . show) id (tileCoord (toInteger' x - 1) (toInteger' y) (toInteger' z))
        unborn = case node of RebuiltNode (Revision _) t known → RebuiltNode (Revision (c + 5)) t known; other → other
    -- two areas hold one tile
    storing [(KeyArea under, Just (RecArea (x1, y1, z1) node))] >>= (`shouldSatisfy` refused "RecordsContradict") . inside
    -- an area is named by a closure that has not happened
    storing [(KeyArea lower, Just (RecArea (x1, y1, z1) unborn))] >>= (`shouldSatisfy` refused "RecordsContradict") . inside
    -- a class the closure named as known has a root that is not known, itself or through a link
    let known = case node of RebuiltNode revision at _ → RebuiltNode revision at True; other → other
        unknown = RebuiltNode (authContent (hAuthority hdr)) (tile 2 2 2) False
        naming links = storing ((KeyArea lower, Just (RecArea (x1, y1, z1) known)) : links)
        asked h' = knowledgeThrough h' (\prov → queryCellClass env prov lower)
    naming [(KeyLink known, Just (RecRoot (Root 1 False)))] >>= (`shouldSatisfy` refused "MalformedRecord") . asked
    naming [(KeyLink known, Just (RecChild unknown)), (KeyLink unknown, Just (RecRoot (Root 2 False)))] >>= (`shouldSatisfy` refused "MalformedRecord") . asked
    -- an area's class has no record
    storing [(KeyLink node, Nothing)] >>= \h' → knowledgeThrough h' (\prov → queryCellClass env prov lower) `shouldSatisfy` refused "RetiredNode"
    -- an area reaches past the end of the world, and a name a closure gave has the revision no edit makes
    let forgedIn root change = must (maybe (Left "no such entry") (\page → forgePage h (pgNo page) page) (listToMaybe (changedLeaves h (root (storeRoots (hStore h))) change)))
    forgedIn rOrder (\(key, v) → if BS.length key == 25 then Just (key, biased (2 ^ (62 ∷ Int) + 1) <> BS.drop 8 v) else Nothing) >>= (`shouldSatisfy` refused "MalformedValue") . inside
    forgedIn rLinks (\(key, v) → if BS.head key == 4 then Just (BS.cons 4 (BS.replicate 8 0) <> BS.drop 9 key, v) else Nothing) >>= (`shouldSatisfy` refused "MalformedKey") . asked
    -- the header counts more finished obligations than the queue holds
    let forged = h {hStore = modifyRoots (\r → r {rHeader = hdr {hConsumed = hTail hdr - hHead hdr + 1}}) (hStore h)}
    (\(planned, _, _) → planned) <$> fillWith forged (planMaintenance (hStore forged)) `shouldBe` Right (Refused (Integrity CorruptCounters))
    -- the header counts a number of them the queue could hold, but does not
    let miscounted = h {hStore = modifyRoots (\r → r {rHeader = hdr {hConsumed = if hConsumed hdr == 0 then 1 else hConsumed hdr - 1}}) (hStore h)}
    hTail hdr - hHead hdr `shouldSatisfy` (>= 1)
    -- it asks for discovery though it may count nothing pending, and no edit is judged by its count
    discoveryOwed (hStore miscounted) `shouldBe` True
    let corrupt p = (\(planned, _, _) → planned) <$> fillWith miscounted p `shouldBe` Right (Refused (Integrity CorruptCounters))
    corrupt (planDiscovery env (hStore miscounted))
    corrupt (\w → planRemoval env (hStore miscounted) w (tile 2 2 4))
    -- a build's place is one no step can be at
    halfway ← must (begin run (entriesOf run [(tile 8 8 4, stone)]))
    let s = hStore halfway
        outside = WorkState (ClosureProgress (hAuthority (storeHeader s)) [CellReplacement (tile 8 8 4) stone stone] (Seed 3 0 0) 0 0 0 0 0 0 0 0 0)
        entries = encodeWork (siPalette (hIdent halfway)) WorkProgress (Just outside)
        private h' es = must (privately h' es)
    misplaced ← private halfway entries
    -- a box it has queued lies outside the world
    astray ← private halfway (encodeWork (siPalette (hIdent halfway)) (WorkQueue maxBound) (Just (WorkWaiting (BoxKey maxBound 0 0))))
    fillWith astray (\w → case planBuildStep env (hStore astray) w of BuildBy planned → planned; _ → NoWork) `shouldSatisfy` either (isInfixOf "MalformedValue") (const False)
    (\(planned, _, _) → planned) <$> fillWith misplaced (\w → case planBuildStep env (hStore misplaced) w of BuildBy planned → planned; _ → NoWork) `shouldBe` Right (Refused (Integrity (RecordsContradict TreeWork)))
    -- a build claims a page the committed records are in: ending it gives the page back to no one
    root ← maybe (fail "no runs") pure (rRuns (storeRoots s))
    claimed ← private halfway [(privatePageKey PageMade root, Just privatePageMark)]
    -- and another one past the pages the store uses
    beyond ← private halfway [(privatePageKey PageMade (PageNo (rHw (storeRoots s) + 40)), Just privatePageMark)]
    let abandoned h' = must (fillWith h' (planAbandon (hStore h')) >>= \case (Planned plan, _, _) → commitChecked h' plan; (other, _, _) → Left (take 300 (show other)))
    ended ← abandoned claimed
    endedBeyond ← abandoned beyond
    let clearing h' n = case fillWith h' (planMaintenance (hStore h')) of
          Right (Planned plan, _, _) | n < (200 ∷ Int) → either Left (\h'' → clearing h'' (n + 1)) (commitChecked h' plan)
          Right (planned, _, _) → Right planned
          Left why → Left why
    [clearing h' 0 | h' ← [ended, endedBeyond]] `shouldSatisfy` all (\case Right (Refused (Integrity _)) → True; _ → False)
  where
    toInteger' = toInteger . axisValue

-- | A request of one cell, and one of two whose second stays as it is.
requests ∷ Run → [[CellReplacement]]
requests run = [entriesOf run [(tile 8 8 4, stone)], pair]
  where
    unchanged e = e {replaceFinal = replaceObserved e}
    pair = case entriesOf run [(tile 8 8 4, stone), (tile 8 9 4, slab)] of
      [cell, beside] → [cell, unchanged beside]
      other → other

-- | A build as its last step finds it.
beforeLast ∷ Run → H → IO H
beforeLast run h = do
  next ← must (step brisk (runEnv run) h) >>= maybe (fail "the build ended") pure
  if placeOf next == Right Ended then pure h else beforeLast run next

-- | A provider of a backing that answers a lookup once and refuses it after.
onceWork ∷ IORef [Either WorkLookup Lookup] → WorkProvider → WorkProvider
onceWork asked p =
  WorkProvider
    { workRecord = \k → once asked (Left (WorkAt k)) (WorkUnavailable (WorkAt k)) (workRecord p k)
    , workAbove = \k → once asked (Left (WorkAfter k)) (WorkUnavailable (WorkAfter k)) (workAbove p k)
    }

onceRecords ∷ IORef [Either WorkLookup Lookup] → Provider → Provider
onceRecords asked p =
  p
    { fetchRecord = \k → unless' (LookupRecord k) (fetchRecord p k)
    , fetchFloorRun = \c z → unless' (LookupFloor c z) (fetchFloorRun p c z)
    , fetchArea = \t → unless' (LookupArea t) (fetchArea p t)
    , fetchNext = \k → unless' (LookupNext k) (fetchNext p k)
    , fetchBound = \k a u v → unless' (LookupBound k a u v) (fetchBound p k a u v)
    }
  where
    unless' ∷ Lookup → Fetch a → Fetch a
    unless' key = once asked (Right key) (Unavailable key)

{-# NOINLINE once #-}
once ∷ Eq k ⇒ IORef [k] → k → a → a → a
once asked key refused answer = unsafePerformIO (atomicModifyIORef' asked (\seen → if key `elem` seen then (seen, refused) else (key : seen, answer)))
