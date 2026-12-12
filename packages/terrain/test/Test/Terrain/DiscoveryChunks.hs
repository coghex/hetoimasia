-- | Processing a chunk of a function source in the discovery model: what is recorded, which faces are compared, which
-- pockets connect across them, which chunks are asked for, and the records' replay.
--
-- Every expected answer is stated from the ground the example's function describes ("Test.Terrain.GeneratedFixtures") or from
-- the suite's independent portal oracle ("Test.Terrain.ConnectivityOracle"), never read back from the model. Every function fails
-- for each chunk its example does not supply. The examples assert outcomes, never an order, a time or a step count.
module Test.Terrain.DiscoveryChunks
  ( spec

    -- * The helpers the examples of hidden space that becomes known share ("Test.Terrain.DiscoveryReveal")
  , Region
  , regionAt
  , limitsWith
  , batchOf
  , envsOf
  , envsWith
  , pocketsOf
  , fresh
  , prov
  , hdr
  , allowed
  , applied
  , staged
  , process
  , stepOnce
  , drain
  , processAll
  , voidAt
  , classAt
  , stateOf
  , wantedOf
  , caves
  , padded
  ) where

import Control.Monad (forM_)
import Data.Either (isRight)
import Data.List (nub, permutations)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (RegionCoord (..))
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated (GeneratedShape (..), generatedShapeKey)
import Hetoimasia.Terrain.Geometry (FaceKind (..))
import Hetoimasia.Terrain.Pockets (CellClass (..), ChunkPockets, PocketId, cellClass, pocketList)
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Shape (Side (..), cornerMaskValue, keyCorner)
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3, Content (..), Window (..), connectsAlong, flood, openOn, samples)
import Test.Terrain.DiscoveryHarness (Rig (..), groundScene, newRig)
import Test.Terrain.GeneratedFixtures hiding (irregular, irregularGround)

-- | The examples' chunks, by region.
type Region = (Integer, Integer, Integer)

regionAt ∷ Region → RegionCoord
regionAt (x, y, z) = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

regionOfCoord ∷ RegionCoord → Region
regionOfCoord (RegionCoord x y z) = (toInteger x, toInteger y, toInteger z)

c0, c1, c2 ∷ Region
c0 = (0, 0, 0)
c1 = (1, 0, 0)
c2 = (2, 0, 0)

-- | The default limits with a change.
limitsWith ∷ (DiscoverySpec → DiscoverySpec) → DiscoveryLimits
limitsWith change =
  must
    ( mkDiscoveryLimits
        ( change
            DiscoverySpec
              { specBatchUpdates = toInteger (limitBatchUpdates defaultDiscoveryLimits)
              , specInspectedRecords = toInteger (limitInspectedRecords defaultDiscoveryLimits)
              , specDeltaRecords = toInteger (limitDeltaRecords defaultDiscoveryLimits)
              , specDeltaBytes = toInteger (limitDeltaBytes defaultDiscoveryLimits)
              , specScratchBytes = toInteger (limitScratchBytes defaultDiscoveryLimits)
              , specPendingObligations = toInteger (limitPendingObligations defaultDiscoveryLimits)
              , specRetainedBytes = toInteger (limitRetainedBytes defaultDiscoveryLimits)
              , specBoundaryFaces = toInteger (limitBoundaryFaces defaultDiscoveryLimits)
              }
        )
    )

-- | Limits whose batch holds this many updates, the rest the defaults.
batchOf ∷ Integer → DiscoveryLimits
batchOf n = limitsWith (\given → given {specBatchUpdates = n})

-- | The environment of a generator with the chunks of these regions supplied as ground. Its chunk function fails for every other
-- chunk.
envsOf ∷ Gen → [Region] → Env
envsOf = envsWith defaultDiscoveryLimits

envsWith ∷ DiscoveryLimits → Gen → [Region] → Env
envsWith lim gen regions = withSource (gSpec (forbidding regions gen)) (\g → mkFunctionEnv lim g (foldr (withChunk . groundChunk g . pack g) noGround regions))

-- | The pockets of a generator's chunks.
pocketsOf ∷ Gen → [Region] → Map.Map Region ChunkPockets
pocketsOf gen regions = withSource (gSpec gen) (\g → Map.fromList [(r, groundChunkPockets (groundChunk g (pack g r))) | r ← regions])

fresh ∷ Retained
fresh = newRetained (ArenaId 1)

prov ∷ Retained → Provider
prov = retainedProvider

hdr ∷ Retained → Header
hdr = retainedHeader

allowed ∷ Env → Allowance
allowed = allowanceOf . envLimits

applied ∷ Candidate → Retained → Retained
applied c r = must (applyCandidate c r)

staged ∷ Env → Region → Retained → Either Refusal ChunkOutcome
staged env region r = stageChunk env (hdr r) (prov r) (allowed env) (regionAt region)

-- | Process a chunk: the value its candidate leads to, or the same value when there is nothing to record.
process ∷ Env → Region → Retained → Retained
process env region r = case staged env region r of
  Right (ChunkStaged c) → applied c r
  Right ChunkUnchanged → r
  other → error ("processing " <> show region <> ": " <> show other)

-- | One batch, if there is work.
stepOnce ∷ Env → Retained → Retained
stepOnce env r = case stepDiscovery env (hdr r) (prov r) (allowed env) of
  Right Idle → r
  Right (Progress c _) → applied c r
  other → error ("batch: " <> show other)

-- | Every batch until no obligation remains.
drain ∷ Env → Retained → Retained
drain env = drainWithin env (allowed env)

drainWithin ∷ Env → Allowance → Retained → Retained
drainWithin env allowance r = case stepDiscovery env (hdr r) (prov r) allowance of
  Right Idle → r
  Right (Progress c _) → drainWithin env allowance (applied c r)
  other → error ("batch: " <> show other)

-- | Each chunk processed and its batches drained, in turn.
processAll ∷ Env → [Region] → Retained → Retained
processAll env regions r = foldl' (\acc region → drain env (process env region acc)) r regions

