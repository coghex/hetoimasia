-- | Validated residency limits. The constructor of 'Limits' is private: the
-- only ways to a value are 'mkLimits' and 'defaultLimits', so a limit that is
-- zero, unrepresentable or inconsistent never reaches the model, and a client
-- cannot rewrite a validated figure with record-update syntax.
--
-- Capacity is guaranteed by configuration, not decided per request. The limits
-- carry the request caps (regions per query and per camera demand, and the cell
-- extent of a region that may ever be loaded), and 'mkLimits' refuses a
-- configuration whose banks cannot hold the worst-case footprint of the largest
-- admissible request of every kind (see 'minimumBytes'). A request within the
-- caps is therefore never invalid for lack of capacity; shortage is only ever
-- busy.
module Hetoimasia.Terrain.Internal.Residency.Limits
  ( Bank (..)
  , Slot (..)
  , allBanks
  , allSlots
  , LimitsSpec (..)
  , LimitField (..)
  , LimitError (..)
  , Limits
  , mkLimits
  , defaultLimits
  , fundExactCorners
  , limitsFundExactCorners
  , limitCeiling
  , limitBytes
  , limitSlot
  , limitQueryRegions
  , limitExtent
  , limitExplicitStagingBytes
  , limitEditCells
  , limitEditChunkCells
  , limitExactEditCells
  , limitExactEditChunkCells
  , limitCameraRegionStagingBytes
  , limitExplicitResidentBytes
  , limitHoldRegions
  , limitCameraRegions
  , limitRegionStoredBytes
  , limitExactRegionStoredBytes
  , limitAgingQuanta
  , limitChunkBytes
  , minimumBytes
  , explicitMinimumBytes
  , regionStoredBytes
  ) where

import Data.Word (Word64)
import Hetoimasia.Terrain.Internal.Residency.Coverage
  ( cellsScratchBytes
  , commandRecordBytes
  , descriptionBytes
  , exactColumnStoredBytes
  , exactRemovalStagingBytes
  , holdRecordBytes
  , interestRecordBytes
  , loadRunsBytes
  , regionColumnReserveBytes
  , regionMetadataBytes
  , regionSegmentReserveBytes
  , regionSegmentStoredBytes
  , removalResidentGrowthBytes
  , exactEditResidentGrowthBytes
  , removalRetainedBytes
  , removalStagingBytes
  )
import Hetoimasia.Terrain.Changes (maxReplacedCells)
import Hetoimasia.Terrain.Generated (maxPackedChunkBytes)
import Hetoimasia.Terrain.Segment (maxSegmentLevels)

-- | The three service-wide byte banks. Each cost category the model charges
-- belongs to exactly one of them (see "Hetoimasia.Terrain.Residency").
data Bank
  = -- | Region and segment metadata, packed detail payload and sparse indexes.
    ResidentBank
  | -- | Retained session edits.
    EditBank
  | -- | Scratch, request bookkeeping, camera descriptions and temporary duplicates.
    StagingBank
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The three counted slots.
data Slot
  = -- | Internal load jobs.
    LoadJobSlot
  | -- | Accepted, unsettled terrain commands.
    CommandSlot
  | -- | Pinned CPU view revisions, counted per view.
    ViewPinSlot
  deriving stock (Eq, Ord, Show, Enum, Bounded)

allBanks ∷ [Bank]
allBanks = [minBound .. maxBound]

allSlots ∷ [Slot]
allSlots = [minBound .. maxBound]

