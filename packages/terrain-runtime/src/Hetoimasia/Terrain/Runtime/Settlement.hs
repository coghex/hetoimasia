-- | The adapter seam: how a host takes part in the service's arbitration.
--
-- A host (the Lua request endpoint of TRA-5, a test fixture) supplies an
-- 'Endpoint' with each request. The service stages work, tells the endpoint it
-- is ready, waits for the endpoint to be eligible, and then commits the content
-- change and the terminal 'Settlement' in one transaction that also decides
-- cancellation, the parent session's admission and the arena's closure. There
-- is one winner: after a commit, 'cancel' answers 'AlreadySettled'; after a
-- cancellation, nothing was committed.
--
-- The three endpoint operations are distinct. 'endpointReady' announces staged
-- work, 'endpointEligible' is the host's grant, and 'endpointSettle' is the
-- terminal delivery, run inside the arbitrating transaction so it is atomic
-- with the commit. Do not run an ordinary IO completion after a commit and call
-- that atomic. A host may prepare a staged answer's success ('endpointPrepare'):
-- the owner evaluates the host's pure work on it before the answer is staged,
-- and only the prepared settlement runs in the arbitrating transaction.
module Hetoimasia.Terrain.Runtime.Settlement
  ( -- * The seam
    Endpoint (..)
  , PreparedSettlement (..)
  , preparedSettle
  , Settlement (..)
  , CancelResult (..)
  , arrivalEndpoint

    -- * Admitting with an endpoint
  , openArenaWith
  , OpenOptions (..)
  , defaultOpenOptions
  , openArenaWithOptions
  , openGeneratedArenaWith
  , openGeneratedArenaWithOptions
  , ExactCorners (..)
  , openGeneratedArenaWithCorners
  , attachArenaWith
  , attachArenaFromWith
  , cellWith
  , columnWith
  , surfaceWith
  , removeWith
  , narrowWith
  , replaceWith
  , replacementRefusalSTM
  , knowledgeWith
  , regionsWith
  , editedWith
  , growWith
  , retryWith

    -- * Cancelling and retiring
  , cancel
  , retire
  , retireSTM
  , takeSTM
  , borrowHeldSTM
  , TakeOutcome (..)
  , releaseArenaLeaseSTM
  ) where

import Control.Concurrent.STM
import Control.Monad (void)
import Data.Int (Int64)
import Data.Maybe (isJust)
import Data.Text (Text)
import Hetoimasia.Terrain.Cell (Cell, Column (..), ZRange)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Runtime.Internal.Core
import Hetoimasia.Terrain.Runtime.Internal.Types
import Hetoimasia.Terrain.Runtime.Receipt (OperationId, ReceiptRequest)
import Hetoimasia.Terrain.Shape (CornerMask)
import Hetoimasia.Terrain.Source (SourceError (..), SourceLimits (..), SourceSpec, definitionHeaderBytes, materialRecordBytes, mkSource)
import Control.DeepSeq (NFData)
import Control.Exception (evaluate)
import Hetoimasia.Terrain.Cell (materialIdBytes)
import Hetoimasia.Terrain.Coordinate (TileCoord (..))
import Hetoimasia.Terrain.Generated (GeneratedSource, GeneratorSpec (..), statesAir, generatedHighest, generatedLowest, generatedMaterials, maxPackedChunkBytes, withGenerated)
import qualified Hetoimasia.Terrain.Residency as R
import Hetoimasia.Terrain.Runtime.Internal.Generation (logThrown, tryNonAsync)
import qualified Data.Text as Text
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.State (StoreConfig, StoreSpec (..), mkStoreConfig)

-- | The ordinary endpoint: always eligible, and settled into a box the caller
-- waits on. A second settlement is ignored.
arrivalEndpoint ∷ IO (Endpoint, TMVar Settlement)
arrivalEndpoint = do
  box <- newEmptyTMVarIO
  pure (Endpoint (pure ()) (pure True) (void . tryPutTMVar box) Nothing, box)

