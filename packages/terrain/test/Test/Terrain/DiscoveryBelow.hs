-- | The space below the lowest level of a function source that states air there: hidden until something known reaches it, then
-- known at once, whichever chunks were staged first, and never a chunk asked for below that level.
--
-- Every expected answer is stated from the ground the example's function describes ("Test.Terrain.GeneratedFixtures") or from
-- the suite's independent portal oracle ("Test.Terrain.ConnectivityOracle"), never read back from the model. The examples assert
-- outcomes, never an order, a time or a step count.
module Test.Terrain.DiscoveryBelow (spec) where

import Control.Monad (forM_)
import qualified Data.Set as Set
import Hetoimasia.Terrain.Cell (Cell (..))
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Coordinate (axisMinValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated (GeneratedShape (..))
import Hetoimasia.Terrain.Pockets (PocketId (..))
import Hetoimasia.Terrain.Residency (Revision)
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Hspec
import Test.Terrain.ConnectivityOracle (Cell3, Content (..), Window (..))
import Test.Terrain.DiscoveryChunks hiding (spec)
import Test.Terrain.GeneratedFixtures

-- | A plate six levels thick on the lowest level given, over air and under open sky. In the first chunk three hollows end at the
-- lowest level: in air, in a bank with one corner high, whose underside is open over an eighth, and in a ramp, whose underside
-- is closed. The dig goes through the plate in the other chunk, far away.
plate ∷ Integer → Gen
plate lowest = airGen "a plate over air" lowest (lowest + 16) (plateSky lowest) (plateGround lowest)

plateSky ∷ Integer → Integer → Integer → Integer
plateSky lowest _ _ = lowest + 6

plateGround ∷ Integer → Integer → Integer → Integer → Spot
plateGround lowest = carved [((4, 4, lowest), air), ((4, 4, lowest + 1), air), ((8, 8, lowest), Just PeakNW), ((8, 8, lowest + 1), air), ((12, 12, lowest), Just RampN), ((12, 12, lowest + 1), air)]

hollows, holed ∷ Region
hollows = (0, 0, 0)
holed = (5, 0, 0)

-- | The cells of the dig through the plate, from the top.
hole ∷ Integer → [Cell3]
hole lowest = [(85, 5, z) | z ← [lowest + 5, lowest + 4 .. lowest]]

digThrough ∷ Env → Integer → Retained → Retained
digThrough env lowest r = foldl' (flip (removed env)) r (hole lowest)

-- | Remove a cell, without and with draining the queue.
removing, removed ∷ Env → Cell3 → Retained → Retained
removing env (x, y, z) r = case stageRemoval env (hdr r) (prov r) (allowed env) (tile x y z) of
  Right (Staged c) → applied c r
  other → error ("removing " <> show (x, y, z) <> ": " <> show other)
removed env c = drain env . removing env c

-- | Give an observed cell another content, without draining the queue.
replacing ∷ Env → Cell → Cell → Cell3 → Retained → Retained
replacing env old final (x, y, z) r = case stageReplacement env (hdr r) (prov r) (allowed env) [CellReplacement (tile x y z) old final] of
  Right (PlaceStaged c) → applied c r
  other → error ("replacing " <> show (x, y, z) <> ": " <> show other)

-- | The deepest supported level, under the first chunk.
deepest ∷ Cell3
deepest = (3, 3, axisMinValue)

-- | The lowest levels the examples take: on a chunk's edge, and inside a chunk.
lowestLevels ∷ [Integer]
lowestLevels = [0, 10]

knowledgeOf ∷ Retained → Revision
knowledgeOf = authKnowledge . hAuthority . hdr

spec ∷ Spec
spec = describe "the space below the lowest level" $ do
  plateSpec
  skySpec
  voidsSpec
  recordsSpec

plateSpec ∷ Spec
plateSpec = describe "under a plate" $
  forM_ lowestLevels $ \lowest →
    it ("stays hidden with the hollows open to it until a far dig, and then all of it is known, whatever was staged first, with the lowest level at " <> show lowest) $ do
      let env = envsOf (plate lowest) [hollows, holed]
          untouched = processAll env [hollows, holed] fresh
          afterwards =
            [ digThrough env lowest untouched
            , digThrough env lowest (processAll env [holed, hollows] fresh)
            , processAll env [hollows] (digThrough env lowest (processAll env [holed] fresh))
            ]
          content dig c@(x, y, z)
            | z < lowest || c `elem` dig = CAir
            | otherwise = case plateGround lowest x y z of
                Nothing → CAir
                Just FullBlock → CBlock
                Just PeakNW → CShape 1
                Just shape → if shape == RampN then CShape 3 else error "a shape the plate does not hold"
          window = Window (0, 96) (0, 16) (lowest - 4, lowest + 6)
          -- the void cells of the two chunks' columns under the sky, those below the lowest level included
          voids dig = [c | c@(x, _, _) ← [(x, y, z) | x ← [0 .. 95], y ← [0 .. 15], z ← [lowest - 4 .. lowest + 5]], x < 16 || x >= 80, content dig c /= CBlock]
          wrong dig r = [(c, got) | c ← voids dig, let got = voidAt env r c, got /= Right (if c `Set.member` expected then VoidKnown else VoidUnknown)]
            where
              expected = floodKnown (plateSky lowest) (content dig) window
          rampCell = (12, 12, lowest)
      wrong [] untouched `shouldBe` []
      voidAt env untouched deepest `shouldBe` Right VoidUnknown
      -- a staging that lacked its chunk leaves nothing behind, so trying it again is staging it for the first time
      staged (envsOf (plate lowest) [holed]) hollows fresh `shouldBe` Right (ChunkSuspended (LookupChunk (regionAt hollows)))
      forM_ afterwards $ \r → do
        wrong (hole lowest) r `shouldBe` []
        voidAt env r rampCell `shouldBe` Right VoidUnknown
        voidAt env r deepest `shouldBe` Right VoidKnown
        wantedOf env r `shouldBe` []
        -- the hole plugged again at its foot
        let plugged = drain env (replacing env Air stone15 (85, 5, lowest) r)
        [voidAt env plugged c | c ← [(4, 4, lowest), (8, 8, lowest), rampCell, (85, 5, lowest + 1), (85, 5, lowest - 1), deepest]]
          `shouldBe` map Right [VoidKnown, VoidKnown, VoidUnknown, VoidKnown, VoidKnown, VoidKnown]

skySpec ∷ Spec
skySpec = describe "under open sky" $ do
  it "is known once a chunk with no ground at all is staged" $
    forM_ lowestLevels $ \lowest → do
      let env = envsOf (airGen "nothing over air" lowest (lowest + 16) (\_ _ → lowest) (\_ _ _ → air)) [hollows]
          done = processAll env [hollows] fresh
      voidAt env fresh deepest `shouldBe` Right VoidUnknown
      map (voidAt env done) [deepest, (200, 7, lowest - 1)] `shouldBe` [Right VoidKnown, Right VoidKnown]
      wantedOf env done `shouldBe` []
  it "is known from the start where the lowest level is the highest, with no chunk" $ do
    let env = envsOf (airGen "a world of air" 0 0 (\_ _ → 0) (\_ _ _ → air)) []
    map (voidAt env fresh) [deepest, (3, 3, -1), (3, 3, 0)] `shouldBe` replicate 3 (Right VoidKnown)

voidsSpec ∷ Spec
voidsSpec = describe "voids made below" $
  forM_ ways $ \(way, open) →
    it ("makes a block closed in by its six neighbours part of the space, opened by " <> way) $ do
      let env = envsOf (plate 0) [hollows, holed]
          placeAll r = foldl' (\acc c → drain env (replacing env Air stone15 c acc)) r (middle : neighbours)
          hidden = drain env (open env (placeAll fresh))
          knownBefore = placeAll (digThrough env 0 fresh)
          opened = open env knownBefore
      voidAt env hidden middle `shouldBe` Right VoidUnknown
      voidAt env (digThrough env 0 hidden) middle `shouldBe` Right VoidKnown
      -- known at the staging itself, before its obligation runs
      voidAt env opened middle `shouldBe` Right VoidKnown
      (knowledgeOf opened > knowledgeOf knownBefore) `shouldBe` True
  where
    middle = (5, 5, -100)
    neighbours = [(4, 5, -100), (6, 5, -100), (5, 4, -100), (5, 6, -100), (5, 5, -101), (5, 5, -99)]
    ways ∷ [(String, Env → Retained → Retained)]
    ways =
      [ ("a removal", \env → removing env middle)
      , ("a replacement with air", \env → replacing env stone15 Air middle)
      , ("a narrowing to a slope", \env r → case stageNarrowing env (hdr r) (prov r) (allowed env) (tile 5 5 (-100)) (must (mkCornerMask 3)) of
            Right (NarrowStaged c) → applied c r
            other → error ("narrowing: " <> show other))
      ]

recordsSpec ∷ Spec
recordsSpec = describe "records and replay" $ do
  it "rebuilds the hidden caves in one class with the space, and every state on the way to telling them" $ do
    let env = envsWith (batchOf 1) (plate 0) [hollows, holed]
        untouched = processAll env [hollows, holed] fresh
        nearly = foldl' (flip (removed env)) untouched (take 5 (hole 0))
        told r = r : case stepDiscovery env (hdr r) (prov r) (allowed env) of
          Right (Progress c _) → told (applied c r)
          Right Idle → []
          other → error ("batch: " <> show other)
        cells = [(4, 4, 0), (8, 8, 0), (12, 12, 0), (4, 4, -1), deepest]
        final = [VoidKnown, VoidKnown, VoidUnknown, VoidKnown, VoidKnown]
        telling = told (removing env (85, 5, 0) nearly)
    [classAt env untouched c == classAt env untouched deepest | c ← take 2 cells] `shouldBe` [True, True]
    any (\r → or [True | (KeyTodo _, RecOwed _ _) ← retainedRecords r]) telling `shouldBe` True
    forM_ (untouched : telling) $ \r → retainedFromRecords (hdr r) (retainedRecords r) `shouldBe` Right r
    forM_ telling $ \r → map (voidAt env (drain env (must (retainedFromRecords (hdr r) (retainedRecords r))))) cells `shouldBe` map Right final
  it "refuses each damaged record that leads below, asking for no chunk" $ do
    let env = envsOf (plate 0) []
        under = (0, 0, -1)
        noChunk = NoChunkBelow (regionAt under)
        history todos records = must (retainedFromRecords (hdr fresh) {hReplaced = True, hTail = todos, hBytes = sum [entryBytes k v | (k, v) ← records]} records)
        stepped over r = either Just (const Nothing) (stepDiscovery over (hdr r) (prov r) (allowed over))
        -- a known pocket that owes the ask given, on the list of an obligation whose own work is done
        asking pid ask faces = askingWith [] pid ask faces
        askingWith more pid ask faces = history 1 $ more <> [(KeyLink (PocketNode pid), RecLink (LinkRoot (Root 1 True)) (Ring Nothing ask)), (KeyTodo 0, RecOwed OwnDone (PocketNode pid)), (KeyProcessed (pocketRegion pid), RecProcessed faces)]
        top = 0x01
        settlingTop = 0x40
        bottom = 0x20
        wanting = history 0 [(KeyWanted (regionAt under), RecWanted)]
        settling = history 1 [(KeyProcessed (regionAt under), RecProcessed top), (KeyTodo 0, RecChunkTodo (ChunkTodo (regionAt under) settlingTop 0 0))]
        naming = history 0 [(KeyRun (col 3 3) 5, runRecord 6 (RunValue BodyAir (Just (PocketNode (PocketId (regionAt under) 4 5 6)))))]
    stepped env (asking (PocketId (regionAt hollows) 0 4 4) askDown bottom) `shouldBe` Just (Corrupt noChunk)
    observedValue (queryWanted env (prov wanting) Nothing 1) `shouldBe` Left (Inconsistent noChunk)
    stateOf env wanting under `shouldBe` Left (Inconsistent noChunk)
    stateOf env fresh under `shouldBe` Right ChunkUnrecorded
    -- a processed record of a region that has no chunk: refused where it is read, and hiding no ask for that region
    let processedUnder = (KeyProcessed (regionAt under), RecProcessed top)
    stateOf env (history 0 [processedUnder]) under `shouldBe` Left (Inconsistent noChunk)
    stepped env (askingWith [processedUnder] (PocketId (regionAt hollows) 0 4 4) askDown bottom) `shouldBe` Just (Corrupt noChunk)
    -- an ask of a pocket that cannot exist, for the chunk above it, which can
    stepped env (asking (PocketId (regionAt under) 0 4 4) askUp top) `shouldBe` Just (Corrupt noChunk)
    stepped env settling `shouldBe` Just (Corrupt noChunk)
    voidAt env naming (3, 3, 5) `shouldBe` Left (Inconsistent noChunk)
    staged env under fresh `shouldBe` Left (Corrupt noChunk)
    -- an ask on the space itself, where the region above its name holds the lowest level and so has a chunk
    let lowest = axisMinValue + 32
        space = PocketId (regionAt (axisMinValue `div` 16, axisMinValue `div` 16, axisMinValue `div` 32)) 0 0 0
    stepped (envsOf (plate lowest) []) (asking space askUp top) `shouldBe` Just (Corrupt (NoChunkBelow (pocketRegion space)))
  it "leaves the reserved name to an ordinary cave over a full block, which a dig makes known" $ do
    let corner = (axisMinValue, axisMinValue, axisMinValue)
        (x, y, z) = corner
        region = (x `div` 16, y `div` 16, z `div` 32)
        env = envsOf (shapeGen "a cave in the world's first cell" z (z + 32) (\_ _ → z + 3) (carved [(corner, air)])) [region]
        untouched = processAll env [region] fresh
    classAt env untouched corner `shouldBe` Right (Just (PocketNode (PocketId (regionAt region) 0 0 0)))
    voidAt env untouched corner `shouldBe` Right VoidUnknown
    voidAt env (foldl' (flip (removed env)) untouched [(x, y, z + 2), (x, y, z + 1)]) corner `shouldBe` Right VoidKnown