-- | Unvalidated limits, as a caller states them. Every field is an 'Integer'
-- so that an unrepresentable figure is refused by name instead of wrapping.
data LimitsSpec = LimitsSpec
  { specResidentBytes ∷ !Integer
  , specEditBytes ∷ !Integer
  , specStagingBytes ∷ !Integer
  , specLoadJobs ∷ !Integer
  , specQueuedCommands ∷ !Integer
  , specPinsPerView ∷ !Integer
  , specAgingQuanta ∷ !Integer
  , -- | The most regions an explicit query may name (the approved 8,192-level
    -- column spans up to 257). Load-job slots are taken at dispatch, so a query
    -- may name more regions than there are slots.
    specQueryRegions ∷ !Integer
  , -- | The cells of a region that may ever be loaded: columns @x < specExtentX@,
    -- rows @y < specExtentY@ and levels @z < specExtentZ@ (at most the region's
    -- 16, 16 and 32). A request naming a cell outside the extent is invalid from
    -- every state. This is the storage format's maximum per-region cost, so a
    -- region's footprint is bounded whatever sequence of requests loads it.
    specExtentX ∷ !Integer
  , specExtentY ∷ !Integer
  , specExtentZ ∷ !Integer
  , -- | The most regions one borrower or publication hold may name, zero for none.
    -- A held region is charged at its stored maximum, and the resident bank must hold
    -- that many at the maximum beside the explicit minimum.
    specHoldRegions ∷ !Integer
  , -- | The structural maximum of a view's stored camera description, in regions, zero
    -- to disable the camera (every description is then withdrawn).
    -- A longer description is truncated in priority order and the remainder
    -- reported; it is never refused.
    specCameraRegions ∷ !Integer
  , -- | The most one region's generated chunk may be, in bytes ('maxPackedChunkBytes' by default), zero when no
    -- arena holds chunks, as a hold cap of zero means no holds. A held chunk is charged to the resident bank at its
    -- packed bytes, and a job that loads one reserves this figure in the resident bank and in staging.
    specChunkBytes ∷ !Integer
  }
  deriving stock (Eq, Show)