-- | Create a named arena with the service's own allowance ('configStore'): the request settles with the creator's lease. It is
-- 'openArenaWithOptions' with 'defaultOpenOptions'.
openArenaWith ∷ Service → Endpoint → Client → Text → SourceSpec → IO (Either Refused Request)
openArenaWith svc ep client name spec = openArenaWithOptions svc ep client name spec defaultOpenOptions

-- | Create a named arena with what the options name. An allowance the options name is validated by the rules of the service's
-- own ('mkStoreConfig': at least 64 MiB, a whole number of MiB, within the configured offset limit, with room for the protected
-- reserve beside the configured overhead), with the service's other store figures; one that can never be granted is refused
-- here, before admission ('RefusedInvalid'), so no request, name claim, credit or reservation exists. A valid one is the arena's
-- allowance from its reservation on, exactly as the service's own would be.
openArenaWithOptions ∷ Service → Endpoint → Client → Text → SourceSpec → OpenOptions → IO (Either Refused Request)
openArenaWithOptions svc ep client name spec options = case openStoreConfig svc options of
  Left why → pure (Left (RefusedInvalid why))
  Right store →
    atomically . admit svc ep $
      case mkSource (configSourceLimits (serviceConfig svc)) spec of
        Left err → SubOpenInvalid client (Definition err)
        Right source → SubOpen client name (RecipeSource source) RefuseExactCorners store

openGeneratedArenaWith ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Endpoint → Client → Text → GeneratorSpec m → IO (Either Refused Request)
openGeneratedArenaWith svc ep client name spec = openGeneratedArenaWithOptions svc ep client name spec defaultOpenOptions

-- | Create a named arena over the game's generator, as 'openArenaWithOptions' creates one over a recipe. Before admission, with
-- nothing of the game's: the options' allowance, then the chunk figure ('RefusedInvalid' when the service's limits give a chunk
-- less than 'maxPackedChunkBytes'). Then the specification is made here, on the caller's thread, in 'withGenerated''s own order,
-- and its definition counted against the source limits as a recipe's is ('definitionHeaderBytes', and for each declared material
-- 'materialRecordBytes' and its identifier's bytes). A specification refused, one that threw (its text goes to the log) or one
-- over the bytes is admitted to settle with its failure once its client is checked; a valid one is admitted as a recipe's open.
-- A specification made that states air below its lowest level is 'RefusedInvalid' for now: a surface read does not look below that
-- level yet. An exception of the 'SomeAsyncException' hierarchy propagates, and nothing is admitted.
openGeneratedArenaWithOptions ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Endpoint → Client → Text → GeneratorSpec m → OpenOptions → IO (Either Refused Request)
openGeneratedArenaWithOptions svc ep client name spec = openGeneratedArenaWithCorners svc ep client name spec RefuseExactCorners

