-- | Discovery over a function source: knowledge from open sky and from the pockets of covered air a chunk's analysis
-- names, edits over supplied ground, and the operations that suspend naming a chunk the caller has not supplied.
--
-- Every expected answer is stated from the ground the example's function describes ("Test.Terrain.GeneratedFixtures"),
-- never read back from a recipe.
module Test.Terrain.DiscoveryFunction (spec) where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.Either (isRight)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Cell (Cell (..), Column (..), CornerFill (..), mkCornerCell, mkMaterialId)
import Hetoimasia.Terrain.Changes (CellReplacement (..))
import Hetoimasia.Terrain.Connectivity (mkComponentKey)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, axisValue)
import Hetoimasia.Terrain.Discovery
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..))
import Hetoimasia.Terrain.Pockets (PocketId (..))
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Shape (Corner (..), mkCornerMask)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec
import Test.Terrain.GeneratedFixtures

-- | The examples' chunks, by region.
type Region = (Integer, Integer, Integer)

limits ∷ DiscoveryLimits
limits = defaultDiscoveryLimits

-- | Generous limits, for an example that narrows one of them.
limitsSpec ∷ DiscoverySpec
limitsSpec =
  DiscoverySpec
    { specBatchUpdates = 64
    , specInspectedRecords = 100000
    , specDeltaRecords = 100000
    , specDeltaBytes = 1048576
    , specScratchBytes = 4194304
    , specPendingObligations = 65536
    , specRetainedBytes = 50331648
    , specBoundaryFaces = 1024
    }

full ∷ Allowance
full = allowanceOf limits

-- | The environment of a generator with the chunks of these regions supplied as ground. Its chunk function fails for every other
-- chunk, so an operation that generated ground it was not given would fail the example.
envsOf ∷ Gen → [Region] → Env
envsOf = envsWith limits

-- | 'envsOf' under other limits.
envsWith ∷ DiscoveryLimits → Gen → [Region] → Env
envsWith lim gen regions = withSource (gSpec (forbidding regions gen)) (\g → mkFunctionEnv lim g (foldr (withChunk . groundChunk g . pack g) noGround regions))

-- | 'envsOf' over 'mkFunctionEnvWithSkies' with no level given: every level comes from the chunks supplied.
skiesOf ∷ Gen → [Region] → Env
skiesOf gen regions = withSource (gSpec (forbidding regions gen)) (\g → mkFunctionEnvWithSkies limits g [] (foldr (withChunk . groundChunk g . pack g) noGround regions))

-- | A call of a source's functions: the sky level of a column, by its x and y, or the chunk function of a region.
type Call = Either (Integer, Integer) RegionCoord

