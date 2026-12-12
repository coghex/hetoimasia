-- | The driver of the store specs: a store, the disk its pages are written to, and
-- the loops an owner and its workers would run, with every measurement the evidence
-- reports.
--
-- Planning is the loop the contract describes: plan through a window; on a pending
-- page fetch it from the disk and plan again from the same window. A transaction is
-- then admitted, every page dispatched and completed (or failed, per the test) and,
-- when eligible, published.
module Test.TerrainRuntime.Store.Harness
  ( -- * The harness
    H (..)
  , Maxes (..)
  , newH
  , specOf
  , smallSpec
  , identOf
  , ident0
  , uncheckedWindow

    -- * Planning
  , fillPlan
  , chargeDominated
  , fillWith
  , fillRetry
  , fillRetryCounting
  , fillFrom
  , fillCounting
  , heightOf
  , withPins
  , noTailOf
  , resignChain
  , withBoundaryOrder
  , forgePage
  , noTailWithOldLeaves
  , deltaFor
  , Outcome (..)
  , commitDelta
  , foldHeld
  , commitPlan
  , runPlanned
  , reclaimAll
  , reclaimAllWithin
  , checkH
  , marksH
  , candidateMarksH
  , markedAt

    -- * Records
  , readAll
  , allRecords
  , storeRecords
  , keysFrom
  , compareRecords

    -- * Keys
  , runKey
  , runRec
  , linkKey
  , childRec
  , rootRec
  , todoKey
  , todoRec
  , tileAt
  , columnAt
  , srcNode
  ) where

import Control.Monad (foldM)
import qualified Data.ByteString as BS
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word64, Word8)
import Hetoimasia.Terrain.Cell (Column, mkColumn)
import Hetoimasia.Terrain.Connectivity (mkComponentKey)
import Hetoimasia.Terrain.Coordinate (RegionCoord, TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery
  ( Authority (..)
  , Header (..)
  , Node (..)
  , Record (..)
  , RecordKey (..)
  , Root (..)
  , Todo (..)
  , recordBounds
  )
import Hetoimasia.Terrain.Palette (emptyPalette)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime.Store.Admission (Credit (..), transactionCredits, worstTransactionCharge)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Body (..), Child (..), Page (..), decodePage, encodePage)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (encodeBound, encodeBoundCount, encodeFree)
import Hetoimasia.Terrain.Runtime.Store.Internal.State
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Test.TerrainRuntime.Store.Reference

-- | The bounds observed over a run: the evidence the specs report.
data Maxes = Maxes
  { mxPages ∷ !Int
  , mxRam ∷ !Int
  , mxSteps ∷ !Int
  , mxWindow ∷ !Int
  , mxClaim ∷ !Int
  , mxPlans ∷ !Int
  , mxWrites ∷ !Int
  , mxFreed ∷ !Int
  }
  deriving stock (Eq, Show)

-- | A store and its disk.
data H = H
  { hStore ∷ !Store
  , hDisk ∷ !Disk
  , hCfg ∷ !StoreConfig
  , hIdent ∷ !StoreIdentity
  , hMaxes ∷ !Maxes
  }

ident0 ∷ StoreIdentity
ident0 = identOf 1 7

identOf ∷ Word64 → Word64 → StoreIdentity
identOf a s = StoreIdentity (ArenaId a) s emptyPalette

-- | The default 64 MiB specification with a given overhead, so a test reaches a
-- small usable page space through a checked configuration.
specOf ∷ Integer → Maybe Integer → StoreSpec
specOf bytes overhead = StoreSpec bytes overhead (toInteger defaultOffsetLimit)

-- | The smallest allowance, 64 MiB, with the default overhead.
smallSpec ∷ StoreSpec
smallSpec = specOf (64 * 1024 * 1024) Nothing

newH ∷ StoreSpec → StoreIdentity → H
newH spec ident = case mkStoreConfig spec of
  Left e → error ("store configuration refused: " <> show e)
  Right cfg → H (newStore cfg ident) emptyDisk cfg ident (Maxes 0 0 0 0 0 0 0 0)

-- | Plan through a window filled from the disk, fetching each pending page. It
-- returns the outcome, the window and the pages fetched.
fillWith ∷ H → (Window → Planned) → Either String (Planned, Window, Int)
fillWith h = fillFrom h (storeWindow (hStore h))