-- | 'openGeneratedArenaWithOptions', saying whether edits of the arena may name exact corner contents
-- ('Hetoimasia.Terrain.Cell.CornerExact'). An arena opened with 'AcceptExactCorners' takes them in a replacement's cells and a
-- narrowing's observation, through every lease on it and for as long as it is open; any other refuses such a request whole. A service
-- that does not fund them ('configFundExactCorners') refuses the accepting open ('RefusedInvalid') before it evaluates anything
-- of the generator or looks at the name, and no request exists. Only a function arena has the choice: a recipe's never accepts them.
openGeneratedArenaWithCorners ∷ (Bounded m, Enum m, NFData m) ⇒ Service → Endpoint → Client → Text → GeneratorSpec m → ExactCorners → OpenOptions → IO (Either Refused Request)
openGeneratedArenaWithCorners svc ep client name spec exact options = case openStoreConfig svc options of
  Left why → pure (Left (RefusedInvalid why))
  Right store
    | R.limitChunkBytes (configLimits (serviceConfig svc)) < fromIntegral maxPackedChunkBytes →
        pure (Left (RefusedInvalid "the service's limits give a chunk less than the largest packed chunk"))
    -- an arena whose cells may hold exact corner contents is opened only by a service that set aside what they take
    | exact == AcceptExactCorners && not (configFundExactCorners (serviceConfig svc)) →
        pure (Left (RefusedInvalid "the service sets nothing aside for exact corner contents"))
    | otherwise → do
        made ← tryNonAsync (evaluate (withGenerated spec Left (Right . Made)) >>= either (pure . Left) (\(Made source) → Right (Made source) <$ forced source))
        case made of
          Left thrown → do
            logThrown (serviceLogger svc) "a generator's specification threw while an arena was opened" [("arena", name)] thrown
            admitted (Left (Generator SpecificationThrew))
          Right (Left refused) → admitted (Left (Generator (SpecificationRefused refused)))
          Right (Right (Made source))
            | statesAir source → pure (Left (RefusedInvalid "an arena cannot state air below its lowest level yet"))
            | total > toInteger limit → admitted (Left (Definition (DefinitionTooLarge total limit)))
            | otherwise → newTVarIO noGenChunks >>= admitted . Right . FunctionSource . GenSource source (genSkyLevel spec)
            where
              limit = limitDefinitionBytes (configSourceLimits (serviceConfig svc))
              total = toInteger definitionHeaderBytes + sum [toInteger (materialRecordBytes + materialIdBytes m) | m ← generatedMaterials source]
    where
      admitted = atomically . admit svc ep . either (SubOpenInvalid client) (\g → SubOpen client name g exact store)
  where
    -- every value of the specification the open uses is evaluated here, so none is first evaluated later elsewhere
    forced source = do
      mapM_ evaluate (generatedMaterials source)
      void (evaluate (generatedLowest source))
      void (evaluate (generatedHighest source))

-- | A source made by 'withGenerated', its brand hidden until the arena's chunks are made with it.
data Made = ∀ s. Made (GeneratedSource s)

-- | The store configuration an open's options give its arena: the service's own when they name no allowance.
openStoreConfig ∷ Service → OpenOptions → Either Text StoreConfig
openStoreConfig svc options = case openAllowanceBytes options of
  Nothing → Right (serviceStoreConfig svc)
  Just bytes → case mkStoreConfig (configStore (serviceConfig svc)) {specAllowanceBytes = bytes} of
    Left err → Left (Text.pack ("an allowance that can never be granted: " <> show err))
    Right store → Right store

-- | Obtain a lease on an existing arena of the same service, by name.
attachArenaWith ∷ Service → Endpoint → Client → Text → IO (Either Refused Request)
attachArenaWith svc ep client name = atomically (admit svc ep (SubAttach client name))

-- | Obtain a lease of this client on the arena a live creator lease of the same service holds. The source is validated when it is
-- admitted and again where the lease is issued: a lease of another service, or one that is not an owner lease, is refused
-- ('RefusedAuthority'); a source that was released, whose client ended or whose arena closed settles 'NotFound'. The new lease is never
-- an owner lease, whichever client asks: releasing it never closes the arena, and growth and retry through it are refused.
attachArenaFromWith ∷ Service → Endpoint → Client → ArenaLease → IO (Either Refused Request)
attachArenaFromWith svc ep client source = atomically (admit svc ep (SubAttachFrom client source))

-- | A cell read. Over a function arena whose stated levels hold the cell, its column's sky level is asked first, once, on the
-- caller's thread ('readWith').
cellWith ∷ Service → Endpoint → ArenaLease → TileCoord → IO (Either Refused Request)
cellWith svc ep lease tile@(TileCoord x y _) = readWith svc ep lease (Column x y) (SubCell lease tile)

