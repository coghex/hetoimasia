-- | The four classes of defect round 1 of review found, each as a class and not as its instances.
--
-- (A) The probe's fixture: every example reaches a filler or a reservation only through a verified 'Fixture'.
-- (B) The growth state machine: every gate point of a growth against every event injected there, and every event
--     in the prepared and releasing states, each outcome one the state table (Service, 'GrowthSlot') allows, with the
--     reported reservation always equal to the file's physical allocation afterwards.
-- (C) Every native resource has an owner at every instant, exceptions included: for each native call at each stage
--     it occurs in, a typed failure, a thrown exception and a cancellation, then the process's open descriptors are
--     back to the baseline, no backing is tracked without a descriptor or the reverse, and the allocation matches.
-- (D) Every charge is released on every path: reviewer reproductions as direct examples and random sequences of
--     submit, cancel, discard, take, close and shutdown with the shared admission back to its starting figures.
module Test.TerrainRuntime.Storage.Classes (spec) where

import Control.Concurrent (throwTo)
import Control.Concurrent.MVar
import Control.Concurrent.STM
import Control.Exception (AsyncException (UserInterrupt), try, SomeException)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as Map
import qualified Data.ByteString.Char8 as BC
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import Data.Word (Word64)
import qualified Foreign.C.Error as C
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service
import Hetoimasia.Foundation.Log (callbackSink, defaultLogFilter, mkLogger)
import Hetoimasia.Foundation.Worker (GroupReport (..), closeWorkerGroup, withWorkerGroup)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types
import qualified Hetoimasia.Terrain.Runtime.Store.Internal.Admission as A
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (PageNo (..), StoreIdentity (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Model (admit)
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import System.IO (hFlush, stdout)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.Support.Bounded (bounded)
import Test.Support.Owned (withOwnedThreadOpening)
import Test.TerrainRuntime.Fixtures (waitDrain)
import Test.TerrainRuntime.Storage.Fixture
import Test.TerrainRuntime.Storage.Harness
import Test.TerrainRuntime.Storage.Lifecycle (checkInvariants)
import Hetoimasia.Terrain.Runtime.Storage.Internal.File (Created (..), closeFile, createPrivate, unlinkFile)
import Test.TerrainRuntime.Storage.ProbeSpec (ExhaustionBad (..), FillError (..), GrowthBad (..), RewriteBad (..), exhaustionVerdict, fillWith, growthVerdict, probeCases, rewriteVerdict, withFillerWith, withMeter)
import Test.TerrainRuntime.Store.Harness (H (..), smallSpec)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (cfgAllowanceBytes)

mib :: Word64
mib = 1024 * 1024

h0 :: H
h0 = newStoreH smallSpec

eio :: Errno
eio = let C.Errno c = C.eIO in Errno (fromIntegral c)

openFdCount :: IO Int
openFdCount = do
  proc' <- doesDirectoryExist "/proc/self/fd"
  length <$> listDirectory (if proc' then "/proc/self/fd" else "/dev/fd")

view :: Env -> IO ServiceView
view env = atomically (serviceView (envSvc env))

backing' :: Env -> Backing -> IO BackingView
backing' env b = atomically (backingView (envSvc env) b) >>= maybe (fail "no backing") pure

allocatedOf :: Env -> IO Word64
allocatedOf env = do
  fds <- fdHandles (envProbe env)
  case fds of
    fd : _ -> either (fail . show) (pure . nsAllocated) =<< nativeStat posixNative fd
    [] -> fail "no descriptor"

-- | The reservation the service reports (held on the volume) equals the file's physical allocation, to the
-- filesystem's accounting of one block.
-- | The service never reports less than the file physically holds, and when it reports more, the excess is a pending
-- reservation (accounted, recoverable by an explicit release): the state after an effect whose result was lost.
reportedCoversPhysical :: Env -> IO ()
reportedCoversPhysical env = do
  held <- sum . svReserved <$> view env
  phys <- allocatedOf env
  sn <- atomically (snapshotOf (envSvc env))
  let hasPending = any (isJust . bsPending) (snBackings sn)
      nBacking = fromIntegral (length (snBackings sn) + snClosing sn) :: Word64
  -- THE LEDGER NEVER UNDER-COUNTS (it counts the allowance, and the file occupies at most that); it may exceed what the
  -- files occupy by the overhead budget each backing leaves unused, and by a pending extra
  (held, phys, hasPending) `shouldSatisfy` \(h, p, pend) -> p <= h && (h <= p + nBacking * budgetBytes (hCfg h0) + 4096 || pend)

reportedMatchesPhysical :: Env -> IO ()
reportedMatchesPhysical env = do
  held <- sum . svReserved <$> view env
  phys <- allocatedOf env
  sn <- atomically (snapshotOf (envSvc env))
  let nBacking = fromIntegral (length (snBackings sn) + snClosing sn) :: Word64
  (held, phys) `shouldSatisfy` \(h, p) -> p <= h && h <= p + nBacking * budgetBytes (hCfg h0) + 4096

-- | The per-volume reserved figures: every one back at zero once every backing is closed.
volumeLedgerClear :: Env -> IO ()
volumeLedgerClear env = (Map.elems . svReserved <$> view env) >>= (`shouldSatisfy` all (== 0))

-- | THE PENDING CHARGE COVERS WHAT WAS OBSERVED (round 8): a growth whose allocation the platform reported 10 MiB over the new
-- allowance's payload, and whose rollback then fails, leaves a pending charge of EVERYTHING the file holds beyond the committed
-- reservation (not the nominal extra): the extra payload plus the 10 MiB, less the 64 MiB already committed.
overPending :: Word64
overPending = payloadBytes (hCfg h0) + 10 * mib

isReserve, isStat :: NativeOp -> Bool
isReserve op = case op of OpReserveRange _ _ -> True; _ -> False
isStat op = op == OpStatFile

-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Storage backend: the classes round 1 of review found" $ do
  fixtureClass
  fillerClass
  growthClass
  sweepClass
  startupClass
  chargeClass

-- ---------------------------------------------------------------------------
-- (A) the probe's fixture

-- | The probe's filler proves its preconditions (round 4): it ends only on the platform's out-of-space result, and the
-- exhausted state is measured before any action that claims it.
fillerClass :: Spec
fillerClass = describe "(A) the probe's filler" $ do
  it "ends only on the platform's out-of-space result: a reservation that fails for another reason, or a length that cannot be established, is a failure and never exhaustion" $
    withSystemTempDirectory "hetoimasia-terrain-filler" $ \dir -> do
      made <- createPrivate productionSeam (BC.pack dir) 1 (const (pure ()))
      c <- either (fail . show) pure made
      let errno x = let C.Errno n = x in Errno (fromIntegral n)
          failsWith e = posixNative {nativeReserve = \_ _ _ -> pure (Left e)}
      -- reasons that are not capacity: EIO, EINVAL, an unsupported allocation
      forM_ [C.eIO, C.eINVAL, C.eNOTSUP, C.eOPNOTSUPP, C.eNOSYS, C.eDQUOT] $ \e ->
        fillWith (failsWith (errno e)) (crFd c) >>= (`shouldBe` Left (FillUnexpected (errno e)))
      -- a length that cannot be established after a reservation that succeeded
      fillWith posixNative {nativeReserve = \_ _ n -> pure (Right n), nativeSetLength = \_ _ -> pure (Left (errno C.eIO))} (crFd c)
        >>= (`shouldBe` Left (FillLength (errno C.eIO)))
      -- the platform's out-of-space result after three whole chunks ends the fill, and the bytes are what was taken
      calls <- newIORef (0 :: Int)
      let capacity = posixNative
            { nativeReserve = \_ _ n -> do
                k <- atomicModifyIORef' calls (\i -> (i + 1, i))
                pure (if k < 3 then Right n else Left (errno C.eNOSPC))
            , nativeSetLength = \_ _ -> pure (Right ())
            }
      fillWith capacity (crFd c) >>= (`shouldBe` Right (3 * 64 * mib))
      _ <- unlinkFile productionSeam (BC.pack dir) (crName c)
      _ <- closeFile productionSeam (crFd c)
      listDirectory dir >>= (`shouldBe` [])
  it "cannot let an example claim exhaustion that was not measured: a filler that is refused at once, on a volume with plenty free, fails before the action runs" $
    withSystemTempDirectory "hetoimasia-terrain-filler2" $ \dir -> do
      fxe <- acquireFixture (Policy maxBound False) dir
      fx <- either (\e -> fail ("fixture refused: " <> show e)) pure fxe
      -- the adapter answers out-of-space for the very first reservation: the fill "ends" having taken nothing
      let immediately = posixNative {nativeReserve = \_ _ _ -> pure (Left (Errno (let C.Errno n = C.eNOSPC in fromIntegral n)))}
      ran <- newIORef False
      r <- try (withMeter fx (\m -> withFillerWith immediately fx m (\_ -> writeIORef ran True)))
      -- it fails for THE reason: the residue the meter reports is far above the bound the refused growth relies on
      either (\e -> show (e :: SomeException)) (const "passed") r `shouldSatisfy` ("ResidueTooLarge" `isInfixOf`)
      readIORef ran >>= (`shouldBe` False)
  it "a platform that would still allocate one more block after the fill is not exhausted: the precondition fails before the action runs" $
    withSystemTempDirectory "hetoimasia-terrain-filler4" $ \dir -> do
      fxe <- acquireFixture (Policy maxBound False) dir
      fx <- either (\e -> fail ("fixture refused: " <> show e)) pure fxe
      calls <- newIORef (0 :: Int)
      -- three whole chunks, the halving down to one block refused (fifteen refusals), then the single block ASKED AFTER
      -- THE FILL is granted
      let granting = posixNative
            { nativeReserve = \_ _ n -> do
                k <- atomicModifyIORef' calls (\i -> (i + 1, i))
                pure (if k < 3 || k >= 18 then Right n else Left (Errno (let C.Errno e = C.eNOSPC in fromIntegral e)))
            , nativeSetLength = \_ _ -> pure (Right ())
            }
      ran <- newIORef False
      r <- try (withMeter fx (\m -> withFillerWith granting fx m (\_ -> writeIORef ran True)))
      either (\e -> show (e :: SomeException)) (const "passed") r `shouldSatisfy` ("OneMoreBlockGranted" `isInfixOf`)
      readIORef ran >>= (`shouldBe` False)
  it "judges the exhausted state by the platform's own statement: one more block must be refused with the out-of-space result, and the residue stays below the bound the refused growth relies on (the 32 MiB APFS reports passes)" $ do
    let enospc = Errno (let C.Errno n = C.eNOSPC in fromIntegral n)
        ioErr = Errno (let C.Errno n = C.eIO in fromIntegral n)
        mib' = 1024 * 1024 :: Word64
    exhaustionVerdict (Left enospc :: Either Errno ()) 0 `shouldBe` Right ()
    exhaustionVerdict (Left enospc :: Either Errno ()) 33681408 `shouldBe` Right ()
    exhaustionVerdict (Left enospc :: Either Errno ()) (64 * mib') `shouldBe` Left (ResidueTooLarge (64 * mib'))
    exhaustionVerdict (Right 4096 :: Either Errno Word64) 0 `shouldBe` Left OneMoreBlockGranted
    exhaustionVerdict (Left ioErr :: Either Errno ()) 0 `shouldBe` Left (OneMoreBlockFailedOther ioErr)
  it "judges the rewrite by what it did: new allocation fails, lost coverage fails, and so does a consumed residue; no growth with the space intact passes, a decrease that still covers the allowance too" $ do
    let mib' = 1024 * 1024 :: Word64
    let allowance = 64 * mib'
    rewriteVerdict allowance (64 * mib') (64 * mib') (32 * mib') (32 * mib') `shouldBe` Right ()
    -- the space coming back (a lazy reclaim) or a small reading difference is not a consumption
    rewriteVerdict allowance (64 * mib') (64 * mib') (32 * mib') (40 * mib') `shouldBe` Right ()
    rewriteVerdict allowance (64 * mib') (64 * mib') (32 * mib') (30 * mib') `shouldBe` Right ()
    -- a decrease that still covers the allowance (a metadata block given back) is not new allocation
    rewriteVerdict allowance (64 * mib' + 4096) (64 * mib') (32 * mib') (32 * mib') `shouldBe` Right ()
    -- a rewrite that had to allocate: the backing GREW, or the residue was consumed
    rewriteVerdict allowance (64 * mib') (96 * mib') (32 * mib') (32 * mib') `shouldBe` Left (AllocationGrew (64 * mib') (96 * mib'))
    rewriteVerdict allowance (64 * mib') (64 * mib' + 4096) (32 * mib') (32 * mib') `shouldBe` Left (AllocationGrew (64 * mib') (64 * mib' + 4096))
    rewriteVerdict allowance (64 * mib') (64 * mib') (32 * mib') 0 `shouldBe` Left (SpaceConsumed (fromIntegral (32 * mib')))
    -- the coverage lost: it fell below the allowance
    rewriteVerdict allowance (64 * mib') (64 * mib' - 4096) (32 * mib') (32 * mib') `shouldBe` Left (CoverageLost allowance (64 * mib' - 4096))
  it "judges a refused growth by what it left: the length and the allocated bytes of the file are what they were" $ do
    growthVerdict (64, 64) (64, 64) `shouldBe` Right ()
    growthVerdict (64, 64) (128, 64) `shouldBe` Left (GrowthChanged (64, 64) (128, 64))
    growthVerdict (64, 64) (64, 128) `shouldBe` Left (GrowthChanged (64, 64) (64, 128))
  it "a filler whose reservation fails for a reason unrelated to capacity cannot yield a passing example" $
    withSystemTempDirectory "hetoimasia-terrain-filler3" $ \dir -> do
      fxe <- acquireFixture (Policy maxBound False) dir
      fx <- either (\e -> fail ("fixture refused: " <> show e)) pure fxe
      let broken = posixNative {nativeReserve = \_ _ _ -> pure (Left (Errno (let C.Errno n = C.eIO in fromIntegral n)))}
      ran <- newIORef False
      before' <- openFdCount
      r <- try (withMeter fx (\m -> withFillerWith broken fx m (\_ -> writeIORef ran True)))
      (either (\e -> const True (e :: SomeException)) (const False) r) `shouldBe` True
      readIORef ran >>= (`shouldBe` False)
      -- the probe's own descriptors are not left held on its failure path (the filler's and the meter's are closed)
      openFdCount >>= (`shouldBe` before')

fixtureClass :: Spec
fixtureClass = describe "(A) the probe fixture" $
  it "refuses a fixture over the cap, a missing one and (where it is the same volume) the ordinary drive, and every probe case fails at the acquisition with nothing allocated" $
    withSystemTempDirectory "hetoimasia-terrain-fixture" $ \dir -> do
      over <- acquireFixture (Policy mib False) dir
      missing <- acquireFixture defaultPolicy (dir </> "absent")
      fine <- acquireFixture (Policy maxBound False) dir
      over `shouldSatisfy` isOver
      missing `shouldSatisfy` \r -> case r of Left (MissingDirectory _) -> True; _ -> False
      fine `shouldSatisfy` either (const False) (const True)
      -- each of the probe's cases, handed the refusal, fails before it does anything
      forM_ [over, missing] $ \refused ->
        forM_ probeCases $ \(name, run) -> do
          r <- try (run (pure refused))
          (name, either (\e -> const True (e :: SomeException)) (const False) r) `shouldBe` (name, True)
      -- nothing was created or reserved on the way
      listDirectory dir `shouldReturn` []
  where
    isOver r = case r of Left (OverCap _ _) -> True; _ -> False

-- ---------------------------------------------------------------------------
-- (B) the growth state machine

data GrowthEvent = EvNone | EvCancel | EvCommit | EvAbandon | EvSecondGrowth | EvReleasePending
  deriving stock (Eq, Show, Enum, Bounded)

growthClass :: Spec
growthClass = describe "(B) the growth state machine" $ do
  it "allows only the outcomes of the state table at every gate point of a growth, for every event injected there" $
    forM_ gatePoints $ \(gname, gate) ->
      forM_ [minBound .. maxBound] $ \ev ->
        withEnv $ \env -> do
          b <- openBacking env ident (hCfg h0)
          -- a token of an earlier, abandoned preparation of this very growth: stale at every gate point
          old <- preparedOn env b
          submitAbandon (envSvc env) b old >>= either (fail . show) pure >>= awaitOutcome env >>= (`shouldBe` Released)
          g <- gate (envProbe env)
          t <- submitGrowth (envSvc env) b (64 * mib) (128 * mib) >>= either (fail . show) pure
          awaitReached g 1
          refusal <- case ev of
            EvNone -> pure Nothing
            EvCancel -> cancelTicket (envSvc env) t >>= \c -> pure (if c == CancelRequested then Nothing else Just (show c))
            EvCommit -> commitBackingGrowth (envSvc env) b old >>= \r ->
              pure (case r of Left (InvalidRequest NoPreparedGrowth) -> Nothing; other -> Just (show other))
            EvAbandon -> submitAbandon (envSvc env) b old >>= \r ->
              pure (case r of Left (InvalidRequest NoPreparedGrowth) -> Nothing; other -> Just (show (fmap (const ()) other)))
            EvSecondGrowth -> submitGrowth (envSvc env) b (64 * mib) (96 * mib) >>= \r ->
              pure (case r of Left (BusyNow GrowthActive) -> Nothing; other -> Just (show (fmap (const ()) other)))
            EvReleasePending -> submitReleasePending (envSvc env) b >>= \r ->
              pure (case r of Left (InvalidRequest NoPreparedGrowth) -> Nothing; other -> Just (show (fmap (const ()) other)))
          (gname, show ev, refusal) `shouldBe` (gname, show ev, Nothing)
          openGate g
          o <- awaitOutcome env t
          case (ev, o) of
            (EvCancel, Cancelled _) -> do
              reportedMatchesPhysical env
              (bvGrowthPrepared <$> backing' env b) >>= (`shouldBe` False)
              allocatedOf env >>= (`shouldSatisfy` (<= 64 * mib + 4096))
            (EvCancel, other) -> expectationFailure (gname <> ": cancel produced " <> show other)
            (_, GrowthPrepared _ _) -> do
              reportedMatchesPhysical env
              (bvGrowthPrepared <$> backing' env b) >>= (`shouldBe` True)
            (_, other) -> expectationFailure (show (gname, ev, other))

  it "revokes the commit authority in the step that accepts an abandon, and refuses every event while the release runs" $
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      p <- prepared env b
      g <- addGate (envProbe env) (== OpSetFileLength (payloadBytes (hCfg h0)))
      t <- submitAbandon (envSvc env) b p >>= either (fail . show) pure
      awaitReached g 1
      -- the release is running: the token commits nothing, a second abandon, a growth and a release are refused
      commitBackingGrowth (envSvc env) b p >>= (`shouldBe` Left (InvalidRequest NoPreparedGrowth))
      submitAbandon (envSvc env) b p >>= (`shouldBe` Left (InvalidRequest NoPreparedGrowth)) . fmap (const ())
      submitGrowth (envSvc env) b (64 * mib) (96 * mib) >>= (`shouldBe` Left (BusyNow GrowthActive)) . fmap (const ())
      submitReleasePending (envSvc env) b >>= (`shouldBe` Left (InvalidRequest NoPreparedGrowth)) . fmap (const ())
      openGate g
      awaitOutcome env t >>= (`shouldBe` Released)
      reportedMatchesPhysical env
      (bvCommittedBytes <$> backing' env b) >>= (`shouldBe` 64 * mib)
      -- the same growth prepared again is a new preparation: the abandoned token is refused and the new one commits
      p2 <- prepared env b
      p2 `shouldSatisfy` (/= p)
      commitBackingGrowth (envSvc env) b p >>= (`shouldBe` Left (InvalidRequest NoPreparedGrowth))
      submitAbandon (envSvc env) b p >>= (`shouldBe` Left (InvalidRequest NoPreparedGrowth)) . fmap (const ())
      commitBackingGrowth (envSvc env) b p2 >>= (`shouldBe` Right ())
      commitBackingGrowth (envSvc env) b p2 >>= (`shouldBe` Left (InvalidRequest NoPreparedGrowth))
      (bvCommittedBytes <$> backing' env b) >>= (`shouldBe` 128 * mib)

  it "refuses a token of another service and sizes off the grid or past the limit before any native work" $ do
    foreignToken <- withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      prepared env b
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      _ <- prepared env b
      commitBackingGrowth (envSvc env) b foreignToken >>= (`shouldBe` Left ForeignHandle)
      -- the token's service is checked through the same resolver as the handle's: a foreign token is a foreign handle
      submitAbandon (envSvc env) b foreignToken >>= (`shouldBe` Left ForeignHandle) . fmap (const ())
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      before' <- length <$> events (envProbe env)
      -- 4 KiB past the committed size is off the 1 MiB grid; past the offset limit is refused too
      submitGrowth (envSvc env) b (64 * mib) (64 * mib + 4096) >>= (`shouldSatisfy` isInvalid) . fmap (const ())
      submitGrowth (envSvc env) b (64 * mib) maxBound >>= (`shouldSatisfy` isInvalid) . fmap (const ())
      length <$> events (envProbe env) >>= (`shouldBe` before')
  where
    isInvalid r = case r of Left (InvalidRequest (AllowanceInvalid _)) -> True; _ -> False
    gatePoints :: [(String, Probe -> IO Gate)]
    gatePoints =
      [ ("before the allocation", \p -> addGate p isReserve)
      , ("before the length", \p -> addGate p (== OpSetFileLength (payloadBytes (hCfg h0) + 64 * mib)))
      , ("before the final verification", \p -> addGateAfter p 1 isStat)
      ]

prepared :: Env -> Backing -> IO PreparedGrowth
prepared env b = preparedOn env b

preparedOn :: Env -> Backing -> IO PreparedGrowth
preparedOn env b = do
  o <- submitGrowth (envSvc env) b (64 * mib) (128 * mib) >>= outcomeOf env
  case o of
    GrowthPrepared p _ -> pure p
    other -> fail ("not prepared: " <> show other)

-- ---------------------------------------------------------------------------
-- (C) every native resource has an owner at every instant

-- | The ways a native call is made to go wrong. The AFTER dimension (round 4): the native effect has HAPPENED and the
-- seam's after-hook then raises, or raises an exception of the asynchronous type: nothing the effect obtained may be
-- lost, whatever the call.
data Injection = Typed | Thrown | Cancelled' | AfterThrown | AfterAsync | BeforeThrown | ErrnoAfter | NoFault
  deriving stock (Eq, Show, Enum, Bounded)

-- | THE EXITS OF A NATIVE STEP (round 8): success ('NoFault'), an errno instead of the call ('Typed': the effect did not happen), an errno
-- AFTER the effect ('ErrnoAfter': it happened, the caller is told it failed), a raise before the call ('BeforeThrown': the before-hook;
-- and 'Thrown': the call's own wrapper, before the effect), a raise after the effect ('AfterThrown' and 'AfterAsync'), and a cancellation.

-- | Whether a close that fails this way leaves the reservation HELD under a platform fact: a raise always does, an errno where the platform
-- has not established that the descriptor was released.
heldClose :: CloseFact -> Injection -> Bool
heldClose fact inj = inj `elem` [Thrown, AfterThrown, AfterAsync, BeforeThrown] || (inj `elem` [Typed, ErrnoAfter] && fact == CloseNotEstablished)

-- | Whether the close fails at all under this injection.
closeFails :: Injection -> Bool
closeFails inj = inj `elem` [Typed, Thrown, AfterThrown, AfterAsync, BeforeThrown, ErrnoAfter]

data Stage = SOpen | SGrow | SRelease | SRead | SWrite | SClose
  deriving stock (Eq, Show)

-- | (stage, native call, the occurrence of it the injection lands on, rules installed first)
matrix :: [(Stage, String, NativeOp -> Bool, Int, Probe -> IO ())]
matrix =
  [ (SOpen, "create", (== OpCreateFile), 0, none)
  , (SOpen, "unlink", (== OpUnlinkFile), 0, none)
  , (SOpen, "cloexec", (== OpCloexecFlag), 0, none)
  , (SOpen, "stat (verify private)", isStat, 0, none)
  , (SOpen, "stat (profile)", isStat, 1, none)
  , (SOpen, "statfs", (== OpStatFilesystem), 0, none)
  , (SOpen, "reserve", isReserve, 0, none)
  , (SOpen, "set length", isLen, 0, none)
  , (SOpen, "stat (verify reservation)", isStat, 2, none)
  , (SOpen, "close (cleanup after a failure)", (== OpCloseFile), 0, \p -> addRule p 1 isReserve (FailWith (Errno 28)))
  -- ROUND 9: THE COMPOUND ROWS. The verification reports MORE than the allowance (a lie the service is told once), refuses (the headroom after the
  -- allocation, the fit), and every stat after it fails (the cleanup cannot re-read the allocation): what the cleanup's close or the rollback then does
  -- under every exit and both facts must still leave the counted figure at least what was observed (the oracle's second reading).
  , (SOpen, "close after a verification refused for headroom, the re-read failing", (== OpCloseFile), 0, \p -> addRule p 1 (== OpStatFilesystem) (FreeBytesAre (cfgAllowanceBytes (hCfg h0) + minHeadroomBytes)) >> addRuleAfter p 2 1 isStat (OverAllocated (budgetBytes (hCfg h0) + 4096)) >> addRuleAfter p 3 (-1) isStat (FailWith eio))
  , (SOpen, "stat (verify reservation) over-reporting, the re-read failing", isStat, 2, \p -> addRuleAfter p 2 1 isStat (OverAllocated (budgetBytes (hCfg h0) + 4096)) >> addRuleAfter p 3 (-1) isStat (FailWith eio))
  , (SGrow, "stat (verify) over-reporting, the re-read failing", isStat, 1, \p -> addRuleAfter p 1 1 isStat (OverAllocated (10 * mib)) >> addRuleAfter p 2 (-1) isStat (FailWith eio))
  , (SOpen, "close after a fit refusal, the re-read failing", (== OpCloseFile), 0, \p -> addRuleAfter p 2 1 isStat (OverAllocated (budgetBytes (hCfg h0) + 1)) >> addRuleAfter p 3 (-1) isStat (FailWith eio))
  , (SGrow, "rollback after a verification refused for headroom, the re-read failing", (== OpSetFileLength (payloadBytes (hCfg h0))), 0, \p -> addRule p 1 (== OpStatFilesystem) (FreeBytesAre (64 * mib + minHeadroomBytes)) >> addRuleAfter p 1 1 isStat (OverAllocated (budgetBytes (hCfg h0) + 4096)) >> addRuleAfter p 2 (-1) isStat (FailWith eio))
  , (SGrow, "rollback after a fit refusal, the re-read failing", (== OpSetFileLength (payloadBytes (hCfg h0))), 0, \p -> addRuleAfter p 1 1 isStat (OverAllocated (10 * mib)) >> addRuleAfter p 2 (-1) isStat (FailWith eio))
  , (SGrow, "stat (profile)", isStat, 0, none)
  , (SGrow, "statfs", (== OpStatFilesystem), 0, none)
  , (SGrow, "reserve", isReserve, 0, none)
  , (SGrow, "set length", isLen, 0, none)
  , (SGrow, "stat (verify)", isStat, 1, none)
  , -- the adapter keeps reporting 10 MiB over from the verification on (a lie the service is told every time it asks: what it was told is what it must count)
  (SGrow, "set length (rollback after a failure)", (== OpSetFileLength (payloadBytes (hCfg h0))), 0, \p -> addRuleAfter p 1 (-1) isStat (OverAllocated (10 * mib)))
  , (SRelease, "stat", isStat, 0, none)
  , (SRelease, "set length", (== OpSetFileLength (payloadBytes (hCfg h0))), 0, none)
  , (SRead, "pread", isRd, 0, none)
  , (SWrite, "pwrite", isWr, 0, none)
  , (SClose, "close", (== OpCloseFile), 0, none)
  ]
  where
    none _ = pure ()
    isLen op = case op of OpSetFileLength _ -> True; _ -> False
    isRd op = case op of OpReadAt _ _ -> True; _ -> False
    isWr op = case op of OpWriteAt _ _ -> True; _ -> False

sweepClass :: Spec
sweepClass = describe "(C) every native resource has an owner at every instant" $
  it "keeps descriptors, tracking and allocation consistent, and the service never counts less than the descriptors may hold, for each native call at each stage under every exit and both platform facts about a failed close" $ do
    -- WHERE THE SECOND PLATFORM FACT CAN CHANGE THE OUTCOME. The service reads the fact in one place ('classifyHeld', called by
    -- 'classifiedClose', its only native close) and uses it only when that close RETURNED an errno: a raise is held and a
    -- success is not, under either fact. The harness's own record of a descriptor reads it at the same point only. A close returns
    -- an errno here only when the injection puts one there, which takes a row whose native call is the close (the SClose row
    -- and the three cleanup closes of an open; no row's own rules touch the close) under 'Typed' or 'ErrnoAfter'. Every other
    -- case makes its closes succeed or raise: 'Thrown', 'BeforeThrown', 'AfterThrown' and 'AfterAsync' raise, 'Cancelled\''
    -- and 'NoFault' leave the close to succeed, and a row of another call never fails one. So those run under one fact.
    let injections = [minBound .. maxBound] :: [Injection]
        errnoExits = [Typed, ErrnoAfter]
        bothFacts = [CloseReleasesOnFailure, CloseNotEstablished]
        factsFor match inj
          | match OpCloseFile && inj `elem` errnoExits = bothFacts
          | otherwise = take 1 bothFacts
    ran <- fmap concat . forM matrix $ \(stage, name, match, occurrence, prelude) ->
      fmap concat . forM injections $ \inj -> forM (factsFor match inj) $ \fact -> do
        baseline <- openFdCount
        putStrLn ("  sweep case: " <> show fact <> " / " <> show stage <> " / " <> name <> " / " <> show inj) >> hFlush stdout
        -- a FAILING native close is kept by the service whoever asked for it: the scope ends with that labelled failure
        -- the unwind of an open whose cleanup close fails in a way the fact does not establish is a HELD close (round 8): the reservation
        -- stays counted to the service's end
        let closeRow = stage == SOpen && "close" `isPrefixOf` name
            heldOpen = closeRow && heldClose fact inj
            ends = (stage == SClose && closeFails inj) || heldOpen
        (if ends then withEnvEndingWithKeptFailureWith defaultOptions {eoCloseFact = fact} (\env -> runCase env fact stage match occurrence prelude inj heldOpen (name == "set length (rollback after a failure)" || "rollback after" `isPrefixOf` name || "over-reporting" `isInfixOf` name)) >> pure () else withEnvWith defaultOptions {eoCloseFact = fact} $ \env -> runCase env fact stage match occurrence prelude inj heldOpen (name == "set length (rollback after a failure)" || "rollback after" `isPrefixOf` name || "over-reporting" `isInfixOf` name))
        fdsAfter <- openFdCount
        ((show fact, show stage, name, show inj), fdsAfter) `shouldBe` ((show fact, show stage, name, show inj), baseline)
        pure (stage, name, inj, fact)
    -- every row under every exit, and both facts for each errno exit of each row that fails a close (named here by the rows
    -- themselves, not by the choice above)
    let exits = [(stage, name, inj) | (stage, name, _, _, _) <- matrix, inj <- injections]
        failedCloses = [(stage, name, inj, fact) | (stage, name, _, _, _) <- matrix, stage == SClose || (stage == SOpen && "close" `isPrefixOf` name), inj <- errnoExits, fact <- bothFacts]
        exitsRun = [(stage, name, inj) | (stage, name, inj, _) <- ran]
    filter (`notElem` exitsRun) exits `shouldBe` []
    failedCloses `shouldSatisfy` (not . null)
    filter (`notElem` ran) failedCloses `shouldBe` []
    putStrLn ("sweep: every native call at its stages (" <> show (length matrix) <> " rows) under every exit (success, errno, errno after the effect, a raise before, a raise inside the call, after the effect: thrown, async, and a cancellation), and both platform facts for the errno exits of the rows that fail a close: " <> show (length ran) <> " cases")
  where
    runCase :: Env -> CloseFact -> Stage -> (NativeOp -> Bool) -> Int -> (Probe -> IO ()) -> Injection -> Bool -> Bool -> IO ()
    runCase env fact stage match occurrence prelude inj heldOpen liar
      | stage == SClose = closeScenario env fact inj
      | otherwise = do
          let probe = envProbe env
          openedRef <- newIORef []
          act <- case stage of
            SOpen -> pure (submitOpen (envSvc env) ExplicitWork (OpenSpec (BC.pack (envDir env)) ident (hCfg h0)))
            SGrow -> do
              b <- openBacking env ident (hCfg h0)
              modifyIORef' openedRef (b :)
              pure (submitGrowth (envSvc env) b (64 * mib) (128 * mib))
            SRelease -> do
              b <- openBacking env ident (hCfg h0)
              modifyIORef' openedRef (b :)
              p <- preparedOn env b
              pure (submitAbandon (envSvc env) b p)
            SRead -> do
              b <- openBacking env ident (hCfg h0)
              modifyIORef' openedRef (b :)
              pure (submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo 5) 1 ReadProbe)
            SWrite -> do
              b <- openBacking env ident (hCfg h0)
              modifyIORef' openedRef (b :)
              let plan = either error id (planFor h0 1)
              (tid, s1) <- either (fail . show) pure (admit plan (hStore h0))
              sw <- either (fail . show) pure (stageWrite s1 tid)
              pure (submitWrite (envSvc env) b sw)
            SClose -> fail "unreachable"
          prelude probe
          gate <- if inj == Cancelled' then Just <$> addGateAfter probe occurrence match else pure Nothing
          case inj of
            Typed -> addRuleAfter probe occurrence 1 match (FailWith eio)
            Thrown -> addRuleAfter probe occurrence 1 match Throw
            AfterThrown -> addAfterRuleAfter probe occurrence 1 match Throw
            AfterAsync -> addAfterRuleAfter probe occurrence 1 match ThrowAsync
            Cancelled' -> pure ()
            BeforeThrown -> addBeforeRuleAfter probe occurrence 1 match Throw
            ErrnoAfter -> errnoAfterRuleAfter probe occurrence 1 match eio
            NoFault -> pure ()
          t <- act >>= either (fail . ("submit refused: " <>) . show) pure
          forM_ gate $ \g -> do
            awaitReached g 1
            void (cancelTicket (envSvc env) t)
            openGate g
          o <- awaitOutcome env t
          opened <- readIORef openedRef
          show o `shouldSatisfy` (not . null)
          v <- view env
          fds <- openFds probe
          -- a before-hook raise on the cleanup close never made the close: that descriptor is still open, named by the held record
          length fds `shouldBe` svBackings v + (if heldOpen && inj == BeforeThrown then 1 else 0)
          -- after an after-hook raised, what the last native step did is UNKNOWN to the caller: the extra may be freed
          -- while the service still counts it, as a pending reservation a retry releases: never less than physical
          when (stage `elem` [SGrow, SRelease]) (if inj `elem` [AfterThrown, AfterAsync, ErrnoAfter] || liar then reportedCoversPhysical env else reportedMatchesPhysical env)
          checkInvariants env
          -- close whatever the case left open: the volume's reserved figures are back to their start
          forM_ [b | Opened b _ <- [o]] (closeBacking (envSvc env))
          forM_ opened (closeBacking (envSvc env))
          if heldOpen
            then do
              -- (at least the allowance; the compound rows observed more, which the held record counts)
              (sum . svReserved <$> view env) >>= (`shouldSatisfy` (>= cfgAllowanceBytes (hCfg h0)))
              (length . snHeld <$> atomically (snapshotOf (envSvc env))) >>= (`shouldBe` 1)
              -- the held close's descriptor, when the before-hook never let the close be made, is closed by the example itself
              when (inj == BeforeThrown) (fdHandles probe >>= mapM_ (nativeClose posixNative) . take 1)
            else volumeLedgerClear env

-- | Closing a backing under each injection: a typed close error, an exception raised by the close and an
-- interruption of the closing thread while it waits at the call.
closeScenario :: Env -> CloseFact -> Injection -> IO ()
closeScenario env fact inj = do
  b <- openBacking env ident (hCfg h0)
  let probe = envProbe env
  case inj of
    Typed -> do
      addRule probe 1 (== OpCloseFile) (FailWith eio)
      rep <- closeBacking (envSvc env) b
      (crClosed rep, crCloseError rep) `shouldBe` (True, Just eio)
    Thrown -> do
      addRule probe 1 (== OpCloseFile) Throw
      rep <- closeBacking (envSvc env) b
      (crClosed rep, crCloseException rep == Nothing) `shouldBe` (True, False)
    -- the close HAPPENED and its after-hook raises (synchronously, or of the asynchronous type): the close is recorded
    -- as having raised and is never repeated
    AfterThrown -> afterClose b Throw
    AfterAsync -> afterClose b ThrowAsync
    -- the before-hook raises: the native close was NEVER made, the descriptor is certainly still open (named by the held record)
    BeforeThrown -> do
      addBeforeRule probe 1 (== OpCloseFile) Throw
      rep <- closeBacking (envSvc env) b
      (crClosed rep, crCloseException rep == Nothing) `shouldBe` (True, False)
    -- the close HAPPENED and the caller is told it failed
    ErrnoAfter -> do
      errnoAfterRuleAfter probe 0 1 (== OpCloseFile) eio
      rep <- closeBacking (envSvc env) b
      (crClosed rep, crCloseError rep) `shouldBe` (True, Just eio)
    NoFault -> do
      rep <- closeBacking (envSvc env) b
      (crClosed rep, crCloseError rep, crCloseException rep) `shouldBe` (True, Nothing, Nothing)
    Cancelled' -> do
      -- the closing thread is interrupted while it waits for a held call: the interruption is remembered, the close
      -- still happens, and the interruption is delivered after it
      g <- addGate probe (\op -> case op of OpReadAt _ _ -> True; _ -> False)
      _ <- submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo 5) 1 ReadProbe >>= either (fail . show) pure
      awaitReached g 1
      done <- newEmptyMVar
      withOwnedThreadOpening (openGate g) (try (closeBacking (envSvc env) b) >>= putMVar done) $ \tid wait -> do
        bounded (atomically (backingView (envSvc env) b >>= \v -> check (maybe False bvClosing v)))
        throwTo tid UserInterrupt
        openGate g
        wait
      r <- readMVar done
      (either (\e -> const True (e :: SomeException)) (const False) r) `shouldBe` True
  (svBackings <$> view env) >>= (`shouldBe` 0)
  if heldClose fact inj
    -- a RAISE is not an error return of close(2) (it is 'not established' on every platform), and an errno is not established to
    -- have released the descriptor under the macOS fact: the reservation stays counted in the held record, and the volume's
    -- figure is exactly the allowance the backing was reserved for
    then do
      (sum . svReserved <$> view env) >>= (`shouldBe` cfgAllowanceBytes (hCfg h0))
      (length . snHeld <$> atomically (snapshotOf (envSvc env))) >>= (`shouldBe` 1)
      checkInvariants env
      -- a before-hook raise never made the close: the descriptor is still open and the example closes it
      when (inj == BeforeThrown) (fdHandles probe >>= mapM_ (nativeClose posixNative) . take 1)
    else volumeLedgerClear env
  where
    afterClose b act = do
      addAfterRule (envProbe env) 1 (== OpCloseFile) act
      rep <- closeBacking (envSvc env) b
      (crClosed rep, crCloseException rep == Nothing) `shouldBe` (True, False)
      -- exactly one native close was made: an after-hook that raised never leads to a second
      evs <- events (envProbe env)
      length [() | OpCloseFile <- evs] `shouldBe` 1

-- ---------------------------------------------------------------------------
-- (C) startup: every started worker has an owner at every instant

startupClass :: Spec
startupClass = describe "(C) worker startup" $
  it "stops and joins every started worker, and keeps the primary failure, whether a start fails, is cancelled, or the abort's join is" $ do
    results <- forM startupCases $ \(name, setup) -> do
      withWorkerGroup $ \group -> do
        probe <- newProbe
        gates <- setup probe
        bank <- either (fail . show) pure (A.mkEditBankConfig A.defaultEditBankSpec)
        admission <- newTVarIO (A.newAdmission bank)
        cfg <- either (fail . show) pure (mkStorageConfig defaultQualified minHeadroomBytes)
        done <- newEmptyMVar
        let quietLogger = mkLogger defaultLogFilter (callbackSink (\_ -> pure ()))
            start = try (withStorageService (StoragePorts admission group quietLogger (seamFor probe) cfg) (\_ -> pure ())) >>= putMVar done
        withOwnedThreadOpening (forM_ gates (openGate . fst)) start $ \tid wait -> do
          -- a cancellation lands where the case holds the start (or the abort's join), then the hold is released
          forM_ gates $ \(g, cancelHere) -> do
            awaitReached g 1
            when cancelHere (throwTo tid UserInterrupt)
            openGate g
          wait
        r <- readMVar done
        report <- closeWorkerGroup group
        -- no worker thread is left live: none was still running when the group closed
        (name, length (reportDrained report)) `shouldBe` (name, 0)
        pure (name, either (\e -> show (e :: SomeException)) (const "started") r)
    -- a typed or thrown failure keeps its own error; a cancellation delivered during the start propagates
    forM_ results $ \(name, shown) -> (name, shown) `shouldSatisfy` \(_, t) -> t /= "started"
    forM_ [r | r@(n, _) <- results, n `elem` ["the second start fails", "the first start is refused", "the abort's join is cancelled"]] $ \(n, t) ->
      (n, t) `shouldSatisfy` \(_, x) -> "WorkerNotStarted" `isIn` x
  where
    isIn needle hay = any (\i -> take (length needle) (drop i hay) == needle) [0 .. length hay]
    startupCases :: [(String, Probe -> IO [(Gate, Bool)])]
    startupCases =
      [ ("the first start is refused", \p -> addRule p 1 (== OpWorkerStart 2) Throw >> pure [])
      , ("the second start fails", \p -> addRule p 1 (== OpWorkerStart 1) Throw >> pure [])
      , ("the first start is cancelled", \p -> (\g -> [(g, True)]) <$> addGate p (== OpWorkerStart 2))
      , ("the second start is cancelled", \p -> (\g -> [(g, True)]) <$> addGate p (== OpWorkerStart 1))
      , -- worker one is held as it stops (the abort's join waits for it) and the caller is cancelled there
        ("the abort's join is cancelled", \p -> do
            addRule p 1 (== OpWorkerStart 1) Throw
            g <- addGate p (== OpWorkerStop 2)
            pure [(g, True)])
      ]

-- ---------------------------------------------------------------------------
-- (D) every charge is released on every path

chargeClass :: Spec
chargeClass = describe "(D) every charge is released on every path" $ do
  it "retires a ticket discarded while its job runs, when the job finishes" $
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      g <- addGate (envProbe env) (\op -> case op of OpReadAt _ _ -> True; _ -> False)
      t <- submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo 5) 1 ReadProbe >>= either (fail . show) pure
      awaitReached g 1
      discardTicket (envSvc env) t
      openGate g
      waitDrain (serviceView (envSvc env) >>= \v -> check (svRecords v == 0))
      l <- A.ledgers <$> readTVarIO (envAdmission env)
      -- only the backing's own record is still charged
      (A.lgControlReserved l, A.lgCacheBacked l, A.lgStagingForeground l) `shouldBe` (backingRecordBytes, 0, 0)

  it "retires an opened backing's outcome nobody took when the service shuts down, and closes the backing" $ do
    baseline <- openFdCount
    withEnv $ \env -> do
      t <- submitOpen (envSvc env) ExplicitWork (OpenSpec (BC.pack (envDir env)) ident (hCfg h0)) >>= either (fail . show) pure
      bounded (atomically (awaitTicket (envSvc env) t))
    -- the environment's own check found the admission at zero; the descriptor is closed too
    openFdCount >>= (`shouldBe` baseline)

  it "never drops an eviction: a read that would need the owner's cache copies waits until the owner releases them" $
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      -- the owner caches a backed, unpinned copy that fills the cache account
      (grant, entry) <- atomically $ do
        a <- readTVar (envAdmission env)
        (gr, a') <- either (const (error "owner cache")) pure (A.reserve A.Foreground [A.CacheCredit (siArena ident) (48 * mib - 2048) A.Backed False] a)
        writeTVar (envAdmission env) a'
        pure (gr, firstEntry gr)
      t <- submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo 5) 1 ReadProbe >>= either (fail . show) pure
      -- a job that needs no credit, queued after it, is dispatched in a scheduling pass that offered the read first
      -- (explicit before maintenance) and refused it: when that job has finished the read was certainly considered
      noop <- submitGrowth (envSvc env) b (64 * mib) (64 * mib) >>= either (fail . show) pure
      awaitOutcome env noop >>= (`shouldBe` GrowthNoChange)
      -- the owner can SEE it must release cache: the view counts the queued jobs refused for want of an eviction
      (svWaitingForCache <$> view env) >>= (`shouldBe` 1)
      -- nothing evicted the owner's copy: it is still charged and the read has not been dispatched
      l <- A.ledgers <$> readTVarIO (envAdmission env)
      A.lgCacheBacked l `shouldSatisfy` (>= 48 * mib - 2048)
      v <- view env
      (svQueued v, svRunning v) `shouldBe` (1, 0)
      -- the owner releases its copy; the read goes
      atomically (modifyTVar' (envAdmission env) (\a -> either (const a) id (A.dropEntry entry a)))
      atomically (modifyTVar' (envAdmission env) (A.release grant))
      awaitOutcome env t >>= (`shouldSatisfy` \o -> case o of Pages _ -> True; _ -> False)
      (svWaitingForCache <$> view env) >>= (`shouldBe` 0)

  it "still wakes for the read that stays queued when another read waiting for the owner's cache copies is withdrawn" $
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      (grant, entry) <- atomically $ do
        a <- readTVar (envAdmission env)
        (gr, a') <- either (const (error "owner cache")) pure (A.reserve A.Foreground [A.CacheCredit (siArena ident) (48 * mib - 2048) A.Backed False] a)
        writeTVar (envAdmission env) a'
        pure (gr, firstEntry gr)
      withdrawn <- submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo 5) 1 ReadProbe >>= either (fail . show) pure
      kept <- submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo 6) 1 ReadProbe >>= either (fail . show) pure
      -- both reads have been offered and refused once a job that needs no credit, queued after them, has finished
      noop <- submitGrowth (envSvc env) b (64 * mib) (64 * mib) >>= either (fail . show) pure
      awaitOutcome env noop >>= (`shouldBe` GrowthNoChange)
      (svWaitingForCache <$> view env) >>= (`shouldBe` 2)
      -- one of them leaves the queue unfunded: the other is still waiting, and the worker idles on it
      cancelTicket (envSvc env) withdrawn >>= (`shouldBe` CancelledBeforeDispatch)
      awaitOutcome env withdrawn >>= (`shouldBe` Cancelled [])
      v <- view env
      (svQueued v, svRunning v) `shouldBe` (1, 0)
      -- the owner releases its copy: the read that stayed goes
      atomically (modifyTVar' (envAdmission env) (\a -> either (const a) id (A.dropEntry entry a)))
      atomically (modifyTVar' (envAdmission env) (A.release grant))
      awaitOutcome env kept >>= (`shouldSatisfy` \o -> case o of Pages _ -> True; _ -> False)
      (svWaitingForCache <$> view env) >>= (`shouldBe` 0)

  it "takes no new borrower of a closing backing, so a caller cannot hold the close open" $
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      done <- readJob' env b 5
      bounded (atomically (awaitTicket (envSvc env) done))
      g <- addGate (envProbe env) (\op -> case op of OpReadAt _ _ -> True; _ -> False)
      held <- readJob' env b 6
      awaitReached g 1
      closed <- newEmptyMVar
      withOwnedThreadOpening (openGate g) (closeBacking (envSvc env) b >>= putMVar closed) $ \_ wait -> do
        bounded (atomically (backingView (envSvc env) b >>= \v -> check (maybe False bvClosing v)))
        -- a finished outcome of the closing backing is refused, so nobody can keep borrowing while the close waits
        withOutcome (envSvc env) done pure >>= (`shouldSatisfy` isNothing')
        openGate g
        wait
      readMVar closed >>= (`shouldSatisfy` crClosed)
      _ <- pure held
      volumeLedgerClear env

  it "gives back exactly what a backing held of its volume after a failed give-back and a close" $
    withEnv $ \env -> do
      b <- openBacking env ident (hCfg h0)
      -- a growth that never published fails to release its extra: it stays pending, charged on the volume
      addRuleAfter (envProbe env) 1 1 isStat (OverAllocated (10 * mib))
      addRule (envProbe env) 1 (== OpSetFileLength (payloadBytes (hCfg h0))) (FailWith eio)
      _ <- submitGrowth (envSvc env) b (64 * mib) (128 * mib) >>= either (fail . show) pure >>= awaitOutcome env
      (sum . svReserved <$> view env) >>= (`shouldBe` (64 * mib + overPending))
      _ <- closeBacking (envSvc env) b
      volumeLedgerClear env

  it "returns the shared admission to exactly its starting figures after random sequences of submit, cancel, discard, take, close and shutdown" $ do
    let seeds = [1 .. 4 :: Int]
    reached <- newIORef []
    -- each environment's end shuts the service down and asserts the admission back at zero
    forM_ seeds $ \seed -> withEnv $ \env -> randomSequence env seed reached
    got <- readIORef reached
    putStrLn ("random sequences: " <> show (length seeds) <> " seeds of 36 operations, reached " <> show [r | r <- [minBound ..], r `elem` got])
    -- what these seeds must reach. Each is the sequence's own choice or an answer it waits for, whatever the workers do meanwhile:
    -- the cancel and the discard of an unfinished read are made while the gate still holds every read
    [r | r <- [minBound ..], r `notElem` got] `shouldBe` []

-- | What a random sequence did, seen in the service's answers. 'AskedForOutcome' is a take of a read's ticket, whose answer depends on
-- how far the workers are; 'TookOpened' is a take that delivered, of an open the sequence waited for.
data Reached
  = AcceptedExplicit
  | AcceptedCamera
  | AcceptedMaintenance
  | CancelledUnfinished
  | DiscardedUnfinished
  | AskedForOutcome
  | TookOpened
  | ClosedBacking
  deriving stock (Eq, Show, Enum, Bounded)

-- | A deterministic pseudo-random sequence of operations against one environment.
randomSequence :: Env -> Int -> IORef [Reached] -> IO ()
randomSequence env seed reached = do
  gate <- addGate (envProbe env) (\op -> case op of OpReadAt _ _ -> True; _ -> False)
  gen <- newIORef (fromIntegral seed * 2654435761 + 12345 :: Word64)
  tickets <- newIORef ([] :: [Ticket])
  backings <- newIORef ([] :: [Backing])
  let next :: Int -> IO Int
      next n = atomicModifyIORef' gen $ \g -> let g' = g * 6364136223846793005 + 1442695040888963407 in (g', fromIntegral ((g' `div` 65536) `mod` fromIntegral n))
      pick :: [x] -> IO (Maybe x)
      pick xs = if null xs then pure Nothing else (\i -> Just (xs !! i)) <$> next (length xs)
  b0 <- openBacking env ident (hCfg h0)
  writeIORef backings [b0]
  forM_ [1 .. 36 :: Int] $ \step -> do
    op <- next (8 :: Int)
    case op of
      0 -> submitSome next tickets backings ExplicitWork
      1 -> submitSome next tickets backings CameraWork
      2 -> submitSome next tickets backings MaintenanceWork
      3 -> readIORef tickets >>= pick >>= mapM_ (\t -> do
        answer <- cancelTicket (envSvc env) t
        when (answer `elem` [CancelledBeforeDispatch, CancelRequested]) (note CancelledUnfinished))
      4 -> readIORef tickets >>= pick >>= mapM_ (\t -> do
        finished <- atomically (pollTicket (envSvc env) t)
        discardTicket (envSvc env) t
        unless finished (note DiscardedUnfinished))
      5 -> readIORef tickets >>= pick >>= mapM_ (\t -> withOutcome (envSvc env) t pure >> note AskedForOutcome)
      6 -> do
        -- nothing may wait on a held read: the gate opens before a close or an open waits for the workers
        openGate gate
        bs <- readIORef backings
        when (length bs > 1) $ pick bs >>= mapM_ (\b -> do
          report <- closeBacking (envSvc env) b
          when (crClosed report) (note ClosedBacking)
          modifyIORef' backings (filter (/= b)))
        when (length bs <= 1 && step > 0) $ do
          r <- submitOpen (envSvc env) ExplicitWork (OpenSpec (BC.pack (envDir env)) ident2 (hCfg h0))
          forM_ r $ \t -> do
            bounded (atomically (awaitTicket (envSvc env) t))
            withOutcome (envSvc env) t (\o -> case o of Opened b _ -> modifyIORef' backings (b :) >> note TookOpened; _ -> pure ()) >>= void . pure
      _ -> when (step > 18) (openGate gate)
    checkInvariants env
  openGate gate
  -- every backing closed: the volume's reserved figures are back to their start, as the admission is at the end
  readIORef backings >>= mapM_ (closeBacking (envSvc env))
  volumeLedgerClear env
  where
    note r = modifyIORef' reached (r :)
    submitSome next tickets backings cls = do
      bs <- readIORef backings
      unless (null bs) $ do
        i <- next (length bs)
        page <- next 200
        r <- submitRead (envSvc env) (bs !! i) cls (hCfg h0) (PageNo (fromIntegral page)) 1 ReadProbe
        forM_ r $ \t -> do
          modifyIORef' tickets (t :)
          note (case cls of ExplicitWork -> AcceptedExplicit; CameraWork -> AcceptedCamera; MaintenanceWork -> AcceptedMaintenance)

firstEntry :: A.Grant -> A.EntryId
firstEntry g = case A.grantEntries g of
  e : _ -> e
  [] -> error "a grant with no cache entry"

readJob' :: Env -> Backing -> Word64 -> IO Ticket
readJob' env b n = submitRead (envSvc env) b ExplicitWork (hCfg h0) (PageNo n) 1 ReadProbe >>= either (fail . show) pure

isNothing' :: Maybe a -> Bool
isNothing' Nothing = True
isNothing' _ = False