-- | 'fillWith' as a caller of the public API drives it: a plan that answers that its window outgrew its
-- bounds is planned again through a fresh window of the same version with half the work ('reduceWork'),
-- down to a unit of one, which must fit. The outcome is what the last window gave.
fillRetry ∷ H → (Window → Planned) → Either String (Planned, Window, Int)
fillRetry h f = (\(p, w, n, _) → (p, w, n)) <$> fillRetryCounting h f

-- | 'fillRetry' counting the checkpoints taken over all the windows it used.
fillRetryCounting ∷ H → (Window → Planned) → Either String (Planned, Window, Int, Int)
fillRetryCounting h f = go (storeWindow (hStore h)) (0 ∷ Int) 0
  where
    go w0 k cps = do
      (p, w, n, c) ← fillCounting h w0 f
      case p of
        Refused (Capacity c') | windowBound c' →
          if windowWork w0 <= 1 || k > 12
            then Left ("a unit of work of one did not fit the window: " <> show c')
            else go (reduceWork w (storeWindow (hStore h))) (k + 1) (cps + c)
        other → Right (other, w, n, cps + c)
    windowBound c = case c of
      WindowExceeded _ _ → True
      WindowBytesExceeded _ _ → True
      ProbesExceeded _ _ → True
      _ → False

fillFrom ∷ H → Window → (Window → Planned) → Either String (Planned, Window, Int)
fillFrom h w00 f = (\(p, w, n, _) → (p, w, n)) <$> fillCounting h w00 f

-- | 'fillFrom' counting the checkpoints: a plan whose window filled while it was proving is continued through a
-- fresh window that keeps the facts it established ('windowCheckpoint'), as a caller of the public API does.
-- Returns the outcome, the last window, the pages and probes fetched and the checkpoints taken.
fillCounting ∷ H → Window → (Window → Planned) → Either String (Planned, Window, Int, Int)
fillCounting h w00 f = go w00 0 0
  where
    total = cfgUsablePages (hCfg h)
    go w n k
      | n > 40000 = Left "planning did not settle: too many pending pages"
      | otherwise = case f w of
      Pending p → case diskRead (hDisk h) p of
        Nothing → Left ("pending page not on disk: " <> show p)
        Just bs → case windowInsert total p bs w of
          Left e → Left ("page " <> show p <> " refused: " <> show e)
          Right w' → go w' (n + 1 ∷ Int) k
      -- a page the plan only has to classify: a page never written is nothing
      PendingProbes ps → go (foldl (\w' p → windowProbe total p (maybe BS.empty id (diskRead (hDisk h) p)) w') w ps) (n + 1 ∷ Int) k
      Checkpoint fs → go (windowCheckpoint fs w) (n + 1) (k + 1 ∷ Int)
      other → Right (other, w, n, k)

fillPlan ∷ H → Delta → TxClass → Either String Planned
fillPlan h d cls = (\(p, _, _) → p) <$> fillWith h (\w → planDeltaPinned standardBounds (hCfg h) (hIdent h) (storeRoots (hStore h)) (pinnedRoots (hStore h)) w cls d)

-- | A delta over the committed header: the next header advances the store revision
-- (and the content and knowledge revisions as the flags say), as #661 does.
deltaFor ∷ Store → Bool → Bool → Int → [(RecordKey, Maybe Record)] → Delta
deltaFor s terrain knowledge updates ws =
  let hdr = storeHeader s
      Authority a (Revision c) (Revision k) (Revision st) = hAuthority hdr
      next = hdr {hAuthority = Authority a (Revision (if terrain then c + 1 else c)) (Revision (if knowledge then k + 1 else k)) (Revision (st + 1))}
   in Delta (hAuthority hdr) next terrain knowledge updates ws

-- | What one transaction did.
data Outcome
  = Committed Plan
  | Nothing'
  | Refusal' PlanRefusal
  deriving stock (Eq, Show)

-- | Admit, write every page and publish: the whole happy path.
-- | The dominance property of the RAM charge, checked for EVERY plan the suite commits: a plan is charged no more than the worst case the
-- admission funds, component by component and account by account (the accounts 'mkEditBankConfig' sizes from that worst case), so a
-- term the charge gains that a worst case forgot fails here, wherever the first plan with that term commits.
chargeDominated ∷ Plan → Either String ()
chargeDominated plan
  | null overComponent && null overCredit = Right ()
  | otherwise = Left ("a plan is charged more RAM than the worst case: components " <> show overComponent <> ", credits " <> show overCredit)
  where
    r = mRam (plMeasure plan)
    w = worstTransactionCharge
    components ∷ RamCharge → [(String, Int)]
    components c = [("io", ramIoBuffers c), ("decoded", ramDecodedCopies c), ("keys", ramKeys c), ("scratch", ramScratch c), ("pagePins", ramPagePins c), ("rootControl", ramRootControl c), ("continuation", ramContinuation c)]
    overComponent = [(n, a, b) | ((n, a), (_, b)) ← zip (components r) (components w), a > b]
    amount cr = case cr of
      StagingCredit n → n
      ControlCredit n → n
      CacheCredit _ n _ _ → n
    overCredit = [(a, b) | (a, b) ← zip (map amount (transactionCredits (ArenaId 1) r)) (map amount (transactionCredits (ArenaId 1) w)), a > b]

commitPlan ∷ H → Plan → Either String H
commitPlan h plan = do
  chargeDominated plan
  (tid, s1) ← either (Left . ("admit: " <>) . show) Right (admit plan (hStore h))
  let go (s, d) (p, bs) = do
        let (r1, sa) = dispatchWrite tid p s
        if r1 /= Applied then Left ("dispatch " <> show p) else Right ()
        let (r2, sb) = completeWrite tid p WriteDone sa
        if r2 /= Applied then Left ("complete " <> show p) else Right ()
        Right (sb, diskWrite p bs d)
  (s2, d2) ← foldM go (s1, hDisk h) (plPages plan)
  (_, s3) ← either (Left . ("publish: " <>) . show) Right (publish tid s2)
  let m = plMeasure plan
      mx = hMaxes h
      mx' =
        mx
          { mxPages = max (mxPages mx) (mPagesWritten m)
          , mxRam = max (mxRam mx) (ramTotal (mRam m))
          , mxSteps = max (mxSteps mx) (mReadSteps m)
          , mxWindow = max (mxWindow mx) (mWindowPages m)
          , mxClaim = max (mxClaim mx) (mClaimed m)
          , mxPlans = mxPlans mx + 1
          , mxWrites = mxWrites mx + mPagesWritten m
          , mxFreed = mxFreed mx + mFreed m
          }
  Right h {hStore = s3, hDisk = d2, hMaxes = mx'}

-- | Plan a delta, and commit it when it is planned.
commitDelta ∷ H → TxClass → Delta → Either String (H, Outcome)
commitDelta h cls d = do
  p ← fillPlan h d cls
  (h', out) ← runPlanned h p
  case out of
    Committed _ → (\folded → (folded, out)) <$> foldHeld h'
    _ → Right (h', out)

-- | The caller's protocol after a commit: maintenance until there is room for one more edit.
-- A fold or a spill changes no region's mark: each is checked against the marks before it.
foldHeld ∷ H → Either String H
foldHeld h
  | not (upkeepOwed (hStore h)) = Right h
  | otherwise =
      fillWith h (planMaintenance (hStore h)) >>= \case
        (Planned plan, _, _) → commitPlan h plan >>= \h' → sameMarks "maintenance" h h' >> foldHeld h'
        (other, _, _) → Left ("no maintenance made room for an edit: " <> take 300 (show other))

-- | The marks of two committed versions are the same: the version after maintenance must be readable and mark what the one before it
-- did. Only a version a test damaged on purpose before the maintenance, which the reference cannot walk, is left to that test's own checks.
sameMarks ∷ String → H → H → Either String ()
sameMarks what h h' = case marksH h of
  Left _ → Right ()
  Right before → case marksH h' of
    Left why → Left (what <> " left marks the reference cannot read: " <> why)
    Right after
      | before /= after → Left (what <> " changed the marks of the regions from " <> show (Set.toList before) <> " to " <> show (Set.toList after))
      | otherwise → Right ()

-- | The regions the committed version marks, walked over the disk's pages by the reference parser.
marksH ∷ H → Either String (Set.Set (Integer, Integer, Integer))
marksH h = markedRegionsAt a (siSource (hIdent h)) (diskRead (hDisk h)) (committedRoot (hStore h) TreeLinks)
  where
    ArenaId a = siArena (hIdent h)

-- | The regions a live build's private candidate marks, or 'Nothing' when no build is live.
candidateMarksH ∷ H → Maybe (Either String (Set.Set (Integer, Integer, Integer)))
candidateMarksH h = case rPrivate (storeRoots (hStore h)) of
  Building _ next _ → Just (markedRegionsAt a (siSource (hIdent h)) (diskRead (hDisk h)) (pinRootOf TreeLinks next))
  _ → Nothing
  where
    ArenaId a = siArena (hIdent h)

-- | Whether a region is marked at the version a reader pinned: the production point lookup, the window filling one page at a time from the
-- disk.
markedAt ∷ H → ReaderToken → RegionCoord → Either String Bool
markedAt h tok region = either (const (Left "the reader is stale")) (\w → go w (0 ∷ Int)) (readerWindow (hStore h) tok)
  where
    total = cfgUsablePages (hCfg h)
    go w n
      | n > 200 = Left "the read did not settle"
      | otherwise = case readerRegionMarked (hStore h) tok w region of
          Read c → Right c
          ReadNeeds p → case diskRead (hDisk h) p of
            Nothing → Left ("page not on disk " <> show p)
            Just bs → either (Left . ("refused " <>) . show) (\w' → go w' (n + 1)) (windowInsert total p bs w)
          other → Left (show other)

runPlanned ∷ H → Planned → Either String (H, Outcome)
runPlanned h p = case p of
  Planned plan → (\h' → (h', Committed plan)) <$> commitPlan h plan
  NoWork → Right (h, Nothing')
  Refused r → Right (h, Refusal' r)
  BlockedByReader a b → Left ("blocked by reader " <> show (a, b))
  Pending q → Left ("unfilled pending " <> show q)
  PendingProbes q → Left ("unfilled probes " <> show q)
  Checkpoint _ → Left "unfilled checkpoint"
  ChunkNeeded r → Left ("a chunk was needed " <> show r)

-- | Reclaim until nothing more can be reclaimed, returning the number of
-- transactions. Stops on a block by a reader or a refusal.
reclaimAll ∷ H → Either String (H, Int)
reclaimAll = reclaimAllWithin 400

-- | 'reclaimAll' allowing a given number of transactions (a large store needs several hundred).
reclaimAllWithin ∷ Int → H → Either String (H, Int)
reclaimAllWithin limit = go 0
  where
    go n h
      | n > limit = Left ("reclamation did not terminate: retired " <> show (usRetiredBytes (usage (hStore h))) <> " free " <> show (rFreePages (storeRoots (hStore h))) <> " loose " <> show (length (rLoose (storeRoots (hStore h)))) <> " version " <> show (storeVersion (hStore h)))
      | otherwise = do
          (p, _, _) ← fillWith h (planMaintenance (hStore h))
          case p of
            Planned plan → commitPlan h plan >>= \h' → sameMarks "reclamation" h h' >> go (n + 1) h'
            NoWork → Right (h, n)
            BlockedByReader {} → Right (h, n)
            Refused r → Left ("reclaim refused: " <> show r)
            Pending _ → Left "pending after fill"
            PendingProbes _ → Left "pending probes after fill"
            Checkpoint _ → Left "checkpoint after fill"
            ChunkNeeded r → Left ("reclamation needed a chunk " <> show r)

-- | The independent checks of the committed store against the disk: the partition,
-- the counters and every tree's structure.
checkH ∷ H → Either String ()
checkH h = case owViolations o of
  [] → Right ()
  vs → Left (unlines (take 8 vs))
  where
    ArenaId a = siArena (hIdent h)
    o = ownership a (siSource (hIdent h)) (hStore h) (diskRead (hDisk h))

-- ---------------------------------------------------------------------------
-- Records

-- | The entries of a tree from a key, so many at most.
keysFrom ∷ TreeId → Maybe Ref → BS.ByteString → Int → M [(BS.ByteString, BS.ByteString)]
keysFrom tree root from most = reverse <$> foldKeys tree root False from Nothing most (\es k v → Right ((k, v) : es)) []

-- | Every record the committed store holds, read through the production reader
-- (bounded ranged reads) after filling the window from the disk.
storeRecords ∷ H → Either String [(RecordKey, Record)]
storeRecords h = concat <$> mapM one [(TreeRuns, minRun), (TreeLinks, minLink), (TreeTodo, KeyTodo 0), (TreeOrder, minArea)]
  where
    s = hStore h
    total = cfgUsablePages (hCfg h)
    one (tree, start) = loop emptyW tree (RangeFrom start) []
    emptyW = storeWindow s
    loop w tree start acc = case rangeRecordsAt s w tree start of
      Left (Need p) → case diskRead (hDisk h) p of
        Nothing → Left ("page " <> show p <> " missing")
        Just bs → either (Left . show) (\w' → loop w' tree start acc) (windowInsert total p bs w)
      Left e → Left (show e)
      Right [] → Right acc
      Right rs →
        let acc' = acc ++ rs
            (lastKey, _) = last rs
         in if length rs < 256 then Right acc' else loop w tree (RangeAfter lastKey) acc'
    minRun = KeyRun (columnAt (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int)))) minBound
    minLink = KeyLink (srcNode (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))))
    minArea = KeyArea (tileAt (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))))
    rangeRecordsAt st w tree start = rangeRecords w (storeHeader st) (committedRoot st) tree start 256

