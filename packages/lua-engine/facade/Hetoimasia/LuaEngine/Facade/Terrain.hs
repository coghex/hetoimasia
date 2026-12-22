{-# LANGUAGE OverloadedStrings #-}

-- | @api.terrain.open@, @attach@, @cell@, @column@, @surface@, @remove@, @narrow@, @replace@, @incarnation@, @acknowledge@, @status@,
-- @grow_storage@, @retry_storage@, @region@, @decode_corners@ and @release@: the terrain calls of the M1 facade (TRA-5, TRA-23), bound over the terrain operations a composition injects
-- ('TerrainServices').
--
-- = What this module decides, and what it leaves to the service
--
-- Everything a script can get wrong is decided here, before any service is asked, as an ordinary Lua error: the host's
-- own arity, type, table and integer-subtype rules first (no authored metamethod runs, a float is not an integer, a list
-- is contiguous, a record has exactly its fields, nothing is copied past the bounds); then the caller (an instance of this
-- facade, never a module's top level and never another instance's captured facade), its phase (acquisition and queries are
-- refused in @shutdown@), the session's admission (a stopping or closed session takes no new work, and that is an error, never
-- @busy@); then the decode of the copied values: names and material identifiers (length), coordinate and corner-mask ranges, and the
-- one place each interval endpoint may sit. Only then are the injected checks asked for the service's own permanent facts (a
-- foreign, wrong-kind, forged or released handle, an ended owner).
--
-- == The decode layer and the validator
--
-- A check made here is classified here, and the layer that runs first wins: every rejection of the copy or the decode is an
-- ordinary error raised before admission, with no request, arena or credit left behind. They are: wrong arity or fields, a
-- sparse list, a metatable, a cycle, a function, a value of the wrong type or of the float subtype, an invalid UTF-8 string, an
-- arena name that is empty or over 128 characters, a material identifier that is empty or over 64 bytes, a cell coordinate outside
-- @[-2^62, 2^62 - 1]@, a lower interval endpoint outside it, an upper endpoint above @2^62@, a corner mask outside @0..15@,
-- a legacy @shape@ field anywhere a solid is authored or observed (a layer, a patch value, a narrowing's observed solid, either cell of a
-- replacement entry), alone or beside @corner_mask@: the schemas have no such field, so the copy refuses it as any record with a field its
-- schema lacks, before admission, and nothing maps it to a corner mask; a layer or patch value that supplies no @corner_mask@, a narrowing's
-- observed solid whose @corner_mask@ is not @1..15@, a narrowing's target mask outside @0..15@, equal to the observed corners
-- or setting a corner they do not, a replacement whose operation identity is below @1@, whose
-- incarnation or revision is negative or is missing without a pick or present with one, or whose entries are not one to three at
-- distinct cells, an acknowledged operation identity below @1@, an ordinary solid (one without @corners@) that
-- has a @corner_mask@ and no @material@, an air patch value that carries a @material@ or @corner_mask@, an open's
-- options that are not @nil@ or a record of at most @storage_bytes@, an allowance (@storage_bytes@, @grow_storage@'s @new_bytes@)
-- below 64 MiB or not a whole number of MiB, exact corner contents (a @corners@ table in either cell of a replacement entry or in a narrowing's
-- observed solid) that have no @corner_mask@ beside them, that are not exactly the raised corners of a @corner_mask@ of @1..15@, each a terrain material identifier and a fill of
-- @"full"@ or @1..15@, or that stand beside a @material@ or @air@ (they take neither), a compact text @decode_corners@ cannot read, and a copy over the bounds of 'argumentLimits'. What is left to the terrain validator, and is the expected @definition@ failure when it
-- refuses a definition that decoded completely: an empty or inverted interval, overlapping or unordered layers, overlapping
-- patches, a material no layer declares (a zero corner mask's included: it is air only once its material, interval and overlaps have
-- been checked), a duplicate material identifier, a material identifier with a control character, and a
-- definition over the validator's 256 KiB or 8,192 authored runs.
--
-- Nothing here is a service locator: every operation is a field of the one facade's 'TerrainServices', reached by a closure
-- built over that facade. The requests these calls return are read, taken, cancelled and waited for through the common request
-- operations ("Hetoimasia.LuaEngine.Facade.Request"), whose kinds this module adds.
module Hetoimasia.LuaEngine.Facade.Terrain
  ( terrainBindings
  , terrainHandleTypes
  , decodeDefinition
  , decodeCell
  , argumentLimits
  ) where

import qualified Data.ByteString as ByteString
import Data.Bits (complement, (.&.))
import Data.Int (Int64)
import Data.List (tails)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Hetoimasia.LuaEngine.Facade.Bindings
import Hetoimasia.LuaEngine.Facade.Caller (Caller (..), Stage (..), requireInstance, whoIsCalling)
import Hetoimasia.LuaEngine.Facade.Corners (cornersOfText, cornersOfValue, terrainCornersValue)
import Hetoimasia.LuaEngine.Facade.Types
import Hetoimasia.LuaEngine.Request (m1HandleType, m1StartResults, m1StartSchemas)
import Hetoimasia.Scripting.Lua.Provider (RequestEndpoint (endpointName))
import Hetoimasia.Scripting.Lua.Registration
  ( ArgumentCheck
  , Binding
  , CapabilityType
  , RequestContext
  , asynchronousNativeRequestIn
  , recoverableRefusals
  , refuseOrdinarily
  , releaseOperation
  , withArgumentCheck
  , withArgumentLimits
  , withPrecondition
  )
import Hetoimasia.Scripting.Lua.Value (Schema (..), Value (..), ValueLimits, capabilityKey, defaultValueLimits, valueLimits)

-- | The request handle types this VM's terrain requests are returned under, for the facade's registration.
terrainHandleTypes ∷ Facade → [CapabilityType]
terrainHandleTypes facade =
  [ m1HandleType (fcRequests facade) kind
  | kind ←
      [ terrainArenaRequestType
      , terrainCellRequestType
      , terrainColumnRequestType
      , terrainSurfaceRequestType
      , terrainRemoveRequestType
      , terrainNarrowRequestType
      , terrainReplaceRequestType
      , terrainIncarnationRequestType
      , terrainStatusRequestType
      , terrainGrowRequestType
      , terrainRetryRequestType
      , terrainRegionRequestType
      ]
  ]

-- | What a definition's copy may hold: the most bytes of its encoding. The terrain validator accepts at most 256 KiB of
-- accounted definition and 8,192 authored runs, which is far below this in copied bytes; the depth and the elements stay the
-- profile's (the host narrows them by it), so the tighter of the two bounds applies to each.
argumentLimits ∷ ValueLimits
argumentLimits = either (const defaultValueLimits) id (valueLimits (2 * 1024 * 1024) 8 1048576)

-- The schemas ---------------------------------------------------------------------------------------

definitionSchema ∷ Schema
definitionSchema =
  SRecord
    [ ("materials", SList SText)
    , ("layers", SList layerSchema)
    , ("patches", SOptional (SList patchSchema))
    ]
  where
    layerSchema =
      SRecord
        [ ("z_min", SOptional SInteger)
        , ("z_max", SOptional SInteger)
        , ("material", SText)
        , ("corner_mask", SOptional SInteger)
        ]
    patchSchema =
      SRecord
        [ ("x", SInteger)
        , ("y", SInteger)
        , ("z_min", SInteger)
        , ("z_max", SInteger)
        , ("value", SRecord [("air", SOptional SBoolean), ("material", SOptional SText), ("corner_mask", SOptional SInteger)])
        ]

-- | A replacement: the operation identity, the observed incarnation and revision (left out with a pick) and the entries.
replaceSchema ∷ Schema
replaceSchema =
  SRecord
    [ ("operation", SInteger)
    , ("incarnation", SOptional SInteger)
    , ("revision", SOptional SInteger)
    , ("cells", SList (SRecord [("x", SInteger), ("y", SInteger), ("z", SInteger), ("observed", valueSchema), ("final", valueSchema)]))
    ]
  where
    valueSchema = SRecord [("air", SOptional SBoolean), ("material", SOptional SText), ("corner_mask", SOptional SInteger), ("corners", SOptional terrainCornersSchema)]

cellSchema, columnSchema, surfaceSchema, regionSchema ∷ Schema
regionSchema = SRecord [("x", SInteger), ("y", SInteger), ("z", SInteger)]
cellSchema = SRecord [("x", SInteger), ("y", SInteger), ("z", SInteger)]
columnSchema = SRecord [("x", SInteger), ("y", SInteger), ("z_min", SInteger), ("z_max", SInteger)]
surfaceSchema = SRecord [("x", SInteger), ("y", SInteger)]

-- | The solid a narrowing's caller observed: its corner mask and its material, or the corners of exact contents. A cell read's value
-- carries more fields (@revision@, @air@) and is refused like any record with a field its schema lacks.
expectedSchema ∷ Schema
expectedSchema = SRecord [("material", SOptional SText), ("corner_mask", SOptional SInteger), ("corners", SOptional terrainCornersSchema)]

-- The decode -------------------------------------------------------------------------------------------

-- | The most levels one column request may span: the service's limit, which is a permanent fact of the request and so an ordinary
-- error here, decided before any temporary bank is asked.
terrainColumnLevels ∷ Int
terrainColumnLevels = 8192

-- | The most cells one replacement may name, the source among them: the service's own bound on a request. Which arena takes a third is the
-- service's to say, as a permanent refusal of the call.
terrainReplacementCells ∷ Int
terrainReplacementCells = 3

-- | A field a record may leave out: absent, or nil.
optionalField ∷ Text → [(Text, Value)] → Maybe Value
optionalField name fields = case lookup name fields of
  Just VNil → Nothing
  other → other

requiredField ∷ Text → [(Text, Value)] → Either Text Value
requiredField name fields = maybe (Left ("the field " <> name <> " is required")) Right (optionalField name fields)

integer ∷ Text → Value → Either Text Int64
integer name = \case
  VInteger found → Right found
  _ → Left (name <> " must be an integer")

-- | A cell coordinate: an integer in @[-2^62, 2^62 - 1]@. Never converted through a float.
coordinate ∷ Text → Value → Either Text Int64
coordinate name value = do
  found ← integer name value
  if found < terrainCellLow || found > terrainCellHigh
    then Left (name <> " is outside the supported range -2^62 .. 2^62 - 1")
    else Right found

-- | An interval's lower end: a supported level.
lowerEnd ∷ Text → Value → Either Text Int64
lowerEnd = coordinate

-- | An interval's exclusive upper end: at most one past the highest supported level. Its relation to the lower end (empty or
-- inverted) is a property of the interval and the validator's.
upperEnd ∷ Text → Value → Either Text Int64
upperEnd name value = do
  found ← integer name value
  if found > terrainEndpointHigh
    then Left (name <> " is above 2^62, one past the highest supported level")
    else Right found