-- | A column read, whose sky level is asked as a cell read's is. A range over the level limit, or one outside the extent, is
-- refused before anything of the game is called; a read that starts below the lowest level and reaches into the stated levels,
-- and that the levels below the lowest already take past the returned-run limit, settles 'TooManyRuns' at admission, as the kernel
-- answers it, and loads nothing.
columnWith ∷ Service → Endpoint → ArenaLease → Column → ZRange → IO (Either Refused Request)
columnWith svc ep lease column range = readWith svc ep lease column (SubColumn lease column range)

-- | A READ ASKS ITS OWN COLUMN'S SKY LEVEL only when admission would take it and its answer can depend on the level. It is first
-- submitted with no level asked, and one transaction refuses it, settles it, admits it as a read that needs no level, or finds
-- that it needs its level and writes nothing ('admitRead'). Only then is the level asked, on the caller's thread, once, and the
-- read submitted again with it, every check made anew: a refusal that only the chunks the level asks for decide is made there.
-- The call is the caller's own: no request exists while it runs, and nothing waits for it. A level outside the stated levels, or
-- a call that throws (its text goes to the log), is the read's failure, settled once closure and the lease are checked. An
-- exception of the 'SomeAsyncException' hierarchy propagates, and nothing is admitted.
readWith ∷ Service → Endpoint → ArenaLease → Column → (AskedSky → Submission) → IO (Either Refused Request)
readWith svc ep lease column submission =
  atomically (admitRead svc ep (submission SkyNotAsked)) >>= \case
    Right decided → pure decided
    Left generator → askSky svc generator column >>= maybe (skyFailed svc ep lease column) (atomically . admit svc ep . submission . SkyAsked)

-- | Ask the sky level of a column, on the caller's thread: 'Nothing' when the call throws, its text logged, or answers a level outside
-- the stated levels.
askSky ∷ Service → Generator → Column → IO (Maybe Int64)
askSky svc (GenSource source sky _) column =
  tryNonAsync (evaluate (sky column)) >>= \case
    Left thrown → do
      logThrown (serviceLogger svc) "a sky-level function threw while a read was formed" [("column", Text.pack (show column))] thrown
      pure Nothing
    Right level
      | level < toInteger (generatedLowest source) || level > toInteger (generatedHighest source) → pure Nothing
      | otherwise → pure (Just (fromInteger level))

-- | Settle a read whose column's sky level failed.
skyFailed ∷ Service → Endpoint → ArenaLease → Column → IO (Either Refused Request)
skyFailed svc ep lease column = atomically (admit svc ep (SubReadFailed lease (Generator (ColumnSkyFailed column))))

-- | A surface read. Over a function arena whose stated levels differ, its column's sky level is asked as a cell read's is
-- ('readWith'), after the refusals that need no function of the game; its whole demand, the column's levels from the one under
-- the stated lowest up to the sky level, is then admitted or refused at once.
surfaceWith ∷ Service → Endpoint → ArenaLease → Column → IO (Either Refused Request)
surfaceWith svc ep lease column = readWith svc ep lease column (SubSurface lease column)

removeWith ∷ Service → Endpoint → ArenaLease → TileCoord → Maybe Precondition → IO (Either Refused Request)
removeWith svc ep lease tile precondition = atomically (admit svc ep (SubRemove lease tile precondition))

-- | The conditional corner edit: clear corners of the solid the caller observed at a tile, while that cell is still current. Any live
-- lease of the arena, creator or attached, may submit it, with the authority and lifecycle outcomes of 'removeWith'. A pair that is no
-- narrowing (air, a corner solid of mask 0, a target that equals or adds to the observed corners) is
-- refused ('RefusedInvalid') before anything is admitted, as is an observation of exact corner contents in an arena not opened to accept
-- them; a well-formed pair whose cell is no longer the observed one in shape, material or fill, or whose precondition is stale, settles
-- 'StaleView' with nothing changed. So does an observation naming a material the arena does not hold: no cell of the arena is that one.
-- What is left keeps the material and fill of every corner the target keeps.
narrowWith ∷ Service → Endpoint → ArenaLease → TileCoord → Cell → CornerMask → Maybe Precondition → IO (Either Refused Request)
narrowWith svc ep lease tile expected target precondition = atomically (admit svc ep (SubNarrow lease tile expected target precondition))