voidAt ∷ Env → Retained → Cell3 → Either Unresolved VoidKnowledge
voidAt env r (x, y, z) = cellVoid <$> observedValue (queryCell env (prov r) (tile x y z))

classAt ∷ Env → Retained → Cell3 → Either Unresolved (Maybe Node)
classAt env r (x, y, z) = observedValue (queryCellClass env (prov r) (tile x y z))

stateOf ∷ Env → Retained → Region → Either Unresolved ChunkState
stateOf env r region = observedValue (queryChunk env (prov r) (regionAt region))

-- | Every wanted chunk, read a page of one at a time, so that every page boundary is crossed.
wantedOf ∷ Env → Retained → [Region]
wantedOf env r = go Nothing
  where
    go from = case observedValue (queryWanted env (prov r) from 1) of
      Right (WantedPage regions next) → map regionOfCoord regions <> maybe [] (go . Just) next
      Left e → error ("wanted: " <> show e)

links ∷ Retained → [(RecordKey, Record)]
links r = [entry | entry@(KeyLink _, _) ← retainedRecords r]

-- | Rock below level 14 and open sky from it, with these cells carved out as air.
caves ∷ String → [Cell3] → Gen
caves name cells = shapeGen name 0 64 (\_ _ → 14) (carved [(c, air) | c ← cells])

-- | A shaft from the sky at (8, 5, 13) down to a tunnel at level 12, y 5, which runs east from x 8 to 40 across two chunk faces.
mouthCave ∷ Gen
mouthCave = caves "a cave with a mouth" ([(8, 5, 13)] <> [(x, 5, 12) | x ← [8 .. 40]])

-- | A tunnel at level 12, y 5, from x 10 to 20, across the face between chunks 0 and 1, with no way out.
sealedAcross ∷ Gen
sealedAcross = caves "a sealed cave across a face" [(x, 5, 12) | x ← [10 .. 20]]

spec ∷ Spec
spec = describe "processing a chunk" $ do
  recordsSpec
  facesSpec
  askingSpec
  missingSpec
  orderSpec
  replaySpec
  limitsSpec
  oracleSpec
  recipeSpec
  measurementSpec

recordsSpec ∷ Spec
recordsSpec = describe "what is recorded" $ do
  it "writes no record for solid rock, open sky, a flat surface or a cave sealed inside one chunk, and none on processing it again" $ do
    let sealedInside = shapeGen "a cave sealed inside one chunk" 0 64 (\_ _ → 20) (carved [((x, 5, 10), air) | x ← [5 .. 7]])
        cases = [(tall, c0), (tall, (0, 0, 2)), (flat, c0), (sealedInside, c0)]
    forM_ cases $ \(gen, region) → do
      let env = envsOf gen [region]
      staged env region fresh `shouldBe` Right ChunkUnchanged
      let once = process env region fresh
      retainedRecords once `shouldBe` []
      staged env region once `shouldBe` Right ChunkUnchanged
      stateOf env once region `shouldBe` Right ChunkUnrecorded
  it "keeps within the largest accounted record its obligation with its position, its processed record and its want" $ do
    let region = regionAt c0
    entryBytes (KeyTodo maxBound) (RecChunkTodo (ChunkTodo region maxBound maxBound maxBound)) `shouldSatisfy` (<= maxRecordBytes)
    entryBytes (KeyProcessed region) (RecProcessed 63) `shouldSatisfy` (<= maxRecordBytes)
    entryBytes (KeyWanted region) RecWanted `shouldSatisfy` (<= maxRecordBytes)