-- | A corner mask: an integer in @0..15@ (NW = 1, NE = 2, SE = 4, SW = 8). Zero is air, which the terrain validator normalizes.
cornerMask ∷ Text → Value → Either Text Int64
cornerMask name value = do
  found ← integer name value
  if found < 0 || found > 15 then Left (name <> " must be a corner mask 0 .. 15") else Right found

-- | The shape a solid record selects: its @corner_mask@, checked for its range. The record is named for the message (@a layer@, @a
-- patch's value@).
solidShape ∷ Text → Maybe Value → Either Text TerrainShape
solidShape owner = \case
  Just found → ShapeCorner <$> cornerMask (owner <> "'s corner_mask") found
  Nothing → Left (owner <> " needs a corner_mask")

materialId ∷ Text → Value → Either Text Text
materialId name = \case
  VText found
    | Text.null found → Left (name <> " is empty")
    | ByteString.length (Text.encodeUtf8 found) > terrainMaterialBytesLimit → Left (name <> " is longer than " <> Text.pack (show terrainMaterialBytesLimit) <> " bytes")
    | otherwise → Right found
  _ → Left (name <> " must be text")

arenaName ∷ Value → Either Text Text
arenaName = \case
  VText found
    | Text.null found → Left "an arena name is empty"
    | Text.compareLength found terrainNameLimit == GT → Left ("an arena name is longer than " <> Text.pack (show terrainNameLimit) <> " characters")
    | otherwise → Right found
  _ → Left "an arena name must be text"

-- | An allowance in bytes, as a script names it: a Lua integer (never a float, a numeric string or anything converted through one)
-- of at least 64 MiB and a whole number of MiB. How large one the service can ever grant (its offset domain, the VM's integer
-- ceiling) is the composition's permanent fact, decided by its check before any bank.
storageBytes ∷ Text → Value → Either Text Int64
storageBytes name value = do
  found ← integer name value
  if found < terrainStorageMinimum
    then Left (name <> " is below the 64 MiB minimum")
    else
      if found `mod` terrainStorageUnit /= 0
        then Left (name <> " is not a whole number of MiB")
        else Right found

-- | An open's options: omitted or nil, an empty record, or a record whose only field is an optional @storage_bytes@ (the host's
-- copy has refused any other field). An absent or nil @storage_bytes@ is the service's own allowance.
decodeOpenOptions ∷ Value → Either Text (Maybe Int64)
decodeOpenOptions = \case
  VNil → Right Nothing
  VRecord fields → traverse (storageBytes "storage_bytes") (optionalField "storage_bytes" fields)
  _ → Left "the open's options must be a table"

