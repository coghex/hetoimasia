-- | The boundaries a store's records name, as ordinary edits over function ground leave them: their counts, the changes held beside the
-- counts, the maintenance that folds those in, and what is refused of a count or a change that is not sound.
module Test.TerrainRuntime.Store.Closure (spec) where

import Control.Monad (foldM)
import qualified Data.ByteString as BS
import Data.List (isInfixOf)
import qualified Data.Map.Strict as Map
import Hetoimasia.Terrain.Connectivity (Axis (..))
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Discovery hiding (Ordinary, Pending)
import Hetoimasia.Terrain.Residency (ArenaId (..))
import Hetoimasia.Terrain.Runtime.Backed.Gather (gatherPinLimit)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), TreeId (TreeOrder), StoreIdentity (siArena, siSource))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
import Hetoimasia.Terrain.Runtime.Store.Internal.Page (Body (Inner, Leaf), Child (..), Page (..), decodePage)
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Field (..), fieldRange)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records (decodeBoundChange, decodeBoundCount, encodeBound, encodeBoundChange, encodeBoundCount)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (Roots (rOrder, rPending), cfgUsablePages)
import Hetoimasia.Terrain.Runtime.Store.Internal.Tree
import Test.Hspec hiding (after)
import Test.TerrainRuntime.Store.Harness
import Test.TerrainRuntime.Store.Reference (TreeWalk (twPages), diskRead, walkTree)
import Test.TerrainRuntime.Store.Building
import Test.TerrainRuntime.Store.Scenes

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

-- | The areas a range read of the order gives, from a key below every area.
areasFrom ∷ H → RangeStart → Either String [RecordKey]
areasFrom h start = lookedUp h $ \w → case rangeRecords w (storeHeader (hStore h)) (committedRoot (hStore h)) TreeOrder start 256 of
  Left (Need p) → Right (Left (Right (Just p)))
  Left why → Left (show why)
  Right rs → Right (Right (map fst rs))

-- | Edits that no maintenance follows, until it owes boundary changes.
crowd ∷ Env → H → [TileCoord] → Either String H
crowd env h (t : rest) | not (upkeepOwed (hStore h)) = edit env h t >>= \h' → crowd env h' rest
crowd _ h _ = Right h

edit ∷ Env → H → TileCoord → Either String H
edit env h t =
  fillWith h (\w → planRemoval env (hStore h) w t) >>= \case
    (Planned plan, _, _) → commitPlan h plan
    (other, _, _) → Left (take 300 (show other))

-- | A change held that is within its bound, but past what the leaf has room for.
forgeHeld ∷ H → Either String H
forgeHeld h = do
  p ← maybe (Left "no changes are held") Right (rPending (storeRoots (hStore h)))
  bytes ← maybe (Left "no page") Right (diskRead (hDisk h) p)
  either (Left . show) Right (decodePage (hIdent h) (cfgUsablePages (hCfg h)) p bytes) >>= \case
    page@(Page _ _ _ (Leaf ((k, _) : es))) → forgePage h p page {pgBody = Leaf ((k, encodeBoundChange (fromInteger (snd (fieldRange BoundaryChange)))) : es)}
    _ → Left "not a leaf"

beforeAll' ∷ RecordKey
beforeAll' = KeyArea (tile (-4000) (-4000) 0)

