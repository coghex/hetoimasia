-- | The mark of a region an explicit edit has changed a cell of, which the store keeps in its links tree beside the records: every
-- history here is checked, after every commit, against an oracle that collects the regions of the cells each explicit edit changes and
-- reads the marks from the parsed pages ('marksH'), and a reader pinned at an earlier version keeps answering as that version did.
-- Maintenance (a fold, a spill, a reclamation) is checked by the harness to leave the marks as they were.
module Test.TerrainRuntime.Store.Regions (spec) where

import Control.Monad (foldM, forM_)
import Data.Maybe (listToMaybe)
import qualified Data.Set as Set
import Data.Set (Set)
import Hetoimasia.Terrain.Cell (Cell (..), mkMaterialId)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), TileCoord, tileCoord)
import Hetoimasia.Terrain.Discovery hiding (Ordinary, Pending)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Private (..), Roots (rPrivate), cfgUsablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree (windowInsert)
import Hetoimasia.Terrain.Shape (mkCornerMask)
import Test.Hspec hiding (after)
import Test.TerrainRuntime.Store.Building (begin, brisk, cleaned, comparable, entriesOf, leftOver, step, worked)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (diskRead, diskWrite)
import Test.TerrainRuntime.Store.Scenes

must ∷ Either String a → IO a
must = either (\e → expectationFailure e >> fail e) pure

tile ∷ Integer → Integer → Integer → TileCoord
tile x y z = either (error . show) id (tileCoord x y z)

stone, slab ∷ Cell
stone = CornerSolid (either (error . show) id (mkMaterialId "stone")) (either (error . show) id (mkCornerMask 15))
slab = CornerSolid (either (error . show) id (mkMaterialId "slab")) (either (error . show) id (mkCornerMask 15))

type Region = (Integer, Integer, Integer)

-- | The region of a tile: 16 by 16 columns and 32 levels, by floor division.
regionOf ∷ (Integer, Integer, Integer) → Region
regionOf (x, y, z) = (x `div` 16, y `div` 16, z `div` 32)

coord ∷ Region → RegionCoord
coord (x, y, z) = RegionCoord (fromInteger x) (fromInteger y) (fromInteger z)

-- | Every region a history here touches, and its neighbours.
probes ∷ [Region]
probes = [(x, y, z) | x ← [-1, 0, 1], y ← [0, 1], z ← [-1, 0, 1, 2, 3]]

-- | Whether each probe is marked at the committed version, through a fresh reader and the production point lookup.
committedAnswers ∷ H → Either String [Bool]
committedAnswers h = do
  (tok, s1) ← either (Left . show) Right (acquireReader (hStore h))
  mapM (markedAt h {hStore = s1} tok . coord) probes

-- | The committed marks, read from the parsed pages and through the point lookup, against the oracle's set.
agrees ∷ String → Set Region → H → Either String ()
agrees what expected h = do
  held ← marksH h
  answers ← committedAnswers h
  let wanted = [Set.member r expected | r ← probes]
  if held /= expected
    then Left (what <> ": the pages mark " <> show (Set.toList held) <> ", the edits changed " <> show (Set.toList expected))
    else if answers /= wanted then Left (what <> ": the point lookup answers " <> show (zip probes answers)) else Right ()

-- | A store of the rooms scene: two rooms at level 2 behind a doorway at (5, 3, 2), in rock to the top of the world.
roomsRun ∷ Run
roomsRun = newRun smallSpec (rooms [3]) 64

placedOrFail ∷ Run → [(TileCoord, Cell)] → Either String Run
placedOrFail run cells =
  placeCells run (entriesOf run cells) >>= \case
    Placed run' → Right run'
    other → Left ("not placed: " <> show other)

-- | One step of a history: an explicit edit, or discovery, given the marks the oracle expects before it; and the tiles whose cells it
-- changes.
data EditStep = EditStep String (Set Region → Run → Either String Run) [(Integer, Integer, Integer)]