facesSpec ∷ Spec
facesSpec = describe "comparing faces" $ do
  it "knows a cave beyond a mouth only once the chunks holding both are processed, whichever first, and no further" $ do
    let env = envsOf mouthCave [c0, c1, c2]
        mouthOnly = processAll env [c0] fresh
        forward = processAll env [c0, c1] fresh
        backward = processAll env [c1, c0] fresh
    voidAt env mouthOnly (12, 5, 12) `shouldBe` Right VoidKnown
    voidAt env mouthOnly (20, 5, 12) `shouldBe` Right VoidUnknown
    forM_ [forward, backward] $ \r → do
      forM_ [(x, 5, 12) | x ← [8 .. 31]] $ \c → voidAt env r c `shouldBe` Right VoidKnown
      -- the continuation into a chunk never processed stays unknown, and that chunk is never asked for
      forM_ [(x, 5, 12) | x ← [32 .. 40]] $ \c → voidAt env r c `shouldBe` Right VoidUnknown
      stateOf env r c2 `shouldBe` Right ChunkUnrecorded
      wantedOf env r `shouldBe` []
  it "keeps a deeper cave joined to a known one only through a chunk never processed unknown until that chunk is processed" $ do
    -- the known tunnel at level 12 runs into chunk 1, falls to level 8 at x 20 and runs back west into chunk 0 at level 8
    let deeper = caves "a cave that returns deeper" ([(8, 5, 13)] <> [(x, 5, 12) | x ← [8 .. 20]] <> [(20, 5, z) | z ← [8 .. 11]] <> [(x, 5, 8) | x ← [10 .. 20]])
        env = envsOf deeper [c0, c1]
        known = processAll env [c0] fresh
        joined = processAll env [c1] known
    voidAt env known (12, 5, 12) `shouldBe` Right VoidKnown
    voidAt env known (12, 5, 8) `shouldBe` Right VoidUnknown
    voidAt env joined (12, 5, 8) `shouldBe` Right VoidKnown
  it "keeps a sealed cave across two chunks unknown and one class, and a dig into one side makes both sides known" $ do
    let env = envsOf sealedAcross [c0, c1]
        both = processAll env [c0, c1] fresh
        dug = case stageRemoval env (hdr both) (prov both) (allowed env) (tile 12 5 13) of
          Right (Staged c) → drain env (applied c both)
          other → error ("dig: " <> show other)
    voidAt env both (12, 5, 12) `shouldBe` Right VoidUnknown
    voidAt env both (18, 5, 12) `shouldBe` Right VoidUnknown
    classAt env both (12, 5, 12) `shouldBe` classAt env both (18, 5, 12)
    voidAt env dug (12, 5, 12) `shouldBe` Right VoidKnown
    voidAt env dug (18, 5, 12) `shouldBe` Right VoidKnown
  it "writes no link record for two pockets that touch the sky and connect across a face" $ do
    let trench = caves "a trench open to the sky across a face" [(x, 5, 13) | x ← [10 .. 20]]
        env = envsOf trench [c0, c1]
        both = processAll env [c0, c1] fresh
    links both `shouldBe` []
    voidAt env both (18, 5, 13) `shouldBe` Right VoidKnown
  it "makes a hidden pocket known through a known one it connects to, advancing knowledge, and keeps the two classes apart" $ do
    let env = envsOf mouthCave [c0, c1, c2]
        first = processAll env [c0] fresh
        second = process env c1 first
        done = drain env second
    voidAt env second (20, 5, 12) `shouldBe` Right VoidUnknown
    voidAt env done (20, 5, 12) `shouldBe` Right VoidKnown
    (authKnowledge (hAuthority (hdr done)) > authKnowledge (hAuthority (hdr second))) `shouldBe` True
    (classAt env done (12, 5, 12) /= classAt env done (20, 5, 12)) `shouldBe` True
  it "joins the two pockets of a sealed cave though a block was placed in the opening before the second chunk was processed" $ do
    let env = envsOf sealedAcross [c0, c1]
        first = processAll env [c0] fresh
        blocked = case stageReplacement env (hdr first) (prov first) (allowed env) [CellReplacement (tile 15 5 12) Air stone15] of
          Right (PlaceStaged c) → drain env (applied c first)
          other → error ("block: " <> show other)
        both = processAll env [c1] blocked
    classAt env blocked (14, 5, 12) `shouldNotBe` classAt env blocked (16, 5, 12)
    classAt env both (14, 5, 12) `shouldBe` classAt env both (16, 5, 12)
  it "drains a compared face whose openings lie at different positions, leaving knowledge and links unchanged" $ do
    let apart = caves "two caves that reach one face at different places" ([(x, 5, 12) | x ← [10 .. 15]] <> [(x, 9, 12) | x ← [16 .. 20]])
        env = envsOf apart [c0, c1]
        first = processAll env [c0] fresh
        queued = process env c1 first
        done = drain env queued
    pendingObligations (hdr queued) `shouldBe` 1
    pendingObligations (hdr done) `shouldBe` 0
    links done `shouldBe` []
    voidAt env done (12, 5, 12) `shouldBe` Right VoidUnknown
    voidAt env done (18, 9, 12) `shouldBe` Right VoidUnknown

askingSpec ∷ Spec
askingSpec = describe "asking for the chunk above or below" $ do
  it "follows a shaft open to the sky down through three chunks, asking for each chunk below it and none beside it" $ do
    let shaft = shapeGen "a shaft through three chunks" 0 128 (\_ _ → 96) (carved [((8, 8, z), air) | z ← [10 .. 95]])
        regions = [(0, 0, 2), (0, 0, 1), (0, 0, 0)]
        env = envsOf shaft regions
        top = processAll env [(0, 0, 2)] fresh
        follow r = case wantedOf env r of
          next : _ → follow (processAll env [next] r)
          [] → r
        done = follow top
    wantedOf env top `shouldBe` [(0, 0, 1)]
    wantedOf env done `shouldBe` []
    forM_ regions $ \region → stateOf env done region `shouldBe` Right ChunkProcessed
    forM_ [(8, 8, z) | z ← [10 .. 95]] $ \c → voidAt env done c `shouldBe` Right VoidKnown
  it "asks once for the rock under a shaft's floor, remembers it once processed, and ends the same when the rock came first" $ do
    let shaft = shapeGen "a shaft to a chunk's floor" 0 96 (\_ _ → 64) (carved [((8, 8, z), air) | z ← [32 .. 63]])
        upper = (0, 0, 1)
        env = envsOf shaft [c0, upper]
        asked = processAll env [upper] fresh
        settled = processAll env [c0] asked
        rockFirst = processAll env [c0] fresh
        late = processAll env [c0] (processAll env [upper] rockFirst)
    wantedOf env asked `shouldBe` [c0]
    stateOf env settled c0 `shouldBe` Right ChunkProcessed
    wantedOf env settled `shouldBe` []
    -- unasked, the rock writes nothing
    retainedRecords rockFirst `shouldBe` []
    retainedRecords late `shouldBe` retainedRecords settled
  it "asks for nothing on behalf of a hidden pocket that opens on its top and bottom faces" $ do
    let hidden = shapeGen "a hidden shaft" 0 128 (\_ _ → 100) (carved [((8, 8, z), air) | z ← [32 .. 63]])
        env = envsOf hidden [(0, 0, 1)]
        done = processAll env [(0, 0, 1)] fresh
    stateOf env done (0, 0, 1) `shouldBe` Right ChunkProcessed
    wantedOf env done `shouldBe` []
  it "asks for the chunks above and below a known pocket in one settlement, and keeps a chunk processed since staging processed" $ do
    -- the shaft at (8, 8) is known through the open sky of the column beside it from level 40, and runs from level 32 to 70
    let sky x y = if (x, y) == (9, 8) then 40 else 100
        open = shapeGen "a shaft known from the side" 0 128 sky (carved [((8, 8, z), air) | z ← [32 .. 70]])
        mid = (0, 0, 1)
        above = (0, 0, 2)
        env = envsOf open [mid, above]
        both = processAll env [mid] fresh
        stagedFirst = process env mid fresh
        aboveSince = drain env (process env above stagedFirst)
    wantedOf env both `shouldBe` [c0, above]
    stateOf env aboveSince above `shouldBe` Right ChunkProcessed
    wantedOf env aboveSince `shouldBe` [c0]
    forM_ [(8, 8, z) | z ← [32 .. 70]] $ \c → voidAt env aboveSince c `shouldBe` Right VoidKnown