spec ∷ Spec
spec = describe "boundary maintenance through the page-resident store" $ do
  it "folds boundary changes in smaller batches when the first would write more than the allowance" $ do
    let spread = [tile (20 + 37 * i `mod` 1999) (61 * i `mod` 1999) 4 | i ← [1 ..]]
    run ← workedGround (take 200 spread)
    let planned h bounds = fillRetry h (planMaintenanceWith bounds (hStore h)) >>= \case
          (Planned plan, _, _) → Right plan
          (other, _, _) → Left (take 300 (show other))
        emptied bounds n h
          | n > (4000 ∷ Int) = Left "maintenance did not end"
          | not (maintenanceOwed (hStore h)) = Right h
          | otherwise = planned h bounds >>= commitPlan h >>= emptied bounds (n + 1)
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

  it "refuses a stored count of the order, or a change held for one, that is above its bound, and an addition that would pass it" $ do
    -- two waves of edits, each begun by a cell whose minimum X no other cell is under, at two different Y: the boundary it names is
    -- counted once the first wave is folded, and the second holds a change to it, the first of all changes held
    let shared y = tile (-40) y 4
        lowest = encodeBound Content AxisX (-40)
        spread from = take 200 [tile (20 + 37 * i `mod` 1999) (61 * i `mod` 1999) 4 | i ← [from ..]]
        first = shared 100 : spread 1
        second = shared 300 : spread 1000
        late = tile 1500 1500 4
    run ← workedGround (late : first <> second)
    let env = runEnv run
    full ← must (crowd env (runH run) first >>= foldHeld >>= \h → crowd env h second)
    upkeepOwed (hStore full) `shouldBe` True
    let ArenaId arena = siArena (hIdent full)
        -- every leaf of a tree, its values changed
        forge = forgeAll full
        forgeAll h0 root change = foldM raise h0 (twPages (walkTree arena (siSource (hIdent h0)) (diskRead (hDisk h0)) ((\(PageNo p) → p) <$> root (storeRoots (hStore h0)))))
          where
            raise h n = case decodePage (hIdent h) (cfgUsablePages (hCfg h)) (PageNo n) <$> diskRead (hDisk h) (PageNo n) of
              Just (Right page@(Page _ _ _ (Leaf es))) → forgePage h (PageNo n) page {pgBody = Leaf [(k, change k v) | (k, v) ← es]}
              _ → Right h
        -- every entry of a tree that is one boundary's
        bounds h root = Map.fromList [(k, v) | n ← twPages (walkTree arena (siSource (hIdent h)) (diskRead (hDisk h)) ((\(PageNo p) → p) <$> root (storeRoots (hStore h)))), Just (Right (Page _ _ _ (Leaf es))) ← [decodePage (hIdent h) (cfgUsablePages (hCfg h)) (PageNo n) <$> diskRead (hDisk h) (PageNo n)], (k, v) ← es, BS.length k == 9]
        -- the nearest boundary at or past the shared one, from below it and from it
        nearest h = [fromRecords (\prov → fetchBound prov Content AxisX up v) h | (up, v) ← [(True, -1000), (False, -40)]]
        -- the order's counts have the keys of nine bytes
        most = fromInteger (snd (fieldRange BoundaryCount))
        counting n k v = if BS.length k == 9 then encodeBoundCount n else v
        maintained h = (\(planned, _, _) → planned) <$> fillWith h (planMaintenance (hStore h))
    -- sound, the shared boundary is counted, one more is held for it, the first batch of maintenance folds that change, and a lookup
    -- finds it: each forgery below meets it
    (Map.lookup lowest (bounds full rOrder) >>= decodeBoundCount) `shouldBe` Just 1
    (Map.lookup lowest (bounds full rPending) >>= decodeBoundChange) `shouldBe` Just 1
    nearest full `shouldBe` [Right (Just (-40)), Right (Just (-40))]
    batch ← must (maintained full >>= \case Planned plan → commitPlan full plan; other → Left (take 300 (show other)))
    (Map.lookup lowest (bounds batch rOrder) >>= decodeBoundCount) `shouldBe` Just 2
    Map.member lowest (bounds batch rPending) `shouldBe` False
    greatest ← must (forge rOrder (counting most))
    above ← must (forge rOrder (counting (most + 1)))
    wrapping ← must (forge rOrder (counting maxBound))
    changed ← must (forge rPending (\_ _ → encodeBoundChange maxBound))
    maintained greatest `shouldBe` Right (Refused (Integrity (RecordsContradict TreeOrder)))
    map maintained [above, wrapping, changed] `shouldSatisfy` all (either (isInfixOf "MalformedValue") (const False))
    -- nor is a lookup answered from one
    concatMap nearest [above, wrapping, changed] `shouldSatisfy` all (either (isInfixOf "MalformedValue") (const False))
    -- a change no edit left there would take the room of the next edit, which maintenance does not owe
    ready ← must (foldHeld full)
    crowded ← must (forgeHeld ready)
    either id (const "an edit") (edit env crowded late) `shouldSatisfy` isInfixOf "MalformedValue"
    -- nor is a count at its bound answered with a change held for it
    risen ← must (forge rOrder (counting most) >>= \h → forgeAll h rPending (\_ _ → encodeBoundChange 1))
    map (either id (const "a boundary")) (nearest risen) `shouldSatisfy` all (isInfixOf "TreeOrder")
    -- the changes held are one leaf
    at ← maybe (fail "no changes are held") pure (rPending (storeRoots (hStore ready)))
    let deeper = \case Page t _ n (Leaf es@((k, _) : (k', _) : _)) → Page t 1 n (Inner [(k, Child at 0), (k', Child (PageNo 9) (fromIntegral (length es)))]); page → page
    page ← must (maybe (Left "no page") Right (diskRead (hDisk ready) at) >>= either (Left . show) Right . decodePage (hIdent ready) (cfgUsablePages (hCfg ready)) at)
    tall ← must (forgePage ready at (deeper page))
    either id (const "an edit") (edit env tall late) `shouldSatisfy` isInfixOf "BadLevel"
