-- | THE ONE PUBLICATION DECISION of the backed terrain owner (TRA-22, requirement 3).
--
-- Every new committed root of every arena becomes authoritative here and nowhere else: a
-- removal, narrowing or replacement with its connection obligations, a private step of a replacement's closure build, a
-- discovery batch, a reclamation step and a creator's growth all pass 'decide'. It is ONE transaction that rechecks what the
-- publication assumes and, when every check holds, writes the forced new state, retires
-- the transaction's slot and its credits and delivers the request's result, all at once.
-- Whatever wins first wins entirely: a cancellation, a lease release, a close or the
-- parent session's end that commits before it leaves the old root, content, knowledge and
-- frontier authoritative; a decision that commits first makes every later cancellation
-- answer that the request was already settled.
--
-- == What is prepared BEFORE the decision, outside it
--
-- 'prepareDecision' builds the whole new state as values and forces them: the next 'Store'
-- (the pure 'publish' of the eligible transaction), the next authority and its checked
-- revision increments (requirement 6: content advances exactly when terrain changed,
-- knowledge exactly when knowledge changed, the store on every commit; none wraps), the
-- edit's answer and the cell's rebuilt resident segment, and a growth's answer. Any of
-- that which fails is refused there, as a defect, before anything is decided.
--
-- == What the decision does, in order
--
-- Reads and comparisons only (table (C) of the pull request lists each with where its
-- value was prepared):
--
-- 1. The service is running and the parent session admits.
-- 2. The arena is live, with the store identity the transaction was planned for.
-- 3. The arena's committed version is the plan's base, and its active transaction is
--    this one.
-- 4. For a request: it is still in the table, and its staging is still current.
-- 5. For a request: the host's 'endpointEligible'.
-- 6. For an edit: its content precondition still holds (@stale_view@).
-- 7. For an edit: each region it changes is still resident with the generation the rebuild was computed
--    over.
--
-- A private step of a closure build checks 1 to 4 and publishes the store alone, as a batch does: no reader, receipt or
-- host sees it, and the switch that does is an edit's decision with all seven.
--
-- Then the writes, none of which can fail on a state the checks admitted: the accounting
-- model's events (a refusal there is an accounting DEFECT: the transaction is abandoned
-- with 'throwSTM', nothing is written, and the owner ends supervised), the new store and
-- resident detail, the request's result, the release of the transaction's edit-bank
-- credits, the slot, and LAST the host's 'endpointSettle' (a callback that throws
-- abandons all of it). Nothing fallible, allocating beyond what the transaction holds,
-- native or Lua runs inside.
--
-- == What runs after
--
-- Nothing the publication depends on: the slot, the credits, the readmission of the
-- requests the commit superseded and the wake of every waiter are all inside the one
-- transaction, so there is no step after the commit that an asynchronous exception
-- could separate from it. Only diagnostics (a probe point, a log record) follow.
module Hetoimasia.Terrain.Runtime.Internal.Publish
  ( Decision (..)
  , DecisionFor (..)
  , EditedRegion (..)
  , Verdict (..)
  , prepareDecision
  , prepareGrowthDecision
  , checkedIncrements
  , decide
  ) where

import Control.Concurrent.STM
import Control.Exception (Exception)
import Control.Monad (forM_, unless, when)
import Data.List (sortOn)
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Word (Word64)
import qualified Hetoimasia.Terrain.Discovery as D
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Palette (Palette)
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Residency (ArenaId, RequestId, Revision (..))
import Hetoimasia.Terrain.Resident (Resident)
import Hetoimasia.Terrain.Runtime.Internal.Chain (chainCommitted, chainPlanValid, chainWantsChanged)
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Receipts (settleSlot)
import Hetoimasia.Terrain.Runtime.Internal.Types
import Hetoimasia.Terrain.Runtime.Receipt (EditReceipt (..))
import Hetoimasia.Terrain.Runtime.Storage.Internal.Service (PreparedGrowth, commitBackingGrowthSTM)
import Hetoimasia.Terrain.Runtime.Store.Internal.Admission (Grant)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (StoreIdentity)
import Hetoimasia.Terrain.Runtime.Store.Internal.Model
  ( ActiveView (..)
  , Published (..)
  , Store
  , TxnId
  , activeView
  , buildLive
  , commitGrowth
  , conditions
  , publish
  , storeConfig
  , storeHeader
  , storeIdentity
  , storeVersion
  , upkeepOwed
  )
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (Effects (..), Plan, plEffects, plIdentity, plWanted, pidBaseVersion)
import Hetoimasia.Terrain.Runtime.Store.Internal.State (cfgAllowanceBytes)