missingSpec ∷ Spec
missingSpec = describe "missing ground" $ do
  it "suspends staging a chunk not supplied, and stalls a batch that needs a recorded neighbour not supplied until it is" $ do
    let everything = envsOf sealedAcross [c0, c1]
        onlyOne = envsOf sealedAcross [c1]
        first = processAll everything [c0] fresh
        queued = process onlyOne c1 first
    staged onlyOne c0 fresh `shouldBe` Right (ChunkSuspended (LookupChunk (regionAt c0)))
    stepDiscovery onlyOne (hdr queued) (prov queued) (allowed onlyOne) `shouldBe` Right (Stalled (LookupChunk (regionAt c0)))
    drain everything queued `shouldBe` processAll everything [c0, c1] fresh

-- ---------------------------------------------------------------------------
-- Six chunks of caves

-- | Six chunks, two rows of three: a known tunnel from a mouth across the first row, which falls and crosses into the second row and
-- runs across it; a sealed cave that a dig opens; a sealed cave that nothing opens; and a sealed cave across the rows.
sixChunks ∷ [Region]
sixChunks = [(x, y, 0) | y ← [0, 1], x ← [0 .. 2]]

-- | The six chunks and the ground around them, which a query of a solid on their boundary reads; none of it is processed.
sixGround ∷ [Region]
sixGround = sixChunks <> [(x, y, z) | x ← [-1 .. 3], y ← [-1 .. 2], z ← [0, 1], (x, y, z) `notElem` sixChunks]

sixCaves ∷ Gen
sixCaves =
  caves
    "six chunks of caves"
    ( [(5, 5, 13)]
        <> [(x, 5, 12) | x ← [5 .. 40]]
        <> [(36, 5, 11), (36, 5, 10)]
        <> [(36, y, 10) | y ← [5 .. 25]]
        <> [(x, 25, 10) | x ← [10 .. 45]]
        <> [(x, 12, 12) | x ← [10 .. 22]]
        <> [(x, 20, 6) | x ← [28 .. 36]]
        <> [(20, y, 8) | y ← [10 .. 22]]
    )

-- | The dig of the edit history: from the sky into the sealed cave at level 12, y 12.
digAt ∷ Cell3
digAt = (12, 12, 13)

dig ∷ Env → Retained → Retained
dig env r = case stageRemoval env (hdr r) (prov r) (allowed env) (let (x, y, z) = digAt in tile x y z) of
  Right (Staged c) → applied c r
  other → error ("dig: " <> show other)

-- | What is known of every cell of the six chunks, at all 32 levels. Every query must answer.
everyCell ∷ Env → Retained → [CellKnowledge]
everyCell env r = [answer (x, y, z) (observedValue (queryCell env (prov r) (tile x y z))) | x ← [0 .. 47], y ← [0 .. 31], z ← [0 .. 31]]
  where
    answer c = either (\e → error ("the query of " <> show c <> ": " <> show e)) id

-- | A step of a schedule: stage a chunk, make the dig, or run one batch.
data Act = Stage Region | Dig | Batch
  deriving stock (Eq, Show)

-- | The order a seed stages the six chunks in: one of their 720 orders.
orderOf ∷ Integer → [Region]
orderOf seed = permutations sixChunks !! fromInteger ((seed * 263 + 101) `mod` 720)

-- | A schedule from a seed: the chunks in the seed's order, the dig at a place among them, and up to two batches after each step.
schedule ∷ Integer → [Act]
schedule seed = concat [act : replicate (fromInteger (draw (100 + i) `mod` 3)) Batch | (i, act) ← zip [0 ..] acts]
  where
    draw salt = (seed * 7919 + salt * 104729 + (seed * salt) * 31) `mod` 1000003
    at = fromInteger (draw 7 `mod` 7)
    staged' = map Stage (orderOf seed)
    acts = take at staged' <> [Dig] <> drop at staged'

run ∷ Env → [Act] → Retained
run env = drain env . foldl' act fresh
  where
    act r (Stage region) = process env region r
    act r Dig = dig env r
    act r Batch = stepOnce env r

orderSpec ∷ Spec
orderSpec = describe "order" $
  it "ends in equal knowledge at every cell of six chunks, whatever order a fixed-seed sample stages them and interleaves batches" $ do
    let env = envsWith (batchOf 2) sixCaves sixGround
        reference = run env (map Stage sixChunks <> [Dig])
        expected = everyCell env reference
        orders = map orderOf seeds
        seeds = [1 .. 6]
        stagedBefore a b order = length (takeWhile (/= a) order) < length (takeWhile (/= b) order)
    -- the sample is worth the comparison: six distinct orders, none the reference's, and the first faces' chunks staged both ways round
    length (nub orders) `shouldBe` length seeds
    (sixChunks `elem` orders) `shouldBe` False
    any (stagedBefore c1 c0) orders `shouldBe` True
    any (stagedBefore c0 c1) orders `shouldBe` True
    any (stagedBefore (0, 1, 0) c0) orders `shouldBe` True
    -- the fixture is worth the comparison: a cave beyond two faces is known, the dug cave is known across its face, and a sealed one is not
    voidAt env reference (36, 25, 10) `shouldBe` Right VoidKnown
    voidAt env reference (20, 12, 12) `shouldBe` Right VoidKnown
    voidAt env reference (30, 20, 6) `shouldBe` Right VoidUnknown
    forM_ seeds $ \seed → everyCell env (run env (schedule seed)) `shouldBe` expected