-- | The field a refusal names.
data LimitField
  = FieldResidentBytes
  | FieldEditBytes
  | FieldStagingBytes
  | FieldLoadJobs
  | FieldQueuedCommands
  | FieldPinsPerView
  | FieldAgingQuanta
  | FieldQueryRegions
  | FieldExtentX
  | FieldExtentY
  | FieldExtentZ
  | FieldHoldRegions
  | FieldCameraRegions
  | FieldChunkBytes
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | Why a limit was refused. A permanently invalid limit is never clamped.
data LimitError
  = -- | The limit is zero or negative: no request could ever fit it.
    LimitNotPositive !LimitField !Integer
  | -- | The limit exceeds 'limitCeiling' (or, for an extent, the region's size)
    -- and cannot be represented with room for checked arithmetic.
    LimitUnrepresentable !LimitField !Integer
  | -- | A bank is smaller than the worst-case footprint of the largest admissible
    -- request: the bank, the bytes that footprint needs and the bytes configured.
    -- The shortfall is the difference.
    BankBelowMinimum !Bank !Integer !Integer
  deriving stock (Eq, Show)

-- | A validated set of limits.
data Limits = Limits
  { lResident ∷ !Word64
  , lEdit ∷ !Word64
  , lStaging ∷ !Word64
  , lJobs ∷ !Word64
  , lCommands ∷ !Word64
  , lPins ∷ !Word64
  , lAging ∷ !Word64
  , lQuery ∷ !Word64
  , lExtent ∷ !(Int, Int, Int)
  , lExplicitStaging ∷ !Word64
  , lExplicitResident ∷ !Word64
  , lHold ∷ !Word64
  , lCamera ∷ !Word64
  , -- | The most cells one edit may write under these limits: the most, of 'maxReplacedCells', the explicit reserve holds.
    lEditCells ∷ !Word64
  , -- | The most cells an edit that asks for a chunk may write: none under a chunk figure of zero.
    lEditChunkCells ∷ !Word64
  , -- | The same two for an edit of an arena whose cells may hold exact corner contents.
    lExactEditCells ∷ !Word64
  , lExactEditChunkCells ∷ !Word64
  , lChunk ∷ !Word64
  , -- | Whether the reserves cover arenas whose cells hold exact corner contents ('fundExactCorners').
    lExact ∷ !Bool
  }
  deriving stock (Eq, Show)

-- | The largest accepted limit, @2^40@. Every sum the model forms is of a few
-- terms bounded by limits and counts, so it stays far below @2^64@ and is
-- additionally computed with checked arithmetic.
limitCeiling ∷ Integer
limitCeiling = 2 ^ (40 ∷ Int)

-- | Validate a specification. The first refused field, in declaration order, is
-- reported, then the first bank below its minimum (resident, edit, staging) and
-- the load jobs. A limit smaller than any single unit charge is refused here
-- (the bank would be below the minimum), never per request, and never clamped.
mkLimits ∷ LimitsSpec → Either LimitError Limits
mkLimits = mkLimitsFor Ordinary

-- | Which cells the reserves are worked out for: ordinary ones, or either those or exact corner contents, the larger each time.
data Detail = Ordinary | EitherDetail
  deriving stock (Eq)

mkLimitsFor ∷ Detail → LimitsSpec → Either LimitError Limits
mkLimitsFor detail spec = do
  resident ← check FieldResidentBytes limitCeiling (specResidentBytes spec)
  edit ← check FieldEditBytes limitCeiling (specEditBytes spec)
  staging ← check FieldStagingBytes limitCeiling (specStagingBytes spec)
  jobs ← check FieldLoadJobs limitCeiling (specLoadJobs spec)
  commands ← check FieldQueuedCommands limitCeiling (specQueuedCommands spec)
  pins ← check FieldPinsPerView limitCeiling (specPinsPerView spec)
  aging ← check FieldAgingQuanta limitCeiling (specAgingQuanta spec)
  query ← check FieldQueryRegions limitCeiling (specQueryRegions spec)
  ex ← checkInt FieldExtentX 16 (specExtentX spec)
  ey ← checkInt FieldExtentY 16 (specExtentY spec)
  ez ← checkInt FieldExtentZ 32 (specExtentZ spec)
  hold ← checkNonNegative FieldHoldRegions limitCeiling (specHoldRegions spec)
  camera ← checkNonNegative FieldCameraRegions limitCeiling (specCameraRegions spec)
  chunk ← checkNonNegative FieldChunkBytes limitCeiling (specChunkBytes spec)
  mapM_ (atLeast spec) allBanks
  -- The cap of an edit that asks for no chunk is decided from the reserves worked out with no chunk: it can take the
  -- unkept chunks of its own regions, so it never has to make room beside one. An edit that asks meets a second cap.
  -- An ordinary arena's caps are worked out from the ordinary figures alone, whatever else the reserves cover.
  pure (Limits resident edit staging jobs commands pins aging query (fromInteger ex, fromInteger ey, fromInteger ez) (fromInteger (explicitMinimumFor detail spec StagingBank)) (fromInteger (explicitMinimumFor detail spec ResidentBank)) hold camera (editCells Ordinary spec edit) (editChunkCells Ordinary spec edit) (editCells detail spec edit) (editChunkCells detail spec edit) chunk (detail == EitherDetail))
  where
    check field top n
      | n <= 0 = Left (LimitNotPositive field n)
      | n > top = Left (LimitUnrepresentable field n)
      | otherwise = Right (fromInteger n)
    checkNonNegative field top n
      | n < 0 = Left (LimitNotPositive field n)
      | n > top = Left (LimitUnrepresentable field n)
      | otherwise = Right (fromInteger n)
    checkInt ∷ LimitField → Integer → Integer → Either LimitError Integer
    checkInt field top n
      | n <= 0 = Left (LimitNotPositive field n)
      | n > top = Left (LimitUnrepresentable field n)
      | otherwise = Right n
    atLeast sp bank =
      let needed = minimumFor detail sp bank
          have = case bank of
            ResidentBank → specResidentBytes sp
            EditBank → specEditBytes sp
            StagingBank → specStagingBytes sp
       in if needed > have then Left (BankBelowMinimum bank needed have) else Right ()

-- | The same limits with reserves that also cover arenas whose cells may hold exact corner contents: every configured figure is as it
-- was, and what is set aside for explicit requests, the camera's unit and the caps of an edit are worked out again from the larger of
-- the ordinary and the exceptional region, job and scratch. A bank that cannot hold them is refused by name, as 'mkLimits' refuses.
-- Without this the model opens no such arena; an ordinary arena's own charges are the same either way.
fundExactCorners ∷ Limits → Either LimitError Limits
fundExactCorners l =
  mkLimitsFor
    EitherDetail
    LimitsSpec
      { specResidentBytes = toInteger (lResident l)
      , specEditBytes = toInteger (lEdit l)
      , specStagingBytes = toInteger (lStaging l)
      , specLoadJobs = toInteger (lJobs l)
      , specQueuedCommands = toInteger (lCommands l)
      , specPinsPerView = toInteger (lPins l)
      , specAgingQuanta = toInteger (lAging l)
      , specQueryRegions = toInteger (lQuery l)
      , specExtentX = toInteger x
      , specExtentY = toInteger y
      , specExtentZ = toInteger z
      , specHoldRegions = toInteger (lHold l)
      , specCameraRegions = toInteger (lCamera l)
      , specChunkBytes = toInteger (lChunk l)
      }
  where
    (x, y, z) = lExtent l

-- | Whether the reserves cover arenas whose cells may hold exact corner contents.
limitsFundExactCorners ∷ Limits → Bool
limitsFundExactCorners = lExact

-- | 'regionStoredBytes' of a region whose cells may hold exact corner contents: the larger of the ordinary figure, which its ordinary
-- cells are charged, and its columns at 'exactColumnStoredBytes'. From 8 levels up the ordinary figure is at least as large.
exactRegionStoredBytes ∷ Integer → Integer → Integer → Integer
exactRegionStoredBytes x y z =
  max (regionStoredBytes x y z) (toInteger regionMetadataBytes + (toInteger regionColumnReserveBytes + toInteger (exactColumnStoredBytes (fromInteger z))) * x * y)

-- | The most one region holds, the largest job for one, the scratch of a load of the whole extent beyond its frame, and what one
-- interval of a job reserves, for the detail the reserves cover.
storedFor, jobFor, scratchFor ∷ Detail → Integer → Integer → Integer → Integer
storedFor = \case
  Ordinary → regionStoredBytes
  EitherDetail → exactRegionStoredBytes
jobFor detail x y z = case detail of
  Ordinary → regionJobBytes x y z
  EitherDetail → max (regionJobBytes x y z) ((toInteger regionColumnReserveBytes + toInteger (exactColumnStoredBytes (fromInteger z))) * x * y)
scratchFor detail x y z = 256 + toInteger (cellsScratchBytes (fromInteger (x * y * z))) + toInteger (loadRunsBytes (fromInteger z) (fromInteger (x * y))) + exactScratchFor detail (x * y * z)

-- | What the scratch of a load that decodes this many cells is charged beyond the ordinary ('exactScratchBytes').
exactScratchFor ∷ Detail → Integer → Integer
exactScratchFor detail cells = case detail of
  Ordinary → 0
  EitherDetail → 4 * cells + 80 * toInteger maxSegmentLevels

-- | What a job for one cell reserves for its interval.
intervalFor ∷ Detail → Integer
intervalFor detail = toInteger regionSegmentReserveBytes + (case detail of Ordinary → 0; EitherDetail → 28)

-- | The staging one cell of an edit reserves.
editStagingFor ∷ Detail → Integer
editStagingFor detail = toInteger (case detail of Ordinary → removalStagingBytes; EitherDetail → exactRemovalStagingBytes)

-- | The resident growth one cell of an edit reserves.
editGrowthFor ∷ Detail → Integer
editGrowthFor detail = toInteger (case detail of Ordinary → removalResidentGrowthBytes; EitherDetail → exactEditResidentGrowthBytes)

-- | The most one region can occupy, whatever sequence of requests and edits made
-- it: its metadata, a column index entry for each of the extent's columns, and for
-- each cell at most one segment of its own (32 bytes of metadata) with three payload
-- bytes. A segment of one cell is uniform, 2 bytes or 3 for a corner; a segment of
-- @k > 1@ cells costs at most @32 + 2 k + ceil (k / 8)@ (at most 100 for 32), which is
-- at most 35 per cell, so a region that removals have fragmented into one-cell
-- segments is the worst case. Computed with exact integers.
regionStoredBytes ∷ Integer → Integer → Integer → Integer
regionStoredBytes x y z =
  toInteger regionMetadataBytes
    + toInteger regionColumnReserveBytes * columns
    + (toInteger regionSegmentStoredBytes + 3) * columns * z
  where
    columns = x * y

-- | The most a job for cells inside the extent can reserve, beyond the region's
-- metadata: every column and every interval, at the model's reservation figures.
regionJobBytes ∷ Integer → Integer → Integer → Integer
regionJobBytes x y z = toInteger regionColumnReserveBytes * columns + toInteger regionSegmentReserveBytes * columns * ((z + 1) `div` 2)
  where
    columns = x * y

-- | The worst-case footprint, in bytes, that the bank must hold for the largest
-- admissible /explicit/ request of every kind (a query, a removal, a handoff's
-- duplicate), computed from the request caps and the region extent with exact
-- arithmetic. Camera demand is best effort and not part of this guarantee. A
-- request of @n@ regions can name regions that already hold everything the extent
-- allows, and then loads the rest, so each region contributes its stored maximum
-- plus the largest job:
--
-- * 'ResidentBank': the most of a query's regions, each with the chunk figure
--   ('specChunkBytes') beside its detail, and a removal (one region, one cell, and its
--   resident growth);
-- * 'StagingBank': the most of a query (its command record, an interest, the
--   scratch of a load of the whole extent and the chunk figure for each region), a
--   removal (its command and staging) and a handoff's temporary duplicate of a region
--   at its stored maximum;
-- * 'EditBank': one removal's retained growth.
--
-- Camera work and holds always leave the 'ResidentBank' and 'StagingBank' figures
-- free ('limitExplicitResidentBytes', 'limitExplicitStagingBytes').
explicitMinimumBytes ∷ LimitsSpec → Bank → Integer
explicitMinimumBytes = explicitMinimumFor Ordinary

explicitMinimumFor ∷ Detail → LimitsSpec → Bank → Integer
explicitMinimumFor detail spec bank = case bank of
  ResidentBank →
    maximum
      [ queryN * (stored + job + chunk)
      , stored + toInteger regionColumnReserveBytes + intervalFor detail + editGrowthFor detail
      ]
  EditBank → toInteger removalRetainedBytes
  StagingBank →
    maximum
      [ toInteger (commandRecordBytes 0) + 32 * queryN + interest * queryN + queryN * (scratch + chunk)
      , toInteger (commandRecordBytes 1) + editStagingFor detail + interest + 256 + toInteger (cellsScratchBytes (fromInteger (min z (toInteger maxSegmentLevels)))) + toInteger (loadRunsBytes (fromInteger z) 1) + exactScratchFor detail (min z (toInteger maxSegmentLevels))
      , stored
      ]
  where
    queryN = specQueryRegions spec
    x = specExtentX spec
    y = specExtentY spec
    z = specExtentZ spec
    stored = storedFor detail x y z
    job = jobFor detail x y z
    interest = toInteger interestRecordBytes
    scratch = scratchFor detail x y z
    chunk = specChunkBytes spec

-- | What each bank must hold. Every bank is partitioned into an explicit reserve (the
-- explicit worst case, 'explicitMinimumBytes') and a camera share (the rest). Camera
-- work and holds draw only on the share and never touch the reserve, so the share
-- must hold the largest single camera unit, or the camera could never make progress:
--
-- * 'ResidentBank': the largest hold, its regions each at the stored maximum (a held
--   region can grow while pinned), or one camera region at its worst, the stored
--   maximum, the largest job and the chunk figure;
-- * 'StagingBank': the largest hold's 64-byte records, or one camera region (its
--   description of one region, its interest, its scratch and the chunk figure).
--
-- The camera region's chunk figure is for a job a view shares with a request that
-- asked for the chunk: a view pays for every job it shares.
--
-- A camera disabled ('specCameraRegions' zero) needs no camera unit, and holds
-- disabled ('specHoldRegions' zero) need no hold.
minimumBytes ∷ LimitsSpec → Bank → Integer
minimumBytes = minimumFor Ordinary

