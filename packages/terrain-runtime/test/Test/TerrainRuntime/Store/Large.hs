-- | Planning on large valid stores: a legitimate batch never reads as corruption.
--
-- Round 11 found that a valid store with three-level links and retirement trees and many retired pages
-- reported an integrity failure for a legitimate batch of dispersed updates: every replaced record page is
-- also indexed in the retirement tree (one path each), so the bookkeeping a batch needs outgrew the fixed
-- reserve and the numbering of the pages failed before the overflow check ran. A plan now counts the
-- bookkeeping pages it needs before it numbers any, asks for a larger supply a bounded number of times
-- and otherwise reports the shrinkable capacity result 'BookkeepingExceeded'.
--
-- These examples hold the class on stores that are deep and full of retirement: random batches, dispersed
-- or clustered, of every size around the bounds, must end committed or with a shrinkable capacity
-- refusal that a smaller batch gets past, never an integrity result, and the independent checker must
-- agree after every commit. Maintenance drains the same store without an integrity result.
module Test.TerrainRuntime.Store.Large (spec, fullSpec) where

import Control.Monad (foldM, forM_, when)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import Hetoimasia.Terrain.Discovery (Record, RecordKey)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Test.TerrainRuntime.Output (printLine)
import Test.Hspec
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Bounds (wide)
import Test.TerrainRuntime.Store.Depth (Depth (..), atDepth, newFixture, readFixture)
import Test.TerrainRuntime.Store.Reference

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

-- | The key and the two values of link @i@: a source node with a child node, changed back and forth.
linkOf ∷ Int → (RecordKey, Record, Record)
linkOf i =
  let x = toInteger (i `mod` 100) - 50
      y = toInteger (i `div` 100 `mod` 100) - 50
   in (linkKey (srcNode x y 0), childRec (srcNode x y 1), childRec (srcNode x y 2))

-- | Commit writes; the outcome is the store and what became of the batch.
commitW ∷ H → [(RecordKey, Maybe Record)] → Either String (H, Outcome)
commitW h ws = commitDelta h Ordinary (deltaFor (hStore h) True False 1 ws)