replaySpec ∷ Spec
replaySpec = describe "records and replay" $ do
  let env = envsWith (batchOf 1) sixCaves sixGround
      rebuilt r = retainedFromRecords (hdr r) (retainedRecords r)
  it "rebuilds the knowledge and work of six processed chunks from the records, part-way through an obligation too" $ do
    let done = run env (map Stage sixChunks <> [Dig])
        -- the second row's last chunk compares two faces, north and west: one batch of one update leaves it part-way
        earlier = processAll env [c0, c1, c2, (0, 1, 0), (1, 1, 0)] fresh
        queued = process env (2, 1, 0) earlier
        partWay = stepOnce env queued
        sequenceNo = hHead (hdr partWay)
    rebuilt done `shouldBe` Right done
    observedValue (queryObligation env (hdr partWay) (prov partWay) sequenceNo) `shouldBe` Right (Just Pending)
    rebuilt partWay `shouldBe` Right partWay
    case rebuilt partWay of
      Right again → everyCell env (drain env again) `shouldBe` everyCell env (drain env partWay)
      Left e → expectationFailure (show e)
  it "refuses a chunk both wanted and processed, an obligation for a chunk not processed or comparing with one, a position past every list, and a region outside the supported ones" $ do
    let done = run env (map Stage sixChunks)
        h = hdr done
        records = retainedRecords done
        with extra header = retainedFromRecords header {hBytes = hBytes header + sum [entryBytes k v | (k, v) ← extra]} (records <> extra)
        queuedFor region = [(KeyTodo (hTail h), RecChunkTodo (ChunkTodo region 1 1 0))]
        tail' = h {hTail = hTail h + 1}
        outside = RegionCoord maxBound 0 0
    hHead h `shouldBe` hTail h
    with [(KeyWanted (regionAt c0), RecWanted)] h `shouldBe` Left (MalformedRecord (KeyWanted (regionAt c0)))
    with (queuedFor (regionAt (5, 5, 0))) tail' `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    with [(KeyProcessed outside, RecProcessed 1)] h `shouldBe` Left (MalformedRecord (KeyProcessed outside))
    with [(KeyWanted outside, RecWanted)] h `shouldBe` Left (MalformedRecord (KeyWanted outside))
    with (queuedFor outside) tail' `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    -- chunk 0 opens east onto chunk 1, which opens west: a comparison of that face is legitimate at a position among the face's
    -- 512 cells, never past them, and an obligation with no face left and nothing to settle has no work
    let east = 4
        todoOf left at = [(KeyTodo (hTail h), RecChunkTodo (ChunkTodo (regionAt c0) east left at))]
        comparing = todoOf east
    with (comparing 0) tail' `shouldSatisfy` isRight
    with (comparing 511) tail' `shouldSatisfy` isRight
    with (comparing 512) tail' `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    with (comparing maxBound) tail' `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    with (todoOf 0 0) tail' `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    -- chunk (1, 1, 0) opens north onto chunk (1, 0, 0) and east onto chunk (2, 1, 0), each opening back: north is compared first,
    -- so east can be left once north is done, never north once east is
    let north = 2
        middle left = [(KeyTodo (hTail h), RecChunkTodo (ChunkTodo (regionAt (1, 1, 0)) (north + east) left 0))]
    with (middle (north + east)) tail' `shouldSatisfy` isRight
    with (middle east) tail' `shouldSatisfy` isRight
    with (middle north) tail' `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    -- a comparison with a chunk not processed: chunk 0 of a sealed cave opens east, and chunk 1 was never processed
    let alone = processAll (envsOf sealedAcross [c0, c1]) [c0] fresh
        ha = hdr alone
        extra = [(KeyTodo (hTail ha), RecChunkTodo (ChunkTodo (regionAt c0) east east 0))]
    stateOf (envsOf sealedAcross [c0, c1]) alone c1 `shouldBe` Right ChunkUnrecorded
    retainedFromRecords ha {hTail = hTail ha + 1, hBytes = hBytes ha + sum [entryBytes k v | (k, v) ← extra]} (retainedRecords alone <> extra)
      `shouldBe` Left (MalformedRecord (KeyTodo (hTail ha)))
    -- the obligation query holds a supplied obligation to the same rule
    let impossible = RecChunkTodo (ChunkTodo (regionAt c0) east east 512)
        supplying = (prov done) {fetchRecord = \k → if k == KeyTodo (hTail h) then Found impossible else fetchRecord (prov done) k}
    observedValue (queryObligation env tail' supplying (hTail h)) `shouldBe` Left (Inconsistent (MalformedRecord (KeyTodo (hTail h))))
    -- and an obligation for a region outside the supported ones, which no ground could ever be supplied for, is malformed to the
    -- query and the batch alike
    let outsideTodo = RecChunkTodo (ChunkTodo outside east east 0)
        supplyingOutside = (prov done) {fetchRecord = \k → if k == KeyTodo (hTail h) then Found outsideTodo else fetchRecord (prov done) k}
    observedValue (queryObligation env tail' supplyingOutside (hTail h)) `shouldBe` Left (Inconsistent (MalformedRecord (KeyTodo (hTail h))))
    stepDiscovery env tail' supplyingOutside (allowed env) `shouldBe` Left (Corrupt (MalformedRecord (KeyTodo (hTail h))))
  it "refuses an obligation that both compares and settles the face above, or the face below" $ do
    -- a shaft through three chunks: the middle one opens on its top and bottom, and the chunks above and below open back
    let shaft = shapeGen "a shaft through three chunks" 0 128 (\_ _ → 96) (carved [((8, 8, z), air) | z ← [10 .. 95]])
        regions = [(0, 0, 2), (0, 0, 1), (0, 0, 0)]
        env' = envsOf shaft regions
        done = processAll env' regions fresh
        h = hdr done
        queued faces left = retainedFromRecords h {hTail = hTail h + 1, hBytes = hBytes h + sum [entryBytes k v | (k, v) ← todo]} (retainedRecords done <> todo)
          where
            todo = [(KeyTodo (hTail h), RecChunkTodo (ChunkTodo (regionAt (0, 0, 1)) faces left 0))]
        top = 0x01
        bottom = 0x20
        settleAbove = 0x40
        settleBelow = 0x80
    forM_ regions $ \region → stateOf env' done region `shouldBe` Right ChunkProcessed
    queued top top `shouldSatisfy` isRight
    queued bottom bottom `shouldSatisfy` isRight
    queued settleAbove 0 `shouldSatisfy` isRight
    queued (top + settleAbove) 0 `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    queued (top + settleAbove) top `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))
    queued (bottom + settleBelow) 0 `shouldBe` Left (MalformedRecord (KeyTodo (hTail h)))