minimumFor ∷ Detail → LimitsSpec → Bank → Integer
minimumFor detail spec bank = case bank of
  ResidentBank →
    explicitMinimumFor detail spec ResidentBank
      + maximum [specHoldRegions spec * stored, if cameraOn then stored + job + specChunkBytes spec else 0]
  StagingBank →
    explicitMinimumFor detail spec StagingBank
      + maximum [toInteger holdRecordBytes * specHoldRegions spec, if cameraOn then toInteger (descriptionBytes 1) + cameraRegionStagingBytes detail x y z + specChunkBytes spec else 0]
  _ → explicitMinimumFor detail spec bank
  where
    cameraOn = specCameraRegions spec > 0
    x = specExtentX spec
    y = specExtentY spec
    z = specExtentZ spec
    stored = storedFor detail x y z
    job = jobFor detail x y z

-- | The approved initial CPU limits (sized for a normal laptop, hundreds of
-- megabytes): 256 MiB resident terrain, 64 MiB retained session edits, 128 MiB CPU
-- render and staging, 128 load jobs, 256 queued commands and two pinned view
-- revisions per view, an aging threshold of 8 service quanta, and the explicit
-- request caps: at most 257 regions in a query (the approved 8,192-level column),
-- 256 in a hold, 16,384 in a stored camera description, and the region's whole 16 x 16 x 32
-- extent, and a chunk figure of 'maxPackedChunkBytes'. They satisfy 'mkLimits' (the worst-case footprints are
-- recorded in the terrain README and checked by the tests). Camera demand has no cap: it is best effort.
defaultLimits ∷ Limits
defaultLimits =
  Limits
    { lResident = 256 * mib
    , lEdit = 64 * mib
    , lStaging = 128 * mib
    , lJobs = 128
    , lCommands = 256
    , lPins = 2
    , lAging = 8
    , lQuery = 257
    , lExtent = (16, 16, 32)
    , lExplicitStaging = fromInteger (explicitMinimumBytes defaultSpec StagingBank)
    , lExplicitResident = fromInteger (explicitMinimumBytes defaultSpec ResidentBank)
    , lHold = 256
    , lCamera = 16384
    , lEditCells = editCells Ordinary defaultSpec (64 * mib)
    , lEditChunkCells = editChunkCells Ordinary defaultSpec (64 * mib)
    , lExactEditCells = editCells Ordinary defaultSpec (64 * mib)
    , lExactEditChunkCells = editChunkCells Ordinary defaultSpec (64 * mib)
    , lChunk = fromIntegral maxPackedChunkBytes
    , lExact = False
    }
  where
    mib = 1024 * 1024