-- | The definition a copied value is, or the first reason it is not.
decodeDefinition ∷ Value → Either Text TerrainDefinition
decodeDefinition = \case
  VRecord fields → do
    materialsValue ← requiredField "materials" fields
    layersValue ← requiredField "layers" fields
    materials ← case materialsValue of
      VList found → traverse (materialId "a material identifier") found
      _ → Left "materials must be a list"
    layers ← case layersValue of
      VList found → traverse decodeLayer found
      _ → Left "layers must be a list"
    patches ← case optionalField "patches" fields of
      Nothing → Right []
      Just (VList found) → traverse decodePatch found
      Just _ → Left "patches must be a list"
    Right (TerrainDefinition materials layers patches)
  _ → Left "a definition must be a table"
  where
    decodeLayer = \case
      VRecord fields → do
        lo ← traverse (lowerEnd "a layer's z_min") (optionalField "z_min" fields)
        hi ← traverse (upperEnd "a layer's z_max") (optionalField "z_max" fields)
        material ← requiredField "material" fields >>= materialId "a layer's material"
        shape ← solidShape "a layer" (optionalField "corner_mask" fields)
        Right (TerrainLayer lo hi material shape)
      _ → Left "a layer must be a table"
    decodePatch = \case
      VRecord fields → do
        x ← requiredField "x" fields >>= coordinate "a patch's x"
        y ← requiredField "y" fields >>= coordinate "a patch's y"
        lo ← requiredField "z_min" fields >>= lowerEnd "a patch's z_min"
        hi ← requiredField "z_max" fields >>= upperEnd "a patch's z_max"
        value ← requiredField "value" fields >>= decodePatchValue
        Right (TerrainPatch x y lo hi value)
      _ → Left "a patch must be a table"
    decodePatchValue = decodeValue "a patch value" "a patch's material"