-- | Everything a publication writes, prepared and forced before the decision.
data Decision = Decision
  { decArena ∷ !ArenaId
  , decIdentity ∷ !StoreIdentity
  , decBase ∷ !Word64
  , -- | The transaction the publication ends ('Nothing' for a growth, which publishes no
    -- roots: its decision commits the cap with nothing active in the store).
    decTxn ∷ !(Maybe TxnId)
  , decNext ∷ !Store
  , -- | The authority once published.
    decAuthority ∷ !D.Authority
  , decFor ∷ !DecisionFor
  , -- | The plan's net change of the store's wanted chunks ('plWanted'); none for a growth.
    decWanted ∷ !Int
  }

-- | What the publication is for, with what it delivers.
data DecisionFor
  = -- | A whole-cell removal, a narrowing or a replacement with its obligations: the request and its precondition,
    -- the answer it settles with, each region it changes, and the rebuild (palette and resident detail).
    ForEdit !RequestId !(Maybe Precondition) !Answer ![EditedRegion] !Palette !Resident
  | -- | A discovery batch, a reclamation step or the end of a build nobody wants: no request, no settlement.
    ForBatch
  | -- | A private step of this request's closure build: the store alone.
    ForPrivate !RequestId
  | -- | A creator's growth: the backend's prepared extra range is committed with the
    -- store's cap and the request's answer.
    ForGrowth !RequestId !PreparedGrowth !GrowAnswer

-- | One region an edit changes: the generation its rebuild was computed over, the bytes the edit adds to the region's
-- charge and the room the charge then has beyond the detail ('chargeEdit').
data EditedRegion = EditedRegion !RegionCoord !Word64 !Word64 !Word64

-- | How a decision ended. Only 'Committed' wrote anything.
data Verdict
  = -- | Published: the new roots, revisions and result are authoritative together.
    Committed !D.Authority
  | -- | A private step was published: no content, knowledge or result changed.
    Checkpointed
  | -- | A cancellation, a release, a close, the arena's end or the service's closing won:
    -- nothing was written; the holder drains and ends.
    LostToEnd
  | -- | The host is not (or no longer) eligible: nothing was written; the holder aborts
    -- without a write and waits again, holding no slot.
    NotEligible
  | -- | The request's staging no longer holds (the content moved): nothing was written;
    -- the holder aborts and the request is staged again.
    StagingMoved
  | -- | The arena paused while the transaction ran, and its kind of work does not publish while it
    -- is paused (see 'permittedWhilePaused'): nothing was written; the holder aborts.
    PausedFirst
  deriving stock (Eq, Show)

-- | A defect found inside the decision: the accounting model refused an event the checks
-- admitted. It abandons the whole transaction (nothing written) and ends the owner.
newtype DecisionDefect = DecisionDefect Text
  deriving stock (Show)

instance Exception DecisionDefect