allRecords ∷ H → Either String [(RecordKey, Record)]
allRecords = storeRecords

-- | The records the reference holds against those the store holds.
compareRecords ∷ [(RecordKey, Record)] → H → Either String ()
compareRecords expected h = do
  actual ← storeRecords h
  let e = Map.fromList expected
      a = Map.fromList actual
  if e == a
    then Right ()
    else
      Left
        ( "records differ: expected "
            <> show (Map.size e)
            <> ", store has "
            <> show (Map.size a)
            <> "; first difference "
            <> show (take 2 (Map.toList (Map.difference e a)), take 2 (Map.toList (Map.difference a e)), take 2 [(k, v, Map.lookup k a) | (k, v) ← Map.toList e, Map.lookup k a /= Just v])
        )


-- | Every record a reader sees, read through a fresh window and the disk only.
readAll ∷ H → ReaderToken → Either String [(RecordKey, Record)]
readAll h tok = concat <$> mapM one [(TreeRuns, minRun), (TreeLinks, minLink), (TreeTodo, KeyTodo 0), (TreeOrder, minArea)]
  where
    s = hStore h
    total = cfgUsablePages (hCfg h)
    minRun = KeyRun (columnAt (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int)))) minBound
    minLink = KeyLink (srcNode (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))))
    minArea = KeyArea (tileAt (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))) (-(2 ^ (62 ∷ Int))))
    one (tree, start) = do
      w0 ← either (const (Left "stale reader")) Right (readerWindow s tok)
      loop w0 tree (RangeFrom start) []
    loop w tree start acc = case readerRange s tok w tree start 256 of
      Read [] → Right acc
      Read rs →
        let acc' = acc ++ rs
         in if length rs < 256 then Right acc' else loop w tree (RangeAfter (fst (last rs))) acc'
      ReadNeeds p → case diskRead (hDisk h) p of
        Nothing → Left ("page " <> show p <> " missing")
        Just bs → either (Left . show) (\w' → loop w' tree start acc) (windowInsert total p bs w)
      ReadCorrupt e → Left (show e)
      ReadStale → Left "stale reader"
      ReadWrongWindow w' → Left ("wrong window " <> show w')