-- | A value is air (@{air = true}@) or a solid (@{material = TEXT, corner_mask = INTEGER}@): never both, never neither, and
-- @air = false@ with no material is neither. The record and its material are named for the message.
decodeValue ∷ Text → Text → Value → Either Text TerrainPatchValue
decodeValue what materialName = \case
  VRecord fields →
    let corner = optionalField "corner_mask" fields
     in case (optionalField "air" fields, optionalField "material" fields) of
          (Just (VBoolean True), Nothing)
            | corner == Nothing → Right PatchAir
          (Just (VBoolean True), _) → Left (what <> " that is air carries no material or corner_mask")
          (air, Just material)
            | air == Nothing || air == Just (VBoolean False) → PatchSolid <$> materialId materialName material <*> solidShape what corner
            | otherwise → Left (what <> " is air or a material with a corner_mask")
          _ → Left (what <> " is {air = true} or {material = TEXT, corner_mask = INTEGER}")
  _ → Left (what <> " must be a table")

-- | A cell as an entry of a replacement states it: 'decodeValue', or exact contents when the record has @corners@.
decodeEditValue ∷ (Text → Bool) → Text → Text → Value → Either Text TerrainEditValue
decodeEditValue valid what materialName value =
  exactContents valid what value >>= maybe (EditUniform <$> decodeValue what materialName value) (Right . EditCorners . snd)

-- | The mask and the raised corners of a record that has @corners@, and nothing for one that has none. Exact contents stand beside their
-- @corner_mask@ and nothing else.
exactContents ∷ (Text → Bool) → Text → Value → Either Text (Maybe (Int64, [TerrainCorner]))
exactContents valid what = \case
  VRecord fields | Just corners ← optionalField "corners" fields → do
    if isJust (optionalField "material" fields) || isJust (optionalField "air" fields)
      then Left (what <> " with corners carries no material and no air of its own")
      else Right ()
    mask ← requiredField "corner_mask" fields >>= integer (what <> "'s corner_mask")
    Just . (,) mask <$> cornersOfValue valid what mask corners
  _ → Right Nothing

-- | An operation identity: a Lua integer of at least 1, which is the whole of the native range.
operationId ∷ Value → Either Text Int64
operationId value = do
  found ← integer "the operation identity" value
  if found < 1 then Left "the operation identity must be at least 1" else Right found

-- | A replacement and whether it carries a pick. The observation is the record's @incarnation@ and @revision@, or the pick's, never
-- both and never neither.
decodeReplacement ∷ (Text → Bool) → Bool → Value → Either Text TerrainReplacement
decodeReplacement valid picked = \case
  VRecord fields → do
    operation ← requiredField "operation" fields >>= operationId
    observed ← case (picked, optionalField "incarnation" fields, optionalField "revision" fields) of
      (True, Nothing, Nothing) → Right Nothing
      (True, _, _) → Left "a replacement with a pick takes its incarnation and revision from the pick: leave both out"
      (False, Just incarnation, Just revision) → Just <$> ((,) <$> counter "incarnation" incarnation <*> counter "revision" revision)
      (False, _, _) → Left "a replacement needs the observed incarnation and revision, or a pick"
    entries ← requiredField "cells" fields >>= \case
      VList found
        | null found || not (null (drop terrainReplacementCells found)) → Left "a replacement has one to three cells"
        | otherwise → traverse decodeChange found
      _ → Left "cells must be a list"
    let cells = [cell | TerrainChange cell _ _ ← entries]
    if or [cell `elem` later | cell : later ← tails cells]
      then Left "a replacement names one cell twice"
      else Right (TerrainReplacement operation observed entries)
  _ → Left "a replacement must be a table"
  where
    counter name value = do
      found ← integer name value
      if found < 0 then Left (name <> " must not be negative") else Right found
    decodeChange = \case
      VRecord fields → do
        cell ← decodeCell (VRecord fields)
        observed ← requiredField "observed" fields >>= decodeEditValue valid "an observed cell" "an observed material"
        final ← requiredField "final" fields >>= decodeEditValue valid "a final cell" "a final material"
        Right (TerrainChange cell observed final)
      _ → Left "an entry of cells must be a table with x, y, z, observed and final"

-- | A cell: three checked coordinates.
decodeCell ∷ Value → Either Text TerrainCell
decodeCell = \case
  VRecord fields → do
    x ← requiredField "x" fields >>= coordinate "x"
    y ← requiredField "y" fields >>= coordinate "y"
    z ← requiredField "z" fields >>= coordinate "z"
    Right (TerrainCell x y z)
  _ → Left "a cell must be a table with x, y and z"