-- | 'defaultLimits' as a specification: the figures its derived reserves are worked out from.
defaultSpec ∷ LimitsSpec
defaultSpec =
  LimitsSpec
    { specResidentBytes = 256 * mib
    , specEditBytes = 64 * mib
    , specStagingBytes = 128 * mib
    , specLoadJobs = 128
    , specQueuedCommands = 256
    , specPinsPerView = 2
    , specAgingQuanta = 8
    , specQueryRegions = 257
    , specExtentX = 16
    , specExtentY = 16
    , specExtentZ = 32
    , specHoldRegions = 256
    , specCameraRegions = 16384
    , specChunkBytes = toInteger maxPackedChunkBytes
    }
  where
    mib = 1024 * 1024

-- | Whether limits of this specification hold an edit of this many cells, each in a region of its own and asking for its
-- chunk at the specification's chunk figure (zero for an edit that asks for none): the edit bank holds the retained
-- growth of them all, and the explicit reserve ('explicitMinimumBytes', which camera work and holds never touch) holds
-- each region with its cell's growth and its chunk, and the command record with each cell's staging, interest, load and
-- chunk. The minimum budgets themselves are those of one cell and no chunk: smaller limits stay valid.
holdsCells ∷ Detail → LimitsSpec → Word64 → Word64 → Bool
holdsCells detail spec edit cells =
  toInteger edit >= n * toInteger removalRetainedBytes
    && explicitMinimumFor detail spec ResidentBank >= n * (storedFor detail x y z + toInteger regionColumnReserveBytes + intervalFor detail + editGrowthFor detail + chunk)
    && explicitMinimumFor detail spec StagingBank
      >= toInteger (commandRecordBytes cells)
        + n * (editStagingFor detail + toInteger interestRecordBytes + 256 + toInteger (cellsScratchBytes (fromInteger (min z (toInteger maxSegmentLevels)))) + toInteger (loadRunsBytes (fromInteger z) 1) + exactScratchFor detail (min z (toInteger maxSegmentLevels)) + chunk)
  where
    n = toInteger cells
    chunk = specChunkBytes spec
    x = specExtentX spec
    y = specExtentY spec
    z = specExtentZ spec