-- ---------------------------------------------------------------------------
-- Limits

-- | A value with records of 40 more processed chunks far away, so that its accounted bytes exceed the smallest valid retained limit.
padded ∷ Retained → Retained
padded r = must (retainedFromRecords (hdr r) {hBytes = hBytes (hdr r) + sum [entryBytes k v | (k, v) ← extra]} (retainedRecords r <> extra))
  where
    extra = [(KeyProcessed (RegionCoord (100 + i) 0 0), RecProcessed 0) | i ← [0 .. 39]]

limitsSpec ∷ Spec
limitsSpec = describe "limits" $ do
  it "records a wanted chunk of rock, and settles a pocket's last want, at a retained limit already full, since each frees what it adds" $ do
    let shaft = shapeGen "a shaft to a chunk's floor" 0 96 (\_ _ → 64) (carved [((8, 8, z), air) | z ← [32 .. 63]])
        upper = (0, 0, 1)
        env = envsOf shaft [c0, upper]
        -- the retained limit is exactly what the value holds
        full r = envsWith (limitsWith (\given → given {specRetainedBytes = toInteger (headerBytes + hBytes (hdr r))})) shaft [c0, upper]
        queued = padded (process env upper fresh)
        asked = padded (processAll env [upper] fresh)
    -- the obligation's one update writes the want and retires the obligation
    pendingObligations (hdr queued) `shouldBe` 1
    case stepDiscovery (full queued) (hdr queued) (prov queued) (allowed env) of
      Right (Progress c _) → do
        wantedOf env (applied c queued) `shouldBe` [c0]
        pendingObligations (hdr (applied c queued)) `shouldBe` 0
      other → expectationFailure (show other)
    -- the rock opens on no face: processing it deletes its want and records it, with no obligation
    wantedOf env asked `shouldBe` [c0]
    case staged (full asked) c0 asked of
      Right (ChunkStaged c) → do
        stateOf env (applied c asked) c0 `shouldBe` Right ChunkProcessed
        wantedOf env (applied c asked) `shouldBe` []
      other → expectationFailure (show other)
  it "refuses a chunk's staging or update that grows past a full retained limit, naming the total, which then funds it" $ do
    -- the retained limit is exactly a figure
    let limitAt bytes gen regions = envsWith (limitsWith (\given → given {specRetainedBytes = toInteger bytes})) gen regions
        grown old new = hBytes (hdr new) - hBytes (hdr old)
    -- staging: chunk 0 of a sealed cave alone records itself; chunk 1 beside it records itself and queues its comparison
    let env = envsOf sealedAcross [c0, c1]
        start = padded fresh
        first = padded (processAll env [c0] fresh)
    forM_ [(start, c0), (first, c1)] $ \(r, region) → do
      let limit = headerBytes + hBytes (hdr r)
          grows = grown r (process env region r)
      grows `shouldSatisfy` (> 0)
      staged (limitAt limit sealedAcross [c0, c1]) region r `shouldBe` Left (CapacityBlocked CapacityRetainedBytes (limit + grows) limit)
      staged (limitAt (limit + grows) sealedAcross [c0, c1]) region r `shouldSatisfy` \case
        Right (ChunkStaged _) → True
        _ → False
    -- an update: a known shaft open both ways asks for the chunks above and below in one settlement, and retires its obligation
    let sky x y = if (x, y) == (9, 8) then 40 else 100
        open = shapeGen "a shaft known from the side" 0 128 sky (carved [((8, 8, z), air) | z ← [32 .. 70]])
        regions = [(0, 0, 1), (0, 0, 2)]
        both = envsOf open regions
        queued = padded (process both (0, 0, 1) fresh)
        limit = headerBytes + hBytes (hdr queued)
        grows = grown queued (drain both queued)
        batchAt bytes = stepDiscovery (limitAt bytes open regions) (hdr queued) (prov queued) (allowed both)
    pendingObligations (hdr queued) `shouldBe` 1
    grows `shouldSatisfy` (> 0)
    batchAt limit `shouldBe` Left (CapacityBlocked CapacityRetainedBytes (limit + grows) limit)
    case batchAt (limit + grows) of
      Right (Progress c _) → wantedOf both (applied c queued) `shouldBe` [c0, (0, 0, 2)]
      other → expectationFailure (show other)
  it "over a recipe, refuses a batch under a retained limit below the history before asking for the obligation it would read" $ do
    let scene = groundScene "a recipe of flat stone" 4 (0, 4) (0, 4) 2 []
        recipe = rigEnv (newRig defaultDiscoveryLimits scene)
        dug = case stageRemoval recipe (hdr fresh) (prov fresh) (allowed recipe) (tile 2 2 3) of
          Right (Staged c) → padded (applied c fresh)
          other → error ("dig: " <> show other)
        h = hdr dug
        limit = headerBytes + hBytes h - 1
        tight = rigEnv (newRig (limitsWith (\given → given {specRetainedBytes = toInteger limit})) scene)
        withheld = (prov dug) {fetchRecord = \k → if k == KeyTodo (hHead h) then Unavailable (LookupRecord k) else fetchRecord (prov dug) k}
    pendingObligations h `shouldBe` 1
    stepDiscovery tight h withheld (allowed tight) `shouldBe` Left (CapacityBlocked CapacityRetainedBytes minimumRetainedBytes limit)
  it "runs an update that leaves fewer bytes under a limit below what the history holds, when its result fits" $ do
    -- a shaft to a chunk's floor: the one update writes the want below and retires the larger obligation
    let shaft = shapeGen "a shaft to a chunk's floor" 0 96 (\_ _ → 64) (carved [((8, 8, z), air) | z ← [32 .. 63]])
        regions = [c0, (0, 0, 1)]
        env = envsOf shaft regions
        queued = padded (process env (0, 0, 1) fresh)
        shrinks = hBytes (hdr queued) - hBytes (hdr (drain env queued))
        limit = headerBytes + hBytes (hdr queued) - shrinks
        tight = envsWith (limitsWith (\given → given {specRetainedBytes = toInteger limit})) shaft regions
    shrinks `shouldSatisfy` (> 0)
    case stepDiscovery tight (hdr queued) (prov queued) (allowed env) of
      Right (Progress c _) → do
        wantedOf env (applied c queued) `shouldBe` [c0]
        pendingObligations (hdr (applied c queued)) `shouldBe` 0
      other → expectationFailure (show other)
  it "drains a face of a hundred and more disjoint openings within the smallest scratch allowance" $ do
    -- single cells of air on the two sides of the face between chunks 0 and 1, never at one position
    let chequered = caves "a chequered face" ([(15, y, z) | y ← [0 .. 15], z ← [0 .. 12], even (y + z)] <> [(16, y, z) | y ← [0 .. 15], z ← [0 .. 12], odd (y + z)])
        env = envsOf chequered [c0, c1]
        tight = (allowed env) {allowScratchBytes = minimumScratchBytes}
        first = processAll env [c0] fresh
        queued = case stageChunk env (hdr first) (prov first) tight (regionAt c1) of
          Right (ChunkStaged c) → applied c first
          other → error ("the second chunk: " <> show other)
        done = drainWithin env tight queued
        pockets = pocketsOf chequered [c0, c1]
    forM_ [c0, c1] $ \region → length (pocketList (pockets Map.! region)) `shouldSatisfy` (>= 100)
    pendingObligations (hdr queued) `shouldBe` 1
    pendingObligations (hdr done) `shouldBe` 0
    links done `shouldBe` []
    voidAt env done (15, 0, 0) `shouldBe` Right VoidUnknown
    voidAt env done (16, 0, 1) `shouldBe` Right VoidUnknown