-- | A narrowing's observed solid and its target mask. The solid is a corner mask @1..15@ of a material or of exact contents; the target is
-- @0..15@ and a strict subset of the observed high corners. Every failure is a permanent fact of the call, decided before any service is asked.
decodeNarrowing ∷ (Text → Bool) → Value → Value → Either Text (TerrainExpected, Int64)
decodeNarrowing valid expected target = do
  exact ← exactContents valid "the observed solid" expected
  (observed, corners) ← case expected of
    _ | Just (mask, raised) ← exact → Right (TerrainExpectedCorners raised, mask)
    VRecord fields → do
      material ← requiredField "material" fields >>= materialId "the observed material"
      case optionalField "corner_mask" fields of
        Just found → do
          mask ← integer "the observed corner_mask" found
          if mask >= 1 && mask <= 15 then Right (TerrainExpected material (ShapeCorner mask), mask) else Left "the observed corner_mask must be 1 .. 15"
        Nothing → Left "the observed solid needs a corner_mask"
    _ → Left "the observed solid must be a table with a material and a corner_mask"
  wanted ← cornerMask "the target mask" target
  if wanted .&. complement corners /= 0
    then Left "the target mask sets a corner the observed solid does not have"
    else
      if wanted == corners
        then Left "the target mask equals the observed corners: a narrowing clears at least one"
        else Right (observed, wanted)

-- | A column request: the column and a valid half-open range of levels.
decodeColumn ∷ Value → Either Text TerrainColumnAsk
decodeColumn = \case
  VRecord fields → do
    x ← requiredField "x" fields >>= coordinate "x"
    y ← requiredField "y" fields >>= coordinate "y"
    lo ← requiredField "z_min" fields >>= lowerEnd "z_min"
    hi ← requiredField "z_max" fields >>= upperEnd "z_max"
    if hi <= lo
      then Left "z_max must be greater than z_min"
      else
        if toInteger hi - toInteger lo > toInteger terrainColumnLevels
          then Left ("a column range spans at most " <> Text.pack (show terrainColumnLevels) <> " levels")
          else Right (TerrainColumnAsk x y lo hi)
  _ → Left "a column must be a table with x, y, z_min and z_max"

-- | A region: three region indices, each one whose every cell is a supported coordinate.
decodeRegion ∷ Value → Either Text TerrainRegion
decodeRegion = \case
  VRecord fields → do
    x ← requiredField "x" fields >>= regionIndex "x" terrainRegionColumnsLow terrainRegionColumnsHigh
    y ← requiredField "y" fields >>= regionIndex "y" terrainRegionColumnsLow terrainRegionColumnsHigh
    z ← requiredField "z" fields >>= regionIndex "z" terrainRegionLevelsLow terrainRegionLevelsHigh
    Right (TerrainRegion x y z)
  _ → Left "a region must be a table with x, y and z"
  where
    regionIndex name low high value = do
      found ← integer name value
      if found < low || found > high
        then Left (name <> " is outside the supported region indices " <> Text.pack (show low) <> " .. " <> Text.pack (show high))
        else Right found

decodeSurface ∷ Value → Either Text (Int64, Int64)
decodeSurface = \case
  VRecord fields → do
    x ← requiredField "x" fields >>= coordinate "x"
    y ← requiredField "y" fields >>= coordinate "y"
    Right (x, y)
  _ → Left "a surface column must be a table with x and y"

-- The bindings ------------------------------------------------------------------------------------------