-- | The most cells, of 'maxReplacedCells', these limits hold at once ('holdsCells', which grows with the cells).
fundedCells ∷ Detail → LimitsSpec → Word64 → Word64
fundedCells detail spec edit = fromIntegral (length (takeWhile (holdsCells detail spec edit) [1 .. fromIntegral maxReplacedCells]))

-- | The most cells an edit that asks for no chunk may write under this specification, one to three: the minimum budgets hold one.
editCells ∷ Detail → LimitsSpec → Word64 → Word64
editCells detail spec edit = max 1 (fundedCells detail spec {specChunkBytes = 0} edit)

-- | The most cells an edit that asks for a chunk may write under this specification: none when no arena holds chunks,
-- otherwise the most that the limits hold with their chunks.
editChunkCells ∷ Detail → LimitsSpec → Word64 → Word64
editChunkCells detail spec edit
  | specChunkBytes spec == 0 = 0
  | otherwise = fundedCells detail spec edit

-- | The most cells one edit may write: one to three, reckoned without the chunk figure. The model knows no ground, so it holds a
-- recipe's edits to this too; what serves a recipe refuses its third cell before it asks the model.
limitEditCells ∷ Limits → Word64
limitEditCells = lEditCells

-- | A second ceiling, beside 'limitEditCells', on the cells of an edit that asks for a chunk: 0 to 3, reckoned with
-- the chunk figure, and 0 when that is zero. Either may be the smaller, and such an edit may write the smaller of the two.
limitEditChunkCells ∷ Limits → Word64
limitEditChunkCells = lEditChunkCells