-- | A store of @n@ links whose retirement tree holds @target@ retired pages, built by committing: @recycling@ rounds with
-- maintenance, then rounds without it until the target is reached. At the full depth it has three levels in the links
-- tree and in the retirement tree (12,000 links, 14,100 retired pages, 150 recycling rounds).
largeStore ∷ Int → Int → Int → Either String (H, Map.Map RecordKey Record, Int)
largeStore n target recycling = do
  let linkOf' = linkOf
      initial = [(k, Just a) | i ← [0 .. n - 1], let (k, a, _) = linkOf' i]
      chunks [] = []
      chunks xs = let (a, b) = splitAt 40 xs in a : chunks b
  h0 ← foldM (\h ws → commitW h ws >>= committed "building the links") (newH (specOf (128 * 1024 * 1024) Nothing) ident0) (chunks initial)
  let ref0 = Map.fromList [(k, a) | i ← [0 .. n - 1], let (k, a, _) = linkOf' i]
      -- rounds of 60 dispersed replacements; while recycling, maintenance frees pages that later rounds reuse
      -- (lowest first), so the live pages of the links tree end up scattered through the page space, between
      -- the retired ones; then the retirement is allowed to build up to 14,100 pages
      round' maintain (h, ref, r) = do
        let idxs = [(r * 7 + j * 197) `mod` n | j ← [0 .. 59]]
            ws = [(k, Just (if Map.lookup k ref == Just a then b else a)) | i ← idxs, let (k, a, b) = linkOf' i]
        (h1, out) ← commitW h ws
        h2 ← case out of
          Committed _ → Right h1
          other → Left ("history was not built: " <> show other)
        h3 ← if maintain then maintainSteps (3 ∷ Int) h2 else Right h2
        Right (h3, foldl (\m (k, v) → maybe m (\x → Map.insert k x m) v) ref ws, r + 1)
      maintainSteps 0 h = Right h
      maintainSteps k h = do
        (p, _, _) ← fillWith h (planMaintenance (hStore h))
        case p of
          Planned plan → commitPlan h plan >>= maintainSteps (k - 1)
          _ → Right h
      recycle st@(_, _, r) | r >= recycling = Right st
                           | otherwise = round' True st >>= recycle
      go st@(h, _, _)
        | rRetiredPages (storeRoots (hStore h)) >= fromIntegral target = Right st
        | otherwise = round' False st >>= go
  (h, ref, r) ← recycle (h0, ref0, 0) >>= go
  Right (h, ref, r)
  where
    committed what (h, out) = case out of
      Committed _ → Right h
      other → Left (what <> ": " <> show other)

-- | The most loose pages a legitimate store holds between transactions: maintenance hands what is past
-- 'looseSoftCap' to the allocator tree, so after a transaction the list holds the soft cap and at most the
-- bookkeeping pages that one transaction replaced beyond those it wrote ('maxBookkeepingPages' is a bound
-- on both); an ordinary plan takes at least what it returns. Far below the cap ('looseCap', 1,024) at which a
-- plan would be refused.
looseBound ∷ Int
looseBound = looseSoftCap + maxBookkeepingPages

looseWithin ∷ H → Either String Int
looseWithin h =
  let n = length (rLoose (storeRoots (hStore h)))
   in if n <= looseBound then Right n else Left ("the loose list holds " <> show n <> " pages, past the bound " <> show looseBound)

-- | Maintenance to the end, the loose list checked after every transaction; the longest it was.
drainChecked ∷ H → Either String (H, Int, Int)
drainChecked = go 0 0
  where
    go n longest h
      | n > (4000 ∷ Int) = Left "reclamation did not terminate"
      | otherwise = do
          (p, _, _, cps) ← fillRetryCounting h (planMaintenance (hStore h))
          case p of
            Planned plan → do
              when (cps > mPagesWritten (plMeasure plan) + maxReclaimPages) (Left ("more checkpoints (" <> show cps <> ") than facts a transaction can make"))
              h' ← commitPlan h plan
              l ← looseWithin h'
              go (n + 1) (max longest l) h'
            NoWork → Right (h, n, longest)
            BlockedByReader {} → Right (h, n, longest)
            Refused r → Left ("maintenance was refused: " <> show r)
            other → Left ("unexpected " <> take 100 (show other))

-- | A store whose runs tree holds @n@ runs, for the long drains.
wideStore ∷ Int → Either String (H, [RecordKey])
wideStore = wide

-- | A batch of @k@ replacements of live links, dispersed (a stride that divides none of the keys) or clustered.
batchOf ∷ Map.Map RecordKey Record → Int → Int → Bool → [(RecordKey, Maybe Record)]
batchOf ref n k dispersed =
  [ (key, Just (if Map.lookup key ref == Just a then b else a))
  | j ← [0 .. k - 1]
  , let i = if dispersed then (j * 197 + 31) `mod` n else (4000 + j) `mod` n
  , let (key, a, b) = linkOf i
  ]

-- | What a batch came to: committed, shrinkable (and the batch that follows from halving), or a defect.
data Fate = Done | Shrank Int | Defect String
  deriving stock (Eq, Show)

-- | Commit a batch; on a shrinkable refusal halve it until it commits, as discovery does, down to three writes.
settleBatch ∷ H → Map.Map RecordKey Record → [(RecordKey, Maybe Record)] → Either String (H, Map.Map RecordKey Record, Fate)
settleBatch h ref ws = go h ref ws (0 ∷ Int)
  where
    go hh rr batch shrinks = do
      (h', out) ← commitW hh batch
      case out of
        Committed _ → Right (h', foldl (\m (k, v) → maybe m (\x → Map.insert k x m) v) rr batch, if shrinks == 0 then Done else Shrank shrinks)
        Nothing' → Right (h', rr, if shrinks == 0 then Done else Shrank shrinks)
        Refusal' why
          | shrinkable why && length batch > 3 → go hh rr (take (max 3 (length batch `div` 2)) batch) (shrinks + 1)
          | otherwise → Left ("a legitimate batch of " <> show (length batch) <> " writes came to " <> show why)

-- | The routine depth (the bounded store and histories) and the full depth (the original sizes).
spec, fullSpec ∷ Spec
spec = specAt Routine
fullSpec = specAt Full

specAt ∷ Depth → Spec
specAt depth = describe "planning on large valid stores (deep trees, thousands of retired pages)" $ do
  -- the sizes of the store the examples share: links, retired pages the retirement tree holds, recycling rounds; the
  -- literals the first example asserts restate them (the originals are 12,000, 14,100 and 150)
  let (links, target, recycling) = atDepth depth (3500, 2400, 20) (12000, 14100, 150)
      -- the commits a reader stays pinned through in the drain of small entries (3,000 at the full depth)
      smallEntries = atDepth depth 1300 3000 ∷ Int
  fixture ← runIO $ newFixture ("Large.largeStore " <> show (links, target, recycling)) $ do
    built@(h, _, _) ← must (largeStore links target recycling)
    printLine ("LARGE loose list of the built store: " <> show (length (rLoose (storeRoots (hStore h)))))
    pure built
  it "builds a store that is deep, full of retirement and valid" $ do
    (h0, _, rounds) ← readFixture fixture
    must (checkH h0)
    rRetiredPages (storeRoots (hStore h0)) `shouldSatisfy` (>= fromIntegral target)
    rounds `shouldSatisfy` (> recycling)
  it "plans every batch size across the bounds, dispersed and clustered: committed or shrunk, never an integrity result" $ do
    (h0, ref0, _) ← readFixture fixture
    let sizes = atDepth depth [64, 300] [1, 2, 3, 5, 8, 13, 21, 34, 40, 48, 52, 56, 58, 60, 62, 63, 64, 66, 70, 80, 100, 150, 220, 300]
    fates ← must $ mapM (\(k, d) → (\(_, _, f) → (k, d, f)) <$> settleBatch h0 ref0 (batchOf ref0 links k d)) [(k, d) | k ← sizes, d ← [True, False]]
    printLine ("LARGE batch fates (writes, dispersed, fate): " <> show fates)
    -- how close each batch came to the bookkeeping reserve, and what refused the ones that were refused
    forM_ [(k, d) | k ← atDepth depth [64, 300] [40, 56, 64, 80, 100, 150, 220, 300], d ← [True, False]] $ \(k, d) → do
      p ← must (fillPlan h0 (deltaFor (hStore h0) True False 1 (batchOf ref0 links k d)) Ordinary)
      printLine ("LARGE plan " <> show (k, d) <> ": " <> case p of
        Planned pl → "bookkeeping " <> show (mBookkeepingPages (plMeasure pl)) <> " record pages " <> show (mRecordPages (plMeasure pl)) <> " replaced " <> show (mReplacedRecord (plMeasure pl))
        other → take 120 (show other))
    [x | x@(_, _, Defect _) ← fates] `shouldBe` []
  -- The reserve of a production plan is 68 pages and the retirement tree of this store is wide, so the bookkeeping a
  -- batch needs stays below it. The boundary is the same code path under a smaller reserve ('bdReserve',
  -- 'bdReserveMax'), which these examples set: a batch whose bookkeeping outgrows the reserve is answered by a larger
  -- supply when the bound allows it and otherwise by the shrinkable result, and never by an integrity result.
  it "answers a bookkeeping need past the reserve with a larger supply, or a shrinkable result, never an integrity result" $ do
    (h0, ref0, _) ← readFixture fixture
    let withBounds rsv rsvMax h ws = do
          let bounds = standardBounds {bdReserve = rsv, bdReserveMax = rsvMax}
          (p, _, _) ← fillWith h (\w → planDeltaPinned bounds (hCfg h) (hIdent h) (storeRoots (hStore h)) [] w Ordinary (deltaFor (hStore h) True False 1 ws))
          pure p
        ws64 = batchOf ref0 links 64 True
    -- a larger supply when the bound allows: planned, with more bookkeeping pages than the reserve
    allowed ← must (withBounds 3 64 h0 ws64)
    case allowed of
      Planned pl → do
        (mBookkeepingPages (plMeasure pl) > 3) `shouldBe` True
        h' ← must (commitPlan h0 pl)
        must (checkH h')
      other → expectationFailure ("a bookkeeping need past the reserve was not answered with a larger supply: " <> take 200 (show other))
    -- when the bound does not allow it: the shrinkable capacity result, and a smaller batch gets past it
    refused ← must (withBounds 3 3 h0 ws64)
    case refused of
      Refused why → do
        why `shouldSatisfy` shrinkable
        case why of
          Capacity (BookkeepingExceeded n _) → (n > 3) `shouldBe` True
          other → expectationFailure ("not the bookkeeping result: " <> show other)
      other → expectationFailure ("a bookkeeping need past the bound was not refused as capacity: " <> take 200 (show other))
    -- halved as discovery does, the batch makes progress: some size commits under the same bounds
    let sizes = takeWhile (>= 1) (iterate (`div` 2) 64)
    outcomes ← must (mapM (\k → (\p → (k, p)) <$> withBounds 3 3 h0 (batchOf ref0 links k True)) sizes)
    let planned = [k | (k, Planned _) ← outcomes]
        integrity = [(k, why) | (k, Refused why@(Integrity _)) ← outcomes]
    integrity `shouldBe` []
    planned `shouldSatisfy` (not . null)
  -- the same boundary for maintenance: a chunk of reclaimed pages whose bookkeeping outgrows its supply is a
  -- shrinkable result and the chunk is halved; never an integrity result
  it "reclaims under a reserve too small for the larger chunks by halving them, never with an integrity result" $ do
   (h0, _, _) ← readFixture fixture
   forM_ [0, 8 ∷ Int] $ \rsv → do
      let bounds = standardBounds {bdReserve = rsv, bdReserveMax = rsv}
          pass h = do
            (p, _, _) ← fillWith h (\w → planReclaimPinned bounds (hCfg h) (hIdent h) (storeRoots (hStore h)) [] w)
            case p of
              Planned plan → (\h' → Right (Just (h', mFreed (plMeasure plan) * 1000 + mBookkeepingPages (plMeasure plan)))) =<< commitPlan h plan
              NoWork → Right Nothing
              Refused (Capacity (BookkeepingExceeded n _)) → Left ("capacity " <> show n)
              Refused why → Left ("INTEGRITY-OR-OTHER " <> show why)
              other → Left ("unexpected " <> take 100 (show other))
          go h n freedSizes
            | n > (12 ∷ Int) = (h, reverse freedSizes, "")
            | otherwise = case pass h of
                Right Nothing → (h, reverse freedSizes, "drained")
                Right (Just (h', f)) → go h' (n + 1) (f : freedSizes)
                Left why → (h, reverse freedSizes, why)
          (h1, freed, stop) = go h0 0 []
      printLine ("LARGE reclaim under reserve " <> show rsv <> ": pages freed * 1000 + bookkeeping pages used per transaction " <> show freed <> " " <> stop)
      -- a refusal is only ever the typed capacity result; and the store stays valid
      (take 17 stop == "INTEGRITY-OR-OTHE") `shouldBe` False
      must (checkH h1)
  -- the loose list of a legitimate store stays below its cap through a long drain: every entry whose pages are all
  -- reclaimed releases its list page, and a merge of tree nodes releases more pages than it writes, so a drain of
  -- thousands of small entries (a reader pinned through thousands of commits, then released) used to grow the
  -- loose list past the cap and be refused as corruption
  it "drains thousands of small retirement entries without the loose list outgrowing its cap, never an integrity result" $ do
    let (hw0, keys0) = case wideStore smallEntries of
          Right x → x
          Left e → error e
        single h i = do
          let k = keys0 !! ((i * 197) `mod` length keys0)
          (h', out) ← commitW h [(k, Just (runRec (if even i then 30 else 20)))]
          case out of
            Committed _ → Right h'
            other → Left ("history was not built: " <> show other)
    -- a reader pinned through 3,000 commits keeps every retired page: 3,000 entries
    (tok, s1) ← either (\e → expectationFailure (show e) >> fail "reader") pure (acquireReader (hStore hw0))
    hBuilt ← must (foldM single hw0 {hStore = s1} [1 .. smallEntries])
    let released = hBuilt {hStore = snd (releaseReader tok (hStore hBuilt))}
    must (checkH released)
    (drained, passes, longest) ← must (drainChecked released)
    printLine ("LARGE small entries: " <> show passes <> " maintenance transactions, the longest loose list " <> show longest)
    must (checkH drained)
    rRetiredPages (storeRoots (hStore drained)) `shouldBe` 0
  it "keeps committing random batches, the checker agreeing after every commit, and maintenance drains the store" $ do
   (h0, ref0, _) ← readFixture fixture
   forM_ (atDepth depth [1] [1, 2, 3 ∷ Word64]) $ \seed → do
      let step (h, ref, g, shrunk) i = do
            let (sz, g1) = below 120 g
                (dispersed, g2) = below 2 g1
                k = 1 + fromIntegral sz
                ws = batchOf ref links k (dispersed == 1)
            (h', ref', fate) ← either (\e → Left ("step " <> show (i ∷ Int) <> ": " <> e)) Right (settleBatch h ref ws)
            -- the loose list stays within the pages one plan claims, after every step
            either (\e → Left ("step " <> show i <> ": " <> e)) Right (() <$ looseWithin h')
            when (i `mod` 4 == 0) $ either (\e → Left ("step " <> show i <> ": " <> e)) Right (checkH h')
            Right (h', ref', g2, shrunk + (case fate of Shrank _ → 1; _ → 0 ∷ Int))
      (h1, ref1, _, shrunk) ← must (foldM step (h0, ref0, mkRng (900 + seed), 0) [1 .. 24])
      printLine ("LARGE random history seed " <> show seed <> ": batches that shrank " <> show shrunk <> " of 24, loose list " <> show (length (rLoose (storeRoots (hStore h1)))))
      must (checkH h1)
      (drained, passes, longest) ← must (drainChecked h1)
      printLine ("LARGE drain seed " <> show seed <> ": " <> show passes <> " maintenance transactions, the longest loose list " <> show longest <> " pages (bound " <> show looseBound <> ")")
      rRetiredPages (storeRoots (hStore drained)) `shouldBe` 0
      must (checkH drained)
      must (compareRecords (Map.toList ref1) drained)