-- ---------------------------------------------------------------------------
-- Irregular ground

-- | A pseudo-random number of three coordinates and a salt, fixed.
hash ∷ Integer → Integer → Integer → Integer → Integer
hash salt x y z = scramble (scramble (salt * 9176 + x * 73856093 + y * 19349663 + z * 83492791))
  where
    scramble n = (n * 1103515245 + 12345) `mod` 2147483648

-- | Air, rock and the 14 slopes, from a fixed seed.
irregularGround ∷ Integer → Integer → Integer → Spot
irregularGround x y z
  | r < 45 = air
  | r < 60 = rock
  | otherwise = Just ([shape | shape ← [minBound .. maxBound], shape /= FullBlock] !! fromInteger (r `mod` 14))
  where
    r = hash 2 x y z `mod` 100

maskOf ∷ GeneratedShape → Int
maskOf shape = cornerMaskValue (keyCorner (generatedShapeKey shape))

contentOf' ∷ Spot → Content
contentOf' Nothing = CAir
contentOf' (Just FullBlock) = CBlock
contentOf' (Just shape) = CShape (maskOf shape)

-- | The step from a cell across a face.
across ∷ Cell3 → FaceKind → Cell3
across (x, y, z) face = case face of
  TopFace → (x, y, z + 1)
  BottomFace → (x, y, z - 1)
  WallFace North → (x, y - 1, z)
  WallFace South → (x, y + 1, z)
  WallFace West → (x - 1, y, z)
  WallFace East → (x + 1, y, z)

allFaces ∷ [FaceKind]
allFaces = [TopFace, WallFace North, WallFace East, WallFace South, WallFace West, BottomFace]

-- | The void cells of a window of covered ground that the oracle's flood reaches from open sky: a cell with a portal of positive
-- area onto a cell at or above its column's sky level, the columns beyond the window included, and every cell joined to one.
floodKnown ∷ (Integer → Integer → Integer) → (Cell3 → Content) → Window → Set.Set Cell3
floodKnown sky contentAt window = Map.keysSet (Map.filter (`Set.member` reached) components)
  where
    covered c@(x, y, z)
      | z >= sky x y = Nothing
      | otherwise = Just (contentAt c)
    components = flood covered window
    opens c face = any (openOn (contentAt c) face) samples
    seeds = [c | c ← Map.keys components, face ← allFaces, let (nx, ny, nz) = across c face, nz >= 0, nz >= sky nx ny, opens c face]
    reached = Set.fromList [components Map.! c | c ← seeds]

oracleSpec ∷ Spec
oracleSpec = describe "irregular ground" $
  it "knows exactly the cells a cell-by-cell flood of two neighbouring chunks' ground from open sky reaches" $ do
    let sky x y = 8 + hash 1 x y 0 `mod` 41
        irregular = shapeGen "irregular ground" 0 64 sky irregularGround
        contentAt (x, y, z) = contentOf' (irregularGround x y z)
        -- the chunks around the two only answer for the solids on the boundary; none of them is processed
        bordering = [(-1, 0, 0), (0, -1, 0), (1, -1, 0), (0, 1, 0), (1, 1, 0), (2, 0, 0), (0, 0, 1), (1, 0, 1)]
        env = envsOf irregular ([c0, c1] <> bordering)
        done = processAll env [c0, c1] fresh
        window = Window (0, 32) (0, 16) (0, 32)
        expected = floodKnown sky contentAt window
        separately = floodKnown sky contentAt (Window (0, 16) (0, 16) (0, 32)) <> floodKnown sky contentAt (Window (16, 32) (0, 16) (0, 32))
        voids = [c | c@(x, y, z) ← [(x, y, z) | x ← [0 .. 31], y ← [0 .. 15], z ← [0 .. 31]], z < sky x y, contentAt c /= CBlock]
        -- every covered void answers, known exactly when the flood reaches it
        wrong = [(c, got) | c ← voids, let got = voidAt env done c, got /= Right (if c `Set.member` expected then VoidKnown else VoidUnknown)]
    -- the ground is worth the comparison: the face between the chunks makes known space that neither chunk knows alone
    (Set.size separately < Set.size expected) `shouldBe` True
    (length voids > Set.size expected) `shouldBe` True
    expected `Set.isSubsetOf` Set.fromList voids `shouldBe` True
    wrong `shouldBe` []