-- | Replace one to three observed cells with their exact final cells, under an operation identity of the caller's. Every observed cell
-- is checked together with the revision, and whatever changes is published at one content revision, or nothing is; an entry whose cell
-- already is its final one may stand beside entries that change theirs. A third cell is taken only by an arena over a function that was opened to accept exact
-- corner contents, under limits that hold it ('Hetoimasia.Terrain.Runtime.inspectReplacementCeilingsSTM'); any other refuses the whole
-- request ('RefusedInvalid'), and does so before it answers that anything is busy. Any live lease of the arena may submit one, and is admitted or refused at
-- once. The arena's receipt table decides first: the receipt of this very request is delivered again, whatever has been edited
-- since; the identity held for another request settles 'IdentityConflict'; a request still in flight, and a fresh identity with
-- no free slot, are refused ('BusyReceipts'). A fresh request is refused if it is malformed, settles 'StaleView' unless its
-- incarnation, revision and every observed cell are the arena's now. Its cells may hold exact corner contents where the arena was opened
-- to accept them ('openGeneratedArenaWithCorners'); elsewhere such a request is refused whole, never answered with one material. Over a recipe arena, one that adds
-- solid and that the local detour test does not certify is prepared through the store's build of its closure, over as many
-- publications as that takes, and then commits like any other. Over a function arena no replacement is put to that test and none
-- seals; there one of three cells that changes any of them is prepared through a build of its own, which no reader sees before the
-- commit. Only a success keeps a receipt.
replaceWith ∷ Service → Endpoint → ArenaLease → OperationId → ReceiptRequest → IO (Either Refused Request)
replaceWith svc ep lease op request = atomically (admit svc ep (SubReplace lease op request))