-- | 'limitEditCells' and 'limitEditChunkCells' for an arena whose cells may hold exact corner contents, whose edits reserve more. An
-- ordinary arena's stay what they are without it.
limitExactEditCells, limitExactEditChunkCells ∷ Limits → Word64
limitExactEditCells = lExactEditCells
limitExactEditChunkCells = lExactEditChunkCells

limitBytes ∷ Limits → Bank → Word64
limitBytes l ResidentBank = lResident l
limitBytes l EditBank = lEdit l
limitBytes l StagingBank = lStaging l

limitSlot ∷ Limits → Slot → Word64
limitSlot l LoadJobSlot = lJobs l
limitSlot l CommandSlot = lCommands l
limitSlot l ViewPinSlot = lPins l

-- | The most regions one explicit query may name.
limitQueryRegions ∷ Limits → Word64
limitQueryRegions = lQuery

-- | The staging one camera region needs beyond its entry in a description: its interest
-- and the scratch of a load of the whole extent.
cameraRegionStagingBytes ∷ Detail → Integer → Integer → Integer → Integer
cameraRegionStagingBytes detail x y z = toInteger interestRecordBytes + scratchFor detail x y z

-- | What a camera region needs of staging beyond its entry in a description (its
-- interest, the scratch of a load of the whole extent and the chunk figure of a job it
-- shares). A description is bounded so that this always fits beside it in the camera
-- share, or the camera could never start its first region.
limitCameraRegionStagingBytes ∷ Limits → Word64
limitCameraRegionStagingBytes l = let (x, y, z) = lExtent l in fromInteger (cameraRegionStagingBytes (if lExact l then EitherDetail else Ordinary) (toInteger x) (toInteger y) (toInteger z)) + lChunk l

-- | The most one region's generated chunk may be, in bytes; zero when no arena holds chunks.
limitChunkBytes ∷ Limits → Word64
limitChunkBytes = lChunk

-- | The staging bytes camera work and holds always leave free, so that an explicit
-- request is never starved of staging by camera interests: the staging minimum for
-- the explicit requests.
limitExplicitStagingBytes ∷ Limits → Word64
limitExplicitStagingBytes = lExplicitStaging

-- | The resident bytes camera pins always leave unpinned (free or evictable), so
-- that an explicit request is never starved of resident room by a view that keeps
-- re-pinning: the resident minimum for the explicit requests.
limitExplicitResidentBytes ∷ Limits → Word64
limitExplicitResidentBytes = lExplicitResident

-- | The most regions one hold may name.
limitHoldRegions ∷ Limits → Word64
limitHoldRegions = lHold

-- | The structural maximum of a view's stored camera description, in regions.
limitCameraRegions ∷ Limits → Word64
limitCameraRegions = lCamera

-- | The columns, rows and levels of a region that may ever be loaded.
limitExtent ∷ Limits → (Int, Int, Int)
limitExtent = lExtent

-- | The most one region can occupy under this extent (a handoff's duplicate of a
-- region can be no larger).
limitRegionStoredBytes ∷ Limits → Word64
limitRegionStoredBytes l = let (x, y, z) = lExtent l in fromInteger (regionStoredBytes (toInteger x) (toInteger y) (toInteger z))

-- | The same of an arena whose cells may hold exact corner contents: the larger of that figure and the exceptional one.
limitExactRegionStoredBytes ∷ Limits → Word64
limitExactRegionStoredBytes l = let (x, y, z) = lExtent l in fromInteger (exactRegionStoredBytes (toInteger x) (toInteger y) (toInteger z))

-- | The number of dispatches an eligible job may be passed over before it is
-- served with foreground priority.
limitAgingQuanta ∷ Limits → Word64
limitAgingQuanta = lAging