-- ---------------------------------------------------------------------------
-- The recipe

recipeSpec ∷ Spec
recipeSpec = describe "over a recipe" $
  it "is refused" $ do
    let env = rigEnv (newRig defaultDiscoveryLimits (groundScene "a recipe of flat stone" 4 (0, 4) (0, 4) 2 []))
    staged env c0 fresh `shouldBe` Right ChunkOverRecipe

-- ---------------------------------------------------------------------------
-- The measurement

-- | The pairs of pockets that connect across the faces of a chunk, from the two chunks' cells by the portal oracle: for each face,
-- every pair of facing cells whose contents connect, named by the pockets their chunks' answers put them in.
pairsAcross ∷ (Cell3 → Content) → (Integer → Integer → Integer) → Map.Map Region ChunkPockets → Region → [(FaceKind, Set.Set (PocketId, PocketId))]
pairsAcross contentAt sky pockets (rx, ry, rz) =
  [ (face, Set.fromList [(p, q) | (a, b) ← facing face, Just p ← [pocketAt a], Just q ← [pocketAt b], connects face a b])
  | face ← allFaces
  ]
  where
    (x0, y0, z0) = (rx * 16, ry * 16, rz * 32)
    facing face = case face of
      TopFace → [((x, y, z0 + 31), (x, y, z0 + 32)) | x ← xs, y ← ys]
      BottomFace → [((x, y, z0), (x, y, z0 - 1)) | x ← xs, y ← ys]
      WallFace East → [((x0 + 15, y, z), (x0 + 16, y, z)) | y ← ys, z ← zs]
      WallFace West → [((x0, y, z), (x0 - 1, y, z)) | y ← ys, z ← zs]
      WallFace South → [((x, y0 + 15, z), (x, y0 + 16, z)) | x ← xs, z ← zs]
      WallFace North → [((x, y0, z), (x, y0 - 1, z)) | x ← xs, z ← zs]
    xs = [x0 .. x0 + 15]
    ys = [y0 .. y0 + 15]
    zs = [z0 .. z0 + 31]
    covered (x, y, z) = z >= 0 && z < sky x y
    connects face a b
      | not (covered a && covered b) = False
      | otherwise = case face of
          TopFace → connectsAlong 2 (contentAt a) (contentAt b)
          BottomFace → connectsAlong 2 (contentAt b) (contentAt a)
          WallFace East → connectsAlong 0 (contentAt a) (contentAt b)
          WallFace West → connectsAlong 0 (contentAt b) (contentAt a)
          WallFace South → connectsAlong 1 (contentAt a) (contentAt b)
          WallFace North → connectsAlong 1 (contentAt b) (contentAt a)
    pocketAt c@(x, y, z) = do
      chunk ← Map.lookup (x `div` 16, y `div` 16, z `div` 32) pockets
      case cellClass chunk (fromInteger (x `mod` 16)) (fromInteger (y `mod` 16)) (fromInteger (z `mod` 32)) of
        Just (InPocket pid) | covered c → Just pid
        _ → Nothing

measurementSpec ∷ Spec
measurementSpec = describe "the measurement" $
  it "processes a chunk of irregular ground after its six irregular neighbours inside the default limits, and reports its figures" $ do
    let sky x y = 70 + hash 1 x y 0 `mod` 41
        ground = shapeGen "irregular ground over three chunk levels" 0 128 sky irregularGround
        contentAt (x, y, z) = contentOf' (irregularGround x y z)
        measured = (0, 0, 1)
        neighbours = [(1, 0, 1), (-1, 0, 1), (0, 1, 1), (0, -1, 1), (0, 0, 2), (0, 0, 0)]
        env = envsOf ground (measured : neighbours)
        start = processAll env neighbours fresh
        pockets = pocketsOf ground (measured : neighbours)
        pairs = pairsAcross contentAt sky pockets measured
        stagedIt = case staged env measured start of
          Right (ChunkStaged c) → c
          other → error ("the measured chunk: " <> show other)
        batches r acc = case stepDiscovery env (hdr r) (prov r) (allowed env) of
          Right Idle → (r, reverse acc)
          Right (Progress c halt) → batches (applied c r) ((candidateReport c, halt) : acc)
          other → error ("the measured chunk's batch: " <> show other)
        (end, reports) = batches (applied stagedIt start) []
        providerReads = reportAttemptedReads (candidateReport stagedIt) + sum [reportAttemptedReads rep | (rep, _) ← reports]
        line =
          "#857 measurement: pockets "
            <> show (length (pocketList (pockets Map.! measured)))
            <> ", connecting pairs "
            <> show (sum [Set.size s | (_, s) ← pairs])
            <> " "
            <> show [(face, Set.size s) | (face, s) ← pairs]
            <> ", records left "
            <> show (length (retainedRecords end) - length (retainedRecords start))
            <> ", accounted bytes "
            <> show (hBytes (hdr end) - hBytes (hdr start))
            <> ", provider reads "
            <> show providerReads
            <> " (staging "
            <> show (reportAttemptedReads (candidateReport stagedIt))
            <> "), batches "
            <> show (length reports)
            <> ", structural updates "
            <> show (sum [reportUpdates rep | (rep, _) ← reports])
            <> ", joins "
            <> show (sum [reportJoins rep | (rep, _) ← reports])
    putStrLn line
    stateOf env end measured `shouldBe` Right ChunkProcessed
    pendingObligations (hdr end) `shouldBe` 0
    [halt | (_, halt) ← reports, halt /= HaltBatchFull, halt /= HaltDrained] `shouldBe` []