-- | The revision rule (requirement 6), checked BEFORE the decision against the authority
-- the plan was made on: content advances by exactly one when the plan changes terrain and
-- not otherwise, knowledge likewise, the store by exactly one on every commit, the arena
-- never changes, and nothing wraps (an increment past the last value is refused here; #661
-- refuses it at staging first).
checkedIncrements ∷ D.Authority → Effects → Either Text D.Authority
checkedIncrements base effects = do
  let next = effAuthority effects
      step what before after changed
        | after == before && not changed = Right ()
        | changed && before /= maxBound && after == before + 1 = Right ()
        | otherwise = Left (Text.pack (what <> " revision " <> show before <> " -> " <> show after <> " for a plan that " <> (if changed then "changes" else "does not change") <> " it"))
      rev (Revision n) = n
  when (D.authArena next /= D.authArena base) (Left "a plan names another incarnation")
  step "content" (rev (D.authContent base)) (rev (D.authContent next)) (effTerrain effects)
  step "knowledge" (rev (D.authKnowledge base)) (rev (D.authKnowledge next)) (effKnowledge effects)
  step "store" (rev (D.authStore base)) (rev (D.authStore next)) True
  Right next

-- | Build the decision's writes from an eligible transaction, outside any transaction, and
-- check them. The caller forces the result before it decides.
prepareDecision ∷ ArenaId → Store → TxnId → Plan → DecisionFor → Either Text Decision
prepareDecision aid store tid plan for = do
  (published, next) ← either (Left . Text.pack . ("the store refused to publish an eligible transaction: " <>) . show) Right (publish tid store)
  _ ← checkedIncrements (D.hAuthority (storeHeader store)) (pubEffects published)
  unless (D.hAuthority (storeHeader next) == effAuthority (pubEffects published)) (Left "the published header is not the plan's authority")
  Right
    Decision
      { decArena = aid
      , decIdentity = storeIdentity store
      , decBase = pidBaseVersion (plIdentity plan)
      , decTxn = Just tid
      , decNext = next
      , decAuthority = effAuthority (plEffects plan)
      , decFor = for
      , decWanted = plWanted plan
      }

-- | Build a growth's decision: the store with its larger allowance committed ('commitGrowth',
-- which clears only a capacity pause), and its answer.
prepareGrowthDecision ∷ ArenaId → Store → RequestId → PreparedGrowth → Either Text Decision
prepareGrowthDecision aid store rid prepared = do
  next ← either (Left . Text.pack . ("the store refused to commit an obtained growth: " <>) . show) Right (commitGrowth store)
  Right
    Decision
      { decArena = aid
      , decIdentity = storeIdentity store
      , decBase = storeVersion store
      , decTxn = Nothing
      , decNext = next
      , decAuthority = D.hAuthority (storeHeader store)
      , decFor = ForGrowth rid prepared (GrowAnswer aid (cfgAllowanceBytes (storeConfig next)) True)
      , decWanted = 0
      }