-- | Discovery to its end, one batch at a time, the marks checked against the oracle after every batch's commit.
drainChecked ∷ Set Region → Run → Either String Run
drainChecked expected = go (0 ∷ Int)
  where
    go n run
      | n > 2000 = Left "discovery did not drain"
      | otherwise = do
          (run', progressed) ← batchStep run
          agrees ("discovery batch " <> show n) expected (runH run')
          if progressed then go (n + 1) run' else Right run'

-- | A live build stepped to its end, the marks checked after every step's commit: the marks before it until its switch, and those and
-- the regions its request changes from the switch on.
finishChecked ∷ Env → Set Region → Set Region → H → Either String H
finishChecked env earlier sealed = go (0 ∷ Int)
  where
    go n h
      | n > 4000 = Left "the build did not finish"
      | otherwise =
          step brisk env h >>= \case
            Nothing → Right h
            Just h' → do
              let switched = case rPrivate (storeRoots (hStore h')) of
                    Switched _ → True
                    _ → False
              agrees ("build step " <> show n) (if switched then earlier <> sealed else earlier) h'
              go (n + 1) h'

history ∷ [EditStep]
history =
  [ -- an edit at level 32 alone: the region above the boundary, not the one below
    EditStep "removal at level 32" (const (`removeCell` tile 2 2 32)) [(2, 2, 32)]
  , -- the cell below joins the run of air across the boundary: the region of the cell it changes, and nothing beside it
    EditStep "removal at level 31, joining the run above" (const (`removeCell` tile 2 2 31)) [(2, 2, 31)]
  , EditStep "narrowing" (\_ r → narrowCell r (tile 17 2 5) (either (error . show) id (mkCornerMask 12))) [(17, 2, 5)]
  , EditStep "replacement" (\_ r → placedOrFail r [(tile 20 20 40, slab)]) [(20, 20, 40)]
  , -- the narrowed cell is restored to the stone the source holds: its region stays marked
    EditStep "restoration" (\_ r → placedOrFail r [(tile 17 2 5, stone)]) [(17, 2, 5)]
  , -- a pair across x = 15 and 16 whose second entry asks for the stone it holds: only the first cell changes
    EditStep "pair with one unchanged entry" (\_ r → placedOrFail r [(tile 15 6 70, slab), (tile 16 6 70, stone)]) [(15, 6, 70)]
  , -- the discovery the edits owe: no explicit edit, no mark
    EditStep "discovery" drainChecked []
  ]

-- | What a lookup through the provider answers, the window filling one page at a time from the disk.
fetched ∷ H → (Provider → Fetch a) → Either String (Maybe a)
fetched h ask = go (storeWindow (hStore h)) (0 ∷ Int)
  where
    go w n
      | n > 500 = Left "a lookup did not settle"
      | otherwise = do
          prov ← either (Left . show) Right (providerAt (hStore h) w)
          case ask prov of
            Found a → Right (Just a)
            Absent → Right Nothing
            Unavailable missing → case missingAt (hStore h) w missing of
              Right (Right (Just p)) | Just bytes ← diskRead (hDisk h) p → either (Left . show) (\w' → go w' (n + 1)) (windowInsert (cfgUsablePages (hCfg h)) p bytes w)
              other → Left ("no page was named: " <> show other)

spec ∷ Spec
spec = describe "the mark of a region an explicit edit changed a cell of" $ do
  it "is written by each explicit edit for the regions of the cells it changes, in step with the oracle, and a reader at each version answers as it did" $ do
    must (agrees "unedited" Set.empty (runH roomsRun))
    let go (run, expected, pins) (i, EditStep what edit tiles) = do
          let expected' = expected <> Set.fromList (map regionOf tiles)
          run' ← edit expected' run
          agrees what expected' (runH run')
          -- a reader is pinned at every other version, and kept to the end
          if even (i ∷ Int)
            then do
              (tok, s1) ← either (Left . show) Right (acquireReader (hStore (runH run')))
              Right (run' {runH = (runH run') {hStore = s1}}, expected', (what, tok, expected') : pins)
            else Right (run', expected', pins)
    (done, expected, pins) ← must (foldM go (roomsRun, Set.empty, []) (zip [0 ..] history))
    expected `shouldBe` Set.fromList [(0, 0, 1), (0, 0, 0), (1, 0, 0), (1, 1, 1), (0, 0, 2)]
    -- every pinned version answers as it did after every later commit, and after the cleanup that runs while they are held
    after ← must (cleaned (runH done))
    must (agrees "after the cleanup" expected after)
    forM_ pins $ \(what, tok, wanted) →
      (what, mapM (markedAt after tok . coord) probes) `shouldBe` (what, Right [Set.member r wanted | r ← probes])
    -- released, the versions they held are given back, and nothing changes the marks
    let released = foldr (\(_, tok, _) s → snd (releaseReader tok s)) (hStore after) pins
    final ← must (cleaned after {hStore = released})
    must (agrees "after the release" expected final)

  it "is written by no transaction that aborts, and a reader pinned before an edit reads none" $ do
    let h = runH roomsRun
    (tok, pinned) ← must (either (Left . show) Right (acquireReader (hStore h)))
    (planned, _, _) ← must (fillWith h (\w → planRemoval (runEnv roomsRun) (hStore h) w (tile 2 2 40)))
    plan ← case planned of
      Planned p → pure p
      other → expectationFailure ("not planned: " <> take 200 (show other)) >> fail "not planned"
    -- admitted, its pages written, then aborted: the committed version is the one there was
    (tid, admitted) ← must (either (Left . show) Right (admit plan pinned))
    aborted ← must (either (Left . show) Right (abortTransaction tid admitted))
    let written = foldl (\d (p, bytes) → diskWrite p bytes d) (hDisk h) (plPages plan)
        h' = h {hStore = aborted, hDisk = written}
    must (agrees "aborted" Set.empty h')
    -- the same edit committed marks its region; the reader pinned before it reads no mark
    edited ← must (commitPlan h' plan >>= foldHeld)
    must (agrees "committed" (Set.singleton (0, 0, 1)) edited)
    must (markedAt edited tok (RegionCoord 0 0 1)) `shouldReturn` False

  it "is published by a sealing replacement with its switch: none while it is prepared, none for an unchanged entry, none for a reader pinned before" $ do
    -- an earlier edit far off marks its region first, which the switch keeps
    run ← must (removeCell roomsRun (tile 40 40 70))
    let door = tile 5 3 2
        earlier = Set.singleton (2, 2, 2)
    must (agrees "edited" earlier (runH run))
    (tok, pinned) ← must (either (Left . show) Right (acquireReader (hStore (runH run))))
    -- the doorway is sealed, and a cell of rock far off is asked to hold the stone it holds
    begun ← must (begin run {runH = (runH run) {hStore = pinned}} (entriesOf run [(door, stone), (tile 20 20 40, stone)]))
    -- while the build is prepared the committed version keeps the earlier mark alone, and the candidate adds the doorway's region
    must (agrees "prepared" earlier begun)
    candidateMarksH begun `shouldBe` Just (Right (earlier <> Set.singleton (0, 0, 0)))
    -- every private step keeps the committed marks, and the switch adds the doorway's region and no other
    done ← must (finishChecked (runEnv run) earlier (Set.singleton (0, 0, 0)) begun)
    case rPrivate (storeRoots (hStore done)) of
      Switched _ → pure ()
      other → expectationFailure ("the build did not switch: " <> show other)
    must (agrees "switched" (earlier <> Set.singleton (0, 0, 0)) done)
    must (mapM (markedAt done tok) [RegionCoord 0 0 0, RegionCoord 2 2 2]) `shouldReturn` [False, True]
    let released = snd (releaseReader tok (hStore done))
    after ← must (cleaned done {hStore = released})
    must (agrees "cleaned" (earlier <> Set.singleton (0, 0, 0)) after)

  it "is published by no build that is abandoned or overtaken" $ do
    let run = roomsRun
        entries = entriesOf run [(tile 5 3 2, stone)]
    -- abandoned: its candidate's mark goes with its pages
    begun ← must (begin run entries)
    must (agrees "begun" Set.empty begun)
    candidateMarksH begun `shouldBe` Just (Right (Set.singleton (0, 0, 0)))
    ended ← must (fillWith begun (planAbandon (hStore begun)) >>= \case (Planned plan, _, _) → commitPlan begun plan; (other, _, _) → Left (take 300 (show other)))
    must (agrees "abandon committed" Set.empty ended)
    abandoned ← must (cleaned ended)
    leftOver abandoned `shouldBe` (NoBuild, Nothing, 0)
    must (agrees "abandoned" Set.empty abandoned)
    -- overtaken: the ordinary edit's mark stands, and the build's is never published
    begun' ← must (begin run entries)
    overtaken ← must (removeCell run {runH = begun'} (tile 20 20 40))
    planBuildStep (runEnv run) (hStore (runH overtaken)) (storeWindow (hStore (runH overtaken))) `shouldBe` BuildEnded
    after ← must (cleaned (runH overtaken))
    leftOver after `shouldBe` (NoBuild, Nothing, 0)
    must (agrees "overtaken" (Set.singleton (1, 1, 1)) after)
    comparable (storeHeader (hStore after)) `shouldBe` comparable (retainedHeader (runRef overtaken))

  it "is no record: a range of the links tree ends before the marks, and the record after the last link is the pending work after them" $ do
    -- the junction after edits, discovery and a certified pair, with one removal's discovery still pending: links, a mark and a todo
    run ← worked
    let h = runH run
    must (marksH h) `shouldReturn` Set.singleton (0, 0, 0)
    -- the records, read range by range, are the reference's, and no mark is among them
    records ← must (storeRecords h)
    must (compareRecords (retainedRecords (runRef run)) h)
    let links = [k | (k@(KeyLink _), _) ← records]
        todos = [r | r@(KeyTodo _, _) ← records]
    (null links, null todos) `shouldBe` (False, False)
    -- the record after the last link is past the marks that sort after it: the first pending todo
    must (fetched h (\prov → fetchNext prov (Just (last links)))) `shouldReturn` listToMaybe todos
    -- and the record after each is the next one read, with none after the last
    successors ← must (mapM (\(k, _) → fetched h (\prov → fetchNext prov (Just k))) records)
    successors `shouldBe` map Just (drop 1 records) <> [Nothing]
    must (fetched h (\prov → fetchNext prov Nothing)) `shouldReturn` listToMaybe records