-- ---------------------------------------------------------------------------
-- Keys

tileAt ∷ Integer → Integer → Integer → TileCoord
tileAt x y z = either (error . show) id (tileCoord x y z)

columnAt ∷ Integer → Integer → Column
columnAt x y = either (error . show) id (mkColumn x y)

runKey ∷ Integer → Integer → Integer → RecordKey
runKey x y lo = KeyRun (columnAt x y) (fromInteger lo)

runRec ∷ Integer → Record
runRec = RecRun . fromInteger

srcNode ∷ Integer → Integer → Integer → Node
srcNode x y z = SrcNode (maybe (error "key") id (mkComponentKey (tileAt x y z) []))

linkKey ∷ Node → RecordKey
linkKey = KeyLink

childRec ∷ Node → Record
childRec = RecChild

rootRec ∷ Word64 → Bool → Record
rootRec n k = RecRoot (Root n k)

todoKey ∷ Word64 → RecordKey
todoKey = KeyTodo

todoRec ∷ Integer → Integer → Integer → Word8 → Record
todoRec x y z d = RecTodo (Todo (tileAt x y z) d)

-- | A window over root sets a test builds by hand, which no root record or pin gives a checksum: the test-only
-- constructor that reads such roots unchecked. A production window refuses them ('RootChecksumMissing').
uncheckedWindow ∷ StoreIdentity → Word64 → Window
uncheckedWindow ident v = windowUnchecked (emptyWindow ident v)