-- | THE decision. One transaction; see the module header for what it checks and writes.
-- The owner calls it masked, with the decision forced.
decide ∷ Service → Maybe Grant → Decision → STM Verdict
decide svc credit dec = do
  open ← sessionOpen (serviceAdmission svc)
  st ← readSt svc
  let aid = decArena dec
  case Map.lookup aid (stateArenas st) of
    _ | statePhase st /= Running || not open → pure LostToEnd
    Nothing → pure LostToEnd
    Just arena
      | storeIdentity (arenaStore arena) /= decIdentity dec → pure LostToEnd
      | storeVersion (arenaStore arena) /= decBase dec || fmap avId (activeView (arenaStore arena)) /= decTxn dec →
          throwSTM (DecisionDefect "the committed store is not the base of the transaction the owner holds")
      -- EVERY PUBLICATION OF A PAUSED ARENA IS CHECKED HERE: ordinary history never publishes after
      -- a pause, whatever was in flight when it was recorded
      | Just task ← stateSlot st
      , not (permittedWhilePaused (slotWork task) arena) →
          pure PausedFirst
      | otherwise → case decFor dec of
          -- a reveal chain's plan publishes only while its work holds: an ask dropped, a chunk that failed or a staging's chunk
          -- that left memory loses it, and the holder drains
          ForBatch
            | maybe False slotChain (stateSlot st)
            , not (chainPlanValid st aid) →
                pure LostToEnd
          ForBatch → do
            commitStore Nothing []
            -- a plan of a function arena's reveal chain: its staging and what is known of the wanted chunks change with the store
            -- a function arena's store counts its wanted chunks by every commit's effects; only the chain's own plan ends its work
            when (isJust (arenaGenerator arena)) $ do
              chainWantsChanged svc aid (decWanted dec)
              when (maybe False slotChain (stateSlot st)) (chainCommitted svc aid)
            -- a published maintenance transaction is the prerequisite its arena's other work waited for, once there is room for an edit
            when (maybe False ((`elem` [SlotReclaim, SlotAbandon]) . slotWork) (stateSlot st) && not (upkeepOwed (decNext dec))) $
              modifySt svc (\s → s {stateNeedsMaintenance = Set.delete aid (stateNeedsMaintenance s)})
            -- a batch that ends a build holds the arena's discovery while the request's next build is live
            when (fmap slotWork (stateSlot st) == Just SlotDiscovery && buildLive (arenaStore arena) && not (buildLive (decNext dec))) $
              modifySt svc (\s → s {stateArenas = Map.adjust (\a → a {arenaClosure = fmap (\c → c {closureOvertaken = True}) (arenaClosure a)}) aid (stateArenas s)})
            -- a batch that publishes past a staged replacement of three cells may have cost it its build, or the room to begin one: it is
            -- the last to pass it while its host is eligible
            when (fmap slotWork (stateSlot st) == Just SlotDiscovery) $ do
              let passed = Set.fromList [r | (r, q) ← Map.toList (stateRequests st), reqArena q == Just aid, threeCells (reqCmd q), StagedPhase _ ← [reqPhase q]]
              unless (Set.null passed) $
                modifySt svc (\s → s {stateArenas = Map.adjust (\a → a {arenaPassed = Set.union passed (Set.filter (`Map.member` stateRequests s) (arenaPassed a))}) aid (stateArenas s)})
            -- the room a request waits for is that request's work, no turn of internal work's
            slotDone (fmap slotWork (stateSlot st) /= Just SlotRoom)
            markFreed svc
            pure (Committed (decAuthority dec))
          ForPrivate rid → case Map.lookup rid (stateRequests st) of
            Just asked | not (isDone asked) →
              if not (stagedCurrent rid asked arena)
                then pure StagingMoved
                else do
                  commitStore Nothing []
                  let overtaken = maybe False (\c → closureOwner c == rid && closureOvertaken c) (arenaClosure arena)
                  modifySt svc (\s → s {stateArenas = Map.adjust (\a → a {arenaClosure = Just (Closure rid overtaken False)}) aid (stateArenas s)})
                  slotDone False
                  markFreed svc
                  pure Checkpointed
            _ → pure LostToEnd
          ForEdit rid precondition answer edited palette resident → case Map.lookup rid (stateRequests st) of
            Nothing → pure LostToEnd
            Just asked
              | not (stagedCurrent rid asked arena) → pure StagingMoved
              | otherwise → do
                  eligible ← endpointEligible (reqEndpoint asked)
                  if not eligible
                    then pure NotEligible
                    else
                      -- THE HOST'S CALLBACK RAN IN THIS TRANSACTION and may have released the lease, ended the client, acknowledged a
                      -- receipt or closed the arena: everything below is decided on the state as it stands now, never on what was
                      -- read before the callback
                      afterGrant rid >>= \case
                        Nothing → pure LostToEnd
                        Just (now, req, cur)
                          | not (stagedCurrent rid req cur) → pure StagingMoved
                          | editIsStale req precondition cur → do
                              -- the precondition no longer holds: the removal settles stale_view with nothing
                              -- changed; the transaction is the holder's to abort (it publishes nothing)
                              terminateWith False svc rid (Failed StaleView)
                              pure LostToEnd
                          | otherwise → do
                              forM_ edited $ \(EditedRegion region generation _ _) →
                                unless (regionGeneration now aid region == Just generation) $
                                  throwSTM (DecisionDefect "an edited region changed between the rebuild and the decision")
                              let content = D.authContent (decAuthority dec)
                              -- every region of the edit changes at the one revision
                              case (reqCmd req, edited) of
                                (CReplace {}, _) → modelEvent (R.ReplacementCommitted rid content 0 [(region, growth) | EditedRegion region _ growth _ ← edited])
                                (_, [EditedRegion _ _ growth _]) → modelEvent (R.RemovalCommitted rid content 0 growth)
                                _ → throwSTM (DecisionDefect "a removal or a narrowing changes one region")
                              -- the commit is backed already: each region's detail is a cache again at once, with no
                              -- transfer and no duplicate (requirement 6: offload needs no new authoritative write)
                              forM_ edited $ \(EditedRegion region _ _ _) → do
                                modelEvent (R.BeginHandoff aid region 0)
                                modelEvent (R.HandoffConfirmed aid region)
                              -- THE RECEIPT COMMITS WITH THE EXCHANGE: the slot the request reserved is settled with the answer this
                              -- transaction delivers, in this same write of the arena. A slot that is not this request's reservation is
                              -- an accounting defect: nothing is written.
                              receipts ← case (reqReceipt req, answer) of
                                (Just claim, AReplaced committed) →
                                  case settleSlot rid claim (EditReceipt (replacedIncarnation committed) (replacedRevision committed) (replacedChanged committed)) (arenaReceipts cur) of
                                    Nothing → throwSTM (DecisionDefect "a committed edit's receipt slot is not its reservation")
                                    Just table → pure (Just table)
                                (Just _, _) → throwSTM (DecisionDefect "a receipted edit settles with an answer that is no replacement's")
                                (Nothing, _) → pure Nothing
                              commitStore receipts [(edited, palette, resident)]
                              modifySt svc (\s → s {stateRequests = Map.insert rid (settledEdit req) (stateRequests s)})
                              readmitSuperseded aid rid
                              slotDone False
                              markFreed svc
                              endpointSettle (reqEndpoint req) (Succeeded answer)
                              pure (Committed (decAuthority dec))
          ForGrowth rid prepared answer → case Map.lookup rid (stateRequests st) of
            Nothing → pure LostToEnd
            Just asked → do
              eligible ← endpointEligible (reqEndpoint asked)
              if not eligible
                then pure NotEligible
                else
                  afterGrant rid >>= \case
                    Nothing → pure LostToEnd
                    Just (_, req, cur) → do
                      commitBackingGrowthSTM (serviceStorage svc) (arenaBacking cur) prepared >>= \case
                        Left failure → throwSTM (DecisionDefect (Text.pack ("the backend refused the cap of a prepared growth: " <> show failure)))
                        Right () → pure ()
                      commitStore Nothing []
                      releaseReq svc rid req
                      slotDone False
                      markFreed svc
                      endpointSettle (reqEndpoint req) (Succeeded (AGrown answer))
                      pure (Committed (decAuthority dec))
  where
    modelEvent event =
      applyEvent svc event >>= \case
        Left refusal → throwSTM (DecisionDefect (Text.pack ("the accounting model refused " <> show event <> ": " <> show refusal)))
        Right _ → pure ()
    shrinkage rooms (EditedRegion region _ _ room) = keepCredit region room rooms
    -- the new store, and for a removal the rebuilt detail, in one write; a fault record is kept only
    -- while its condition still pauses the new store (a growth's commit clears capacity). Only the fields a publication owns are
    -- written, onto the arena as it stands: a host callback that ran in this transaction may have changed another (its receipts), and
    -- a whole arena captured before it would put that back.
    commitStore receipts rebuilt =
      modifySt svc $ \s →
        s
          { -- no edit is admitted before maintenance has made room for the largest one
            stateNeedsMaintenance = (if upkeepOwed (decNext dec) then Set.insert (decArena dec) else id) (stateNeedsMaintenance s)
          , stateArenas =
              Map.adjust
                ( \cur →
                    ( case rebuilt of
                        [(edited, palette, resident)] → cur {arenaStore = decNext dec, arenaPalette = palette, arenaResident = resident, arenaShrunk = foldl' shrinkage (arenaShrunk cur) edited, arenaGeneration = bumpGeneration (arenaGeneration cur), arenaClosure = Nothing, arenaPassed = Set.empty}
                        _ → cur {arenaStore = decNext dec}
                    )
                      { arenaFaults = Map.filterWithKey (\c _ → c `elem` conditions (decNext dec)) (arenaFaults cur)
                      , arenaReceipts = fromMaybe (arenaReceipts cur) receipts
                      }
                )
                (decArena dec)
                (stateArenas s)
          }
    -- what is still there after a host callback of this transaction: the state, the request and the arena, with the store the
    -- publication was prepared for (the callback may have settled the request, released a lease or closed the arena)
    afterGrant rid = do
      now ← readSt svc
      open' ← sessionOpen (serviceAdmission svc)
      pure $ case (Map.lookup rid (stateRequests now), Map.lookup (decArena dec) (stateArenas now)) of
        (Just req, Just cur)
          | statePhase now == Running
          , open'
          , storeIdentity (arenaStore cur) == decIdentity dec
          , storeVersion (arenaStore cur) == decBase dec
          , fmap avId (activeView (arenaStore cur)) == decTxn dec →
              Just (now, req, cur)
        _ → Nothing
    -- the slot ends with the publication, and its credits return in the same transaction
    slotDone internal = do
      ending ← stateSlot <$> readSt svc
      forM_ credit $ \g → modifyTVar' (serviceEditBank svc) (releaseCredit g)
      modifySt svc $ \s →
        s
          { stateSlot = Nothing
          , stateExplicitRun = if internal then 0 else stateExplicitRun s + 1
          }
      -- AN EDIT'S HAND ENDS WITH ITS PLAN'S TRANSACTION, in the publication that takes its slot away: the plan keeps no ground
      forM_ ending (endSlotHand svc)
    -- the edit is stale on the arena as it is now, decided by the one function the staged-effect query answers by
    editIsStale req precondition arena = case reqPhase req of
      StagedPhase sg | Just effect <- editEffect (reqCmd req) (stagedWork sg) (decArena dec) arena → effect == EditStale
      _ → preconditionStale (decArena dec) arena precondition
    stagedCurrent rid req arena = case reqPhase req of
      StagedPhase sg → stagedRevision sg == arenaRevision arena && not (storeMoved rid arena (stagedWork sg))
      Waiting → False
      Announced → False
      Done → False
      -- a staged read is current while the content revision it was read at holds; a regional snapshot, never computed again, always is
      phase → maybe False (maybe True ((== arenaRevision arena) . fst) . readRevisions) (stagedReadOf phase)
    -- every other pending removal of the arena, and every read that lost its staging to the
    -- commit, is admitted again at the new revision (as the baseline commit did)
    readmitSuperseded aid rid = do
      after ← readSt svc
      let others =
            [ r
            | (r, q) ← sortOn (reqSeq . snd) (Map.toList (stateRequests after))
            , r /= rid
            , reqArena q == Just aid
            , case reqPhase q of Done → False; _ → True
            , case reqCmd q of CRemove {} → True; CNarrow {} → True; CReplace {} → True; CCell {} → True; CColumn {} → True; CSurface {} → True; CGeneratedSurface {} → True; CKnowledge {} → True; CGeneratedKnowledge {} → True; _ → False
            ]
      -- a surface read starts over with the whole demand of its first admission ('restartSurfaceSTM')
      forM_ others (\r → restartSurfaceSTM svc r >> readmitSTM svc r)
      -- a regional copy is of the version it pinned, whatever commits: only its ask is made again, where the commit ended the work
      -- that was loading one of its chunks
      forM_ [r | (r, q) ← sortOn (reqSeq . snd) (Map.toList (stateRequests after)), reqArena q == Just aid, CRegions {} ← [reqCmd q], reqModel q, not (all (chunkHeld after aid . R.demandRegion) (reqDemand q))] (askCopyAgainSTM svc)
    regionGeneration st aid region =
      case [R.regionGeneration r | r ← R.modelRegions (stateModel st), R.regionArena r == aid, R.regionCoord r == region] of
        g : _ → Just g
        [] → Nothing
