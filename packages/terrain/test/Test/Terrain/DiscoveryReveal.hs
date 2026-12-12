-- | Hidden space of a function source that becomes known: a pocket settled while hidden remembers the chunks above and below it
-- that it would have asked for, every record of a hidden class names the next of its ring, and a class that becomes known is
-- owed a visit by the obligation that revealed it, which asks for those chunks then.
--
-- Every expected answer is stated from the ground the example's function describes ("Test.Terrain.GeneratedFixtures"), never
-- read back from the model. Every function fails for each chunk its example does not supply. The examples assert outcomes, never
-- an order, a time or a step count.
module Test.Terrain.DiscoveryReveal (spec) where

import Control.Monad (forM_)
import Data.Either (isRight)
import Data.List (nub, permutations)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Connectivity (mkComponentKey)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Pockets (CellClass (..), PocketId (..), cellClass)
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3)
import Test.Terrain.DiscoveryChunks hiding (spec)
import Test.Terrain.GeneratedFixtures

tileOf ∷ Cell3 → TileCoord
tileOf (x, y, z) = tile x y z

-- | Stage the removal of a cell, without running its obligation.
digged ∷ Env → Cell3 → Retained → Retained
digged env c r = case stageRemoval env (hdr r) (prov r) (allowed env) (tileOf c) of
  Right (Staged staged') → applied staged' r
  other → error ("dig at " <> show c <> ": " <> show other)

-- | Remove a cell and drain the queue.
dug ∷ Env → Cell3 → Retained → Retained
dug env c = drain env . digged env c

-- | Stage the replacement of an air cell by a final cell, without running its obligation.
restored ∷ Env → Cell3 → Cell → Retained → Retained
restored env c final r = case stageReplacement env (hdr r) (prov r) (allowed env) [CellReplacement (tileOf c) Air final] of
  Right (PlaceStaged staged') → applied staged' r
  other → error ("restoring " <> show c <> ": " <> show other)

-- | The pocket a cell of a generator's chunk is in.
pocketAt ∷ Gen → Region → Cell3 → Node
pocketAt gen region (x, y, z) = case cellClass (pocketsOf gen [region] Map.! region) (fromInteger (x `mod` 16)) (fromInteger (y `mod` 16)) (fromInteger (z `mod` 32)) of
  Just (InPocket pid) → PocketNode pid
  other → error ("no pocket at " <> show (x, y, z) <> ": " <> show other)

-- | The list each obligation heads, read from the records: the sequence and its members in turn.
owedLists ∷ Retained → [(Word64, [Node])]
owedLists r = [(q, walk (Just first)) | (KeyTodo q, RecOwed _ first) ← retainedRecords r]
  where
    records = Map.fromList (retainedRecords r)
    walk = maybe [] (\node → node : walk (Map.lookup (KeyLink node) records >>= linkOf >>= ringNext . snd))

-- | The ring of a node's link record, if it has one.
ringOf ∷ Retained → Node → Maybe Ring
ringOf r node = snd <$> (lookup (KeyLink node) (retainedRecords r) >>= linkOf)

-- | Rebuild a value with records added or replaced, and with the header's byte total and the obligations it names matched.
rebuiltWith ∷ Retained → (Header → Header) → [(RecordKey, Record)] → Either Integrity Retained
rebuiltWith r header changes = retainedFromRecords (header (hdr r)) {hBytes = sum [entryBytes k v | (k, v) ← Map.toList records]} (Map.toList records)
  where
    records = foldr (uncurry Map.insert) (Map.fromList (retainedRecords r)) changes

-- | One more obligation at the tail.
oneMore ∷ Header → Header
oneMore h = h {hTail = hTail h + 1}

below, above ∷ Region
below = (0, 0, 0)
above = (0, 0, 2)

regionU ∷ Region
regionU = (0, 0, 1)

-- ---------------------------------------------------------------------------
-- A hidden cave beside a known one

-- | Chunk (0, 0, 1) holds a cave sealed but for one face: a shaft from its floor at level 32 up to a tunnel at level 40, which
-- runs east into chunk (1, 0, 1). There the tunnel rises to the sky at column (20, 5), whose sky level is 50.
besideCells ∷ [Cell3]
besideCells = [(8, 5, z) | z ← [32 .. 40]] <> [(x, 5, 40) | x ← [8 .. 20]] <> [(20, 5, z) | z ← [41 .. 49]]

besideSky ∷ Integer → Integer → Integer
besideSky x y = if (x, y) == (20, 5) then 50 else 100

revealedBeside ∷ Gen
revealedBeside = shapeGen "a hidden cave beside a known one" 0 128 besideSky (carved [(c, air) | c ← besideCells])

-- | 'revealedBeside' with a second, known shaft in chunk (0, 0, 1), from the sky at column (3, 3) down to the chunk's floor: its
-- settlement asks for the solid rock of chunk (0, 0, 0).
revealedBesideAsked ∷ Gen
revealedBesideAsked = shapeGen "a hidden cave beside a known one, and a known shaft" 0 128 sky (carved [(c, air) | c ← besideCells <> [(3, 3, z) | z ← [32 .. 49]]])
  where
    sky x y = if (x, y) == (3, 3) then 50 else besideSky x y

regionA, regionB ∷ Region
regionA = (0, 0, 1)
regionB = (1, 0, 1)

-- ---------------------------------------------------------------------------
-- Other fixtures

-- | A tunnel at level 45, y 5, from x 8 to 40 across three chunks side by side, sealed, two levels under the surface at level 47.
-- It rises at column (8, 5) to the top of chunk (0, 0, 1), where the columns around it hold rock to level 100, and falls at
-- column (40, 5) to the floor of chunk (2, 0, 1).
sealedRow ∷ Gen
sealedRow = shapeGen "a sealed cave across three chunks" 0 128 sky (carved [(c, air) | c ← cells])
  where
    sky x y = if abs (x - 8) <= 1 && abs (y - 5) <= 1 then 100 else 47
    cells = [(x, 5, 45) | x ← [8 .. 40]] <> [(8, 5, z) | z ← [46 .. 63]] <> [(40, 5, z) | z ← [32 .. 44]]

-- | A shaft at column (8, 5) from level 28 to level 45, across the face between chunks (0, 0, 0) and (0, 0, 1), sealed under the
-- surface at level 47.
shaftDown ∷ Gen
shaftDown = shapeGen "a sealed shaft across a chunk's floor" 0 128 (\_ _ → 47) (carved [((8, 5, z), air) | z ← [28 .. 45]])

-- | A shaft at column (8, 8) from level 10 to level 90, through three chunks, sealed under the surface at level 92.
sealedShaft ∷ Gen
sealedShaft = shapeGen "a shaft sealed at the top through three chunks" 0 128 (\_ _ → 92) (carved [((8, 8, z), air) | z ← [10 .. 90]])

shaftRegions ∷ [Region]
shaftRegions = [(0, 0, 2), (0, 0, 1), (0, 0, 0)]

-- | A sealed pocket at column (8, 5) from chunk (0, 0, 1)'s floor to level 40, under the surface at level 45; at column (10, 5) the
-- surface is at level @skyBeside@.
sealedPocket ∷ Integer → Gen
sealedPocket skyBeside = shapeGen "a sealed pocket under the surface" 0 128 sky (carved [((8, 5, z), air) | z ← [32 .. 40]])
  where
    sky x y = if (x, y) == (10, 5) then skyBeside else 45

-- | In chunk (0, 0, 1): a sealed pocket at column (8, 5), from the chunk's floor to level 38, under the surface at level 45, and a
-- sealed pocket at column (10, 5), from level 39 to the chunk's top, under rock to level 100.
owedJoin ∷ Gen
owedJoin = shapeGen "two sealed pockets, one under the surface" 0 128 sky (carved [(c, air) | c ← [(8, 5, z) | z ← [32 .. 38]] <> [(10, 5, z) | z ← [39 .. 63]]])
  where
    sky x y = if (x, y) == (8, 5) then 45 else 100

-- ---------------------------------------------------------------------------

spec ∷ Spec
spec = describe "hidden space that becomes known" $ do
  askingSpec
  visitSpec
  orderSpec
  replaySpec

askingSpec ∷ Spec
askingSpec = describe "asking for the chunks above and below" $ do
  it "asks for the chunk below a hidden cave once a chunk beside it makes the cave known, in either order of staging" $ do
    let env = envsOf revealedBeside [regionA, regionB]
        hiddenFirst = processAll env [regionA] fresh
        forward = processAll env [regionA, regionB] fresh
        backward = processAll env [regionB, regionA] fresh
    voidAt env hiddenFirst (8, 5, 32) `shouldBe` Right VoidUnknown
    wantedOf env hiddenFirst `shouldBe` []
    forM_ [forward, backward] $ \r → do
      voidAt env r (8, 5, 32) `shouldBe` Right VoidKnown
      wantedOf env r `shouldBe` [below]
  it "asks for the chunks above and below a hidden cave across three chunks once a dig from the surface into any of them drains" $ do
    let regions = [(0, 0, 1), (1, 0, 1), (2, 0, 1)]
        env = envsOf sealedRow regions
        hidden = processAll env regions fresh
    wantedOf env hidden `shouldBe` []
    forM_ [(12, 5, 46), (24, 5, 46), (36, 5, 46)] $ \c → do
      let opened = dug env c hidden
      voidAt env opened (40, 5, 32) `shouldBe` Right VoidKnown
      voidAt env opened (8, 5, 63) `shouldBe` Right VoidKnown
      wantedOf env opened `shouldBe` [(0, 0, 2), (2, 0, 0)]
  it "asks for nothing when the chunk below a hidden pocket was processed before the pocket becomes known" $ do
    let env = envsOf shaftDown [regionU, below]
        both = processAll env [regionU, below] fresh
        opened = dug env (8, 5, 46) both
    wantedOf env both `shouldBe` []
    voidAt env opened (8, 5, 30) `shouldBe` Right VoidKnown
    wantedOf env opened `shouldBe` []
  it "follows a shaft sealed at the top through three chunks once a dig into its top drains, to every cell of it known" $ do
    let env = envsOf sealedShaft shaftRegions
        top = processAll env [(0, 0, 2)] fresh
        opened = dug env (8, 8, 91) top
        done = follow env opened
    wantedOf env top `shouldBe` []
    wantedOf env opened `shouldBe` [(0, 0, 1)]
    wantedOf env done `shouldBe` []
    forM_ shaftRegions $ \region → stateOf env done region `shouldBe` Right ChunkProcessed
    forM_ [(8, 8, z) | z ← [10 .. 90]] $ \c → voidAt env done c `shouldBe` Right VoidKnown
  it "keeps what the staging of a dig made known, and the chunk it then asks for, when the cell is restored before its obligation runs" $ do
    let gen = sealedPocket 45
        env = envsOf gen [regionU]
        processed = processAll env [regionU] fresh
        -- a hidden air run at level 41 joined to the pocket, and a known air run from level 43 to the surface
        prepared = foldl' (flip (dug env)) processed [(8, 5, 41), (8, 5, 44), (8, 5, 43)]
        opened = digged env (8, 5, 42) prepared
        done = drain env (restored env (8, 5, 42) stone15 opened)
    voidAt env prepared (8, 5, 35) `shouldBe` Right VoidUnknown
    voidAt env opened (8, 5, 35) `shouldBe` Right VoidKnown
    forM_ [(8, 5, z) | z ← [32 .. 40]] $ \c → voidAt env done c `shouldBe` Right VoidKnown
    wantedOf env done `shouldBe` [below]
  it "finds nothing through a dug cell restored to a full block before its obligation runs, though known air lies beyond it" $ do
    let gen = sealedPocket 40
        env = envsOf gen [regionU]
        processed = processAll env [regionU] fresh
        opened = digged env (9, 5, 40) processed
        done = drain env (restored env (9, 5, 40) stone15 opened)
    -- the dig alone would join the pocket to the open sky beyond it
    voidAt env (drain env opened) (8, 5, 35) `shouldBe` Right VoidKnown
    voidAt env done (8, 5, 35) `shouldBe` Right VoidUnknown
    wantedOf env done `shouldBe` []
  it "asks for every chunk a class's pockets asked for when its owed members are joined to another class, whichever class was the larger" $ do
    let env = envsOf owedJoin [regionU]
        processed = processAll env [regionU] fresh
        -- the pocket at column (8, 5) grows to five records by digs beside it; the known air run above it holds four
        grown = foldl' (flip (dug env)) processed [(8, 5, 39), (7, 5, 38), (7, 5, 37), (7, 5, 36), (8, 5, 44), (8, 5, 43), (8, 5, 42), (8, 5, 41)]
        -- the pocket at column (10, 5) grows to thirteen records by digs beside it
        larger = foldl' (flip (dug env)) grown [(11, 5, z) | z ← [55, 54 .. 44]]
    forM_ [(grown, True), (larger, False)] $ \(start, ownedWins) → do
      -- an unfinished obligation between the two classes, then a dig whose staging makes the first known
      let queued = digged env (9, 5, 39) start
          revealed = digged env (8, 5, 40) queued
          done = drain env revealed
      voidAt env queued (8, 5, 35) `shouldBe` Right VoidUnknown
      voidAt env revealed (8, 5, 35) `shouldBe` Right VoidKnown
      map fst (owedLists revealed) `shouldBe` [hHead (hdr revealed) + 1]
      (classAt env done (8, 5, 35) == classAt env revealed (8, 5, 35)) `shouldBe` ownedWins
      voidAt env done (10, 5, 50) `shouldBe` Right VoidKnown
      wantedOf env done `shouldBe` [below, above]

visitSpec ∷ Spec
visitSpec = describe "visits" $ do
  let env = envsOf revealedBeside [regionA, regionB]
      single = envsWith (batchOf 1) revealedBeside [regionA, regionB]
      queued = process env regionB (processAll env [regionA] fresh)
      -- the comparison that makes the cave known, and nothing more
      revealed = stepOnce single queued
      member = pocketAt revealedBeside regionA (8, 5, 32)
      sequenceNo = hHead (hdr revealed)
  it "visits the members of a class made known in an earlier batch with no chunk supplied" $ do
    let noChunk = envsOf revealedBeside []
    owedLists revealed `shouldBe` [(sequenceNo, [member])]
    case stepDiscovery noChunk (hdr revealed) (prov revealed) (allowed noChunk) of
      Right (Progress c HaltDrained) → wantedOf env (applied c revealed) `shouldBe` [below]
      other → expectationFailure (show other)
  it "stops a visit whose member's record is not supplied, naming it, and gives the fully supplied result once it is" $ do
    let withheld = (prov revealed) {fetchRecord = \k → if k == KeyLink member then Unavailable (LookupRecord k) else fetchRecord (prov revealed) k}
    stepDiscovery env (hdr revealed) withheld (allowed env) `shouldBe` Right (Stalled (LookupRecord (KeyLink member)))
    owedLists revealed `shouldBe` [(sequenceNo, [member])]
    fmap ringAsk (ringOf revealed member) `shouldBe` Just askDown
    retainedRecords (drain env revealed) `shouldBe` retainedRecords (processAll env [regionA, regionB] fresh)
  it "refuses a visit the retained limit cannot hold, naming the total, and writes its want under a limit that holds it" $ do
    let start = padded revealed
        limit = headerBytes + hBytes (hdr start)
        grows = entryBytes (KeyWanted (regionAt below)) RecWanted
        limitAt bytes = envsWith (limitsWith (\given → given {specRetainedBytes = toInteger bytes})) revealedBeside [regionA, regionB]
        batchAt bytes = stepDiscovery (limitAt bytes) (hdr start) (prov start) (allowed env)
    batchAt limit `shouldBe` Left (CapacityBlocked CapacityRetainedBytes (limit + grows) limit)
    case batchAt (limit + grows) of
      Right (Progress c _) → do
        wantedOf env (applied c start) `shouldBe` [below]
        owedLists (applied c start) `shouldBe` []
      other → expectationFailure (show other)
  it "reads an obligation whose own work is finished as pending while it holds members, and retires it with its last member's visit" $ do
    let asked = stepOnce single revealed
    observedValue (queryObligation env (hdr revealed) (prov revealed) sequenceNo) `shouldBe` Right (Just Pending)
    observedValue (queryObligation env (hdr asked) (prov asked) sequenceNo) `shouldBe` Right (Just Pending)
    case stepDiscovery single (hdr asked) (prov asked) (allowed single) of
      Right (Progress c _) → do
        let retired = applied c asked
        owedLists retired `shouldBe` []
        ringOf retired member `shouldBe` Just noRing
        observedValue (queryObligation env (hdr retired) (prov retired) sequenceNo) `shouldBe` Right (Just Expanded)
        pendingObligations (hdr retired) `shouldBe` 0
      other → expectationFailure (show other)
  it "refuses a dig while the queue is full of an obligation kept by its list, records a wanted chunk of rock meanwhile, and stages the dig once it is retired" $ do
    let full = envsWith (limitsWith (\given → given {specBatchUpdates = 1, specPendingObligations = 1})) revealedBesideAsked [regionA, regionB, below]
        started = processAll full [regionA] fresh
        kept = stepOnce full (process full regionB started)
        stageDig r = stageRemoval full (hdr r) (prov r) (allowed full) (tile 12 12 40)
    wantedOf full started `shouldBe` [below]
    pendingObligations (hdr kept) `shouldBe` 1
    [own | (KeyTodo _, RecOwed own _) ← retainedRecords kept] `shouldBe` [OwnDone]
    stageDig kept `shouldBe` Left (CapacityBlocked CapacityObligations 2 1)
    case staged full below kept of
      Right (ChunkStaged c) → do
        let withRock = applied c kept
        stateOf full withRock below `shouldBe` Right ChunkProcessed
        wantedOf full withRock `shouldBe` []
        pendingObligations (hdr withRock) `shouldBe` 1
        stageDig (drain full withRock) `shouldSatisfy` \case
          Right (Staged _) → True
          _ → False
      other → expectationFailure (show other)

-- ---------------------------------------------------------------------------
-- Six chunks of caves that open up and down

-- | Six chunks at level 1, two rows of three, under a surface at level 60. The first row holds a tunnel at level 50 from a mouth
-- at column (5, 5), which rises at column (24, 5) to the top of chunk (1, 0, 1) and falls at column (36, 5) through the floor of
-- chunk (2, 0, 1) to level 20 of chunk (2, 0, 0). The second row holds a sealed tunnel at level 58, which a dig opens, rising at column (10, 20) to the top of chunk
-- (0, 1, 1) and falling at column (40, 20) to the floor of chunk (2, 1, 1). A sealed cave nothing opens runs across the rows at
-- column x 20, level 40, and falls to the floor of chunk (1, 1, 1). The columns around each rising shaft hold rock to level 100.
sixAsking ∷ Gen
sixAsking = shapeGen "six chunks of caves that open up and down" 0 128 sky (carved [(c, air) | c ← cells])
  where
    sky x y
      | abs (x - 24) <= 1 && abs (y - 5) <= 1 = 100
      | abs (x - 10) <= 1 && abs (y - 20) <= 1 = 100
      | otherwise = 60
    cells =
      [(5, 5, z) | z ← [50 .. 59]]
        <> [(x, 5, 50) | x ← [5 .. 40]]
        <> [(24, 5, z) | z ← [51 .. 63]]
        <> [(36, 5, z) | z ← [20 .. 49]]
        <> [(x, 20, 58) | x ← [10 .. 40]]
        <> [(10, 20, z) | z ← [59 .. 63]]
        <> [(40, 20, z) | z ← [32 .. 57]]
        <> [(20, y, 40) | y ← [10 .. 22]]
        <> [(20, 22, z) | z ← [32 .. 39]]

sixRegions ∷ [Region]
sixRegions = [(x, y, 1) | y ← [0, 1], x ← [0 .. 2]]

-- | The six chunks, the chunks around them and those above and below, which the wanted chunks and the queries of solids on the
-- boundary read.
sixGround ∷ [Region]
sixGround = [(x, y, z) | x ← [-1 .. 3], y ← [-1 .. 2], z ← [0 .. 2]]

sixDig ∷ Cell3
sixDig = (24, 20, 59)

-- | What is known of every cell of the six chunks. Every query must answer.
everyCell ∷ Env → Retained → [CellKnowledge]
everyCell env r = [answer (x, y, z) (observedValue (queryCell env (prov r) (tile x y z))) | x ← [0 .. 47], y ← [0 .. 31], z ← [32 .. 63]]
  where
    answer c = either (\e → error ("the query of " <> show c <> ": " <> show e)) id

-- | A step of a schedule: stage a chunk, make the dig, or run one batch.
data Act = Stage Region | Dig | Batch
  deriving stock (Eq, Show)

orderOf ∷ Integer → [Region]
orderOf seed = permutations sixRegions !! fromInteger ((seed * 263 + 101) `mod` 720)

-- | A schedule from a seed: the chunks in the seed's order, the dig just after the chunk it digs into for an even seed and just
-- before it for an odd one, and up to two batches after each step.
schedule ∷ Integer → [Act]
schedule seed = concat [act : replicate (fromInteger (draw (100 + i) `mod` 3)) Batch | (i, act) ← zip [0 ..] acts]
  where
    draw salt = (seed * 7919 + salt * 104729 + (seed * salt) * 31) `mod` 1000003
    order = orderOf seed
    at = length (takeWhile (/= (1, 1, 1)) order) + fromInteger ((seed + 1) `mod` 2)
    staged' = map Stage order
    acts = take at staged' <> [Dig] <> drop at staged'

run ∷ Env → [Act] → Retained
run env = drain env . foldl' act fresh
  where
    act r (Stage region) = process env region r
    act r Dig = digged env sixDig r
    act r Batch = stepOnce env r

-- | Process each wanted chunk as it is asked for until none is.
follow ∷ Env → Retained → Retained
follow env r = case wantedOf env r of
  next : _ → follow env (processAll env [next] r)
  [] → r

orderSpec ∷ Spec
orderSpec = describe "order" $
  it "ends six chunks of caves that open up and down in equal knowledge and wanted chunks, whatever order a fixed-seed sample stages them in" $ do
    let env = envsWith (batchOf 2) sixAsking sixGround
        reference = run env (map Stage sixRegions <> [Dig])
        followed = follow env reference
        seeds = [1 .. 6]
        orders = map orderOf seeds
        -- the shaft's air in a chunk only following the wants processes
        shaftBelow = [(36, 5, z) | z ← [20 .. 31]]
        stagedBeforeDig region seed = Stage region `elem` takeWhile (/= Dig) (schedule seed)
    -- the sample is worth the comparison: six distinct orders, none the reference's, the dig made before and after the chunk it
    -- digs into
    length (nub orders) `shouldBe` length seeds
    (sixRegions `elem` orders) `shouldBe` False
    any (stagedBeforeDig (1, 1, 1)) seeds `shouldBe` True
    any (not . stagedBeforeDig (1, 1, 1)) seeds `shouldBe` True
    -- the fixture is worth the comparison: each staged chunk is recorded, the caves that open up and down are known and asked for,
    -- and the sealed one is not
    forM_ sixRegions $ \region → stateOf env reference region `shouldBe` Right ChunkProcessed
    voidAt env reference (40, 20, 32) `shouldBe` Right VoidKnown
    voidAt env reference (20, 22, 32) `shouldBe` Right VoidUnknown
    wantedOf env reference `shouldBe` [(0, 1, 2), (1, 0, 2), (2, 0, 0), (2, 1, 0)]
    forM_ seeds $ \seed → do
      let ended = run env (schedule seed)
      everyCell env ended `shouldBe` everyCell env reference
      wantedOf env ended `shouldBe` wantedOf env reference
      let again = follow env ended
      everyCell env again `shouldBe` everyCell env followed
      forM_ shaftBelow $ \c → voidAt env again c `shouldBe` Right VoidKnown
      [stateOf env again region | region ← sixGround] `shouldBe` [stateOf env followed region | region ← sixGround]
      wantedOf env again `shouldBe` []

replaySpec ∷ Spec
replaySpec = describe "records and replay" $ do
  it "rebuilds knowledge, obligations and owed members after a reveal, part-way through a list and between the two updates of a visit" $ do
    let env = envsWith (batchOf 1) sixAsking sixGround
        processed = processAll env sixRegions fresh
        steps r = r : case stepDiscovery env (hdr r) (prov r) (allowed env) of
          Right (Progress c _) → steps (applied c r)
          Right Idle → []
          other → error ("batch: " <> show other)
        states = steps (digged env sixDig processed)
        heads r = [first | (_, first : _) ← owedLists r]
        owing = filter (not . null . heads) states
        revealed = take 1 owing
        partWay = take 1 [r | r ← owing, r' ← revealed, heads r /= heads r']
        asked = take 1 [r' | (r, r') ← zip states (drop 1 states), [first] ← [heads r], heads r' == [first], fmap ringAsk (ringOf r first) /= Just 0, fmap ringAsk (ringOf r' first) == Just 0]
        picked = revealed <> partWay <> asked
    length picked `shouldBe` 3
    forM_ picked $ \r → do
      retainedFromRecords (hdr r) (retainedRecords r) `shouldBe` Right r
      case retainedFromRecords (hdr r) (retainedRecords r) of
        Right again → do
          everyCell env (drain env again) `shouldBe` everyCell env (drain env r)
          wantedOf env (drain env again) `shouldBe` wantedOf env (drain env r)
        Left e → expectationFailure (show e)
  it "refuses a history whose rings, lists or asks are malformed, and a new form an obligation's own part or a closure rules out" $ do
    let env = envsOf revealedBeside [regionA, regionB]
        hiddenFirst = processAll env [regionA] fresh
        revealed = stepOnce (envsWith (batchOf 1) revealedBeside [regionA, regionB]) (process env regionB hiddenFirst)
        forward = processAll env [regionA, regionB] fresh
        pocket = pocketAt revealedBeside regionA (8, 5, 32)
        column = col 3 3
        run41 = RunNode column 41
        listSeq = hHead (hdr revealed)
        source = maybe (error "no component key") SrcNode (mkComponentKey (tile 0 0 0) [])
        malformedLink node = Left (MalformedRecord (KeyLink node))
        malformedTodo q = Left (MalformedRecord (KeyTodo q))
        known = LinkRoot (Root 1 True)
        hidden = LinkRoot (Root 1 False)
        -- a pocket of a chunk alone, recorded as processed with the faces given
        alone region faces ask = retainedFromRecords (hdr fresh) {hBytes = sum [entryBytes k v | (k, v) ← records]} records
          where
            pid = PocketNode (PocketId region 0 5 8)
            records = [(KeyLink pid, RecLink hidden (Ring (Just pid) ask)), (KeyProcessed region, RecProcessed faces)]
        topmost = RegionCoord 0 0 (2 ^ (57 ∷ Int) - 1)
    -- the histories are sound before they are broken
    forM_ [hiddenFirst, revealed, forward] $ \r → retainedFromRecords (hdr r) (retainedRecords r) `shouldBe` Right r
    ringOf hiddenFirst pocket `shouldBe` Just (Ring (Just pocket) askDown)
    owedLists revealed `shouldBe` [(listSeq, [pocket])]
    -- a hidden root that names no next, in a history that holds its chunk's processed record
    rebuiltWith hiddenFirst id [(KeyLink pocket, RecRoot (Root 1 False))] `shouldBe` malformedLink pocket
    -- a hidden class whose records are two rings
    rebuiltWith hiddenFirst id [(KeyLink pocket, RecLink (LinkRoot (Root 2 False)) (Ring (Just pocket) askDown)), (KeyLink run41, RecLink (LinkChild pocket) (Ring (Just run41) 0))]
      `shouldBe` malformedLink pocket
    -- a list that names a missing record, a record of a hidden class, a record already on it, or one on another list
    rebuiltWith revealed id [(KeyTodo listSeq, RecOwed OwnDone run41)] `shouldBe` malformedTodo listSeq
    rebuiltWith hiddenFirst oneMore [(KeyTodo (hTail (hdr hiddenFirst)), RecOwed OwnDone pocket)] `shouldBe` malformedTodo (hTail (hdr hiddenFirst))
    rebuiltWith revealed id [(KeyLink pocket, RecLink known (Ring (Just pocket) askDown))] `shouldBe` malformedTodo listSeq
    rebuiltWith revealed oneMore [(KeyTodo (hTail (hdr revealed)), RecOwed OwnDone pocket)] `shouldBe` malformedTodo (hTail (hdr revealed))
    -- a record of a known class on no list that names a next or carries an ask
    rebuiltWith forward id [(KeyLink pocket, RecLink known (Ring Nothing askDown))] `shouldBe` malformedLink pocket
    rebuiltWith forward id [(KeyLink pocket, RecLink known (Ring (Just pocket) 0))] `shouldBe` malformedLink pocket
    -- an ask on a node that is not a pocket, on a pocket whose chunk is not processed, towards a closed face, or out of range
    rebuiltWith hiddenFirst id [(KeyLink run41, RecLink hidden (Ring (Just run41) askDown))] `shouldBe` malformedLink run41
    alone (RegionCoord 0 0 1) 0x24 askDown `shouldSatisfy` isRight
    alone (RegionCoord 5 5 1) 0x24 askDown `shouldSatisfy` isRight
    let elsewhere = PocketNode (PocketId (RegionCoord 5 5 1) 0 5 8)
    rebuiltWith hiddenFirst id [(KeyLink elsewhere, RecLink hidden (Ring (Just elsewhere) askDown))] `shouldBe` malformedLink elsewhere
    let east = 0x04
        top = 0x01
    alone (RegionCoord 0 0 1) east 0 `shouldSatisfy` isRight
    alone (RegionCoord 0 0 1) east askDown `shouldBe` malformedLink (PocketNode (PocketId (RegionCoord 0 0 1) 0 5 8))
    pocketNameValid (PocketId topmost 0 5 8) `shouldBe` True
    pocketNameValid (PocketId topmost {regionZ = regionZ topmost + 1} 0 5 8) `shouldBe` False
    alone topmost top 0 `shouldSatisfy` isRight
    alone topmost top askUp `shouldBe` malformedLink (PocketNode (PocketId topmost 0 5 8))
    -- a ring, a next or an owed member of a source component
    rebuiltWith hiddenFirst id [(KeyLink source, RecLink hidden (Ring (Just source) 0))] `shouldBe` malformedLink source
    rebuiltWith hiddenFirst id [(KeyLink pocket, RecLink hidden (Ring (Just source) askDown))] `shouldBe` malformedLink pocket
    rebuiltWith revealed id [(KeyTodo listSeq, RecOwed OwnDone source)] `shouldBe` malformedTodo listSeq
    -- a plain record at the end of a list, a run whose parent is a known source component
    let pocketLink = maybe (error "the pocket has no link record") fst (lookup (KeyLink pocket) (retainedRecords revealed) >>= linkOf)
        towardsRun = [(KeyLink pocket, RecLink pocketLink (Ring (Just run41) askDown))]
    rebuiltWith revealed id (towardsRun <> [(KeyLink run41, RecChild source), (KeyLink source, RecRoot (Root 2 True))]) `shouldBe` malformedTodo listSeq
    -- an obligation with a sound list whose own part today's rules refuse: a position past every cell of the face it compares,
    -- and an edit with no connection left to inspect; one whose own work is finished holds a member by its form
    let west = 0x10
    rebuiltWith revealed id [(KeyTodo listSeq, RecOwed (OwnChunk (ChunkTodo (regionAt regionB) west west 512)) pocket)] `shouldBe` malformedTodo listSeq
    rebuiltWith revealed id [(KeyTodo listSeq, RecOwed (OwnChunk (ChunkTodo (regionAt regionB) west west 0)) pocket)] `shouldSatisfy` isRight
    rebuiltWith revealed id [(KeyTodo listSeq, RecOwed (OwnEdit (Todo (tile 8 5 40) edgeCount)) pocket)] `shouldBe` malformedTodo listSeq
    -- a next or an owed member in a history that holds a closure
    let closure = (hdr fresh) {hRebuilt = True, hReplaced = True}
        ringed = RecLink hidden (Ring (Just run41) 0)
    retainedFromRecords closure {hBytes = entryBytes (KeyLink run41) ringed} [(KeyLink run41, ringed)] `shouldBe` malformedLink run41
    let owedRecords = [(KeyLink run41, RecRoot (Root 1 True)), (KeyTodo 0, RecOwed (OwnEdit (Todo (tile 3 3 41) 1)) run41)] in retainedFromRecords closure {hTail = 1, hBytes = sum [entryBytes k v | (k, v) ← owedRecords]} owedRecords `shouldBe` malformedTodo 0
  it "accepts a history that shows no function source, whose hidden class names no next, and an update and a query over a function source refuse it" $ do
    let column = col 3 3
        records =
          [ (KeyRun column 5, RecRun 6)
          , (KeyRun column 10, RecRun 11)
          , (KeyLink (RunNode column 5), RecChild (RunNode column 10))
          , (KeyLink (RunNode column 10), RecRoot (Root 2 False))
          , (KeyTodo 0, RecTodo (Todo (tile 3 3 10) 1))
          ]
        header = (hdr fresh) {hTail = 1, hBytes = sum [entryBytes k v | (k, v) ← records]}
        env = envsOf flat [below]
    case retainedFromRecords header records of
      Right r → do
        observedValue (queryCell env (prov r) (tile 3 3 5)) `shouldBe` Left (Inconsistent (MalformedRecord (KeyLink (RunNode column 5))))
        stepDiscovery env (hdr r) (prov r) (allowed env) `shouldBe` Left (Corrupt (MalformedRecord (KeyLink (RunNode column 10))))
      Left e → expectationFailure (show e)