-- | What is known of a cell (#661's known solid and known void), read from the arena's store at one
-- committed version and settled like any read: current while its content and knowledge revisions hold.
--
-- Over a function arena, a read admission would take and whose answer can depend on the sky has the levels of its tile's column and of
-- the four beside it asked as a cell read has its one ('readWith'): on the caller's thread, each once, with no request in being. The
-- first that fails is the read's failure, naming its column. The read is then admitted or refused at once for all it can need: its
-- cell and at most four chunks.
knowledgeWith ∷ Service → Endpoint → ArenaLease → TileCoord → IO (Either Refused Request)
knowledgeWith svc ep lease tile =
  atomically (admitRead svc ep (SubKnowledge lease tile SkiesNotAsked)) >>= \case
    Right decided → pure decided
    Left generator → asking generator [] (knowledgeColumns tile)
  where
    asking _ levels [] = atomically (admit svc ep (SubKnowledge lease tile (SkiesAsked (knowledgeSkies (reverse levels)))))
    asking generator levels (Nothing : columns) = asking generator (Nothing : levels) columns
    asking generator levels (Just column : columns) =
      askSky svc generator column >>= maybe (skyFailed svc ep lease column) (\level → asking generator (Just level : levels) columns)

-- | A regional terrain-and-knowledge snapshot of some regions (#690), built from one committed version
-- and settled labelled with its identities. Its borrow is the service's until the host takes it
-- ('retire' or 'retireSTM', which take it in the transaction that retires the result), then the host's
-- until it releases it ('Hetoimasia.Terrain.Runtime.releaseRegionBorrow').
regionsWith ∷ Service → Endpoint → ArenaLease → [RegionCoord] → IO (Either Refused Request)
regionsWith svc ep lease regions = atomically (admit svc ep (SubRegions lease regions))

-- | Whether each of some whole regions was edited, read from the store's marks at one committed
-- version and settled labelled with that version's content revision ('Hetoimasia.Terrain.Runtime.editedIn'). It admits with
-- a regional snapshot's bounds on the set and holds a command slot and a record, nothing more.
editedWith ∷ Service → Endpoint → ArenaLease → [RegionCoord] → IO (Either Refused Request)
editedWith svc ep lease regions = atomically (admit svc ep (SubEdited lease (isJust (endpointPrepare ep)) regions))

-- | The creator's growth of an arena's allowance to a size in bytes (requirement 9): equal is an
-- idempotent success, smaller settles @storage_size_not_increased@, larger becomes spendable only
-- when the storage backend has obtained it and the decision commits the cap with the result. A
-- size that can never be granted is refused before admission; an attached lease has no authority.
growWith ∷ Service → Endpoint → ArenaLease → Integer → IO (Either Refused Request)
growWith svc ep lease bytes = atomically (admit svc ep (SubGrow lease bytes))

-- | The creator's explicit retry of a paused arena: a bounded revalidation that clears only the
-- cause it verified gone, and never repeats a failed edit. On a ready arena it succeeds idempotently.
retryWith ∷ Service → Endpoint → ArenaLease → IO (Either Refused Request)
retryWith svc ep lease = atomically (admit svc ep (SubRetry lease))

-- | Cancel a request. If it has not settled, cancellation wins and nothing is
-- committed; if its commit won, this answers 'AlreadySettled' and cannot undo it.
cancel ∷ Service → Request → IO CancelResult
cancel svc request = atomically (cancelRequest svc request)

-- | Retire a settled request's accepted result, returning the credits it holds.
-- The ordinary 'Hetoimasia.Terrain.Runtime.await' does this itself.
retire ∷ Service → Request → IO ()
retire svc request = atomically (retireRequest svc request)

-- | 'retire' as a transaction, for a host whose own release of the request's result is made in one (the Lua host gives a request's credit back
-- in the transaction that takes the result or accounts its work, on whichever thread does): the retirement is then part of that release, never
-- left queued for a later call. The same function, writing the same state; it does nothing for a request that is not settled.
retireSTM ∷ Service → Request → STM ()
retireSTM = retireRequest

-- | Retire a settled request's accepted result and take what it hands over, in one transaction: a
-- regional snapshot's borrow ('Hetoimasia.Terrain.Runtime.requestRegionSnapshot') becomes the host's,
-- charged until the host releases it ('Hetoimasia.Terrain.Runtime.releaseRegionBorrow'), but only while
-- the request still owns it: a borrow released before the take (the request retired, its lease or client
-- ended, its arena or the service closed) is never handed over, and the take answers 'TakeReleased'. A host
-- uses a regional answer only on 'Taken', in the transaction that took it. Plain 'retireSTM' releases a
-- borrow nobody took instead. For any other settled result the two are the same and the take answers
-- 'Taken'.
takeSTM ∷ Service → Request → STM TakeOutcome
takeSTM = takeRequest

-- | Whether the service still holds a regional borrow charged to this request: while the request is pending, its result untaken, or
-- (when the request ended while its build read or its copies were being turned into the snapshot) until the owner's safe point. It is
-- what a host reads to prove its work on a regional request over: the borrow's charge is back, not only the request's own record. A borrow
-- the host took ('takeSTM') is the host's and is not held for the request.
borrowHeldSTM ∷ Service → Request → STM Bool
borrowHeldSTM = requestBorrowHeld

-- | 'Hetoimasia.Terrain.Runtime.releaseLease' as a transaction, for a host that gives a lease back from inside one (the Lua host does, for a
-- lease the service made for an open it then settled instead of publishing): the lease is released in that transaction and never left
-- queued for a later call. The same release, idempotent, and a lease of another service is refused.
releaseArenaLeaseSTM ∷ Service → ArenaLease → STM (Either Refused ())
releaseArenaLeaseSTM svc (ArenaLease tag lid)
  | tag /= serviceTag svc = pure (Left RefusedAuthority)
  | otherwise = Right <$> releaseLeaseSTM svc lid