-- | 'skiesOf' over a source that records each call of its two functions in the list. The chunks are packed, the list emptied and
-- the chunks analysed and evaluated whole, giving the calls of the analysis; then the list is emptied again and the environment
-- made, so what it holds after is what the environment called.
recordedSkiesOf ∷ IORef [Call] → Gen → [Region] → IO ([Call], Env)
recordedSkiesOf calls gen regions = withSource recorded $ \g → do
  packed ← mapM (evaluate . pack g) regions
  writeIORef calls []
  ground ← evaluate (force (map (groundChunk g) packed))
  analysis ← readIORef calls
  writeIORef calls []
  env ← evaluate (mkFunctionEnvWithSkies limits g [] (foldr withChunk noGround ground))
  pure (analysis, env)
  where
    base = gSpec (forbidding regions gen)
    recorded =
      base
        { genSkyLevel = \c@(Column x y) → called (Left (toInteger (axisValue x), toInteger (axisValue y))) (genSkyLevel base c)
        , genChunk = \r → called (Right r) (genChunk base r)
        }
    called ∷ Call → a → a
    called what x = unsafePerformIO (modifyIORef' calls (what :) >> pure x)
    {-# NOINLINE called #-}

-- | The columns whose sky level an analysis of a chunk asks: its own 256 and the 64 across its four sides, each once, but for
-- those outside the supported coordinates.
analysisColumns ∷ Region → [(Integer, Integer)]
analysisColumns (rx, ry, _) = filter supported (own <> sides)
  where
    (x0, y0) = (rx * 16, ry * 16)
    own = [(x0 + lx, y0 + ly) | lx ← [0 .. 15], ly ← [0 .. 15]]
    sides = concat [[(x0 + l, y0 - 1), (x0 + l, y0 + 16), (x0 - 1, y0 + l), (x0 + 16, y0 + l)] | l ← [0 .. 15]]
    supported (x, y) = all (\v → v >= negate (2 ^ (62 ∷ Int)) && v < 2 ^ (62 ∷ Int)) [x, y]

-- | The result and the reads of every batch until one leaves nothing to do or gives no candidate, the batch it gives last
-- included.
batches ∷ Env → Retained → [(Either Refusal Step, ReadSet)]
batches env r = case stepDiscoveryTraced env (hdr r) (prov r) full of
  step@(Right (Progress c _), _) → step : batches env (applied c r)
  other → [other]

-- | Rock below the sky level, which is 20 in the columns of chunk 0 and this level in every other column: it steps across each of
-- chunk 0's four sides.
stepped ∷ Integer → Gen
stepped beyond = shapeGen "a sky level that steps at chunk 0's sides" 0 64 sky (carved [])
  where
    sky x y = if x >= 0 && x < 16 && y >= 0 && y < 16 then 20 else beyond

regionAt ∷ Region → RegionCoord
regionAt (x, y, z) = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

c0, c1 ∷ Region
c0 = (0, 0, 0)
c1 = (1, 0, 0)

-- | Rock below level 14, open sky from it, and these cells of air carved into the rock:
--
-- * a sealed tunnel at level 12, y 5, x 3 to 17, which crosses the face between chunks 0 and 1;
-- * a buried pocket of one cell at (10, 10, 12);
-- * a pocket open to the sky at x 24, y 5, levels 12 and 13;
-- * a tunnel at level 12, y 8, x 3 to 8, with a shaft to the sky at (3, 8, 13);
-- * a sealed tunnel at level 12, y 12, x 3 to 8.
caves ∷ Gen
caves = shapeGen "caves" 0 64 (\_ _ → 14) (carved [(cell, air) | cell ← cells])
  where
    cells =
      [(x, 5, 12) | x ← [3 .. 17]]
        <> [(10, 10, 12)]
        <> [(24, 5, 12), (24, 5, 13)]
        <> [(x, 8, 12) | x ← [3 .. 8]]
        <> [(3, 8, 13)]
        <> [(x, 12, 12) | x ← [3 .. 8]]

fresh ∷ Retained
fresh = newRetained (ArenaId 1)

prov ∷ Retained → Provider
prov = retainedProvider

hdr ∷ Retained → Header
hdr = retainedHeader

applied ∷ Candidate → Retained → Retained
applied c r = must (applyCandidate c r)

remove ∷ Env → TileCoord → Retained → Retained
remove env t r = case stageRemoval env (hdr r) (prov r) full t of
  Right (Staged c) → applied c r
  other → error ("removal of " <> show t <> ": " <> show other)

narrow ∷ Env → TileCoord → Int → Retained → Retained
narrow env t m r = case stageNarrowing env (hdr r) (prov r) full t (must (mkCornerMask m)) of
  Right (NarrowStaged c) → applied c r
  other → error ("narrowing of " <> show t <> ": " <> show other)

place ∷ Env → TileCoord → Cell → Cell → Retained → Retained
place env t old new r = case stageReplacement env (hdr r) (prov r) full [CellReplacement t old new] of
  Right (PlaceStaged c) → applied c r
  other → error ("replacement at " <> show t <> ": " <> show other)

-- | Exact corner contents of mask 5: stone in the north-west and a named material, partial, in the south-east.
bank ∷ String → Cell
bank name = must (mkCornerCell [(NorthWest, must (mkMaterialId "stone"), FullCorner), (SouthEast, must (mkMaterialId name), PartialCorner 9)])

-- | Every batch until no obligation remains.
drain ∷ Env → Retained → Retained
drain env r = case stepDiscovery env (hdr r) (prov r) full of
  Right Idle → r
  Right (Progress c _) → drain env (applied c r)
  other → error ("batch: " <> show other)

knowledge ∷ Env → Retained → TileCoord → Either Unresolved CellKnowledge
knowledge env r t = observedValue (queryCell env (prov r) t)

voidAt ∷ Env → Retained → TileCoord → Either Unresolved VoidKnowledge
voidAt env r t = cellVoid <$> knowledge env r t

classAt ∷ Env → Retained → TileCoord → Either Unresolved (Maybe Node)
classAt env r t = observedValue (queryCellClass env (prov r) t)

knowledgeRevision ∷ Retained → Revision
knowledgeRevision = authKnowledge . hAuthority . hdr

-- | Whether any record names open sky, as a key, a parent or a run's origin.
namesSky ∷ Retained → Bool
namesSky r = any names (retainedRecords r)
  where
    names (key, record) = key == KeyLink SkyNode || record == RecChild SkyNode || (fmap (rvOrigin' . snd) (recordRun record) == Just (Just SkyNode))
    rvOrigin' (RunValue _ origin) = origin

missing ∷ Region → Lookup
missing = LookupChunk . regionAt

pocket ∷ Region → Integer → Integer → Integer → PocketId
pocket region level y x = PocketId (regionAt region) (fromInteger level) (fromInteger y) (fromInteger x)

spec ∷ Spec
spec = describe "discovery over a function source" $ do
  describe "the environment" $ do
    it "is made over a function that fails for every chunk, without calling it, and answers the sky from no chunk" $ do
      let env = envsOf (forbidding [] flat) []
      _ ← evaluate env
      envSharedBytes env `shouldBe` 0
      knowledge env fresh (tile 3 3 11) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
      knowledge env fresh (tile 3 3 10) `shouldBe` Left (MissingRecord (missing c0))
    it "is made over a function whose chunk and sky functions both fail if called" $ do
      let silent = (gSpec flat) {genChunk = \r _ _ → error ("the chunk function was called for " <> show r), genSkyLevel = \c → error ("the sky function was called for " <> show c)}
      env ← evaluate (withSource silent (\g → mkFunctionEnv limits g noGround))
      envSharedBytes env `shouldBe` 0

  describe "knowledge of untouched ground" $ do
    it "knows the air at and above the sky level with no chunk, and with the chunk the surface solid and not the cells under it" $ do
      let none = envsOf flat []
          held = envsOf flat [c0]
      knowledge none fresh (tile 3 3 11) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
      knowledge none fresh (tile 3 3 63) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
      knowledge none fresh (tile 3 3 200) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
      knowledge held fresh (tile 3 3 10) `shouldBe` Right (CellKnowledge SolidKnown NoVoidHere)
      knowledge held fresh (tile 3 3 9) `shouldBe` Right (CellKnowledge SolidUnknown NoVoidHere)
      knowledge held fresh (tile 3 3 0) `shouldBe` Right (CellKnowledge SolidUnknown NoVoidHere)
    it "knows a slope at the surface and the air under a loose sky level, with no record" $ do
      let env = envsOf shaped [c0]
      -- (1, 0): a ramp rising north; (2, 0): a corner that dips; level 11 is air under the sky level 12
      knowledge env fresh (tile 1 0 10) `shouldBe` Right (CellKnowledge SolidKnown VoidKnown)
      knowledge env fresh (tile 2 0 10) `shouldBe` Right (CellKnowledge SolidKnown VoidKnown)
      knowledge env fresh (tile 1 0 11) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
      knowledge env fresh (tile 0 0 10) `shouldBe` Right (CellKnowledge SolidKnown NoVoidHere)
      retainedRecords fresh `shouldBe` []
    it "does not know a sealed cave, a buried pocket or an untouched wall" $ do
      let env = envsOf caves [c0, c1]
      knowledge env fresh (tile 5 5 12) `shouldBe` Right (CellKnowledge NoSolid VoidUnknown)
      knowledge env fresh (tile 10 10 12) `shouldBe` Right (CellKnowledge NoSolid VoidUnknown)
      knowledge env fresh (tile 5 6 12) `shouldBe` Right (CellKnowledge SolidUnknown NoVoidHere)
      -- a pocket open to the sky is known with no record
      knowledge env fresh (tile 24 5 12) `shouldBe` Right (CellKnowledge NoSolid VoidKnown)
    it "answers a buried ramp under a chunk's top level from its own chunk: the face it opens entirely exposes no solid" $ do
      -- rock up to level 40, but for a ramp at the top level of chunk 0; the chunk above is not supplied
      let deep = shapeGen "a buried ramp" 0 64 (\_ _ → 40) (carved [((8, 8, 31), Just RampN)])
          env = envsOf deep [c0]
      knowledge env fresh (tile 8 8 31) `shouldBe` Right (CellKnowledge SolidUnknown VoidUnknown)
    it "knows a solid exposed to open sky on one face though the neighbour across another needs a chunk not supplied" $ do
      -- rock below level 12, but column x 9 is open sky from level 0; the column north of (8, 0) is in chunk (0, -1, 0)
      let gap = shapeGen "a gap in the rock" 0 64 (\x _ → if x == 9 then 0 else 12) (\_ _ _ → rock)
          env = envsOf gap [c0]
      knowledge env fresh (tile 8 0 10) `shouldBe` Right (CellKnowledge SolidKnown NoVoidHere)
      -- with no face exposed, the chunk the query waits for is named
      knowledge env fresh (tile 5 0 10) `shouldBe` Left (MissingRecord (missing (0, -1, 0)))

  describe "edits" $ do
    let env = envsOf caves [c0, c1]
    it "makes a sealed cave's pocket known when a dig from the sky reaches it, and not the pocket it continues into across a chunk face" $ do
      let dug = drain env (remove env (tile 5 5 13) fresh)
      voidAt env dug (tile 5 5 13) `shouldBe` Right VoidKnown
      voidAt env dug (tile 5 5 12) `shouldBe` Right VoidKnown
      voidAt env dug (tile 15 5 12) `shouldBe` Right VoidKnown
      voidAt env dug (tile 16 5 12) `shouldBe` Right VoidUnknown
      (knowledgeRevision dug > knowledgeRevision fresh) `shouldBe` True
      classAt env dug (tile 5 5 12) `shouldBe` classAt env dug (tile 15 5 12)
      (classAt env dug (tile 16 5 12) /= classAt env dug (tile 15 5 12)) `shouldBe` True
      classAt env dug (tile 16 5 12) `shouldBe` Right (Just (PocketNode (pocket c1 12 5 0)))
    it "keeps a buried removal unknown, makes a removal beside a hidden pocket one space with it, and a later dig knows both" $ do
      let buried = drain env (remove env (tile 2 14 3) fresh)
          beside = drain env (remove env (tile 11 10 12) buried)
      voidAt env buried (tile 2 14 3) `shouldBe` Right VoidUnknown
      voidAt env beside (tile 11 10 12) `shouldBe` Right VoidUnknown
      voidAt env beside (tile 10 10 12) `shouldBe` Right VoidUnknown
      classAt env beside (tile 11 10 12) `shouldBe` classAt env beside (tile 10 10 12)
      let dug = drain env (remove env (tile 11 10 13) beside)
      voidAt env dug (tile 11 10 12) `shouldBe` Right VoidKnown
      voidAt env dug (tile 10 10 12) `shouldBe` Right VoidKnown
      voidAt env dug (tile 2 14 3) `shouldBe` Right VoidUnknown
    it "knows a narrowing beside a known pocket once its batch drains" $ do
      -- the ramp rises east, so its void opens west, onto the pocket at x 24
      let narrowed = narrow env (tile 25 5 12) 6 fresh
      voidAt env narrowed (tile 25 5 12) `shouldBe` Right VoidUnknown
      voidAt env (drain env narrowed) (tile 25 5 12) `shouldBe` Right VoidKnown
    it "stages a block across a known tunnel, keeps both sides known, and begins no preparation or area for it" $ do
      let entry = CellReplacement (tile 5 8 12) Air stone15
          closure = beginClosure env (hdr fresh) (prov fresh) full [entry]
          blocked = drain env (place env (tile 5 8 12) Air stone15 fresh)
      voidAt env fresh (tile 6 8 12) `shouldBe` Right VoidKnown
      case closure of
        Right (ClosureDecided (PlaceStaged _)) → pure ()
        other → expectationFailure ("a preparation began: " <> show other)
      -- a closure takes two cells: a third is staged by a replacement alone, and refused here before its ground is asked for
      let three = entry : [CellReplacement (tile x 5 20) Air stone15 | x ← [3, 4]]
      case stageReplacement env (hdr fresh) (prov fresh) full three of
        Right (PlaceStaged _) → pure ()
        other → expectationFailure ("the replacement of three: " <> show other)
      forM_ [env, envsOf caves []] $ \over → do
        beginClosure over (hdr fresh) (prov fresh) full three `shouldBe` Right (ClosureDecided PlaceInvalid)
        beginClosure over (hdr fresh) (prov fresh) full (cycle three) `shouldBe` Right (ClosureDecided PlaceInvalid)
      voidAt env blocked (tile 4 8 12) `shouldBe` Right VoidKnown
      voidAt env blocked (tile 6 8 12) `shouldBe` Right VoidKnown
      [k | (k@(KeyArea _), _) ← retainedRecords blocked] `shouldBe` []
    it "knows both sides of a block across a hidden pocket once a dig reaches one of them" $ do
      let blocked = drain env (place env (tile 5 12 12) Air stone15 fresh)
          dug = drain env (remove env (tile 3 12 13) blocked)
      voidAt env blocked (tile 4 12 12) `shouldBe` Right VoidUnknown
      voidAt env blocked (tile 6 12 12) `shouldBe` Right VoidUnknown
      voidAt env dug (tile 4 12 12) `shouldBe` Right VoidKnown
      voidAt env dug (tile 6 12 12) `shouldBe` Right VoidKnown
    it "knows again the void of a block placed in the sky and removed, after its batch, and no record names the sky" $ do
      let blocked = drain env (place env (tile 30 3 20) Air stone15 fresh)
          removed = remove env (tile 30 3 20) blocked
          drained = drain env removed
      voidAt env blocked (tile 30 3 20) `shouldBe` Right NoVoidHere
      voidAt env drained (tile 30 3 20) `shouldBe` Right VoidKnown
      voidAt env drained (tile 30 3 21) `shouldBe` Right VoidKnown
      any namesSky [blocked, removed, drained] `shouldBe` False
    it "keeps a slope placed in the sky known at once, with no advance of the knowledge revision" $ do
      let sloped = place env (tile 28 3 20) Air (solid "stone" 6) fresh
      voidAt env sloped (tile 28 3 20) `shouldBe` Right VoidKnown
      classAt env sloped (tile 28 3 20) `shouldBe` Right (Just SkyNode)
      knowledgeRevision sloped `shouldBe` knowledgeRevision fresh
      let drained = drain env sloped
      voidAt env drained (tile 28 3 20) `shouldBe` Right VoidKnown
      knowledgeRevision drained `shouldBe` knowledgeRevision fresh
      namesSky drained `shouldBe` False
    it "keeps two voids left in the sky known at once within the replacement's write bound, over replayed mask runs in the sky" $ do
      -- mask runs over open-sky levels [19, 22) of two columns: a mask over air reads as the air
      let flatEnv = envsOf flat [c0]
          masks = [(KeyRun (col x 3) 19, RecMaskRun 22 (must (mkCornerMask 6))) | x ← [3, 4]]
          start = must (retainedFromRecords ((hdr fresh) {hBytes = sum [entryBytes k v | (k, v) ← masks]}) masks)
          entries = [CellReplacement (tile x 3 20) Air (solid "stone" 6) | x ← [3, 4]]
      observedValue (queryResolvedCell flatEnv (prov start) (tile 3 3 20)) `shouldBe` Right Air
      case stageReplacement flatEnv (hdr start) (prov start) full {allowWrites = worstPlaceWrites} entries of
        Right (PlaceStaged c) → do
          (reportWrites (candidateReport c) <= worstPlaceWrites) `shouldBe` True
          let placed = applied c start
          [voidAt flatEnv placed (tile x 3 20) | x ← [3, 4]] `shouldBe` [Right VoidKnown, Right VoidKnown]
          [observedValue (queryResolvedCell flatEnv (prov placed) (tile x 3 20)) | x ← [3, 4]] `shouldBe` replicate 2 (Right (solid "stone" 6))
          knowledgeRevision placed `shouldBe` knowledgeRevision start
          namesSky placed `shouldBe` False
        other → expectationFailure ("the two-cell replacement: " <> show other)
    it "keeps two touching ramps placed in the sky one space with the sky, before and after their batch" $ do
      -- both rise east; their voids meet over half the face between them
      let entries = [CellReplacement (tile 3 y 20) Air (solid "stone" 6) | y ← [3, 4]]
          staged = case stageReplacement env (hdr fresh) (prov fresh) full entries of
            Right (PlaceStaged c) → applied c fresh
            other → error ("the replacement: " <> show other)
          drained = drain env staged
      [classAt env staged (tile 3 y 20) | y ← [3, 4]] `shouldBe` replicate 2 (Right (Just SkyNode))
      [classAt env drained (tile 3 y 20) | y ← [3, 4]] `shouldBe` replicate 2 (Right (Just SkyNode))
      namesSky drained `shouldBe` False
    it "admits a replacement in the sky against the obligations it allocates" $ do
      let entries = [CellReplacement (tile 3 y 20) Air (solid "stone" 6) | y ← [3, 4, 5]]
          pendingLimit n = must (mkDiscoveryLimits (limitsSpec {specPendingObligations = n}))
          stage n = let e = envsWith (pendingLimit n) caves [c0, c1] in stageReplacement e (hdr fresh) (prov fresh) (allowanceOf (pendingLimit n)) entries
      stage 2 `shouldBe` Left (CapacityBlocked CapacityObligations 3 2)
      case stage 3 of
        Right (PlaceStaged c) → reportPendingAfter (candidateReport c) `shouldBe` 3
        other → expectationFailure ("the replacement under a limit of three: " <> show other)
    it "marks a covered pocket known through a ramp placed in the sky, which stays open sky and joins nothing" $ do
      -- open sky from level 15 but in column x 9, which is rock to level 30 with air carved at (9, 8, 20)
      let beside = shapeGen "a covered cell beside the sky" 0 64 (\x _ → if x == 9 then 30 else 15) (carved [((9, 8, 20), air)])
          e = envsOf beside [c0]
          ramp = tile 8 8 20
          cave = tile 9 8 20
          -- the ramp rises west, so its void opens east onto the covered cell
          placed = place e ramp Air (solid "stone" 9) fresh
          drained = drain e placed
      classAt e fresh cave `shouldBe` Right (Just (PocketNode (pocket c0 20 8 9)))
      voidAt e drained cave `shouldBe` Right VoidKnown
      -- the pocket touched the sky already, so only the classes can show a wrong join: the ramp is the class of untouched sky,
      -- the pocket a class of its own
      let sky = classAt e drained (tile 8 8 40)
      sky `shouldBe` Right (Just SkyNode)
      classAt e drained ramp `shouldBe` sky
      classAt e drained cave `shouldBe` Right (Just (PocketNode (pocket c0 20 8 9)))
      (classAt e drained cave /= sky) `shouldBe` True
      namesSky drained `shouldBe` False
    it "makes an edited void known through a sky ramp narrowed to open onto it, keeping the two classes apart through replay" $ do
      -- open sky from level 15 west of x 9, and rock to level 30 from it east
      let besideRock = shapeGen "a rock wall beside the sky" 0 64 (\x _ → if x >= 9 then 30 else 15) (\_ _ _ → rock)
          e = envsOf besideRock [c0]
          ramp = tile 8 8 20
          dug = tile 9 8 20
          sky = classAt e fresh (tile 8 8 40)
          -- the ramp rises east, so its east face is a wall against the cell dug beside it
          sealed = drain e (remove e dug (drain e (place e ramp Air (solid "stone" 6) fresh)))
      voidAt e sealed dug `shouldBe` Right VoidUnknown
      -- narrowed to its north-east corner, the ramp opens its east face onto the dug cell
      let opened = drain e (narrow e ramp 2 sealed)
          answers r = (voidAt e r dug, classAt e r dug, classAt e r ramp)
      voidAt e opened dug `shouldBe` Right VoidKnown
      classAt e opened ramp `shouldBe` sky
      (classAt e opened dug /= sky) `shouldBe` True
      namesSky opened `shouldBe` False
      case retainedFromRecords (hdr opened) (retainedRecords opened) of
        Left why → expectationFailure ("replay refused: " <> show why)
        Right back → answers back `shouldBe` answers opened
    it "narrows and clears a ramp placed in the sky with no record naming the sky, and replays the records" $ do
      let t = tile 8 8 20
          placed = place env t Air (solid "stone" 9) fresh
          narrowed = narrow env t 1 placed
          cleared = remove env t narrowed
      forM_ [narrowed, cleared] $ \r → do
        namesSky r `shouldBe` False
        classAt env r t `shouldBe` Right (Just SkyNode)
        retainedFromRecords (hdr r) (retainedRecords r) `shouldBe` Right r
      observedValue (queryResolvedCell env (prov narrowed) t) `shouldBe` Right (solid "stone" 1)
      observedValue (queryResolvedCell env (prov cleared) t) `shouldBe` Right Air
    it "replaces a block below the lowest stated level without asking for the sky or a chunk" $ do
      let guarded = shapeGen "guarded" 0 64 (\_ _ → error "the sky level was asked for") (\_ _ _ → error "the ground was asked for")
          e = envsOf guarded []
          t = tile 3 3 (-2)
      -- the source cell below the lowest level is a full block of the generator's ground
      block ← either (fail . show) pure (observedValue (queryResolvedCell e (prov fresh) t))
      (block /= Air) `shouldBe` True
      case stageReplacement e (hdr fresh) (prov fresh) full [CellReplacement t block (solid "stone" 6)] of
        Right (PlaceStaged c) → evaluate (length (retainedRecords (applied c fresh))) >>= (`shouldSatisfy` (> 0))
        other → expectationFailure ("the replacement below the lowest level: " <> show other)
    it "answers PlaceInvalid for a final material the source does not declare, before any chunk is asked for" $ do
      let none = envsOf (forbidding [] caves) []
      forM_ [solid "granite" 15, bank "granite"] $ \final →
        stageReplacement none (hdr fresh) (prov fresh) full [CellReplacement (tile 20 3 10) stone15 final] `shouldBe` Right PlaceInvalid
    it "opens a covered pocket through exact corner contents as through a corner solid of their corners, and knows a narrowed one" $ do
      -- the cell over the buried pocket, and a cell over that open to the sky: both keep one corner high
      let edited final = drain env (place env (tile 10 10 13) stone15 final fresh)
          shaped' = solid "stone" 5
          answers r = map (knowledge env r) [tile 10 10 13, tile 10 10 12]
      answers (edited (bank "dirt")) `shouldBe` answers (edited shaped')
      voidAt env (edited (bank "dirt")) (tile 10 10 13) `shouldBe` Right VoidKnown
      let narrowed = narrow env (tile 10 10 13) 4 (edited (bank "dirt"))
      observedValue (queryResolvedCell env (prov narrowed) (tile 10 10 13)) `shouldBe` Right (must (mkCornerCell [(SouthEast, must (mkMaterialId "dirt"), PartialCorner 9)]))

  describe "ground the caller has not supplied" $ do
    let without = envsOf caves [c0]
        all' = envsOf caves [c0, c1, (0, 1, 0)]
        only = envsOf caves [c1]
        both = envsOf caves [c0, c1]
        t = tile 20 3 10
        replace = [CellReplacement t stone15 (solid "stone" 6)]
    it "suspends a removal, a narrowing, a replacement and a query naming exactly the chunk, and gives the supplied result once it is" $ do
      stageRemoval without (hdr fresh) (prov fresh) full t `shouldBe` Right (EditSuspended (missing c1))
      stageNarrowing without (hdr fresh) (prov fresh) full t (must (mkCornerMask 6)) `shouldBe` Right (NarrowSuspended (missing c1))
      stageReplacement without (hdr fresh) (prov fresh) full replace `shouldBe` Right (PlaceSuspended (missing c1))
      knowledge without fresh t `shouldBe` Left (MissingRecord (missing c1))
      stageRemoval only (hdr fresh) (prov fresh) full t `shouldBe` stageRemoval both (hdr fresh) (prov fresh) full t
      stageNarrowing only (hdr fresh) (prov fresh) full t (must (mkCornerMask 6)) `shouldBe` stageNarrowing both (hdr fresh) (prov fresh) full t (must (mkCornerMask 6))
      stageReplacement only (hdr fresh) (prov fresh) full replace `shouldBe` stageReplacement both (hdr fresh) (prov fresh) full replace
      knowledge only fresh t `shouldBe` knowledge both fresh t
      -- one entry of three over the missing chunk suspends the three of them
      let three = [CellReplacement (tile 5 3 10) stone15 Air, CellReplacement (tile 6 3 10) stone15 (solid "stone" 6)] <> replace
      stageReplacement without (hdr fresh) (prov fresh) full three `shouldBe` Right (PlaceSuspended (missing c1))
      case stageReplacement both (hdr fresh) (prov fresh) full three of
        Right (PlaceStaged c) → length (candidateEdited c) `shouldBe` 3
        other → expectationFailure ("the replacement of three over its ground: " <> show other)
    it "stalls a batch naming the chunk, with no candidate, and gives the supplied result once it is" $ do
      let queued = remove both t fresh
      stepDiscovery without (hdr queued) (prov queued) full `shouldBe` Right (Stalled (missing c1))
      case stepDiscovery only (hdr queued) (prov queued) full of
        supplied@(Right (Progress _ _)) → supplied `shouldBe` stepDiscovery both (hdr queued) (prov queued) full
        other → expectationFailure ("the retried batch made no progress: " <> show other)
    it "traces the chunk a stalled batch read, names the missing one and returns no candidate" $ do
      -- the older obligation, in chunk 0, is inspected first; the next needs chunk 1
      let queued = remove both t (remove both (tile 5 3 10) fresh)
          (stalled, trace) = stepDiscoveryTraced without (hdr queued) (prov queued) full
      stalled `shouldBe` Right (Stalled (missing c1))
      readChunks trace `shouldBe` [regionAt c0]
      -- retried from the same header with the missing chunk supplied, past the inspections that had finished
      case (stepDiscovery (envsOf caves [c1, c0]) (hdr queued) (prov queued) full, stepDiscovery all' (hdr queued) (prov queued) full) of
        (Right (Progress retried halt), Right (Progress supplied halt')) → (retried, halt) `shouldBe` (supplied, halt')
        other → expectationFailure ("the retried batch: " <> show other)
    it "traces the chunk an inspection read when the batch is refused for capacity" $ do
      let queued = remove both (tile 2 14 3) fresh
      case stepDiscoveryTraced (envsOf caves [c0]) (hdr queued) (prov queued) full {allowWrites = 0} of
        (Left (CapacityBlocked _ _ _), trace) → readChunks trace `shouldBe` [regionAt c0]
        other → expectationFailure ("the batch was not refused for capacity: " <> show other)
    it "traces the chunk a batch read when a later obligation's record is malformed, and no provider answer" $ do
      let queued = remove both (tile 2 14 5) (remove both (tile 2 14 3) fresh)
          second = hHead (hdr queued) + 1
          p = prov queued
          broken = p {fetchRecord = \k → if k == KeyTodo second then Found (RecRoot (Root 1 False)) else fetchRecord p k}
      case stepDiscoveryTraced (envsOf caves [c0]) (hdr queued) broken full of
        (Left (Corrupt _), trace) → (readChunks trace, readRecords trace) `shouldBe` ([regionAt c0], [])
        other → expectationFailure ("the batch was not refused as corrupt: " <> show other)
    it "inspects no neighbour across a face an edited cell does not open, so a block at a chunk face drains on its own chunk" $ do
      let blocked = place both (tile 15 5 12) Air stone15 fresh
      pendingObligations (hdr (drain (envsOf caves [c0]) blocked)) `shouldBe` 0
    it "charges the same provider reads to a batch whether its inspections read one chunk or two" $ do
      -- the same removal of untouched rock, one column inside chunk 0's face and on it: the records read are alike, the ground is not
      let batch at = case stepDiscoveryTraced both (hdr (remove both at fresh)) (prov (remove both at fresh)) full of
            (Right (Progress c _), trace) → (reportAttemptedReads (candidateReport c), readChunks trace)
            other → error ("the supplied batch: " <> show other)
          (inside, insideChunks) = batch (tile 14 3 10)
          (onFace, onFaceChunks) = batch (tile 15 3 10)
      (insideChunks, onFaceChunks) `shouldBe` ([regionAt c0], [regionAt c0, regionAt c1])
      onFace `shouldBe` inside
    it "needs no chunk for a cell an air run or an exact run fixes" $ do
      let none = envsOf caves []
          -- another material, so the run holds the exact cell rather than a mask over the ground's
          edited = place both (tile 21 3 10) stone15 (solid "dirt" 15) (remove both t fresh)
      observedValue (queryResolvedCell none (prov edited) t) `shouldBe` Right Air
      observedValue (queryResolvedCell none (prov edited) (tile 21 3 10)) `shouldBe` Right (solid "dirt" 15)
    it "answers whether a cell was removed from its floor run alone, with no ground" $ do
      let none = envsOf caves []
          removed = remove both t fresh
      observedValue (queryRemoved none (prov removed) t) `shouldBe` Right True
      observedValue (queryRemoved none (prov removed) (tile 21 3 10)) `shouldBe` Right False
      observedValue (queryRemoved none (prov fresh) (tile 5 5 11)) `shouldBe` Right False

  describe "sky levels from supplied ground" $ do
    let t = tile 20 3 10
        -- the last chunk of the supported x: the columns across its east side are outside the supported coordinates
        edge = (2 ^ (58 ∷ Int) - 1, 0, 0)
        supplied = [c0, c1, edge]
    it "gives what mkFunctionEnv gives for edits, their batches, a chunk's staging and a query, and calls neither function" $ do
      calls ← newIORef []
      (analysis, skies) ← recordedSkiesOf calls caves supplied
      let plain = envsOf caves supplied
          removed = remove plain t fresh
          sloped = [CellReplacement t stone15 (solid "stone" 6)]
      sort analysis `shouldBe` sort (map Left (concatMap analysisColumns supplied))
      stageRemovalTraced skies (hdr fresh) (prov fresh) full t `shouldBe` stageRemovalTraced plain (hdr fresh) (prov fresh) full t
      stageNarrowingTraced skies (hdr fresh) (prov fresh) full t (must (mkCornerMask 6)) `shouldBe` stageNarrowingTraced plain (hdr fresh) (prov fresh) full t (must (mkCornerMask 6))
      stageReplacementTraced skies (hdr fresh) (prov fresh) full sloped `shouldBe` stageReplacementTraced plain (hdr fresh) (prov fresh) full sloped
      batches skies removed `shouldBe` batches plain removed
      fst (last (batches skies removed)) `shouldBe` Right Idle
      stageChunkTraced skies (hdr fresh) (prov fresh) full (regionAt c0) `shouldBe` stageChunkTraced plain (hdr fresh) (prov fresh) full (regionAt c0)
      knowledge skies removed t `shouldBe` knowledge plain removed t
      -- open sky above chunk 1, in a chunk not supplied, from the levels chunk 1 keeps
      knowledge skies removed (tile 20 3 40) `shouldBe` knowledge plain removed (tile 20 3 40)
      readIORef calls `shouldReturn` []
    it "suspends naming a slope's chunk where it reads the level of open sky it lacks, and answers open sky once the chunk is supplied" $ do
      let at = tile 28 3 20
          sloped = place (envsOf caves [c1]) at Air (solid "stone" 6) fresh
      classAt (skiesOf caves []) sloped at `shouldBe` Left (MissingRecord (missing c1))
      classAt (skiesOf caves [c1]) sloped at `shouldBe` Right (Just SkyNode)
      classAt (envsOf caves [c1]) sloped at `shouldBe` Right (Just SkyNode)
      -- a cell its run settles asks no level: a block of another material has no void, and a slope of another material left
      -- where a removal's air was keeps that air's node
      let blocked = place (envsOf caves [c1]) (tile 21 3 10) stone15 (solid "dirt" 15) fresh
          kept = place (envsOf caves [c1]) t Air (solid "dirt" 6) (remove (envsOf caves [c1]) t fresh)
      classAt (skiesOf caves []) blocked (tile 21 3 10) `shouldBe` Right Nothing
      classAt (skiesOf caves []) kept t `shouldBe` classAt (envsOf caves []) kept t
      classAt (skiesOf caves []) kept t `shouldSatisfy` isRight
    it "answers the open sky across each of a chunk's faces from the level its chunk keeps, and never names the chunk across" $ do
      let ground = stepped 12
      -- the top solid of a column at the east, west, south and north faces
      forM_ [tile 15 3 19, tile 0 3 19, tile 3 15 19, tile 3 0 19] $ \at → do
        let removal env = stageRemovalTraced env (hdr fresh) (prov fresh) full at
            removed = remove (envsOf ground [c0]) at fresh
        removal (skiesOf ground [c0]) `shouldBe` removal (envsOf ground [c0])
        batches (skiesOf ground [c0]) removed `shouldBe` batches (envsOf ground [c0]) removed
        fst (last (batches (skiesOf ground [c0]) removed)) `shouldBe` Right Idle
    it "answers a level across a chunk's face outside the stated levels, too large for a word, as mkFunctionEnv does" $ do
      let ground = stepped (2 ^ (70 ∷ Int))
          at = tile 15 3 19
          removal env = stageRemovalTraced env (hdr fresh) (prov fresh) full at
          removed = remove (envsOf ground [c0]) at fresh
          first env = stepDiscoveryTraced env (hdr removed) (prov removed) full
      removal (skiesOf ground [c0]) `shouldBe` removal (envsOf ground [c0])
      first (skiesOf ground [c0]) `shouldBe` first (envsOf ground [c0])

  describe "classes and whole components" $ do
    let env = envsOf caves [c0, c1]
    it "answers two sky cells as one space, distinct from a block's none, with no record of the sky" $ do
      classAt env fresh (tile 0 0 14) `shouldBe` Right (Just SkyNode)
      classAt env fresh (tile 30 15 40) `shouldBe` Right (Just SkyNode)
      classAt env fresh (tile 5 6 12) `shouldBe` Right Nothing
      classAt env fresh (tile 5 5 12) `shouldBe` Right (Just (PocketNode (pocket c0 12 5 3)))
      retainedRecords fresh `shouldBe` []
    it "answers UnknownComponent from every whole-component reader" $ do
      let key = fromMaybe (error "key") (mkComponentKey (tile 5 5 12) [])
          unknown = Left (Inconsistent (UnknownComponent key))
      observedValue (queryComponentKnown env (prov fresh) key) `shouldBe` unknown
      observedValue (queryComponentParts env (prov fresh) key) `shouldBe` unknown
      observedValue (queryKnownBoundary env (prov fresh) key boundaryStart) `shouldBe` unknown
    it "plans a region cell by cell, and a region outside the supported coordinates with no tile" $ do
      let region = RegionCoord 1 0 0
          outside = RegionCoord (2 ^ (58 ∷ Int)) 0 0
      Just (planRegionKnowledgeOf env region Map.empty) `shouldBe` planRegionKnowledgeCells region
      planRegionKnowledgeCells outside `shouldBe` Nothing
      planRegion (planRegionKnowledgeOf env outside Map.empty) `shouldBe` outside
      planTiles (planRegionKnowledgeOf env outside Map.empty) `shouldBe` []
      -- by runs the same region needs its own chunk and the four beside it: the first one lacking is named, and with them supplied
      -- the plan answers every cell as a query does
      planRegionColumns env region Map.empty (regionColumns region) `shouldBe` Left (RegionCoord 1 (-1) 0)
      let supplied = envsOf caves [c0, c1, (2, 0, 0), (1, -1, 0), (1, 1, 0)]
          known = knowledge supplied fresh
          cells = [tile x y z | x ← [16 .. 31], y ← [0 .. 15], z ← [0 .. 31]]
          answered = do
            planned ← either (Left . show) Right (planRegionColumns supplied region Map.empty (regionColumns region))
            plan ← maybe (Left "no plan") Right (planOfColumns region planned)
            answers ← either (Left . show) Right (mapM known (planTiles plan))
            maybe (Left "the answers do not match the plan") Right (assembleRegionKnowledge plan answers)
      case answered of
        Left why → expectationFailure why
        Right rk → [at | at ← cells, fmap Just (known at) /= Right (regionKnowledgeAt rk at)] `shouldBe` []
    it "plans no tile, through both planners, for a region whose levels overflow" $ do
      let high = RegionCoord 0 0 (2 ^ (59 ∷ Int))
      planTiles (planRegionKnowledgeOf env high Map.empty) `shouldBe` []
      planTiles (planRegionKnowledge env high Map.empty) `shouldBe` []
      planPieces (planRegionKnowledge env high Map.empty) `shouldBe` 0
      assembleRegionKnowledge (planRegionKnowledgeOf env high Map.empty) [] `shouldBe` Nothing
      assembleRegionKnowledge (planRegionKnowledge env high Map.empty) [] `shouldBe` Nothing

  describe "records and replay" $ do
    let env = envsOf caves [c0, c1]
    it "replays the records of edits over pockets and the sky, with work still pending, to the same state, work and knowledge" $ do
      -- the narrowing and the replacements leave their obligations pending when the records are taken
      let r =
            narrow env (tile 25 5 12) 6
              . place env (tile 6 5 12) Air (solid "stone" 6)
              . place env (tile 12 3 20) Air (bank "dirt")
              . remove env (tile 11 10 12)
              . drain env
              . remove env (tile 5 5 13)
              $ fresh
          cells = [tile x y z | (x, y, z) ← [(5, 5, 12), (6, 5, 12), (16, 5, 12), (10, 10, 12), (11, 10, 12), (5, 5, 13), (25, 5, 12)]]
      (pendingObligations (hdr r) > 0) `shouldBe` True
      [any (\(k, _) → k == KeyLink n) (retainedRecords r) | n ← [PocketNode (pocket c0 12 5 3)]] `shouldBe` [True]
      -- the narrowed cell keeps the fixture's material with the ramp's corners
      observedValue (queryResolvedCell env (prov r) (tile 25 5 12)) `shouldBe` Right (solid "stone" 6)
      case retainedFromRecords (hdr r) (retainedRecords r) of
        Left why → expectationFailure ("replay refused: " <> show why)
        Right back → do
          back `shouldBe` r
          observedValue (queryResolvedCell env (prov back) (tile 25 5 12)) `shouldBe` Right (solid "stone" 6)
          observedValue (queryResolvedCell env (prov back) (tile 12 3 20)) `shouldBe` Right (bank "dirt")
          stepDiscovery env (hdr back) (prov back) full `shouldBe` stepDiscovery env (hdr r) (prov r) full
          map (knowledge env (drain env back)) cells `shouldBe` map (knowledge env (drain env r)) cells
    it "refuses a pocket whose first cell is outside its chunk or whose region is unsupported, in a link key, a parent and a run's origin" $ do
      let column = col 3 3
          good = pocket c0 12 5 3
          bads = [pocket c0 32 0 0, pocket c0 0 16 0, pocket c0 0 0 16, PocketId (RegionCoord (2 ^ (58 ∷ Int)) 0 0) 0 0 0]
          asRoot p = [(KeyLink (PocketNode p), RecRoot (Root 1 True))]
          asParent p = [(KeyLink (RunNode column 5), RecChild (PocketNode p)), (KeyLink (PocketNode p), RecRoot (Root 2 True))]
          asOrigin p = [(KeyRun column 5, runRecord 6 (RunValue (BodyExact (solid "stone" 6)) (Just (PocketNode p))))]
          replay entries = retainedFromRecords ((hdr fresh) {hReplaced = True, hBytes = sum [entryBytes k v | (k, v) ← entries]}) entries
          accepted = either (const False) (const True)
      mapM_ (\shape → accepted (replay (shape good)) `shouldBe` True) [asRoot, asParent, asOrigin]
      sequence_ [(bad, accepted (replay (shape bad))) `shouldBe` (bad, False) | bad ← bads, shape ← [asRoot, asParent, asOrigin]]