-- | The bindings of the hidden namespace, in their own spellings: @terrain_open@, @terrain_attach@, @terrain_attach_host@, @terrain_cell@,
-- @terrain_column@, @terrain_surface@, @terrain_remove@, @terrain_release@ and the rest. The initial chunk wraps each in the facade's
-- own closure. The services' own extra bindings (a test fixture's) follow.
terrainBindings ∷ Facade → TerrainServices → [Binding]
terrainBindings facade services =
  [ withArgumentLimits argumentLimits . withArgumentCheck openCheck $
      asynchronousNativeRequestIn "terrain_open" [SText, definitionSchema, SOptional openOptionsSchema] (m1StartSchemas terrainArenaRequestType) openAct
  , withArgumentCheck attachCheck $
      asynchronousNativeRequestIn "terrain_attach" [SText] (m1StartSchemas terrainArenaRequestType) attachAct
  , withArgumentCheck attachHostCheck $
      asynchronousNativeRequestIn "terrain_attach_host" [] (m1StartSchemas terrainArenaRequestType) attachHostAct
  , withArgumentCheck cellCheck $
      asynchronousNativeRequestIn "terrain_cell" [arena, cellSchema] (m1StartSchemas terrainCellRequestType) cellAct
  , withArgumentCheck columnCheck $
      asynchronousNativeRequestIn "terrain_column" [arena, columnSchema] (m1StartSchemas terrainColumnRequestType) columnAct
  , withArgumentCheck surfaceCheck $
      asynchronousNativeRequestIn "terrain_surface" [arena, surfaceSchema] (m1StartSchemas terrainSurfaceRequestType) surfaceAct
  , withArgumentCheck removeCheck $
      asynchronousNativeRequestIn "terrain_remove" [arena, cellSchema, SOptional (SCapability terrainPickType)] (m1StartSchemas terrainRemoveRequestType) removeAct
  , withArgumentCheck narrowCheck $
      asynchronousNativeRequestIn "terrain_narrow" [arena, cellSchema, expectedSchema, SInteger, SOptional (SCapability terrainPickType)] (m1StartSchemas terrainNarrowRequestType) narrowAct
  , withArgumentCheck statusCheck $
      asynchronousNativeRequestIn "terrain_status" [arena] (m1StartSchemas terrainStatusRequestType) statusAct
  , withArgumentCheck growCheck $
      asynchronousNativeRequestIn "terrain_grow_storage" [arena, SInteger] (m1StartSchemas terrainGrowRequestType) growAct
  , withArgumentCheck retryCheck $
      asynchronousNativeRequestIn "terrain_retry_storage" [arena] (m1StartSchemas terrainRetryRequestType) retryAct
  , withArgumentCheck regionCheck $
      asynchronousNativeRequestIn "terrain_region" [arena, regionSchema] (m1StartSchemas terrainRegionRequestType) regionAct
  , withArgumentLimits argumentLimits . withArgumentCheck replaceCheck $
      asynchronousNativeRequestIn "terrain_replace" [arena, replaceSchema, SOptional (SCapability terrainPickType)] (m1StartSchemas terrainReplaceRequestType) replaceAct
  , withArgumentCheck incarnationCheck $
      asynchronousNativeRequestIn "terrain_incarnation" [arena] (m1StartSchemas terrainIncarnationRequestType) incarnationAct
  , -- The decode of a regional read's compact corners: a pure function of its two arguments, so an instance may call it in any hook and
    -- after a stop, and no lease, request or service is involved.
    withArgumentCheck decodeCornersCheck $
      asynchronousNativeRequestIn "terrain_decode_corners" [SInteger, SText] [terrainCornersSchema] decodeCornersAct
  , -- An acknowledgment is no request: one non-waiting transaction answered at once, so nothing can cancel it half done and it takes
    -- no place of any request bank.
    withArgumentCheck acknowledgeCheck $
      asynchronousNativeRequestIn "terrain_acknowledge" [arena, SInteger] [SText] acknowledgeAct
  , -- A release is allowed wherever an instance's finite hook runs, shutdown and after a quit included, so the session's
    -- admission is deliberately not read. It never waits and it is never a module's top-level service.
    withPrecondition instanceOnly $
      withArgumentCheck releaseCheck $
        recoverableRefusals (releaseOperation "terrain_release" terrainArenaType [SText] releaseAct)
  ]
    <> tsExtraBindings services
  where
    arena = SCapability terrainArenaType
    openOptionsSchema = SRecord [("storage_bytes", SOptional SInteger)]

    instanceOnly owner = do
      calling ← whoIsCalling facade owner
      pure $ case requireInstance calling of
        Left why → Just (clipText 200 why)
        Right _ → Nothing

    identityOf = recordId . callerRecord
    rootOf = recordContent . callerRecord

    -- The rule every acquisition and query meets first: an instance of this facade (no module's top level), not shutdown, and
    -- a session that takes new work. Either role may ask.
    gate ∷ Text → Caller → IO (Maybe Text)
    gate what caller
      | callerStage caller == StageEnding = pure (refuseText (what <> " is not available in shutdown"))
      | otherwise =
          endpointAdmission (fcEndpoints facade) >>= \case
            AdmissionStopping → pure (refuseText "the session is stopping: no new terrain work starts")
            AdmissionClosed → pure (refuseText "the session is closed: no new terrain work starts")
            AdmissionOpen → pure Nothing

    -- A check: the caller, the gate, the decode of the copied values, then the service's own permanent facts.
    checked ∷ Text → ([Value] → Either Text a) → (Caller → a → ArgumentCheck) → ArgumentCheck
    checked what decode serviceCheck owner values = do
      calling ← whoIsCalling facade owner
      case requireInstance calling of
        Left why → pure (refuseText why)
        Right caller →
          gate what caller >>= \case
            Just why → pure (Just why)
            Nothing → case decode values of
              Left why → pure (refuseText why)
              Right found → serviceCheck caller found owner values

    -- An action: the same decode of the same copied values, which the check accepted.
    starting ∷ Text → Text → ([Value] → Either Text a) → (Caller → a → RequestContext → IO TerrainStart) → RequestContext → [Value] → IO [Value]
    starting what handleType decode start context values = do
      calling ← callingIn facade context
      case requireInstance calling of
        Left why → failEngine facade ("a terrain request was made with no instance running: " <> why)
        Right caller → case decode values of
          Left why → failEngine facade (what <> " was valid at its check and is not at its action: " <> why)
          Right found →
            start caller found context >>= \case
              TerrainStarted started → pure (m1StartResults handleType started)
              TerrainRefused why → refuseOrdinarily (clipText 200 why)

    -- open ----------------------------------------------------------------------------------------------
    openTarget = \case
      [name, definition, options] → (,,) <$> arenaName name <*> decodeDefinition definition <*> decodeOpenOptions options
      _ → Left "an arena name, a definition and optional options are required"
    openCheck = checked "a terrain open" openTarget $ \caller (name, definition, bytes) → tsOpenCheck services (identityOf caller) (rootOf caller) name definition bytes
    openAct = starting "a terrain open" terrainArenaRequestType openTarget $ \caller (name, definition, bytes) → tsOpenStart services (identityOf caller) (rootOf caller) name definition bytes

    -- attach --------------------------------------------------------------------------------------------
    attachTarget = \case
      [name] → arenaName name
      _ → Left "an arena name is required"
    attachCheck = checked "a terrain attach" attachTarget $ \caller name → tsAttachCheck services (identityOf caller) (rootOf caller) name
    attachAct = starting "a terrain attach" terrainArenaRequestType attachTarget $ \caller name → tsAttachStart services (identityOf caller) (rootOf caller) name

    -- attach_host -----------------------------------------------------------------------------------------
    attachHostTarget = \case
      [] → Right ()
      _ → Left "attach_host takes no arguments"
    -- A provider opts in by declaring the host attach endpoint. Any other has no host publication: the call is refused at its check, with
    -- no call into the provider, and its action (which a refused check never reaches) refuses the same way.
    hostOptedIn = any ((== terrainHostAttachEndpoint) . endpointName) (tsEndpoints services)
    noPublication = "this terrain provider publishes no arena to attach to"
    attachHostCheck
      | hostOptedIn = checked "a terrain host attach" attachHostTarget $ \caller () → tsAttachCheck services (identityOf caller) (rootOf caller) terrainHostAttachName
      | otherwise = checked "a terrain host attach" attachHostTarget $ \_ () _ _ → pure (refuseText noPublication)
    attachHostAct
      | hostOptedIn = starting "a terrain host attach" terrainArenaRequestType attachHostTarget $ \caller () → tsAttachStart services (identityOf caller) (rootOf caller) terrainHostAttachName
      | otherwise = starting "a terrain host attach" terrainArenaRequestType attachHostTarget $ \_ () _ → pure (TerrainRefused noPublication)

    -- cell, column and surface ----------------------------------------------------------------------------
    cellTarget = \case
      [VCapability handle, cell] → (,) (capabilityKey handle) <$> decodeCell cell
      _ → Left "an arena and a cell are required"
    cellCheck = checked "a terrain cell read" cellTarget $ \caller (key, cell) → tsCellCheck services (identityOf caller) key cell
    cellAct = starting "a terrain cell read" terrainCellRequestType cellTarget $ \caller (key, cell) → tsCellStart services (identityOf caller) key cell

    columnTarget = \case
      [VCapability handle, column] → (,) (capabilityKey handle) <$> decodeColumn column
      _ → Left "an arena and a column are required"
    columnCheck = checked "a terrain column read" columnTarget $ \caller (key, ask) → tsColumnCheck services (identityOf caller) key ask
    columnAct = starting "a terrain column read" terrainColumnRequestType columnTarget $ \caller (key, ask) → tsColumnStart services (identityOf caller) key ask

    surfaceTarget = \case
      [VCapability handle, column] → (\(x, y) → (capabilityKey handle, x, y)) <$> decodeSurface column
      _ → Left "an arena and a column are required"
    surfaceCheck = checked "a terrain surface read" surfaceTarget $ \caller (key, x, y) → tsSurfaceCheck services (identityOf caller) key x y
    surfaceAct = starting "a terrain surface read" terrainSurfaceRequestType surfaceTarget $ \caller (key, x, y) → tsSurfaceStart services (identityOf caller) key x y

    -- remove --------------------------------------------------------------------------------------------
    removeTarget = \case
      [VCapability handle, cell, pick] → do
        found ← decodeCell cell
        authority ← case pick of
          VNil → Right Nothing
          VCapability token → Right (Just (capabilityKey token))
          _ → Left "the pick must be a pick authority"
        Right (capabilityKey handle, found, authority)
      _ → Left "an arena, a cell and an optional pick are required"
    removeCheck = checked "a terrain removal" removeTarget $ \caller (key, cell, pick) → tsRemoveCheck services (identityOf caller) key cell pick
    removeAct = starting "a terrain removal" terrainRemoveRequestType removeTarget $ \caller (key, cell, pick) → tsRemoveStart services (identityOf caller) key cell pick

    -- narrow ---------------------------------------------------------------------------------------------
    narrowTarget = \case
      [VCapability handle, cell, expected, target, pick] → do
        found ← decodeCell cell
        (observed, wanted) ← decodeNarrowing (tsMaterialValid services) expected target
        authority ← case pick of
          VNil → Right Nothing
          VCapability token → Right (Just (capabilityKey token))
          _ → Left "the pick must be a pick authority"
        Right (capabilityKey handle, found, observed, wanted, authority)
      _ → Left "an arena, a cell, the observed solid, a target mask and an optional pick are required"
    narrowCheck = checked "a terrain narrowing" narrowTarget $ \caller (key, cell, observed, wanted, pick) → tsNarrowCheck services (identityOf caller) key cell observed wanted pick
    narrowAct = starting "a terrain narrowing" terrainNarrowRequestType narrowTarget $ \caller (key, cell, observed, wanted, pick) → tsNarrowStart services (identityOf caller) key cell observed wanted pick

    -- replace ---------------------------------------------------------------------------------------------
    replaceTarget = \case
      [VCapability handle, record, pick] → do
        authority ← case pick of
          VNil → Right Nothing
          VCapability token → Right (Just (capabilityKey token))
          _ → Left "the pick must be a pick authority"
        replacement ← decodeReplacement (tsMaterialValid services) (isJust authority) record
        Right (capabilityKey handle, replacement, authority)
      _ → Left "an arena, a replacement and an optional pick are required"
    replaceCheck = checked "a terrain replacement" replaceTarget $ \caller (key, replacement, pick) → tsReplaceCheck services (identityOf caller) key replacement pick
    replaceAct = starting "a terrain replacement" terrainReplaceRequestType replaceTarget $ \caller (key, replacement, pick) → tsReplaceStart services (identityOf caller) key replacement pick

    -- incarnation and acknowledge ----------------------------------------------------------------------------
    incarnationCheck = checked "a terrain incarnation read" arenaTarget $ \caller key → tsIncarnationCheck services (identityOf caller) key
    incarnationAct = starting "a terrain incarnation read" terrainIncarnationRequestType arenaTarget $ \caller key → tsIncarnationStart services (identityOf caller) key

    acknowledgeTarget = \case
      [VCapability handle, operation] → (,) (capabilityKey handle) <$> operationId operation
      _ → Left "an arena and an operation identity are required"
    acknowledgeCheck = checked "a terrain acknowledgment" acknowledgeTarget $ \caller (key, _) _ _ → fmap (clipText 200) <$> tsAcknowledgeCheck services (identityOf caller) key
    acknowledgeAct context values = do
      calling ← callingIn facade context
      case requireInstance calling of
        Left why → failEngine facade ("a terrain acknowledgment was made with no instance running: " <> why)
        Right _ → case acknowledgeTarget values of
          Left why → failEngine facade ("a terrain acknowledgment was valid at its check and is not at its action: " <> why)
          Right (key, operation) →
            tsAcknowledge services key (fromIntegral operation) >>= \case
              Left why → refuseOrdinarily (clipText 200 why)
              Right answer → pure [VText answer]

    -- status, grow_storage and retry_storage ------------------------------------------------------------------
    arenaTarget = \case
      [VCapability handle] → Right (capabilityKey handle)
      _ → Left "an arena is required"
    statusCheck = checked "a terrain status" arenaTarget $ \caller key → tsStatusCheck services (identityOf caller) key
    statusAct = starting "a terrain status" terrainStatusRequestType arenaTarget $ \caller key → tsStatusStart services (identityOf caller) key

    growTarget = \case
      [VCapability handle, bytes] → (,) (capabilityKey handle) <$> storageBytes "new_bytes" bytes
      _ → Left "an arena and the new allowance in bytes are required"
    growCheck = checked "a terrain storage growth" growTarget $ \caller (key, bytes) → tsGrowCheck services (identityOf caller) key bytes
    growAct = starting "a terrain storage growth" terrainGrowRequestType growTarget $ \caller (key, bytes) → tsGrowStart services (identityOf caller) key bytes

    retryCheck = checked "a terrain storage retry" arenaTarget $ \caller key → tsRetryCheck services (identityOf caller) key
    retryAct = starting "a terrain storage retry" terrainRetryRequestType arenaTarget $ \caller key → tsRetryStart services (identityOf caller) key

    -- region --------------------------------------------------------------------------------------------
    regionTarget = \case
      [VCapability handle, region] → (,) (capabilityKey handle) <$> decodeRegion region
      _ → Left "an arena and a region are required"
    regionCheck = checked "a terrain region read" regionTarget $ \caller (key, region) → tsRegionCheck services (identityOf caller) key region
    regionAct = starting "a terrain region read" terrainRegionRequestType regionTarget $ \caller (key, region) → tsRegionStart services (identityOf caller) key region

    -- decode_corners ------------------------------------------------------------------------------------
    decodeCornersTarget = \case
      [VInteger mask, VText text] → cornersOfText (tsMaterialValid services) mask text
      _ → Left "a corner_mask and a corner_data are required"
    decodeCornersCheck = instanceArgumentCheck facade $ \_ values → pure (either refuseText (const Nothing) (decodeCornersTarget values))
    decodeCornersAct _ values = case decodeCornersTarget values of
      Left why → failEngine facade ("a corner_data was valid at its check and is not at its action: " <> why)
      Right corners → pure [terrainCornersValue corners]

    -- release -------------------------------------------------------------------------------------------
    -- Another instance's handle and a handle of another kind are ordinary errors before any service is asked; a handle that
    -- has ended is the release path's own to answer.
    releaseCheck ∷ ArgumentCheck
    releaseCheck owner = \case
      [VCapability handle] → do
        calling ← whoIsCalling facade owner
        case requireInstance calling of
          Left why → pure (refuseText why)
          Right caller → fmap (clipText 200) <$> tsReleaseCheck services (identityOf caller) (capabilityKey handle)
      _ → pure Nothing

    releaseAct = \case
      [VCapability handle] → (\word → [VText word]) <$> tsRelease services (capabilityKey handle)
      _ → pure []