-- | The levels of a tree of the store, from the page its root names.
heightOf ∷ H → TreeId → Int
heightOf h t = case rootOf (storeRoots (hStore h)) t >>= \r → diskRead (hDisk h) r >>= either (const Nothing) Just . parsePage a (siSource (hIdent h)) of
  Just pg → rpLevel pg + 1
  Nothing → 0
  where
    ArenaId a = siArena (hIdent h)

-- | A store with @n@ readers pinned at distinct versions: each acquired, then a commit that rewrites a link, so
-- that every pinned version has record paths of its own (the worst case for the proofs).
withPins ∷ (Int → (RecordKey, Record)) → Int → H → Either String (H, [ReaderToken])
withPins writeAt n h0 = go h0 [] [0 .. n - 1]
  where
    go h toks [] = Right (h, reverse toks)
    go h toks (i : is) = do
      (tok, s') ← either (Left . show) Right (acquireReader (hStore h))
      let (key, val) = writeAt i
      (h', out) ← commitDelta h {hStore = s'} Ordinary (deltaFor s' True False 1 [(key, Just val)])
      case out of
        Committed _ → go h' (tok : toks) is
        other → Left ("a commit between pins: " <> show other)


-- | The store with no tail left: one free extent runs from the used space to the last usable page, whose leaf of
-- the allocator tree is the last page, so every page the allocator hands out lies below the used space and must
-- be proven unreachable. The store must have no free extent yet.
noTailOf ∷ H → Either String H
noTailOf h = do
  let roots = storeRoots (hStore h)
      usable = fromIntegral (cfgUsablePages (hCfg h)) ∷ Word64
      hw = rHw roots
      len = usable - 1 - hw
      leaf = Page TreeFree 0 (PageNo (usable - 1)) (Leaf [encodeFree hw len])
  if rFree roots /= Nothing then Left "the store already has free extents" else Right ()
  bytes ← either (Left . show) Right (encodePage (hIdent h) leaf)
  let roots' = roots {rFree = Just (PageNo (usable - 1)), rFreePages = len, rHw = usable, rLivePages = rLivePages roots + 1, rRootCrcs = rootCrcs (crcList (rRootCrcs roots) ++ [(TreeFree, getLe32' bytes 4092)])}
  Right h {hStore = modifyRoots (const roots') (hStore h), hDisk = diskWrite (PageNo (usable - 1)) bytes (hDisk h)}

-- | 'noTailOf', the first pages of the free extent holding old versions of leaves of a tree of the store (one
-- record each, spread through the tree), so that the proofs of the pages the allocator hands out read paths of
-- that tree.
noTailWithOldLeaves ∷ TreeId → Int → H → Either String H
noTailWithOldLeaves tree n h = do
  let hw0 = rHw (storeRoots (hStore h))
      ArenaId a = siArena (hIdent h)
      recs = twLeaves (walkTree a (siSource (hIdent h)) (diskRead (hDisk h)) ((\(PageNo p) → p) <$> rootOf (storeRoots (hStore h)) tree))
      stride = max 1 (length recs `div` max 1 n)
      samples = take n [r | (i, r) ← zip [0 ∷ Int ..] recs, i `mod` stride == 0]
  h1 ← noTailOf h
  foldM
    ( \acc (i, r) → do
        let pg = Page tree 0 (PageNo (hw0 + fromIntegral i)) (Leaf [r])
        bytes ← either (Left . show) Right (encodePage (hIdent acc) pg)
        Right acc {hDisk = diskWrite (pgNo pg) bytes (hDisk acc)}
    )
    h1
    (zip [0 ∷ Int ..] samples)

-- | Give a store whose record trees were written by hand the boundary order its records make, past its used space.
withBoundaryOrder ∷ [(RecordKey, Record)] → H → H
withBoundaryOrder records h = h {hStore = modifyRoots (const roots') (hStore h), hDisk = foldl' write (hDisk h) pages}
  where
    counts = Map.toAscList (Map.fromListWith (+) [(encodeBound kind axis v, 1) | (key, r) ← records, (kind, axis, v) ← recordBounds key r])
    groups = max 1 ((length counts + 199) `div` 200)
    split n xs = [take size (drop (i * size) xs) | let size = (length xs + n - 1) `div` n, i ← [0 .. n - 1]]
    roots0 = storeRoots (hStore h)
    at i = PageNo (rHw roots0 + fromIntegral (i ∷ Int))
    leaves = [Page TreeOrder 0 (at i) (Leaf [(k, encodeBoundCount n) | (k, n) ← grp]) | (i, grp) ← zip [0 ..] (split groups counts)]
    bytesOf pg = either (error . show) id (encodePage (hIdent h) pg)
    crcOf pg = getLe32' (bytesOf pg) 4092
    firstKey pg = case pgBody pg of
      Leaf ((k, _) : _) → k
      _ → error "withBoundaryOrder: an empty leaf"
    pages = case leaves of
      [one] → [one]
      _ → leaves <> [Page TreeOrder 1 (at groups) (Inner [(firstKey pg, Child (pgNo pg) (crcOf pg)) | pg ← leaves])]
    top = last pages
    made = fromIntegral (length pages)
    write disk pg = diskWrite (pgNo pg) (bytesOf pg) disk
    roots' = roots0 {rOrder = Just (pgNo top), rHw = rHw roots0 + made, rLivePages = rLivePages roots0 + made, rRootCrcs = rootCrcs (crcList (rRootCrcs roots0) <> [(TreeOrder, crcOf top)])}

-- | Make the checksums above a page agree with the page as it is on the disk now.
resignChain ∷ H → PageNo → H
resignChain h0 p0 = foldl (\h t → resign h t p0) h0 allTrees
  where
    total = cfgUsablePages (hCfg h0)
    ident = hIdent h0
    crcOf h p = (\bs → getLe32' bs 4092) <$> diskRead (hDisk h) p
    decodeAt h p = either (const Nothing) Just . decodePage ident total p =<< diskRead (hDisk h) p
    resign h t p
      | rootOf (storeRoots (hStore h)) t == Just p =
          maybe h (\c → h {hStore = modifyRoots (\r → r {rRootCrcs = rootCrcs ([(t', c') | (t', c') ← crcList (rRootCrcs r), t' /= t] ++ [(t, c)])}) (hStore h)}) (crcOf h p)
      | otherwise = case [(q, es) | Just root ← [rootOf (storeRoots (hStore h)) t], q ← descend h root, Just (Page _ _ _ (Inner es)) ← [decodeAt h q], any ((== p) . childPage . snd) es] of
          ((q, es) : _) → case (crcOf h p, decodeAt h q) of
            (Just c, Just (Page tt lv _ _)) →
              let es' = [(k, if childPage ch == p then Child p c else ch) | (k, ch) ← es]
               in case encodePage ident (Page tt lv q (Inner es')) of
                    Right bs → resign h {hDisk = diskWrite q bs (hDisk h)} t q
                    Left _ → h
            _ → h
          [] → h
    -- every page of a tree reachable by its internal entries, from a root
    descend h q = q : case decodeAt h q of
      Just (Page _ _ _ (Inner es)) → concatMap (descend h . childPage . snd) es
      _ → []

-- | Overwrite a page with a re-encoded body whose checksum is valid, and make the checksums above it agree: the forgery
-- of a forger who wants the page read.
forgePage ∷ H → PageNo → Page → Either String H
forgePage h p pg = do
  bs ← either (Left . show) Right (encodePage (hIdent h) pg)
  Right (resignChain h {hDisk = diskWrite p bs (hDisk h)} p)
