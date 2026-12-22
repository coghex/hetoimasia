# hetoimasia-lua-engine

The Lua-first engine's **configuration boundary and role policy** (LFE-3, LFE-6 and LFE-8 of
[the design](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/designs/lua_first_engine_design.md)): a strict parser for
the format-1 launch manifest `hetoimasia.json`, from supplied bytes to a
resolved role, entry and tick configuration, the **fixed M1 profile** of
limits with validated, smaller test profiles, the **M1 behavior selection**: which
export field each role selects, the exact cadence rules and the export-module ceilings,
and the **boot checkpoint**: the proof, before any authored Lua, that the manifest
parsed is the manifest the content scan pinned and that every declared entry names an
inventoried regular file; and the **session coordinator** (LFE-13), which composes the
selected roles' VMs into one session and owns how they start, advance, fail and stop together.

The library opens no folder, starts no Lua, worker, window or GPU, prints nothing and
exits nowhere. Its manifest, profile and behavior modules perform no IO: every function
is pure and returns a plain value or a bounded refusal. The boot checkpoint reads only
through the verified read the caller passes it (normally the content inventory's), and
imports no module that opens a file itself. The **M1 request adapter**
(LFE-7) is the `request` sublibrary beside it, in a source directory of its own
so that this one stays pure: see [below](#the-m1-request-adapter). The **raw-data provider**
(LFE-10) is the `data` sublibrary, the **module coordinator** (LFE-11) the `modules` sublibrary, the **texture
pipeline** (LFE-16) the `texture` sublibrary, the **authoring facade** (LFE-12) the `facade` sublibrary and the **session
coordinator** (LFE-13) the `session` sublibrary, for the same reason:
see [the data provider](#the-raw-data-provider-lfe-10), [the coordinator](#the-module-coordinator-lfe-11),
[the texture pipeline](#the-texture-pipeline-lfe-16), [the facade](#the-authoring-facade-lfe-12) and
[the session coordinator](#the-session-coordinator-lfe-13).

The library depends on `hetoimasia-foundation` (its `Duration`, checked
nanoseconds from 1 to 2^64 − 1), on the Lua host and its runtime
(`hetoimasia-scripting-lua` and its `runtime-lua` sublibrary, for the behavior
selection only: the manifest and the profile import nothing of them) and on `array`,
`base`, `bytestring`, `containers` and `text`; and, for the boot checkpoint only, on the
public modules of `hetoimasia-content` (the anchored root, the logical identity policy
and the inventory). It depends on no GLFW, Vulkan, console, sample or game package, and it
imports no module that performs IO of its own. Later slices add the rest of the role
composition to this package; they are not here.

| Module | Contents |
| --- | --- |
| `Hetoimasia.LuaEngine.Manifest` | `parseManifest`, `parseManifestWith`; `Manifest`, `RoleSelection`, `declaredEntries`; every refusal type |
| `Hetoimasia.LuaEngine.Profile` | `fixedM1Profile`, `validateProfile`; the limit types and their accessors; the derived values |
| `Hetoimasia.LuaEngine.Behavior` | `behaviorField`, `exportLimits`, `cadenceOf`, `behaviorRequest`; `CadenceRefusal` |
| `Hetoimasia.LuaEngine.Boot` | `contentConfiguration`, `bootCheckpoint`, `bootCheckpointFrom`, `checkManifestPinned`; `Checkpoint`, `ResolvedEntry`, `BootRefusal` |
| `Hetoimasia.LuaEngine.Request` (sublibrary `request`) | the M1 request policy over a validated profile and the exact common result adapter: `m1Requests`, `startM1`, `m1ArgumentCheck`, `m1RequestBindings` |
| `Hetoimasia.LuaEngine.Data` (sublibrary `data`) | the raw-data provider over the content package's read pool and the per-VM byte bank: `dataService`, `dataEndpoint`, `dataKey`, `startData`, `dataArgumentCheck`, `newByteBankFor` |
| `Hetoimasia.LuaEngine.Modules` (sublibrary `modules`) | the module-job coordinator over the loader, the request protocol and the read pool: `withModuleCoordinator`, `coordinatorPlan`, `coordinatorEndpoint`, `attachLoader`, `moduleKey`, `startModule`, `moduleArgumentCheck`, `bootModule`, `lookupImmediate`, `coordinatorCounts`, `awaitDrained` |
| `Hetoimasia.LuaEngine.Texture`, `Hetoimasia.LuaEngine.Texture.Backend` (sublibrary `texture`) | the texture pipeline: `textureSpec`, `withTexturePipeline`, `newTextureOwner`, `textureService`, `textureEndpoint`, `textureKey`, `startTexture`, `textureArgumentCheck`, `withTexture`, `releaseTexture`; and the backend port `TextureBackend`, `Upload`, `UploadSink` |
| `Hetoimasia.LuaEngine.Scene` (sublibrary `scene`) | the fixed M1 scene schema: `sceneLimits`, `prepareScene`, `PreparedScene`, `SceneContent`, `textureUses`, `SceneRefusal`, `sceneCandidate`, `initialContent`, `sceneSchema`, `sceneArgumentCheck`, `scenePublishBinding` |
| `Hetoimasia.LuaEngine.Facade` (sublibrary `facade`) | the M1 authoring surface of one VM: `newFacade`, `FacadeSpec`, `FacadeEndpoints`, `installFacade`, `facadeInstanceConfig`, `facadeRequestEndpoints`, `declareInstance`, `forgetInstance`, `inventoryResolver`, `lexicalResolver`, `withOutput`, `writeAuthored`, `newInstanceIds` |
| `Hetoimasia.LuaEngine.Session`, `.Session.Failure`, `.Session.Pacing`, `.Session.State` (sublibrary `session`) | the session coordinator: `runSession`, `SessionSpec`, `Session`, `sessionStatus`, `sessionOutcomeNow`, `requestStop`, `latchTerminalFailure`; the status and outcome vocabulary, the failure schema and its bounds, the pure pacing arithmetic and the pure state machine; `Harness` as an abstract type and `noHarness` |
| `Hetoimasia.LuaEngine.Session.Harness` (private sublibrary `session-harness`) | the session's test seams: the probe, the second instance of a role and the tick counter's base; reachable from this package's own test suite alone |

Every other module is hidden. A client of the pure boundary imports the manifest, the profile and the behavior modules.

## The manifest

`parseManifest bytes` takes the bytes of exactly one root manifest and returns
a `Manifest` or the first `ManifestError`. The caller reads the file and names
the root; this package never learns a path.

```haskell
parseManifest ∷ ByteString → Either ManifestError Manifest
parseManifestWith ∷ Profile → ByteString → Either ManifestError Manifest
```

### What a `Manifest` holds, and what it does not claim

- `manifestBytes` are the exact bytes that were parsed (the caller's buffer, not
  a reserialization), so later anchored inventory and fingerprint work checks
  what was actually parsed.
- `manifestId` is the validated stable content identifier, exactly as written.
- `manifestRoles` is `GameplayOnly`, `PresentationOnly` or `BothRoles`. A
  gameplay role carries its tick `Duration` and a presentation role carries no
  tick, so a tick without gameplay, or gameplay without a tick, cannot be
  represented. Each role records its selected entry text and whether it came from
  the role's own `entry` (`ExplicitEntry`) or from the common one
  (`CommonEntry`). A text both roles share is one authored input that each VM
  will still load independently.
- `manifestCommonEntry` and `declaredEntries` keep **every declared entry
  text**, including a common `entry` that every role overrides. The later
  inventory check must cover all of them, not only the selected ones.
- Array order in `vms` is not startup or dependency order and is not recorded.
  No bootstrap VM is invented and no role is created to satisfy an entry.

The result claims nothing about the filesystem. Entry texts are kept exactly as
decoded: the root-relative literal-path grammar, NFC and case identity (LFE-5),
inventory regular-file presence (LFE-6) and hash verification are the content
layer's, and run before any Lua. The parser has no path normalization of its own
that could disagree with that layer.

### Syntax

A non-executable UTF-8 JSON object. RFC 8259 is the grammar; this profile is
stricter in these ways, all refused as `ManifestSyntax`:

- at most **65,536 bytes**, whitespace included (`ManifestTooLarge`, decided
  first and without reading the bytes);
- well-formed UTF-8 (`InvalidUtf8`) and no byte order mark (`ByteOrderMark`);
- no comments, trailing commas, `NaN`, `Infinity`, single quotes, unescaped
  control characters U+0000–U+001F, invalid escapes, or unpaired surrogate
  `\u` escapes; whitespace is only space, tab, line feed and carriage return;
- nesting of at most **eight containers**, the outer object counting
  (`NestingTooDeep`), enforced as containers open;
- no duplicate object key **after JSON escape decoding**, at every object
  (`DuplicateKey`, with the path). Duplicates are looked for before any object is
  collapsed into a map, so there is no last-key-wins behavior;
- nothing but whitespace after the object (`TrailingData`), and the root is an
  object (`RootNotObject`).

No includes, interpolation or execution exist.

**Bounds.** The byte and depth limits come from the profile and are enforced
during parsing, not after a tree exists. A number is kept as slices of the input
and examined by digit counts: no value, `Integer`, power of ten or allocation
grows with an exponent's size, so `1e999999999` costs no more than its nine
digits. Strings and arrays are bounded by the input.

### Schema

| Field | Contract |
| --- | --- |
| `format` | Required JSON number whose **exact decimal value is 1**: `1`, `1.0`, `1e0`, `10E-1` and `0.1e1` are accepted; `1.00000000000000000001`, `0.99999999999999999999`, `-1` and `1e999999999` are refused (`UnsupportedFormat`). Never converted to binary floating point. A string is refused. |
| `id` | Required, 1–64 ASCII characters matching `[a-z][a-z0-9_-]*` (`InvalidId`). Exact case, never derived from a folder. |
| `entry` | Optional common entry text; the fallback for a selected role without its own. |
| `tick_seconds` | Decimal text, required exactly when gameplay is selected (`TickRequired`) and forbidden for presentation only (`TickForbidden`). No default. |
| `vms` | Optional array of one or two role declarations (`EmptyVms`, `TooManyVms`). Absent selects both roles. |

A role declaration is an object with required `role` and `clock` strings and
optional `entry`, and no other field. Only `gameplay`/`logical` and
`presentation`/`elapsed` pair (`UnknownRole`, `UnknownClock`, `ClockMismatch`),
and a role appears once (`DuplicateRole`). An explicit per-role `entry` overrides
the common one; a role with neither is `MissingEntry`.

No `mods`, dependency, compatibility, asset-list, window, cadence or metadata
field is accepted (`UnknownField`). `null` is `NullValue` and a wrong type is
`WrongType`; nothing is ignored or coerced.

### `tick_seconds`

ASCII digits, optionally followed by a decimal point and one to nine digits, with
at least one digit before the point. No sign, exponent, whitespace, fraction
expression, JSON number substitution or default. Leading zeros and trailing
fraction zeros are harmless. The value converts **exactly** to whole nanoseconds
and must be at least 1 and at most 2^64 − 1 (the profile's maximum):
`"0.000000001"` and `"18446744073.709551615"` are the endpoints, and `"0"`,
`"18446744073.709551616"` and a tenth fraction digit are refused with a
`TickProblem`. A whole part too large to matter is refused before it is
converted. There is no rounding.

The `lua` command's own `parseSeconds` accepts the same text for its options. It
is console code and the engine never imports the console, so this package has
its own implementation of the same contract; the console is unchanged.

### Which refusal comes first

The order is fixed, and for a syntactically valid document it never depends on
member order:

1. the byte limit;
2. syntax, on the whole document: UTF-8, byte order mark, grammar and nesting
   (at the first offending byte), duplicate keys (the first object in document
   order that has one, then its first repeated key), trailing data;
3. the schema: unknown fields (the least key by code point, never the first
   written), then `format`, `id`, `entry`, `vms` (elements by index) and
   `tick_seconds`.

A refusal cites a location, never unbounded text: every offending string is an
`Excerpt` cut to 64 code points, and a `FieldPath` is at most eight segments.
Reordering the elements of a valid `vms` array resolves to the same
configuration; a refusal may cite an element's index.

## The fixed M1 profile

`fixedM1Profile` holds the production values, **defined once** and selected by
the future assembly. Nothing reads them from Lua, a manifest, the environment or
the command line, and there is no tuning API. Each limit is one constructor of a
closed type whose unit is the type: `ByteLimit` (`Bytes`), `CountLimit` (`Count`)
and `DurationLimit` (`Duration`). Read one with `bytesLimit`, `countLimit` or
`durationLimit`. KiB, MiB and GiB are powers of 1024.

| Family | Fixed M1 values |
| --- | --- |
| Manifest and content | 64 KiB manifest; depth 8 containers; 10,000 inventory entries including root; 32 path segments; 1,024 UTF-8 path bytes and 255 per segment, on the native/supplied and NFC forms |
| Hashing | 64 MiB per file; 1 GiB per root, summed by path; 64 KiB streaming buffer |
| Modules | 1 MiB source; 256 identities per VM including pending and failed; chain depth 32 including the root; 16 MiB uncompiled source bank per VM with 1 MiB reserved for the active chain's progress |
| Instances and requests | 2 instances per VM; the normal launcher creates one root per role; 16 accepted, unretired requests per instance and 64 per VM |
| Data and copied values | 8 MiB data or result; 64 MiB retained data bytes per VM; a copied crossing of 16 MiB, depth 8 and 65,536 elements |
| Scenes | 4,096 sprites; 2 MiB encoded input; depth 4; one latest scene and one bounded publication draft per window; no publication FIFO |
| Diagnostics | message 2 KiB; traceback 8 KiB; complete role-failure record 16 KiB; opaque instance ID 128 UTF-8 bytes; engine report 64 KiB with at most 16 secondary summaries of 2 KiB each; print and warn 4 KiB per call |
| PNG | 32 MiB encoded; 4,096 chunks; axes 1–2,048; 4,194,304 pixels; 40 MiB of inflated scanlines; 128 MiB accounted payload and workspace per texture pipeline |
| Textures | memory only: 512 MiB of nominal bytes per UI instance and 1 GiB per session, every texture charged at least 4 KiB; no count of textures is a limit |
| Windows and sprites | 1 pending, live and retiring window slot per UI instance; title 512 UTF-8 bytes; requested width and height 1–4,096; x and y in [−1,000,000, 1,000,000]; width and height in (0, 1,000,000] |
| Native budget selection | 2 target records; 2 frame slots per window and 4 aggregate; 4 frameless batches; 2 generations per target; 16 tracked images per generation; 2 GiB accounted native bytes; 4,096 objects; reclaim pass of 64 records; 32 progress actions per turn; 100 ms maximum idle backoff |
| Workers | 2 I/O workers, 1 decode worker, 2 texture pipeline lanes |
| Numeric ranges | Lua logical tick, cadence, offset and wait counts and generated public counters through 2^63 − 1 (init tick 0, positive counts from 1); manifest duration through the full positive Word64 nanosecond range |

These are **configuration values**, not proof of live accounting, codec
allocation safety, GPU availability or a total Lua or process memory cap. The
slices that own admission and retirement enforce them, along with Float32
geometry, elapsed conversion and scheduling. They bound engine service payloads,
not Lua or process memory. The native budget values stay CPU data here; mapping
them into the backend's validated model belongs to the graphics composition.

### Derived, not stored

- `pngOutputBytes` is `rgba8BytesPerPixel` (4) times the pixel limit: 16 MiB.
  The same value is reserved at texture admission.
- `sceneElementBound` is 6 fixed elements plus 6 per sprite under the
  copied-value element counting (a table is one element, a key none): 24,582 at
  4,096 sprites, within 65,536. `sceneCallElementBound` adds the window handle a
  publishing call carries beside the scene (`sceneCallExtraElements`, one element:
  the reader keeps one counter for all the arguments of a call): 24,583 at 4,096
  sprites. Validation relates the call's count, not the scene's alone, to
  `CopiedValueElements`, and the call's bytes (`SceneInputBytes` plus
  `sceneCallExtraBytes`, 64) to `CopiedValueBytes`, so a profile that validates
  can always carry a publishing call; a profile whose limit is exactly the
  scene-only bound is refused.
- The **six adopted scene revisions per target** are not a limit here. The
  profile records the two frame slots per window; the graphics composition
  derives six from them (`2 * (slots + 1)`, owned by the Vulkan package, which
  this package never imports) and defers adoption when full.

### Smaller injected profiles

A test builds one by changing a copy of `profileSpec fixedM1Profile` and
validating it. `validateProfile` checks, in order, that the derived products fit
64 bits (`DerivedOverflow`), that every limit is positive and **no larger than
its fixed value** (`LimitNotPositive`, `LimitAboveFixed`), that every limit is
**at least the least the engine's own schema, format and crossings need of it**
(`LimitBelowMinimum`, below), and that the relations below hold
(`RelationBroken`). A profile can only shrink; no value is clamped. The 64-per-VM request limit is not "corrected" to fit 16 per instance
times 2 instances: independently bounded maxima need not be simultaneously
attainable.

#### The least each limit may be (`Hetoimasia.LuaEngine.Profile.Minimum`)

Most limits are **caps on what comes in** (a manifest, a module's source, a data file, a PNG, a request, a scene, a window, a native budget): a cap too small to hold any real input refuses content, loudly and early, and breaks nothing the engine makes itself, so the least such a cap may be is the least positive value, one. A few limits are **bounds on what the engine itself writes or hands across**; a bound below the least its own schema, format or crossing needs would be a promise it cannot keep, and validation refuses it (`LimitBelowMinimum LIMIT GIVEN LEAST`, after the ceilings and before the relations), so a profile it accepts is one the engine can use without a second refusal at the point of use:

| Limit | Least | Why |
| --- | --- | --- |
| `RoleFailureRecordBytes` | 37 (`schemaWordsBytes`: the longest code `state_unavailable` 17, stage `shutdown` 8 and role `presentation` 12) | a failure record's schema words cannot be shortened; every text is cut away first, so the whole-record cap holds for every code, stage and role only from here up (round 9's finding: a bound of 2 was accepted) |
| `InstanceIdBytes` | 6 (`minimumInstanceIdBytes`) | the first identity the session issues |
| `PrintWarnBytes` | `minimumPrintWarnBytes` of the identity bound | a warning must be able to name its writer, end in the marker and a line end |
| `CopiedValueBytes` | `minimumCopiedValueBytes` of the identity and print bounds and the most text a failure may hold (`failureTextBytes`) | what the facade itself makes cross the value boundary, the [status record](#the-session-controls-lfe-26) of two failed roles included (565 at the smallest bounds) |
| `CopiedValueElements` | the larger of `sceneFixedElements + sceneElementsPerSprite + sceneCallExtraElements` (13) and `minimumStatusElements` (30) | a publishing call of one sprite and the largest status record must be able to cross |
| `CopiedValueDepth` | `minimumStatusDepth` (3) | the status record nests three deep: the record, a role, a failure |
| `PngPipelineWorkspaceBytes` | 4 (`rgba8BytesPerPixel`) | a texture holds at least one RGBA8 pixel |
| `TextureBytesPerUiInstance`, `TextureBytesPerSession` | 4,096 (`textureMinimumChargeBytes`) | a texture is charged at least the minimum charge, so a bank that cannot hold one cannot admit any; that the instance bank also holds the admission's reservation (the larger of the largest level and the minimum charge) is the relation `OutputWithinTextureBytesPerUi` |
| every other byte, count and duration limit | 1 (1 ns) | a cap on what comes in, or on a text cut visibly to it; the relations then keep them consistent (the smallest legal profile, every limit at its least, satisfies all of them) |

The facade's own check of the first six (`LimitBelowFormatting`) is a guard that no validated profile reaches; the other bounds the session and its services check (`NotRepresentable`: a value that does not fit a machine integer; the texture pipeline's job capacity and PNG limits; the scene limits) are unreachable for a validated profile because every ceiling is within the machine integers and every least is at least one. The examples (`Profile`, *the least each limit may be*) accept each limit at its least and refuse it one below, for every limit.

| Relation | Meaning |
| --- | --- |
| `ManifestWithinHashFile`, `ModuleSourceWithinHashFile`, `HashFileWithinHashRoot` | the manifest and a module are files the hashing limit admits, and a file fits its root |
| `ActiveChainReserveHoldsModuleSource`, `ActiveChainReserveWithinSourceBank` | the active-chain reservation can hold one module's source and fits the bank |
| `ChainDepthWithinIdentities`, `RequestsPerInstanceWithinVm` | an active chain is among the cache identities; an instance's requests are among its VM's |
| `DataWithinRetainedBank`, `DataWithinCopiedValue` | a data result fits the VM's retained bytes and the crossing |
| `SceneInputWithinCopiedValue`, `SceneDepthWithinCopiedDepth`, `SceneElementsWithinCopiedElements` | scene limits fit the copied-value ceilings, the publishing call's window handle (one element, 64 bytes) included |
| `FailureRecordHoldsMessageAndTraceback`, `FailureRecordHoldsInstanceId`, `SecondarySummariesWithinReport` | a failure record holds its parts; the secondary summaries fit the engine report |
| `SegmentWithinPath`, `PathSegmentsWithinPathBytes` | a segment fits the path; each segment takes at least a byte |
| `PixelsWithinAxes` | the pixel limit does not exceed the axis limit squared |
| `OutputWithinTextureBytesPerUi`, `TextureBytesPerUiWithinSession`, `OutputWithinPipelineWorkspace`, `InflatedScanlinesWithinPipelineWorkspace` | one image's output fits a UI instance's bytes, which fit the session's, and fits the pipeline workspace with the inflated scanlines |
| `FrameSlotsAggregateHoldsWindow`, `FrameSlotsAggregateWithinTargets` | the aggregate holds one window's slots and no more than all targets could use |

## The M1 behavior selection

LFE-8 adds the policy that sits over the Lua runtime's generic behavior mechanism
([`hetoimasia-scripting-lua`](../scripting-lua/README.md#export-modules-and-captured-behaviors)).
That mechanism evaluates an export module, keeps its returned table in the VM, validates a behavior's
fixed schema and captures its hooks for an instance; it knows no role. This module is the M1 choice made
over it, and it is as pure as the rest: it evaluates nothing and starts no VM. It imports only the
Lua host's and runtime's public modules, which a boundary example checks.

| Function | What it decides |
| --- | --- |
| `behaviorField role` | the export field a role selects: `gameplay` or `presentation`, read by raw access; nothing else in the table is looked at |
| `exportLimits profile` | the source, identity and chain ceilings of a VM's export modules and of the Lua host's module loader (LFE-9), from the profile: `ModuleSourceBytes` (1 MiB), `ModuleIdentitiesPerVm` (256), failed and in-progress ones counted, and `ModuleChainDepth` (32), the root counted; the loader holds exactly these, and `Test.LuaEngine.Loader` runs a real owner configured from the fixed profile |
| `cadenceOf role shape` | the interval a behavior's `update` falls due on, from what its table read as, or the first `CadenceRefusal` |
| `behaviorRequest role identity label facade name class` | the request that admits an instance of a role's behavior: the field, the injected facade and the role's rule |

The role and the facade are the caller's: the assembly supplies the role, and the facade is the narrow
per-instance value the later service package builds. Nothing a module's returned table says chooses
either. The manifest's tick duration keeps its full positive 64-bit range: gameplay's cadence is a whole
number of ticks of whatever tick duration the owner was configured with, and nothing here defaults or
changes one.

### Cadence

Applied to a behavior that has an `update` hook. A behavior without one has no cadence, stays alive until
it is stopped, and has neither cadence field: either is an error (`CadenceWithoutUpdate`).

| Role | `every_ticks` | `every_seconds` |
| --- | --- | --- |
| gameplay | optional, default 1; a Lua **integer** from 1 through 2^63 − 1 | refused (`FieldNotAllowed`) |
| presentation | refused (`FieldNotAllowed`) | **required**; a Lua integer or float, finite and positive |

* A tick count must be an integer. An integer-valued float such as `1.0`, a numeric string, zero, a negative
  number and a table are refused (`TicksNotInteger`, `TicksNotPositive`); nothing is coerced. 2^63 is not an
  integer (Lua reads it as a float), so overflow is refused too.
* Seconds convert **exactly**: the value the Lua number represents (an integer's, or the exact rational a
  double is) times 1,000,000,000, rounded **upward**, must be a positive 64-bit count of nanoseconds
  (`SecondsTooLarge` otherwise). The conversion is `Integer` arithmetic, never a floating product that could
  overflow or round down, and never the source literal: `0.1` is the nearest double to a tenth, which is
  slightly above it, so it converts to `100000001` ns. A positive input below a nanosecond is one nanosecond,
  never zero. There is no default interval for a UI.
* The result is an `Interval` (`LogicalTicks`, or `ElapsedEvery`) the runtime resolves exactly or not at all
  through its existing scheduler; there is no new timer and no change to `dt`.

### What proves it

`Test.LuaEngine.Behavior`: the field of each role; the limits from the fixed profile and a smaller validated
one; the gameplay endpoints (1 and 2^63 − 1), the refusals of zero, negatives, floats of any value, strings and
tables, and of seconds; presentation's mandatory interval, finite and positive checks, sub-nanosecond input
rounded upward, `0.1`, the largest accepted count and the first refused one, checked against an independently
written integer oracle over the doubles on both sides of the boundary and across a spread of magnitudes; the
no-update behaviors; and the request carrying the role's rule.

## The boot checkpoint

`Hetoimasia.LuaEngine.Boot` is the small manifest-to-inventory check that runs after
the content scan and before any authored Lua (LFE-6). It starts no VM, worker, pool,
window or launcher command, parses and compiles no Lua, and claims nothing about the
behavior of an entry. The launcher opens the content root once, scans it into an
`Inventory` ([the content package](../content/README.md#whole-folder-inventory-and-verified-reads-lfe-6)),
keeps the same anchored root for the session, and asks this module for the result.

```haskell
contentConfiguration ∷ Profile → Either ConfigurationRefusal ContentConfiguration
bootCheckpoint       ∷ Profile → Inventory → VerifiedReader → IO (Either BootRefusal Checkpoint)
bootCheckpointFrom   ∷ Profile → ContentRoot → Inventory → IO (Either BootRefusal Checkpoint)
checkManifestPinned  ∷ Inventory → Manifest → Either BootRefusal ()
```

`contentConfiguration` is the only place the content layer's numbers come from: the
fixed M1 profile gives 10,000 entries including the root, 32 segments, 1,024 path bytes
and 255 per segment, 64 MiB per file, 1 GiB per root and a 64 KiB buffer, and a validated
smaller profile gives smaller ones through the same check. The content package holds no
default.

A `VerifiedReader` is the narrow service the checkpoint reads the manifest through
(`bootCheckpointFrom` passes the inventory's own `readVerified` over the open root). The
checkpoint, in order:

1. names `hetoimasia.json` exactly (a name the limits in force cannot hold is
   `ManifestNameRefused`);
2. asks the inventory alone: no such entry (including a root that holds only
   `Hetoimasia.json`, and a valid manifest in the parent folder) is `ManifestAbsent`; a
   directory at that name is `ManifestNotAFile`; an inventoried length above the 64 KiB
   manifest limit is `ManifestOverLimit`, decided before a byte is read. No other
   spelling and no other folder is searched;
3. reads the pinned bytes through the verified reader within that limit (a refused read
   is `ManifestReadRefused`, with the read's own outcome), compares them once more with
   the inventoried length and digest (`ManifestNotPinned`), and **parses the manifest
   from those bytes**, so the bytes parsed are the bytes pinned and nothing is ever
   reserialized or compared as JSON (`ManifestRefused` carries the parser's refusal,
   whose schema and depth behavior is unchanged);
4. validates every declared entry text, in `declaredEntries` order, as a literal
   root-relative reference under the content identity policy and requires it to name an
   inventoried regular file: `EntryReferenceRefused`, `EntryAbsent` (including a case
   mismatch) or `EntryNotAFile`. A common `entry` that every selected role overrides is
   checked like any other.

A `Checkpoint` carries the manifest, the manifest's content key, a `ResolvedEntry` (slot,
text, key and inventoried length) for every declared entry, and the content key each
selected role will load, gameplay before presentation. The later launcher consumes it
under the root it already holds; this package neither starts those roles nor wires the
`run` command.

`checkManifestPinned` answers the other order: a `Manifest` parsed from revision A while
the scan pinned revision B is refused with `ManifestNotPinned` however alike the two
documents parse, because it compares the parsed manifest's exact bytes with the
inventoried length and SHA-256.

Ordinary refusals are values. Cancellation, misuse and a failing reader propagate as the
exceptions they are; the checkpoint holds no handle and no buffer beyond the manifest
bytes it was handed, which it keeps only inside the `Manifest` it returns, so there is
nothing to release.

### What proves it

`Test.LuaEngine.Boot`, over real temporary folders and the packages' public interfaces
only: the content configuration from the fixed profile (the approved numbers, read back)
and from a validated smaller one; a common entry, separate entries with a fully overridden
common entry, and both one-role arrangements; the manifest at exactly 65,536 bytes and one
past it (refused before the reader is called), under the fixed and a smaller profile; a
missing manifest, a case-mismatched one, one in the parent folder, a directory at its name;
the A/B cases (a replaced manifest of the same or another length, valid or not, refused at
the read; a manifest parsed from A beside a scan that pinned a valid or an equivalent B
refused; the same bytes accepted; a reader that returns other bytes refused); every
declared entry refused when it is an invalid reference, absent, a case mismatch or a
directory; cancellation while the checkpoint holds the read, after which the root still
closes and a fresh checkpoint is whole; a failing reader propagating; two folders booting
independently; and a separately compiled client composing the root, the scan and the
checkpoint through public modules.

## The M1 request adapter

`Hetoimasia.LuaEngine.Request` (LFE-7, sublibrary `request`) is M1's policy and result adaptation over the host's
opt-in admission, [`Hetoimasia.Scripting.Lua.Admission`](../scripting-lua/README.md#atomic-request-admission). The
host supplies the mechanism: one transaction that reserves a request's places, result lease and provider credits
together or answers busy with nothing reserved, the timing assignment, the required-failure latch, the one-shot
settlement and the cancellation race. This module supplies what is M1's. It depends on the profile, on `scripting-lua`
and its `runtime-lua` and on base libraries, imports no private module of the host, and imports nothing of a game, a
window, a GPU, the console or the content layer. It implements **no service**: a texture, data, module or window
service builds its own request-producing binding from `startM1`, with its own endpoint, expected failure codes,
credits and lease, and assembles the four operations under `api.request`.

### Policy from the profile

`m1Requests profile handles` reads, once, from a validated `Profile`: 16 accepted, unretired requests per instance
and 64 per VM (`RequestsPerInstance`, `RequestsPerVm`; the 64 is **not** reduced to the 32 two instance slots reach, so
the aggregate refusal is exercised with a validated smaller profile), the copied-value ceilings (`CopiedValueBytes`,
`CopiedValueDepth`, `CopiedValueElements`), the 2 KiB message (`MessageBytes`), the path bound (`PathBytes`) and the
numeric ceiling (`LuaIntegerMaximum`, 2^63 − 1: the largest tick, offset and request number). A smaller injected
profile reaches the adapter only through `validateProfile`.

### What a script sees

A request-producing call, written by a service, is a dot call and answers two values: `request, nil` when accepted,
or `nil, {code = "busy", message = TEXT}` when a temporary bank had no room (`m1StartResults`, `m1StartSchemas`). Busy
is data: not an error, not the instance's failure, with no handle, provider action or partial reservation; a later
call may succeed, nothing retries it, and the message is bounded by `MessageBytes`.

The request is an opaque handle owned by the instance that made it, including across two instances of one VM
(`m1HandleType`, over the `RequestHandles` the owner is given). The four operations (`m1RequestBindings`):

| Operation | Answers |
| --- | --- |
| `ready(r)` | a Boolean; consumes nothing |
| `take(r)` | `{status="pending"}`, consuming nothing; otherwise exactly one fresh record, and the handle is spent: `{status="success", value=VALUE}`, `{status="failure", error={code=CODE, message=TEXT, root=ID, path=PATH}}` or `{status="cancelled"}` |
| `cancel(r)` | `"cancelled"` when this call won the settlement, `"already_settled"` when the request had settled |
| `wait(r)` | no values; suspends cooperatively without blocking the VM thread and consumes nothing; refused in `init` and `shutdown` before waiting |

Only the fields of the variant are present. A content failure carries `root` and `path`; a window failure omits them.
The message is bounded diagnostic detail, cut at a character with a visible `...` to the profile's bound, and the whole
envelope is measured against the owner's limits when the reply is accepted, so a settlement that is retained is one
that can be delivered. Wrong arity, wrong type, wrong kind of handle, another instance's or a spent handle, and a wrong
phase are ordinary Lua errors raised before any provider action (`recoverableRefusals`, and a precondition for the
phase); an invocation that catches one can still succeed, and it cannot clear a required failure that was latched.
Cancellation is itself a terminal result to take. The codes of a service's failures are the service's
(`askCodes`); this module does not classify filesystem or image failures.

### Permanent refusals

Wrong role, phase or ownership, a malformed or unrepresentable offset and exhausted request numbers are permanent:
ordinary Lua errors with no handle and no work, never busy. A service composes `m1ArgumentCheck` into its
request-producing binding with `withArgumentCheck`, which decides them from the copied argument values and the
engine's own state, before the action. A permanent refusal of the service's own (a second window while one is held, say)
is a check of its own beside it, and stays distinguishable from a bank that is merely full. Exhaustion or arithmetic
that fails after a valid admission is an engine failure, never a retroactive busy.

### What is not here

The content, data, module and texture services and their providers, the window service, the two-role startup and
failure coordinator, session and role escalation, time and output APIs, native resource banks and retirement, real
pacing and any claim of replay or cross-platform determinism. Fake providers prove the reservation and runtime
boundary here, not later real-provider accounting.

### What proves it

`Test.LuaEngine.Request.*`, in `lua-engine-tests`, run real instances on a real supervised scheduled owner with a
controlled fake provider, fake credit banks and fake lease resources, bindings written the way a facade writes them,
and validated smaller profiles: the busy record and its bound; 16 per instance at the fixed profile and the VM bound
through a profile whose instance bound is below it; every variant of the four operations; wrong phase, handle and
kind; the texture lease built and kept live after a take; the numeric ceiling and the request numbers from the
profile; the message, path and copied-value bounds, where a reply that breaks them is a provider defect and never an
envelope; a service's own permanent refusal said apart from busy; and required and optional failure through the
adapter. They build every fixture beside the suite from public host modules; none is imported from the host's suites.

## The raw-data provider (LFE-10)

`Hetoimasia.LuaEngine.Data` (the `data` sublibrary) answers a request for the exact bytes of an inventoried file. It is a
**composable typed endpoint**, not a Lua API: `api.content.data(path [, options])` of [the facade](#the-authoring-facade-lfe-12)
(LFE-12) parses its arguments with `dataKey`, builds its binding from `startData` and `dataArgumentCheck`, and declares `dataValueSchema`
(a byte string) for the common `take`. Nothing here is installed in a VM; the
examples drive it through a binding of their own. It imports the profile, the [request adapter](#the-m1-request-adapter),
the content package's public modules (`Identity`, `Inventory`, `ReadPool`) and the host's public modules, and nothing of a
game, window, GPU or console.

### What a script receives

A successful `take` yields `{status = "success", value = BYTES}`: the whole file copied to an ordinary Lua string, with NUL,
invalid UTF-8, a byte order mark, line endings and an empty file preserved. No text decoding, normalization, parser,
execution, serialization or Lua resource lease is involved, and the string is ordinary Lua memory after `take`: it stays
usable after the request retires and needs no release. The result and its envelope fit the profile's crossing: 8 MiB of
data plus the record around it is well inside 16 MiB. Nothing is cached: every request of a path repeats the verified
read.

An expected failure carries one of `not_found` (not an inventoried regular file: absent, a directory, another case, or a
file added after the scan), `content_changed` (the content is no longer what the scan pinned, or no longer a permitted
type), `io_error` or `too_large`, with the root and path of the file and a bounded message. A malformed address is a
permanent argument error before any admission (`dataKey` refuses it), never a content failure. The host's required and
optional rules, timing and cancellation apply unchanged: nothing is duplicated in the provider.

### What is reserved, and when

One transaction admits a request (the host's `startAdmitted`) and reserves, before the provider is handed anything:

| Reservation | Owner | For which requests |
|---|---|---|
| Request and result records, per-instance, per-VM and owner places | the host | every request |
| The file's known length in the VM's `ByteBank` (`data bytes`) | this service, one bank per VM: the profile's `RetainedDataBytesPerVm` (64 MiB), made only by `newByteBankFor`; `dataService` refuses a bank whose limit is not the profile's | an eligible file (a zero-byte file reserves none but still a slot) |
| One queue slot of the session's pool (`io queue`) | the pool | an eligible file |

A closure that lands between the argument check and the admission (the owner ended, or the pipeline began closing) is a permanent
refusal, never busy: the liveness credit fails inside the admission, and `startTexture` answers `TextureRefused` with the reason
(`TextureStarted` carries the host's answer otherwise); the facade raises it as the error it is. A bank without room is the host's busy answer, naming the bank, with **no file work and nothing left reserved**
(`catchSTM` undoes a half-made reservation: a request that wins the bytes and loses the slot leaves no byte charged).
Two VMs asking at once for the pool's last slot get exactly one acceptance. A path the inventory does not hold, and a file
over the data ceiling (`DataBytes`, 8 MiB), are **not** busy: they are accepted with only their records and fail as
`not_found` / `too_large` without a worker, a file open or a payload byte, even while the byte bank is full. The inventory
is immutable, so classifying a request when it is asked and when it is handed over cannot disagree.

### The byte bank and the buffer

The bytes charged for a request are the one allocation the verified read produces (see
[the pool](../content/README.md#the-buffer)). They are charged from admission, while the job waits, while a worker reads,
while a finished result is held for its logical tick or waits for `take`, and while a cancelled request's read is
retiring. They are returned only when the host returns the credit: after the result was taken or discarded **and** the
provider's work is retired, at an accounted boundary of the owner, never from a worker's thread. Cancelling, losing the
Lua handle, `ready`, `wait` or the instance ending is not evidence of retirement. The same allocation is never charged
twice, and no separately retained engine payload is left uncharged. The bank bounds the payload this service retains, not
Lua's or the process's memory. One bank belongs to one VM and is shared by its instances; one instance's cleanup discards
only its own results; a VM that ends returns its own bytes and neither stops the pool nor touches another VM's bank.

### Settlement

Both logical and presentation instances may ask. The provider passes the requesting metadata (necessity, source, offset)
to the host and keeps no timing or failure latch of its own: on logical time a finished result is held, hidden from `ready`,
`take` and `wait`, until its assigned position (default offset 1, init at tick 0), a late read holds its tick, and a cancel
before the position wins; on arrival a result settles when it comes. A worker never waits for any of that: it releases its
execution slot when the sink returns.

### Failure and teardown

Failures known at admission use no worker. A reader, pool or sink defect is a `ProviderFailure`, which the host treats as
a provider defect: it fails the owner at its next boundary, required or optional alike, and is never given a code. A pool
that cannot take a job (closed or failed) raises from the endpoint's submit, so the host takes the request back whole
(credits returned unused) and fails the owner. Nothing here retries, restarts, polls or times out; a read that never
returns keeps its owners live. The pool outlives the owners: the session builds it inside the scopes of the root and
inventory and encloses the owners' supervision with it.

### State

| State | Owner | Writers | Readers | Lifetime |
|---|---|---|---|---|
| `ByteBank` charge | one VM's `DataService` | the host's admission (`creditReserve`) and the owner's boundaries (`creditRelease`) | `byteBankCharged` | the VM's service; zero at rest |
| Pool slots and jobs | the session's pool ([content](../content/README.md#the-verified-read-pool-lfe-10)) | the same, and the pool's workers for the jobs | `status`, `retired` | the pool's scope |
| Request records, holds, places | the host | the host | diagnostics | per [admission](../scripting-lua/README.md#atomic-request-admission) |

### What proves it

`Test.LuaEngine.Data.*` (group `test.lua-engine`) run real instances on real supervised owners, a real temporary content
root, inventory and pool, and the production reader behind gates. Real-file evidence: exact bytes for empty, NUL,
non-UTF-8, BOM and line-ending content, taken once and usable after retirement; repeated independent reads; a file at the
ceiling and one byte over; the fixed profile's exact 8 MiB inside the 16 MiB crossing; same-size edit, growth, removal and
replacement by a directory, including edits made after a job was queued; a file that really cannot be opened (mode 000;
reported pending, not passed, where the process can read it anyway). Injected evidence, labelled in the examples: an
`io_error` and a reader defect produced by a replaced reader. Races, each gated rather than slept: busy with zero file
work and nothing leaked; no overbooking by simultaneous VMs; checked bank arithmetic and a bank that is not the profile's refused; at most two reads at once with the
oldest queued read next; a finished result held for a future tick while its worker runs another read and its bytes stay
charged; default and explicit due positions; a late read holding the tick; reversed completion order not changing
delivery order; queued and in-progress cancels; an early held result against a cancel; instance stop waiting for a
read; one instance or VM ending while another carries on; an owner stopped repeatedly; every place held yet completions
still landing; and a pool that is down when a request is handed over.

## The texture pipeline (LFE-16)

`Hetoimasia.LuaEngine.Texture` (the `texture` sublibrary) answers a request for a **usable, instance-owned texture**: one
operation covering a verified read, a static PNG decode, an upload and a registration. It is a composable typed endpoint,
not a Lua API: the eventual graphics facade (LFE-21) parses its arguments with `textureKey`, builds its binding from
`startTexture` beside `textureArgumentCheck`, registers the handle type `texture` over its `Leases`, and binds
`releaseTexture` to `release`. Nothing is installed in a VM. It imports the profile, the [request
adapter](#the-m1-request-adapter), the content package's public modules, the [bounded PNG
decoder](../asset-image/README.md#bounded-png-decode), the foundation's resource and worker modules and the host's public
modules, and nothing of a game, window, GPU, Vulkan, GLFW or console. **It cannot succeed without a backend**:
`TextureBackend` is injected (below), and the concrete implementation is LFE-17's; a fake backend is a test fixture only.

### What a script receives

A successful `take` yields `{status = "success", value = {texture = HANDLE, width = INTEGER, height = INTEGER}}` with the
instance's opaque texture lease and the source dimensions (`textureValueSchema`). Success is made only by the backend's
evidence that the upload completed **and** the registration is usable; a decoded image, an accepted submission or an
allocated native handle is none of that. It promises no displayed frame and no window, and works before any window exists.
An expected failure carries one of `textureCodes` with the root and path: `not_found`, `content_changed`, `io_error`,
`too_large` (a file over 32 MiB, or a decode over a limit, the lane's workspace included), `unsupported_format` (not a PNG,
or animated) and `invalid_image` (a PNG that is not sound, a nonbinary alpha under `coverage = "binary"`, or a texel that breaks the
declared `normal_encoding`; each carries a bounded reason that names the policy that failed). A malformed address, a wrong phase and a closed owner are ordinary Lua errors before any
admission. Texture acquisition is **presentation-instance hook work**: each instance's `TextureOwner` carries the role its facade
boundary declared for it (`newTextureOwner pipeline role`, from the instance's immutable metadata, never from Lua), and an owner
for a logical instance is refused before any reservation. Required is the default and optional is explicit; there is no tick
offset. A backend, device, allocator, reader or
cleanup fault is a provider defect: it fails the owner, required or optional alike, is never given a code and never busy.

### What is reserved, and when

One atomic admission (the host's `startAdmitted`) reserves, before the provider is handed anything:

| Reservation | Bank | Returned |
|---|---|---|
| Owner liveness (nothing is reserved) | the texture owner is open and the pipeline is open, read in the admission's own transaction | n/a |
| Request and result records, the owner's places | the host: 16 per instance, 64 per VM | the result taken **and** the work retired |
| Result lease capacity | the instance's lease scope | with the instance's lease |
| 16 MiB of nominal RGBA8 bytes (at least the 4 KiB minimum charge) | `texture bytes`: 512 MiB per instance and 1 GiB per session, taken from both or neither; the only bound on how many textures an instance holds | shrunk to `width * height * 4` (never below 4 KiB) once the decode validated the dimensions; the remainder returned when the texture is proved retired |
| Coverage bytes, only for `coverage = "binary"` | `coverage bytes`: the session's one injected CPU render/staging account, 128 MiB (`RenderAccount`); the worst case the validated pixel limit allows, `ceil (4,194,304 ÷ 8)` = 524,288 plane bytes plus the fixed 128 bytes of metadata | shrunk to the exact plane and metadata once the decode validated the dimensions; returned with the last CPU interest in the loaded version, or by the credit release of a request that ended without a version |
| One accepted-work record | `texture jobs`: the session's job capacity (`textureSpec`), which bounds every stage queue | the request taken and its work retired |
| One queue slot of the shared read pool | `io queue` | the request taken and its read retired (only for a file that will be read) |

**Memory is the only bound on how many textures there are** (owner decision 2026-11-08: "drop the count, the number is arbitrary in
a bindless system, set the limit on memory"; the values are the manager's choice under the owner's delegation). An instance holds
any number of pending, live and retiring textures its byte limits admit; no bank, credit, refusal text or error code states a count.
Every texture is charged at least `textureMinimumChargeBytes` (4 KiB) in both banks, from admission until its proven retirement,
even when it decodes to fewer bytes: the reservation is the larger of the largest level and 4 KiB, and the decode shrinks it to the
larger of the decoded size and 4 KiB. Without that floor 1 GiB would admit 268,435,456 one-pixel textures, far more than any
device's descriptor array, and a full table could bind before bytes did. With it, a bank of *n* bytes holds at most *n* ÷ 4 KiB
textures, and every structural capacity that holds textures is *derived* from the byte limits and so never answers first: the
native texture table (1 GiB ÷ 4 KiB + slot 0 = 262,145) and the facade's lease scope (512 MiB ÷ 4 KiB + the window slot + one lease of headroom = 131,074, the headroom being what lets the bytes answer before the lease at double saturation with a window held).
Validation requires each byte limit to be at least 4 KiB and the instance bank to hold the reservation (the larger of
`pngOutputBytes` and 4 KiB), so a validated profile always admits at least one maximum-size texture. The per-owner number of held
textures remains only as the read-only `ownerTexturesHeld` observation: nothing compares it with anything. The request bounds
(`RequestsPerInstance` 16, `RequestsPerVm` 64) bind before bytes for in-flight reservations (16 × 16 MiB = 256 MiB of the 512 MiB).

A bank without room is the host's busy answer, naming the bank, with **no file open, no decode, no backend call and nothing
left reserved**; a refusal that races other admissions takes nothing from them, because every reservation is made in one STM
transaction. The 16 MiB is reserved without reading a header, so a small image can be refused busy while larger
reservations are held: accepted behavior. A file the inventory does not hold, or one over 32 MiB, is accepted and fails
without a worker. The nominal bytes **transfer** to the texture when a lease adopts it: they are not returned
when the request is taken, when the pipeline's CPU buffers retire or when Lua loses its handle, but when the backend proves
the texture itself retired.

### Image kinds, coverage and the shared CPU account (TRA-15)

`TextureRequest` carries a `TexturePolicy`: the image `kind`, whether `coverage = "binary"` is required, and the
`normal_encoding` the texels are declared to carry. The default is `colourPolicy` (premultiplied sRGB, no coverage, no
encoding), which is every M1 request. `texturePolicy` refuses the one incompatible combination, a normal encoding on a
colour image (never an implicit `kind = "data"`).

* **Colour** is the existing path: `TexelRgba8Srgb`, premultiplied once in linear light. **Data** is linear numeric data:
  the bounded decoder's `DecodeData` policy, uploaded and registered as `TexelRgba8Linear` (`Upload.uploadFormat`), with no
  gamma conversion and no premultiplication, the RGB of a transparent texel kept. Exactly one tightly packed, top-row-first
  level; no mip generation and no extra decoded image. The generic loader's dimension limits are untouched.
* **Binary coverage.** The decode worker inspects the very alpha bytes that will be uploaded: only 0 and 255 are valid. A
  nonbinary image is the expected failure `invalid_image` with a reason that names `coverage=binary` and the first offending
  texel, before any upload or publication; nothing is thresholded. Otherwise one `CoveragePlane` (one bit per texel, see the
  [asset package](../asset-image/README.md#data-maps-tra-15)) is kept with the loaded version. Without `coverage`, ordinary
  translucent loading is valid and no binary authority is invented.
* **Normal encoding.** `unit-normal-rgb-v1` is checked on the same bytes: every nontransparent texel's RGB in 1..255 and not
  `(128, 128, 128)`; transparent RGB is ignored; accepted bytes are never changed. A failure is `invalid_image`, naming
  `normal_encoding=unit-normal-rgb-v1` and the texel. The checked encoding is a fact of the loaded version, present only
  when it was requested and every texel passed; an otherwise identical raw-data request does not gain it. Asking for the
  encoding does not assert binary alpha.
* **The shared account.** The plane and its fixed metadata are charged to the one injected `RenderAccount`, not to the lane
  (the decoder's workspace is a distinct account, and the texture's nominal bytes are another). The charge is a credit
  composed into the request's one STM admission, so a full account is the host's `busy` answer with nothing reserved, and
  **no later stage reserves from it, refuses on it or waits for it**: accepted work is never converted to `busy`. It is
  reserved at the worst case and shrunk, once, to the exact plane and metadata when the decode has validated the
  dimensions (the 16 MiB nominal-byte precedent). Two loads of one path are two versions with two separately charged
  planes, and the overlap of an old and a new version is charged twice until the old one's last interest ends.
* **Interests and retention.** A loaded version lives as long as it has an interest: the pipeline's while it delivers
  (the job's, then the cell's), the lease's once a lease adopts the texture, and one for every consumer that calls
  `retainTexture` (or `withRetainedTexture`) through the same protected-resource boundary as `withTextureOr`. A
  `TextureRequirement` states what the consumer needs (the kind, binary coverage, a checked encoding); a version without
  it is a clear refusal, as data, before anything is retained. The retained value pairs the registration's identity, the
  dimensions, the shared plane and the checked profile, all from the one version, so a path, a recycled registration slot or a
  reused handle generation can never pair an old plane with a new texture; its fields are private (the identity is read
  through `retainedView` and `retainedVersion`, which no record update can reach). The plane is read **through the retained
  value's own interest** (`retainedCoverage` is an STM read, `Nothing` once that interest is released), and the plane is built
  and fully evaluated in the decode stage before the level is handed over, so it never closes over the decoded RGBA image. The
  last interest's drop clears the plane from the version in the transaction that returns the charge: a job, a cell or a lease
  record that still names the version (a texture awaiting its GPU retirement) reaches no payload. A Lua `release` stops the lease granting new
  interests (and drops the lease's own, at once) and leaves the ones already taken. The CPU plane ends with its last
  interest; the texture's nominal bytes and GPU registration end on the backend's evidence of retirement; neither
  event stands in for the other. `releaseRetained` is idempotent.
* **Publication.** `api.scene.publish` accepts any live texture lease, unchanged. A published data texture is sampled from
  its linear UNORM image as numbers and is not reinterpreted as premultiplied sRGB colour; the adapter registers it with the
  matching texel format.

A failure in the decode worker's policy checks settles the job through the same transition as any other refusal, so the lane's
charges return, and the reservation is returned by the host's credit release, exactly once.

### The pieces and who owns them

| State | Owner | Writers | Readers | Lifetime and disposal |
|---|---|---|---|---|
| The pipeline's one state (`PState`: jobs, lanes, orphans, latch) | the pipeline scope, `withTexturePipeline` | the host's admission and credit release, the read workers' sinks, the decode worker, the backend's sink calls, the drain; always STM | `pipelineReading` | the scope; the drain waits for every started stage before it returns |
| A texture owner's banks and role | one instance's bindings, from `newTextureOwner` (no registry) | admission, the decode stage's shrink, the lease and the pipeline's housekeeping | `ownerReading` | until its textures are retired; `closeTextureOwner` only stops new requests |
| A lane and its workspace bank (128 MiB) | the pipeline | the read sink, the decoder's account, the handoff, the backend's buffer retirement | `readingLanes` | a job holds it from the start of its read until the backend stops reading the level |
| A job (stage, buffers, withdrawn/stopping flags) | the pipeline | the same | diagnostics | from admission until the host returns its record; entries exist only for admitted requests |
| A texture's `Cell` | the pipeline until the answer offers it, then the host (adopt or drop), then the lease | the backend's sink, the answer's offer, the adoption recipe, the release | the retirement readings | one transition per decision on the cell (offer, adopt, claim); exactly one party calls the backend's release, once |
| The session's CPU render/staging account (`RenderAccount`) | the composition root: `run/Hetoimasia/Run/Session.hs` makes exactly one per session, sized `m1RenderAccountBytes` (128 MiB), and passes it narrowly to `withTexturePipeline`; a test composition injects its own; the pipeline makes none | the request's reservation at its admission (`reserveHold`), the decode's one shrink (`shrinkHold`), the last release of a version's interests (`returnOwned`), the host's credit release (`returnHold`), and any other consumer through `accountReserve`/`accountRelease` | `accountCharged` | the session; never reset, never raised, no cache. Terrain's internal staging ledger (`packages/terrain/README.md`, the staging bank) is **not yet unified** with it: a later terrain service receives this same handle |
| A request's reservation (`Reservation`) | the request: `prepareRequest` makes it with the prepared token | admission, the decode's shrink, the transfer to the version (`takeOwnership`, in the transaction that records the version) | `reservationReading` | `Unreserved → Held n → (Held m) → Owned m → Done`, or `Held → Done`; every state past `Done` is final, so the bytes go back exactly once |
| A loaded `Version` (the checked kind, dimensions and normal encoding, and a variable holding the one shared coverage plane, cleared by the last interest) | the pipeline, which makes it and holds the first interest | its interest count only: every operation is one STM transaction; the facts are immutable | any holder of an interest | from the decode that built it to its last interest; an interest is a token dropped exactly once |

There are two session read workers (the shared pool, LFE-10), **one decode worker** and **two lanes**. No thread is made
for a request, an instance or a VM.

### A job

```
Pending --lane--> Reading --sink--> DecodeWait --worker--> Decoding --handoff--> Uploading --> Settled
   (any stage --> Settled when withdrawn, refused or failed)
```

* **Pending**: accepted and waiting for a lane; no workspace, no file. The oldest admitted job starts first (the order is
  fixed inside the admission transaction).
* **Reading**: the lane's workspace is charged the file's known length and the read goes to the shared pool with the
  texture's 32 MiB allowance. Reads use the ordinary class; the pool's priority for an active module dependency is
  untouched. The read worker's execution slot is free as soon as the sink returned.
* **DecodeWait / Decoding**: the one decode worker preflights the PNG (`preflightPng`), shrinks the nominal charge in one
  transaction, and decodes with `decodeBounded` onto the lane's workspace bank. The input is released and dropped at the
  handoff, the one place the pipeline stops holding it.
* **Uploading**: the decoded level is borrowed by the backend and charged to the lane until the backend retires it.
* **Settled**: the job holds no lane, workspace or buffer. **A job is never answered to the host before it is Settled**:
  the host reads an answer as proof the provider's work is over, so answering while a lane still charges the job's buffers
  would end the request's work early.

The lane is released, and the next pending job started, in the transaction that settles a job. Transitions no event drives
(a read cancelled after its worker took it retires without calling its sink; a delivered texture no lease will own) are
driven by the decode worker's loop and, at close, by the drain: both run the same housekeeping step in STM, so nothing
polls and nothing sleeps, and closing never depends on the worker being alive.

### A texture nobody owns yet

On the backend's usable registration the pipeline holds a `Cell` and answers the request with a resource the host builds,
on the owner's thread, into the lease the admission reserved. Until that build runs the texture belongs to the cell and
afterwards to the lease. Three decisions are made on the cell, each one transaction, so a texture is never both published and
released:

* **offer**: the answer that hands the host a resource first moves the cell from delivered to *offered*, in the same
  transaction that reads whether the host still wants the job. A cell something already claimed (a shutdown) cannot be
  offered, and the request is answered a failure; a job the host withdrew is answered nothing, and the withdrawal released the
  cell;
* **adopt**: the host's build moves an offered cell to adopted. The one other state it can find is claimed, and that only
  after the host's own interest ended (the request was cancelled or its instance ended between the answer and the build),
  which the host discovers atomically with the result and answers by releasing the lease it built, so its charges return when
  the release retires;
* **claim**: the pipeline may claim a cell nobody adopted (a failed upload, a withdrawn job, a request the host answered late
  or refused, a build the host dropped); a **shutdown** (a failed pipeline, a closing scope) may claim only a cell nobody
  *offered*; the lease claims an adopted one; exactly one party ever does, and it calls the backend once.

So a shutdown never starts releasing a texture the host holds for adoption: that texture is adopted, and lives until its lease
ends, or it is dropped (the host returns the credit unused) and the pipeline then releases it. The drain waits for an offered
texture to be adopted or dropped. If the host drops the build it does not tell the provider, so the pipeline learns of it where
the host does return a credit: a credit that transfers, returned unused, means no lease owns the texture, and the pipeline's
housekeeping releases it and returns the charge only when the backend proves it retired.

### Release, cancellation and teardown

* `releaseTexture` revokes the instance's authority for new scenes at once, asks the backend to release once and never
  waits. It answers `done` when this first release itself completes retirement, `retiring` for a first or repeated release
  while retirement is pending, and `already_released` after an earlier release actually retired. A release that raised is
  retained, is fatal, runs no native cleanup again and is the answer to every later release. Another instance's handle is
  refused by the existing handle boundary before any backend action. A scene that already holds the texture keeps it: the
  backend's retirement reading is the evidence, and the slot and bytes stay charged until it says so.
* Cancelling withdraws interest. Unstarted work is withdrawn (pending, or queued in the pool before any file is opened);
  started work is retired safely: a read runs to its end with its sink suppressed, a decode finishes and discards, an
  upload is told to cancel and the backend still owes the end of the work. Consuming a cancellation releases nothing that is
  active. A late texture is released once and never reaches the request.
* Closing admission precedes every drain. The scope withdraws what has not started, tells started work to stop, then waits
  in STM, outside any uninterruptible release, for every read, decode and upload to retire and for every texture it still
  holds to be released and proved retired, or, if it is offered, adopted or dropped; a cancellation delivered meanwhile is remembered and raised after. Only then does
  the group stop the worker, and only then may the pool, the inventory and the backend unwind. **The drain always runs**: admission
  closes in a transaction of its own, whatever the close step raised (a callback that raises, a cancellation delivered inside it)
  is retained as the first exception, the drain then meets every outstanding obligation, and the retained exception is raised
  after it with the drain's own beside it. The drain's own effects are protected the same way: an effect that raises
  (synchronously: latched; by cancellation: kept) never stops the drain or the effects after it, and a synchronous fault of the
  drain's own transaction, an engine defect it cannot get past, is latched and raised rather than retried into a hang. No
  teardown effect swallows a cancellation: the pipeline's own release of a texture raises it to its caller, and a handler that
  re-raises a failure latches it before it runs any effect that might raise. Nothing is reported over while
  the backend still holds a buffer.

### The backend port

What a backend returns is evaluated inside the same guard that catches what it raises (the reading `textureRelease` answers, the
work record `backendUpload` answers), and a cell's recorded state is built and forced before it is stored, so a value that throws
when first looked at is the call failing, once, and never an exception loose in whoever inspects the cell later. `TextureSpec`'s numbers are read with accessors (`specLanes` and the rest); its record fields are not exported, so a client
cannot build or update a specification of its own. `TextureBackend` has one operation, `backendUpload upload sink`, which must not block, and an `Upload` that carries the level
and its `uploadFormat` (`TexelRgba8Srgb` for colour, `TexelRgba8Linear` for data: the image the backend allocates, uploads and
registers must carry exactly that interpretation), and a sink with four calls: a usable
registration (`sinkReady`, carrying a `BackendTexture` whose `textureRelease` is called at most once and answers the
backend's own reading of its retirement, which only reads and which the pipeline guards as the host does: a reading that
throws or answers failed is a failed retirement, recorded once as the pipeline's failure, terminal for that texture, with its
charge left held and the drain going on), a failure, a withdrawal, and the retirement of the borrowed level. A backend
delivers exactly one terminal event and one retirement per accepted upload. Ownership changes only at `SinkTaken`: a
`SinkLate` answer took nothing, and what the backend passed stays its own. The backend outlives the pipeline and every
texture it delivered.

### Failure latch

The pipeline's first failure is latched with later ones appended as evidence, by one transaction that reads the current
value (`latchFailure`), so concurrent failures are all kept; the scope raises it, composed with a close failure and the
worker group's report, and `awaitPipelineFailure` lets the assembly's supervisor see it.

### What proves it

`Test.LuaEngine.Texture.*` (group `test.lua-engine`) run real instances on real supervised owners and leases, a real
temporary content root, inventory and pool behind gates, the real bounded decoder over generated PNGs, and an **injected**
backend that holds every upload and every release until the example says otherwise (it proves ownership transitions, not
uploaded texels or GPU readiness: LFE-17 establishes those). Each bank is filled and refused with nothing left reserved,
the fixed values are checked, the stages and cancellation windows are driven by gates and hooks, never by sleeping, and a
separately compiled client composes the pipeline through public modules. `PipelineHooks` are this package's coordination
points for those examples; production uses `noHooks`. The data textures of TRA-15 (`Test.LuaEngine.Texture.DataMaps`) drive the
same real pipeline, with the injected account shrunk so that a charge fits exactly or falls a byte short, and read the account,
the interest counts and the owner's banks after each gated event: the interpretation handed to the backend, the policies refused
before any upload, the reservation at worst case and then exact, a simultaneous charge from another consumer, accepted work never
turned busy, two overlapping versions, a Lua release leaving a consumer's interest, GPU retirement and CPU coverage ending
independently, handle reuse, and cancellation at decode, with the upload held, a refused hand-over and an instance ended, each
returning its reservation once. A separately compiled client names the generic data-map boundary (policy, requirement, account,
retained facts, coverage sampling) with no terrain or graphics import, and cannot forge a retained texture, an account, a
reservation or a version. Two rules keep the examples from hanging
or racing: an example acts on a result only after the host's own reply (the script waits for it with `wait_take`; the
pipeline settling a job is not the host having the answer), and every exit of an example or of a nested scope, an assertion
failure included, opens every gate and hook it can hold and lets every backend answer what it owes before anything waits for
the pipeline to drain.

## The module coordinator (LFE-11)

`Hetoimasia.LuaEngine.Modules` (the `modules` sublibrary) is the M1 composition of three mechanisms that each know
nothing of the others: the Lua host's [ordered import chains](../scripting-lua/README.md#ordered-import-chains-the-module-loader)
(one chain at a time per VM, depth first, suspending an importer on a dependency's source), the host's
[atomic request admission](../scripting-lua/README.md#atomic-request-admission) (a request and its result reserved together,
assigned positions, the required-failure latch, the cancellation race), and the content package's
[verified-read pool](../content/README.md#the-verified-read-pool-lfe-10). It adds what is M1's alone: the identity cache's
accounting, the source bank, the join of requests onto jobs and the policy for when each thing happens. Like the data provider
it is a **composable typed endpoint**, not a Lua API: `api.content.module(path [, options])` and the module-bound
`import` of [the facade](#the-authoring-facade-lfe-12) (LFE-12) parse their arguments, resolve the address through the content boundary and call `startModule`,
`moduleArgumentCheck` and the loader's own immediate lookup. It installs nothing in a VM, and no production fake provider, ambient filesystem
loader or game-specific code is in it.

```haskell
withModuleCoordinator ∷ ModuleSpec → (Coordinator → IO a) → IO a          -- reserves its pool slots; closes on exit
coordinatorPlan       ∷ Coordinator → LoaderPlan                           -- the owner's scheduledLoader
coordinatorEndpoint   ∷ Coordinator → RequestEndpoint                      -- the grant's "module" endpoint
attachLoader          ∷ Coordinator → LoaderEndpoint → IO ()               -- once, right after the owner starts
startModule           ∷ Coordinator → ModuleRequest → RequestContext → IO () → IO M1Start
moduleArgumentCheck   ∷ Coordinator → ([Value] → ModuleRequest) → ArgumentCheck
bootModule            ∷ Coordinator → ContentKey → IO (Either BootRefusal BootTicket)
lookupImmediate       ∷ Coordinator → ExportIdentity → STM ImmediateLookup
```

One coordinator belongs to one VM and is made before its owner (the owner's configuration is `scheduledLoader = Just
(coordinatorPlan c)`, `scheduledRequests` granting `coordinatorEndpoint c`, and `vmExportLimits` from
`Hetoimasia.LuaEngine.Behavior.exportLimits` so that the loader and the coordinator hold one set of numbers); the owner's
loader endpoint is given to it with `attachLoader` before any instance is admitted. It lives inside the session's pool scope
and outside its owner: stop the owner first.

### A job, and its waiters

A module is one **job** for the VM whoever names it: a request from an instance, a request from another, an `import` a
running module made, a boot load. Concurrent requests join it, including requests from one instance, and the job reads,
compiles and evaluates the module once, publishing a complete export table or a sticky failure, never a partial export. The
job is the loader's own record (`pending` → `evaluating` → `ready` or `failed`) beside the coordinator's job entry, with **no
second cache**: the coordinator's table holds a job's waiters, source stage and position, never its exports. Another VM has its
own coordinator, jobs, source accounting and exports.

Each external request is a **waiter** of the job, with its own request and result record, its instance attribution and its own
assigned position (a logical request's tick and sequence, fixed when it was admitted; a presentation request settles on
arrival). Every module request is required. **Cancelling a request, or ending its instance, withdraws only that
subscription.** The job goes on: with no waiter left it still reads what it needs, evaluates at the earliest position any
request contributed, and caches its outcome until the VM stops; its dependencies, source work, effects and logical delay are
not cancelled by the departure of whoever first asked.

A success is `{status = "success", value = EXPORTS}` where `EXPORTS` is **precisely the table the VM caches**: the reply
carries a reference to the VM's export slot (`VExportTable`, checked against the VM and the slot where it crosses into
Lua), and the owner pushes the very table under the protected boundary. Functions, cyclic tables and shared upvalues
therefore survive; nothing is serialized, and mutating the table is the trusted shared state of D-7. Only the outer record is a
fresh table, so mutating it changes no settlement. No Lua reference is made for a waiter or a result: the VM's cache reference
is never released before the VM, so there is nothing to release per waiter, and a take spends only its own handle.

### Admission, identities and the cache

`startModule` is `startM1` with one credit when the identity is new: its place among the VM's **permanent** identities
(256 under the fixed profile, counting pending, evaluating, ready and failed entries). The credit is reserved in the same
transaction as the request's records, its place among the instance's 16 and the VM's 64, and its result storage, before the
endpoint is handed anything and before a source is asked for; temporary pressure on any of those banks is the host's `busy`
answer with no handle, read or partial reservation. A request that joins a held identity needs no identity slot (a full cache
still answers lookups and joins) but still needs request capacity.

The permanent decision is taken **where the place is actually taken**, by the identity credit of the admission, in the same
transaction; **the argument check only reads and decides nothing about the cache**. `moduleArgumentCheck` is the host's check of
the arguments and of what is visible about the caller (role, phase, offset, ceiling, request numbers), each an ordinary Lua error
before any work; it neither reserves nor refuses on cache state, so a later check of the same binding that rejects leaves nothing
behind and a place that goes to another thread at any moment is still refused as what it is. The credit (`reserveIdentitySTM`) tells
three things apart:

* **room**: the place is held (counted per identity, and taken whole by the job's creation by whatever path: a request, a boot
  load, a dependency the chain found);
* **full for good**: the VM's permanent entries (pending, evaluating, ready and failed jobs) fill the 256, or the coordinator has
  closed (for **every** request, a join of an identity it holds included, so that nothing is accepted that will never be answered;
  a request the coordinator closes under between its admission and its acceptance is answered with the required failure it is, and
  never left pending). The cache never frees a place, so the credit raises `CreditRefused` and the host refuses the request **before any bank is
  asked**, as an ordinary catchable Lua error naming the module limit (a binding opted in to ordinary refusals, which the LFE-12
  binding is: `pcall` catches it and the invocation can go on). No handle, job, read, hold or failed entry remains, it is not a fault of
  the call, not the instance's failure and not busy, and it wins over a full temporary bank in the same transaction;
* **room held only by other admissions' reservations**, which can still be given back: the credit answers `False`, which is the
  host's `busy` with nothing reserved. A boot load meeting the same state is `BootBusy` (ask again); once the place is a permanent
  job it is `BootCacheFull`.

Temporary banks (the instance's 16 and the VM's 64 request places, the owner's places, result storage, the unsettled boot loads) are
`busy`, data, with nothing reserved. The loader's own ask for a source (`acquireSTM`) is answered with a failure once the coordinator has closed, so a chain never waits
for a source that will not come. That failure is an interest like any other (the loader holds one for every failure it is answered and ends it with `supplierRelease`): it is taken on the identity's job, or on a stopped job made for it within the identity bound (else `SourceNoRoom`), so the release the loader makes is always one the coordinator holds. `startModule` is therefore plain `startM1` (accepted or busy); a permanent refusal is the host's
ordinary error, raised from inside the admission, and the facade's binding (LFE-12) owns only the Lua spelling. `Limits` has a gated
example of each of these, in both orders of a boot load and a request racing for the last place.

What can change decides the answer, on every path: a temporary bank is `busy`; what waiting cannot fix is a refusal (a new identity
at a full cache, `BootCacheFull`, a closed coordinator, `BootClosed`), and a dependency the chain discovers at the limit fails the
accepted chain (`module_limit`).

The coordinator's loader plan (`coordinatorPlan`) **opts in to the host's failed-lookup latch**: its `hookObserved` answers the
attributed failure, so a hook (or a helper a hook called) that `pcall`-imports an identity that has failed still fails its instance
with the module's attributed failure, whatever it did with the error, and nothing fails when no instance's code is running (a task's
lookup latches nothing). A plan that does not opt in keeps the ordinary catchable error. `Positions` proves all three through
`coordinatorPlan` on a real scheduled owner.

A new module at a full cache is **refused before any work**, as an ordinary catchable Lua error naming the module limit, with
no failed entry allocated. A dependency that a running module
discovers at the limit, or past the chain depth or the source limit, fails the **accepted** chain (`module_limit`,
`too_large`), with the dependency given no entry and what the chain completed kept. Taking or cancelling a waiter never frees a
permanent identity: nothing is evicted, restarted or retried. The room reserved for an accepted root counts against the
loader's bound until the loader holds its record (`loaderReserved`), so a dependency cannot take it first. That count is a
fast path, not the arbiter: a dependency's room is decided by the coordinator in the same transaction that would take its
interest (`acquireSTM` answers `SourceNoRoom`), so a request or boot load accepted from another thread after the loader read
`loaderReserved` has the room and the dependency is the one refused, as the ordinary limit it is.

### When a job evaluates

A logical job stands at the **earliest position any admitted request contributed**; it is never made later, so it survives the
cancellation of the request that set it, and an earlier waiter that joins moves a queued job up (`promoteSubmitted`) without
duplicating it. Independent roots start in (tick, sequence) order whatever order they were admitted or their sources arrived in;
a presentation VM starts them in request-admission order. A root at position (T, s) starts only when the scheduler stands just
before tick T with every earlier tick finished (`ticksQuiet`), and **holds tick T** (`ticksHold`) until it has an outcome, so
it finishes before any work of tick T begins and a hook of that tick finds the cache complete. Arriving source never starts a
root, never lets a later root overtake an earlier one that waits for its source, and never exposes an outcome early.

A dependency that is also requested for a later position is evaluated **once, within the importing chain, at the importer's
position**; its own request is answered with the existing outcome at its own position (the host holds a logical answer until
then, and settles a presentation request when the outcome is published). A dependency's failure is the importer's at the
importer's position and never the dependency's own request's before its time. Boot loads use the same identity, chain and
reads with no waiter, no result position and no tick.

### The source stage

Source is read by the pool's two workers, which overlap, into a **per-VM bank of 16 MiB uncompiled source with 1 MiB reserved for
the active chain's next source**. A read is charged its inventoried length before it starts. Unrelated prefetch may use only
the bank less the reserve, so ready prefetch can never starve the dependency the chain waits for; the active chain's next source
may use the reserve. A source over the module limit, or a path the inventory does not hold, is an accepted-load failure
(`too_large`, `not_found`) with no read and no byte reserved. A read that does not fit yet waits among the admitted jobs,
bounded by the identity cache, and neither takes the reserve nor turns acceptance into `busy`.

The coordinator holds `specSlots` of the pool's slots for its life (one of them for the active chain alone), so it never waits for
capacity that only finishing the chain could release, and a worker never waits for anything: its sink stores and hands over the
verified buffer, returns the slot and starts the next read that fits, in one transaction. A job is read at the pool's
`OrdinaryRead` class until the chain waits for it; then a queued read is withdrawn and queued again as `DependencyProgress`,
keeping its slot and its charge, and a read a worker holds is left to finish: one read, one charge, however a dependency is
promoted or reused. Released source is returned to the bank the moment the loader has compiled it (`supplierRelease`), before
the parent waits for its next dependency; the loader's copy of the bytes is the one allocation the charge stands for.

### Failures

A module's own failure is data. It fails the requests that wait for it, each at its own eligible settlement and whether or not
its script reads it, with the code of the **cause** (`not_found`, `content_changed`, `io_error`, `too_large`, `module_error`,
`module_cycle`, `module_limit`), a message bounded at 2 KiB, the root and path of the content that failed (the dependency, when
the cause is one) and the chain it was reached through. A failure with **nobody waiting** is one attributed, bounded diagnostic
through the logger the coordinator was given (component `luaengine.modules`), at most once per failed identity and not for a
dependency whose importer in the same advance carries the report; it fails no instance. A defect of the engine, the pool, a
worker, a completion or the diagnostic sink is not a module failure: the first is recorded where it happened and raised on the
owner at its next boundary, fatal whatever the waiter count.

### Stop and lifetime

An owner's exit stops the loader first (every suspended module closed on the owner, every source interest withdrawn) and then
closes the coordinator, which is idempotent and never waits: admission closes; every pending or evaluating job reads `Stopped`;
boot loads are told; reads no worker has taken are withdrawn without a file being opened (`withdrawQueued`) and the bytes that
arrived for nobody are dropped; the slots no read holds go back to the pool. A read a worker holds finishes, and its sink drops
the buffer, returns its charge and its slot; `awaitDrained` is the proof that all of it has happened. The pool's own scope drains
every started read before the root and the inventory it borrows are released, so a late sink touches only the coordinator's own
state, which refuses to republish, resurrect a waiter or reach the closed VM.

### State, owners and lifetimes

| State | Owner and thread | Created / tracked | Bound | Cancellation windows | Terminal / released when | Proved by |
| --- | --- | --- | --- | --- | --- | --- |
| identity reservation (`csPromised`) | the coordinator; the admitting hook's thread | the admission's identity credit (`reserveIdentitySTM`); the argument check reserves nothing | identities less held | the admission taken back before the endpoint is handed anything | consumed whole by the job's creation, whichever path makes the job (a request, a boot load, a dependency the chain found), so an identity is never counted twice; or its own count returned by `CreditUnused` exactly once (reservations of one identity are counted, so one admission taken back never removes another's) | `Limits` (room promised to a boot load; promise turned into the boot load's job; dependency refused after an interleaved acceptance; both orders of a boot load and a request for the last place), `Stages` |
| job entry (`csJobs`) | the coordinator; the owner's thread, with sinks and withdrawals in STM | `acceptRequest`, a boot load, or the loader asking for a dependency's source | 256 per VM, permanent | none: a job is never withdrawn | at the VM's end (`Stopped` if unfinished) | `Basics`, `Positions`, `Lifecycle` |
| waiter | the job; created by the endpoint's submit | `acceptRequest`, atomically with the join | the request banks (16 per instance, 64 per VM) | cancel, instance end and publication, each once | replied or detached, whichever comes first; the host releases the request place after take and retirement | `Positions`, `Lifecycle` |
| evaluation position (`jobDue`) | the job | the earliest contributed position | one per job | never moves later; promotion races cancellation | the job's outcome | `Positions`, `Promotion` |
| tick hold (`lsGate`) | the hosted loader, per owner | the earliest placed root's tick, recomputed in the transaction that changes it | one hold | promotion moves it earlier; the owner's exit gives it back | the root's outcome | the host's `Loading` examples, `Promotion` |
| source reservation (`csCharges`) | the coordinator; reserved by the owner's thread or a sink | the read's start | 16 MiB, 1 MiB reserved | the read's sink, the loader's release and the VM's close | `supplierRelease`, or the sink of a read nobody wants | `Bank`, `Lifecycle` |
| pool slot (`csSlotsFree`, `csPoolHeld`) | the coordinator, holding the pool's reservations | `withModuleCoordinator` | `specSlots`, one for the active chain | a read withdrawn while queued | the read's sink, or the close | `Bank`, `Stages` |
| read ticket | the job; the pool owns the read | `startRead`, `needJob` | one per job | `withdrawQueued` before issuance only | the sink, or withdrawal | `Bank`, `Lifecycle` |
| export reference | the VM's cache | the loader, in one protected call | one per ready identity | none | the VM's end, never earlier | the host's `ExportTable` examples |

### What proves it

`Test.LuaEngine.Modules.*` (group `test.lua-engine`) run real VMs on real supervised scheduled owners over a real temporary
content root, inventory and pool, with the production reader behind gates and nothing slept: two instances joining one pending
identity and receiving the very table after one read and one evaluation, a cached request answered without a read, fresh
envelopes, functions, cycles and shared upvalues, another VM evaluating independently, and the three outcomes of a lookup
(`Basics`); sources arriving in reverse order, hooks and stop served while the loader waits, an independent VM unaffected,
a later ready root unable to overtake, and nothing started or exposed early (`Order`); A due at 10 importing B requested for 12,
for success and failure and for a presentation owner, longer depth-first chains, a shared base evaluated once, a queued
dependency reused, and a cycle (`Promotion`); a position kept when its waiter cancels, roots ordered by tick and sequence with
an earlier request moving a queued job up, a job finishing and caching with no waiter, one bounded diagnostic, required
failures at each request's own position, and boot loads (`Positions`); the reserve, the slots and the pool's workers, with the
most ever held read back (`Bank`); the full cache, request pressure that is busy atomically, and the limits an accepted load
meets (`Limits`); stop, peers, defects of the engine and duplicate or failing completions (`Lifecycle`); a source arriving before
the loader's record, repeated request and cancel, the fixed profile's numbers and the specifications that are refused
(`Stages`); and a separately compiled client composing the root, the pool and the coordinator through public modules
(`Client`). The host's own examples prove the mechanisms the coordinator relies on, in `lua-host-tests` and `lua-runtime-tests`
(see [the loader chapter](../scripting-lua/README.md#placed-roots-lfe-11)).

## The scene schema (LFE-19)

`Hetoimasia.LuaEngine.Scene` (the `scene` sublibrary) turns the table a script hands over into **bounded, immutable CPU data** for the
publication that follows (LFE-20), or refuses it whole. It starts no window, GPU or native action, publishes nothing, acquires no hold
on any texture and installs nothing in a VM. Its dependencies are the profile, the texture sublibrary's authority check, the host's
public modules and the pure renderer packages; the oracle is a test dependency only.

### What a script writes

```lua
{
  clear = {r = 0, g = 0, b = 0},
  sprites = {
    {texture = texture, x = 32, y = 32, width = 256, height = 256}
  }
}
```

Exactly those fields and no others at every level; `sprites` is a dense list (empty allowed) and nothing has a default. A colour channel
is a Lua integer, or a float that is exactly a whole number, from 0 to 255 (sRGB); a coordinate is a finite number from -1,000,000 to
1,000,000; a width or height is finite, greater than zero and at most 1,000,000; `texture` is the calling instance's own texture
handle. A table used in several places is copied at each of them and each sprite keeps its place. Nothing is coerced, clamped,
rounded, snapped or skipped: a numeric string, a boolean, a fractional channel, NaN, an infinity or an out-of-range value is refused.

### How it is read, and the limits

The host reads the table raw under the scene's own limits (`sceneValueLimits`, applied with the binding's
`withArgumentLimits`): **2 MiB** encoded, depth **4**, and the elements of a maximal scene (6 + 6 per sprite, so 4,096 sprites is 24,582),
all inside the common 16 MiB, depth 8 and 65,536. A binding that takes a window handle beside the scene reads its arguments under `scenePublishLimits`: the same, plus the handle's one element and 64 bytes. The reader applies the smaller of the owner's and the binding's limit while it
copies and stops at the first one it reaches, so a huge or sparse table is refused at a limit and never copied first and checked after;
a metatable (an empty or protected one included), a cycle, a hole, a non-index key, a wrong type, a nil required value, a missing or
extra field and a handle that is not a live texture handle of this VM are refused by the host's value rules, with no metamethod run. By
the host's accounting a scene of `n` sprites is exactly `82 + 116 n` bytes. A profile can shrink any of these (`validateProfile`), which
is how a limit the fixed schema cannot reach before another one refuses it is exercised. `prepareScene` also checks the sprite count itself,
walking at most one past the limit, for a client that builds the value without the host.

### Colour and geometry

A channel becomes linear light by the sRGB transfer function (byte 128 is about 0.2159, not 0.5; 0 and 255 are exactly 0 and 1) with an
alpha of 1. A rectangle is converted to the renderer's 32-bit floats and checked as the quad the renderer places (the unit square through
the sprite's transform, in the UI's logical space): the origin and the origin plus the width, the height and both must be finite, a
positive extent must not be zero as a 32-bit float, and the far edge of either axis must not round back onto the origin. A tiny
rectangle at a large origin is therefore refused, not made to disappear. Fractions and negative or offscreen positions are kept; how
the renderer later maps the logical space to a target is its own contract and never makes a prepared scene invalid.

### Texture authority

Each distinct texture is borrowed once through the calling instance's own lease (`withTextureOr`: it decides and borrows in one step on
the calling thread) and its complete backend identity and dimensions are copied. A lease that has ended or is retiring, another
instance's (a peer in the same VM included), or of another type is a refusal, not an exception; a defect or a cancellation inside the
borrow is raised as itself. A capability that is not an authentic texture capability of this VM never reaches this check: the host's
boundary refuses it.

**Success is a check of current authority, not a grant.** A `PreparedScene` holds no hold on any texture and cannot extend an
instance's authority. The instance can release a texture, or end, the next moment. The publication (LFE-20) must, in the step that
publishes, revalidate and hold each of `textureUses` through `preparedOwner`'s leases, and publish atomically against release and end;
`useView` is the identity it was checked against, and it never resolves a stale one to a newer texture.

### Refusal

`scenePublishBinding` (and `sceneArgumentCheck` for a binding of one's own) refuses a candidate as **an ordinary Lua error** before the
action: `namespace.name: scene.sprites[3].width: an extent is greater than zero`, at most 160 bytes of fixed words and numbers and never
anything of the authored value. `pcall` catches it and the next valid candidate can be prepared; nothing is latched. Uncaught, it is the
script's own error under the host's existing classification of an ordinary Lua error: the calling instance fails with that bounded
message. The check keeps nothing (a binding's closure is shared by owners), so the action prepares the same copied value again on the same
thread, and a refusal there is a `SceneDefect`, the engine's own failure and fatal. The sink is called only on complete success; a sink
that fails ends the owner, and a later success never clears it.

### The renderer's frame

`sceneCandidate resolve metrics content` builds the existing pure snapshot: one window pass cleared to the opaque colour, one
full-window view of the supplied target metrics (camera at the origin, zoom 1; UI scale 1, pixel snap off, nearest filter, brightness
100%, written out), and one UI layer of the sprites in order. Each sprite places the unit square at its origin with its width and height,
shows the whole image with the neutral tint, the default sampler and material, no clip, frame table, parameter, translucent override or
additive flag. Every sprite has depth key 0, so the renderer's order (ascending depth key, then submission) is the script's list order,
later over earlier through its premultiplied blend. The caller supplies how a backend identity becomes the renderer's handle (it is the
backend's) and the target's metrics; a resize is a new candidate from the same content, a zero framebuffer extent a valid empty viewport,
and nothing in the content knows the window. `initialContent` is the opaque black empty scene a window shows before its first publication.

### Owners, threads and lifetime

| What | Owner | Thread | Lifetime and cleanup |
| --- | --- | --- | --- |
| the copied argument | the host's call | the VM's, inside the binding call | bounded by the scene limits as it is read; dropped when the call returns or raises |
| the draft (accumulating sprites, textures already borrowed) | `prepareScene` | the calling thread | local to the call; dropped on success, refusal or exception; no history, queue or cache |
| a texture's borrow | the instance's lease | the calling thread | for the copy of its identity and dimensions only; nothing is retained |
| the `PreparedScene` | its receiver (the sink) | any | immutable; holds the owner's `Leases`, no hold; ends when dropped |

### What proves it

`Test.LuaEngine.Scene.*` (group `test.lua-engine`) run a real instance that owns a real texture on a real supervised owner, the real
pipeline and decoder with an injected backend, and a controlled sink: the exact example, boundary values and shared tables (`Schema`),
every refusal with the sink and the previous scene untouched and no metamethod run (`Schema`, `Numbers`), the limits at the limit and one
past under the fixed and smaller profiles (`Limits`), texture authority including a peer in the same VM, release, instance end and the
later consumer (`Authority`), pcall, uncaught, copying and a failing sink (`Failure`), the renderer's validation, plan and oracle (`Render`)
and a separately compiled client (`Client`). The host's own examples prove the per-binding limit and the stack and registry balance in
`Test.Lua.Boundary.ArgumentLimits` and the non-throwing lease borrow in `Test.LuaRuntime.Instance.Lease.*`. Oracle evidence proves CPU
semantics, not a displayed pixel.

## The authoring facade (LFE-12)

`Hetoimasia.LuaEngine.Facade` (the `facade` sublibrary) is the M1 Lua authoring surface of one VM: the table an instance's
hooks are handed as `api`, the lexical-root `import`, the role clocks and cooperative waits, and bounded `print` and `warn`,
bound over the [request adapter](#the-m1-request-adapter), the [data provider](#the-raw-data-provider-lfe-10) and the
[module coordinator](#the-module-coordinator-lfe-11) that already exist. It is the first slice that installs anything in a
VM. It adds no service, no provider, no cache, no timer and no queue; it checks what a script asked, calls the service, and
shapes the answer. It imports no texture, scene, graphics, console or game module.

### What the facade gives a script

`init(self, api)`, `update(self, dt_seconds)` and `shutdown(self, reason)` are called as before. `api` is the table `self.api`
holds (the same table, also when the behavior has no `init`): fresh for each instance, ordinary Lua, and holding

| Field | Value |
| --- | --- |
| `api.role`, `api.content_id`, `api.instance_id` | copied strings: `"gameplay"` or `"presentation"`; the content identifier the instance requests under by default; an opaque identity of at most 128 UTF-8 bytes, unique in the session and never reused. It is not a thread, a pointer or an authority |
| `api.content.module(path [, options])` | `options` is `nil`, absent or a plain table with only `root` and `tick_offset` |
| `api.content.data(path [, options])` | `options` is `nil`, absent or a plain table with only `root`, `tick_offset` and `optional` |
| `api.request.ready(r)`, `take(r)`, `wait(r)`, `cancel(r)` | the [common operations](#what-a-script-sees) of the request adapter, for module and data requests alike |
| `api.time.tick()`, `tick_seconds()`, `seconds()`, `wait_ticks(n)`, `wait_seconds(seconds)`, `yield()` | the role clocks and the waits, below |
| `api.session.status()`, `api.session.quit()`, `api.state(...)` | the [session controls](#the-session-controls-lfe-26) (LFE-26) |

`print`, `warn`, `import(path [, root_id])` and `state(...)` are globals. Nothing else is added: no logger, no file handle, no
clock but these, no global `quit` or `status`, no session control beyond the [two functions and the guard](#the-session-controls-lfe-26).

**Calls and validation.** Every call is a dot call with exactly its declared arguments, counted as Lua counts them (an
explicit `nil` is an argument; `api.content.module(path, nil)` is a call with its options omitted, `api.time.tick(nil)` has
an extra argument). A colon call, a missing or extra argument, a value of the wrong type or subtype (`1.0` is not `1`, a
numeric string is not a number), a table with a missing, unknown or non-text key, with a hole, a cycle or any metatable, a
foreign, spent or wrong-kind handle, the wrong role or phase and a permanent numeric or path limit are all **ordinary Lua
errors**: raised before any provider is asked, any file is looked at, any place is reserved or anything is suspended; `pcall`
catches them, the invocation goes on, and a required failure latched independently is not cleared by catching one. Only `nil`
or absence omits a field: `false` is a value. No authored metamethod runs while a table is read, and no module's export
graph is walked. The error's text begins with the name of the engine binding that refused
(`hetoimasia_engine.content_module: ...`): the reason is the contract and the name is diagnostic. A request that a
temporary bank cannot hold is not an error but data: the call returns exactly `request, nil` when accepted and `nil,
{code = "busy", message = TEXT}` when not; nothing is retried by the engine.

| Call | Module top level | `init` | update | `shutdown` |
| --- | --- | --- | --- | --- |
| `content.module`, `content.data` | refused | yes | yes | refused |
| `request.ready`, `take`, `cancel` | refused | yes | yes | yes |
| `request.wait`, `time.yield` | refused | refused | yes | refused |
| `time.tick`, `tick_seconds` | refused | gameplay | gameplay | gameplay |
| `time.seconds` | refused | presentation | presentation | presentation |
| `time.wait_ticks` | refused | refused | gameplay | refused |
| `time.wait_seconds` | refused | refused | presentation | refused |

"Update" is any serving segment, a callback included. A refused module top level means every call, through a facade a hook
left in a shared export as well. A content request is also refused, as an ordinary error and never as `busy`, when the
session's admission is stopping or closed: busy is a capacity answer, and a stopping session will have no more room later.

### The graphics calls (LFE-21)

A composition that injects graphics (`FacadeSpec.fsGraphics`, made by a `GraphicsInjection`; see
[the session](#what-a-composition-injects)) adds four calls and one request kind to the facade. The CPU facade owns every
Lua-visible rule of them and imports no texture, scene, window, GPU, GLFW or Vulkan module: it is handed `GraphicsServices`,
abstract operations, and the concrete composition over the real providers is
[the graphics adapter's](../lua-engine-graphics/README.md#the-graphics-facade-lfe-21). A facade with no graphics has none of the
fields below, no handle type and no request kind, exactly as before. The layout is the same in both roles: a logical
instance's call is an ordinary error of the binding, never a missing field.

| Call | Arguments | Successful result |
| --- | --- | --- |
| `api.content.texture(path [, options])` | `options` is `nil`, absent or a plain table with only `root`, `optional` (a boolean, default `false`; `nil` omits, `false` is a value), `kind` (`"colour"`, the default, or `"data"`), `coverage` (`"binary"`) and `normal_encoding` (`"unit-normal-rgb-v1"`, valid only with `kind = "data"`: with `kind` omitted or `"colour"` it is an ordinary argument error, never an implicit `"data"`). Unknown fields or values, wrong types, metatables and incompatible combinations are ordinary argument errors before any reservation, content access or native work. `tick_offset` is refused, `1` included | `request, nil`; the taken value is `{texture=HANDLE, width=INTEGER, height=INTEGER}` |
| `api.window.open({title=TEXT, width=INTEGER, height=INTEGER})` | exactly the three fields, all required; `width` and `height` are Lua integers (`1.0` and `"1"` are refused) | `request, nil`; the taken value is the window handle itself |
| `api.scene.publish(window, scene)` | the instance's own ready window and a scene of [the scene schema](#the-scene-schema-lfe-19) | no results, once the whole publication is accepted |
| `api.texture.release(texture)` | the instance's own texture, including one already released. Another instance's texture is an ordinary error, with one exception below | `"done"`, `"retiring"` or `"already_released"` |

Every call is a dot call with its exact arity (an explicit `nil` is an argument), a plain record and the host's raw reading: a
colon call, a metatable, an unknown or missing field, a wrong type or subtype and a table that is not a plain record are
ordinary errors before any provider is asked, and no authored metamethod runs. The root defaults to the requesting instance's
content identifier, not the defining module's; a root the session does not enable and an invalid path are refused with no
filesystem action. The title is UTF-8, at most 512 bytes, with no control character (empty is allowed); the dimensions are
`1..4096`; those rules, and the occupied window slot, are the adapter's checks, run after the facade's own.

**A peer's texture handle.** A handle of another instance of the same VM is an ordinary error before any provider action whenever the
host still holds its lease (live, released but retiring, or failed), and whenever the facade still remembers whose it was: the
adapter keeps the issuing instance of the most recent texture issuances of each VM, 4,096 by default
([the adapter's record](../lua-engine-graphics/README.md#the-graphics-facade-lfe-21)). The exception, by the owner's decision
([#536](https://github.com/coghex/hetoimasia/issues/536#issuecomment-6523304300)): a foreign texture handle whose lease has retired
and which has left that record answers `already_released`. Nothing is acquired, released or charged, and it aliases no newer
resource (lease keys are never reissued and a script cannot forge a handle). The owner's own release is `done`, `retiring` and
`already_released` as before, inside and outside the record; wrong-kind, wrong-VM, forged and never-issued handles stay errors.

**Busy.** `content.texture` and `window.open` return `nil, {code="busy", message=TEXT}` when a temporary bank (the request
places, the texture bytes, the provider's records) has no room: two Lua values, no handle, no provider or native action.
Busy comes only from the atomic M1 reservations the admission makes before it acquires a lease or starts a request. A second window
while the instance already has a pending, live or retiring one is the permanent ordinary error `this instance already has a window`,
decided before any temporary bank, so a full bank never turns it into busy. The host's own lease and request capacity refusals are
faults; the lease scope of a VM is therefore made with room above every texture and window the instance's reservations can hold
(16 + 1, see the adapter's derivation), so no accepted M1 admission can reach them.

| Call | Module top level | `init` | update | `shutdown` | After the stop latch |
| --- | --- | --- | --- | --- | --- |
| `content.texture`, `window.open`, `scene.publish` | refused | presentation | presentation | refused | refused (an ordinary error, never busy) |
| `texture.release` | refused | presentation | presentation | presentation | allowed |
| `request.ready`, `take`, `cancel` | refused | yes | yes | yes | yes |
| `request.wait` | refused | refused | yes | refused | yes |

The stop latch is the session's admission, read through the endpoint the facade already has; `quit()` closes it before it returns,
so later statements of the same segment can release, cancel, print and warn but cannot open, load or publish. A module evaluated as
part of a hook-started load is a module: it does not borrow the hook's authority. The window and texture requests are read, taken,
cancelled and waited for through the common `api.request` operations; a window failure is `{status="failure",
error={code="window_error", message=TEXT}}` with no root or path, a texture failure carries both.

### The input calls (TRA-6)

A composition that opts in to input (`GraphicsServices.gsInput`, an `InputServices`; the concrete composition is
[the adapter's](../lua-engine-graphics/README.md#the-lua-input-adapter-tra-6)) adds a table `api.input` with exactly two
functions, `poll` and `acknowledgeReset`, in both roles with one layout: a gameplay instance's call is an ordinary error of the
binding, never a missing field. A facade whose composition did not opt in has no `api.input`, no `input_reset` handle type and no
input consumer, so CPU-only compositions and graphics compositions that did not opt in keep exactly the `api` table they had.
Input is a part of the graphics services because a window exists only through them: input without the window provider cannot be
composed, so there is no Lua-visible state of it. The facade imports no GLFW, Vulkan or game module; it is handed abstract
operations and owns every Lua-visible rule below.

| Call | Arguments | Successful result |
| --- | --- | --- |
| `api.input.poll(window, max_events)` | the instance's own window handle; `max_events` a Lua integer from 1 to 128, and no more than the copied-value limits carry in one packet (the largest packet of `max_events` of the widest events must fit: 128 under the fixed profile) | one [packet](#the-packet) |
| `api.input.acknowledgeReset(window, token)` | the same window and a reset token taken from one of its packets | `"acknowledged"`, `"already_acknowledged"`, `"stale"` or `"closed"` |

Both are finite, nonblocking calls over copied state: no request handle, subscription, blocking wait, handler registration, option
table or input-specific worker; neither pumps a native event loop or waits for future input. A float (an integral one included), a
numeric string, `0`, `129`, a missing or extra argument, a colon call, a foreign, wrong-kind or retired window and a token that is not this
window's are ordinary Lua errors raised **before a single event is read or acknowledged**; `max_events` is checked against the
copied-value limits' capacity before the destructive read, so a normal size or shape refusal can never drain events and discard
them. A smaller validated copied-value profile gets a smaller documented batch (`pollCapacity`) or, when not even one event fits,
refuses every poll; it never silently drops the excess.

| Call | Module top level | `init` | update | `shutdown` | After the stop latch |
| --- | --- | --- | --- | --- | --- |
| `input.poll` | refused | presentation | presentation | refused | refused (an ordinary error) |
| `input.acknowledgeReset` | refused | presentation | presentation | presentation | allowed (it cannot reopen admission) |

A module evaluated during a hook does not borrow the hook's authority, a captured facade of another instance is refused as every
facade call is, and a window or token passed through a shared Lua table grants nothing: the window must be the calling instance's
own live window and the token the one of its consumer.

#### The packet

```text
{ disposition = "running" | "reset_required" | "paused" | "closed"
, epoch       = INTEGER          -- the epoch of the running generation, or of the last one that ran
, exhausted   = BOOLEAN          -- true only when this read saw the end of the feed; false when it stopped at max_events
, events      = { EVENT, ... }   -- an ordered prefix of at most max_events
, reset       = { reason = "overflow" | "suspended", epoch = INTEGER, token = HANDLE | nil } | nil
, observation = { revision = INTEGER
                , focused = BOOLEAN | nil
                , cursor = {x = FLOAT, y = FLOAT} | nil, cursor_inside = BOOLEAN | nil
                , logical = {width = INTEGER, height = INTEGER} | nil
                , framebuffer = {width = INTEGER, height = INTEGER} | nil
                , scale = {x = FLOAT, y = FLOAT} | nil } }
```

* **Disposition.** `running` is a feed delivering (possibly with nothing queued); `reset_required` is a pending reset, which carries
  `reset` with its reason, the epoch it reserved and its token, and no events (a reset committed first supersedes its backlog); `paused`
  is an acknowledged reset the owner has not resumed (`reset` without a token); `closed` is a closed feed. `exhausted` distinguishes
  "I stopped at your bound" (`false`) from "the feed is empty" (`true`): a poll never claims the feed is empty because it stopped at its limit.
* **Observation.** Read in the same transaction as the events and the disposition. Positions are content-area screen coordinates and
  `framebuffer` is pixels; fractional and out-of-window coordinates are preserved; an attribute the platform could not provide is
  absent, never zero and never a guessed scale (a zero drawable extent is a valid `{width = 0, height = 0}`). These are the
  window's *current* values, not event-time metrics: a button's captured position stays unchanged after later motion or resize.
  Only cursor motion and inside-ness coalesce. No conversion to desktop or terrain coordinates and no assumed 1:1 framebuffer mapping.
* **Numbers are exact.** An epoch, a revision, an extent or a count is never passed through a float, and a value no Lua integer holds,
  or a float that is not finite, is the host's defect: it fails the owner (`failEngine`) and is never delivered as an empty poll or a
  made-up value.

#### Events

Every event has `kind` and `epoch` (the epoch it was admitted in) and then:

| `kind` | fields |
| --- | --- |
| `"key"` | `code` (the layout-independent key, `-1` for a key the source does not name), `scancode` (the platform's, kept separate), `action` = `"press"`, `"repeat"` or `"release"`, `mods` |
| `"text"` | `codepoint` (the exact code point, a surrogate included), `text` (a UTF-8 string only when the code point is a Unicode scalar value; absent for a surrogate, which is never replaced by U+FFFD) |
| `"button"` | `button`, `action` = `"press"` or `"release"`, `x` and `y` (the cursor captured for the event; absent when the producer had no sample), `mods` |
| `"scroll"` | `scroll_x`, `scroll_y` (signed fractional floats). **No `mods`**: the source captured none, and a later sample is never attached |
| `"focus"` | `focused` (the ordered transition) |

`mods` is `{shift, control, alt, super, caps_lock, num_lock}`, six booleans, the source's own names. Nothing coalesces but cursor
motion; a repeat is never turned into a press and a missing release is never manufactured. This slice adds no action map, binding,
acceleration, fractional-scroll accumulator or camera interpretation: a later consumer maintains held modifiers from the ordered key and focus
stream.

#### The reset protocol, from the script's side

A pending reset is answered by every poll, with the **same token**, until it is acknowledged: polling consumes and acknowledges
nothing, and no registry of tokens grows. The script must finish or abandon its in-flight handlers and clear its own held keys and
buttons, drag or gesture state and scroll accumulators **before** it acknowledges; it must clear the same state on a focus loss
(which is an ordered `focus` event, not a reset, with no synthetic releases) and on `closed`. The adapter cannot know an
arbitrary Lua table and does not claim to clear it.

```lua
local held, scroll = {}, 0            -- state derived from the events this script handled

local function clear() held, scroll = {}, 0 end

local function pump(self, api)
  local p = api.input.poll(self.win, 64)
  if p.disposition == "running" then
    for _, e in ipairs(p.events) do
      if e.kind == "key" and e.action == "press" then held[e.code] = true
      elseif e.kind == "key" and e.action == "release" then held[e.code] = nil
      elseif e.kind == "scroll" then scroll = scroll + e.scroll_y
      elseif e.kind == "focus" and not e.focused then clear() end
    end
  elseif p.disposition == "reset_required" then
    clear()                                          -- first: nothing derived from the discarded backlog survives
    api.input.acknowledgeReset(self.win, p.reset.token)   -- then acknowledge this exact reset
  elseif p.disposition == "closed" then
    clear()
  end                                                 -- "paused": acknowledged, not resumed; keep polling
end
```

Acknowledging is nonblocking and needs no command or request capacity. `"stale"` answers a token of an earlier reset (it reaches
nothing, and an obsolete token can never acknowledge a newer reset); `"already_acknowledged"` repeats the current episode;
`"closed"` wins over every other outcome. **Acknowledged is not resumed:** the owner resumes only when acknowledgement, the overflow
warning's attempt, the application's admission, focus and an open feed all hold, so a feed can stay `paused` after a successful
acknowledgement, and a key held across a reset produces no new press until it is pressed again.

#### What the facade promises and what it leaves

When the adapter enables the window's input admission is the adapter's contract
([the adapter's](../lua-engine-graphics/README.md#when-admission-is-enabled)): at the instance's first successful poll of that
window, with the consumer registered first; input produced earlier is gated by the host and is not replayed. A script that never
polls never enables its window's input, so it never overflows. A packet that cannot be delivered after its batch was taken is the
engine's failure, not an empty poll.

### The terrain calls (TRA-5, TRA-23)

`api.terrain` exists only when the composition injected terrain (`sxTerrain`); a facade without it has no `terrain` field, no
terrain handle type and no terrain `api.request` operation, and its namespace, request kinds and behavior are exactly what they
were. Either role may call it. The concrete operations are [the terrain adapter's](#the-terrain-adapter) over the TRA-4 service
(`hetoimasia-terrain-runtime`); the facade (`Hetoimasia.LuaEngine.Facade.Terrain`) owns every Lua-visible rule and imports no terrain
module. Every call is a dot call with exactly its declared arguments; a request-producing call answers `request, nil` or
`nil, {code = "busy", message = TEXT}` (exactly two values, nothing accepted, nothing reserved).

| Call | Contract |
| --- | --- |
| `api.terrain.open(name, definition [, options])` | request a session- and content-root-local named arena. The result is this instance's **owner** lease, the arena's only owner lease, settled only after the source is prepared, its file reserved and its first roots written. `options` is omitted, `nil` or a record whose only field is an optional `storage_bytes`: the arena's allowance (see [storage](#storage-status-growth-and-recovery-tra-23)) |
| `api.terrain.attach(name)` | request this instance's **attachment** lease to an existing arena of the same session and content root, over a recipe or over the game's generator, including when the instance is the creator. A missing arena and a pending open answer `not_found`, without waiting |
| `api.terrain.attach_host()` | request this instance's **attachment** lease to the one arena the host published to this instance's content root ([the host's publication](#the-host-published-arena)), over a recipe or over the game's generator. Takes no arguments. Nothing published to the root (including a session composed with the plain `terrainInjection`) and a grant that has expired settle `not_found`; an arena the host closed after the lease was issued and before it was published settles `arena_closed`. Either role; the success value is an ordinary arena handle |
| `api.terrain.cell(arena, {x=, y=, z=})` | the content revision, and air, an authored material and shape, or [exact corner contents](#exact-corner-contents) |
| `api.terrain.column(arena, {x=, y=, z_min=, z_max=})` | the complete coalesced runs, air included, of the half-open range `[z_min, z_max)` at one revision; more than 1,024 runs settles `too_large`, never a truncated answer |
| `api.terrain.surface(arena, {x=, y=})` | the highest occupied cell after edits, explicitly absent for an empty column |
| `api.terrain.remove(arena, {x=, y=, z=} [, pick])` | remove one whole cell, a buried cell or a slope included; air is a no-op; an optional `pick` carries displayed-snapshot consistency |
| `api.terrain.narrow(arena, {x=, y=, z=}, expected, target_mask [, pick])` | narrow the solid the script observed to a strict subset of its high corners, in one atomic edit (see **Narrowing** below); an optional `pick` is a removal's |
| `api.terrain.replace(arena, replacement [, pick])` | change one to three cells from what was observed to what is asked, in one atomic edit under an operation identity that keeps its receipt (see [replacement](#replacement-and-acknowledgment)); an optional `pick` carries the observation |
| `api.terrain.incarnation(arena)` | the incarnation of the arena this lease names, which a replacement states with its observed revision; settled at the call as a status is, through any live lease. One above the VM's integer ceiling is a host defect |
| `api.terrain.acknowledge(arena, operation)` | free an operation's receipt, at once: answers a word, not a request (see [replacement](#replacement-and-acknowledgment)) |
| `api.terrain.region(arena, {x=, y=, z=})` | one 16 × 16 × 32 region, named by its region indices, copied whole: terrain and discovery at one pair of revisions (see [a regional read](#a-regional-read)), over a recipe or over the game's generator |
| `api.terrain.decode_corners(corner_mask, corner_data)` | the `corners` table that a regional read's compact text holds, at once: a pure function of its two arguments, with no arena, lease or request (see [exact corner contents](#exact-corner-contents)) |
| `api.terrain.status(arena)` | a bounded, copied, advisory snapshot of the arena's storage and discovery, through any of this instance's leases of it |
| `api.terrain.grow_storage(arena, new_bytes)` | creator lease only: commit a larger allowance; the size already committed is an idempotent success, a smaller one settles `storage_size_not_increased`; never a shrink |
| `api.terrain.retry_storage(arena)` | creator lease only: one explicit, bounded re-test of what paused the arena; a ready arena is an idempotent success |
| `api.terrain.release(arena)` | non-waiting release of this instance's lease through the host's release path: `done`, `retiring` or `already_released`, repeatable |

`api.terrain.open` and the definition record it decodes (see **Definitions** below) are frozen and unsupported.
Existing content can still use them. The Lua terrain suite now attaches to function arenas opened by the host.

<a id="an-arena-over-a-generator"></a>
**An arena over the game's generator.** Only the host's Haskell code supplies a generator and opens an arena over one; a script reads and
edits it through an attachment (`attach` by its name, or `attach_host` when the host published it). Every call through the attachment is
what it is over a recipe arena, in the same reply shapes, with one difference: a read, a regional read or an edit whose ground the generator
could not give settles `generator_failure`, below. Under service limits that can never serve a regional copy of such an arena (a query limit under four
regions, or fewer than two reader pins an arena) `region` is an ordinary error at the call that holds nothing. The generator's chunk function runs only on the terrain service's generation workers. Its
sky-level function runs there too, and for a script's `cell`, `column` or `surface` whose answer can depend on it, also once, for the read's own
column, on the thread that hands the request to the service (`submitToService`), before the service admits it, as it runs on a native
caller's thread. An edit asks no sky level on that thread.

**Results** (`api.request.take`, `{status = "success", value = V}`; a failure is `{status = "failure", error = {code, message}}`;
the kinds are `terrain_arena`, `terrain_cell`, `terrain_column`, `terrain_surface`, `terrain_remove`, `terrain_narrow`, `terrain_replace`,
`terrain_incarnation`, `terrain_status`, `terrain_grow`, `terrain_retry` and `terrain_region`, each with its own handle type, so `ready`, `take`, `cancel` and `wait` dispatch by kind as for every
other request):

| Kind | `value` |
| --- | --- |
| arena | the arena handle (`terrain_arena`) |
| cell | `{revision = INT, air = BOOL, material = TEXT?, corner_mask = INT?, corners = CORNERS?}`; the `corner_mask` is present exactly when `air` is false, beside the `material` of an ordinary solid or the `corners` of an exact one, never both |
| column | `{revision = INT, runs = {{z_min = INT, z_max = INT, air = BOOL, material = TEXT?, corner_mask = INT?, corners = CORNERS?}, ...}}`; a run's fields are a cell's, and two adjacent runs differ in what they hold, if only in one fill |
| surface | `{revision = INT, occupied = BOOL, z = INT?, material = TEXT?, corner_mask = INT?, corners = CORNERS?}`; an occupied surface carries what a cell does |
| remove, narrow | `{changed = BOOL, revision = INT}`; a narrowing that succeeds always has `changed = true` |
| replace | `{operation = INT, incarnation = INT, revision = INT, changed = BOOL}`: the operation's receipt; `revision` is the content revision it committed |
| incarnation | `{incarnation = INT}` |
| status | `{storage = {state = "ready"\|"paused", reason = TEXT?, reserved_bytes = INT, used_bytes = INT, pending_reclaim_bytes = INT, pending_reserved_bytes = INT}, discovery = {state = "idle"\|"pending"\|"paused", pending_items = INT}, content_revision = INT, knowledge_revision = INT}` |
| grow | `{changed = BOOL, reserved_bytes = INT, storage = {state = TEXT, reason = TEXT?}}` |
| retry | `{changed = BOOL, cleared = {TEXT...}, remaining = {TEXT...}, until_closed = {TEXT...}, storage = {state = TEXT, reason = TEXT?}, discovery = {state = TEXT}}` |
| region | `{content_revision = INT, knowledge_revision = INT, terrain = PART, knowledge = PART}`; a `PART` is `{state = "ready", cells = {...}}` or `{state = "unavailable"}` |

Records are fresh copies; material identifiers are the authored text and a `corner_mask` is an authored corner mask 1 to 15 (mask 0 is air and carries no contents). `CORNERS` is the table of [exact corner contents](#exact-corner-contents), which only an arena opened to accept them ever holds. Besides its `revision` a solid cell has exactly three keys: `air`, `corner_mask` and either `material` or `corners`; no reply has a `shape` field. A content revision that does not fit a Lua integer is a host defect, never a wrapped value.

<a id="exact-corner-contents"></a>
**Exact corner contents.** The host may open an arena over its generator to accept cells whose raised corners hold different materials or
are partly filled (`openGeneratedArenaCorners` with `AcceptExactCorners`, by a service configured with `configFundExactCorners`); a script
attaches to it as to any other. Such a cell is stated the same way wherever a script sends or is handed one:

```lua
{corner_mask = 11, corners = {
  nw = {material = "stone", fill = "full"},
  ne = {material = "gravel", fill = 3},
  sw = {material = "gravel", fill = 15}}}
```

The keys of `corners` are exactly the corners the `corner_mask` raises (`1..15`; `nw` = 1, `ne` = 2, `se` = 4, `sw` = 8). Each holds a terrain
material identifier (1 to 64 UTF-8 bytes, no control character) and a `fill`: the text `"full"` or an integer from 1 to 15, whose meaning is the
game's. A record with `corners` has no `material` and no `air`. No reply names one material for several.

* `replace` takes this form for `observed` and `final`, each on its own, and `narrow` for `expected`, whose surviving corners are kept
  exactly. The patches of `open` have no such form: `corners` there is an unknown field.
* Input is canonicalized natively: when every raised corner is full of one material, the record is the ordinary solid, reads back as
  `material` and `corner_mask`, and is the identical request to one that states it so. An observation is compared whole: another fill at one
  corner is another cell (`stale_view`), and under a held identity another request (`identity_conflict`).
* Only an arena opened to accept them takes exact contents. Any other, one over a recipe included, refuses the whole call as an ordinary
  error before any bank: a replacement with a free identity and an exact cell on either side of any entry, or with three entries whatever they hold (a held identity still answers
  by the receipt table), and a narrowing that observes one. Neither is ever `stale_view` or busy.
* A regional read states an exact cell with one text in place of the table, so that a region has no more elements than any other:
  `{air = false, corner_mask = MASK, corner_data = TEXT}`. For each raised corner in the order NW, NE, SE, SW the text has two decimal digits
  of the material's UTF-8 byte length (`01..64`), the material's bytes, and one lowercase hexadecimal digit of the fill (`0` full, `1..f`
  partial): at most 268 bytes. It holds no palette index. The cell above is `05stone006gravel306gravelf`.
* `decode_corners(corner_mask, corner_data)` answers the `corners` table of such a text. A mask outside `1..15`, a malformed or splitting
  length, an invalid identifier, a fill digit outside `0..9` and `a..f`, a truncated text and trailing bytes are ordinary errors. It decodes literally:
  a text whose raised corners are all full of one material, which no read produces, answers those corners, and only an edit that takes them
  resolves them to the ordinary solid.

A round trip, changing the fill of one corner of a cell found in a region:

```lua
local cell = region.terrain.cells[i]          -- {air = false, corner_mask = 11, corner_data = "05stone006gravel306gravelf"}
local function stated() return {corner_mask = cell.corner_mask, corners = api.terrain.decode_corners(cell.corner_mask, cell.corner_data)} end
local final = stated()
final.corners.ne.fill = 4
request = api.terrain.replace(arena, {operation = op, incarnation = inc, revision = region.content_revision,
  cells = {{x = x, y = y, z = z, observed = stated(), final = final}}})
```

**Definitions** are bounded plain data: `{materials = {TEXT...}, layers = {{z_min = INT?, z_max = INT?, material = TEXT, corner_mask = INT}...},
patches = {{x=, y=, z_min=, z_max=, value = {air = true} | {material = TEXT, corner_mask = INT}}...}?}`. An omitted layer end means the
supported extreme (the last supported cell is covered by an omitted upper end). Soil over stone is an ordinary pair of layers.

A solid names its shape with `corner_mask`, a corner mask 0 to 15 with NW = 1, NE = 2, SE = 4 and SW = 8; a nonzero mask is a corner solid and reads back as `corner_mask`. Mask 0 is air, but the record is
still a solid record until it is validated: it needs a declared `material`, keeps its interval in the layer ordering and overlap checks and in
the patch overlap checks, and only then its cells read as air, exactly as `{air = true}` cells do. A layer needs a `corner_mask`, a solid
patch value needs `material` and `corner_mask`, and an air patch value carries neither `material` nor `corner_mask`. The retired side family has no field: `shape` is refused wherever a solid is authored or observed, alone or beside `corner_mask`, as any record with a field its schema lacks, before admission, and nothing maps it to a mask. A script that authored `shape = 0` (the full block) writes `corner_mask = 15`.

**What is refused, and as what.** The layer that runs first classifies a rejection:

* *The copy and the decode* are ordinary Lua errors, raised before admission, with no request, arena, name or credit left behind and
  no authored metamethod run: wrong arity or fields, a sparse list, a metatable, a cycle, a function, a value of the wrong type or of
  the float subtype (an integral float included), invalid UTF-8, an arena name that is empty or over 128 characters, a material
  identifier that is empty or over 64 UTF-8 bytes, a cell coordinate outside `[-2^62, 2^62 - 1]`, a lower interval end outside it,
  an upper end above `2^62`, a corner mask outside 0 to 15, a `shape` field anywhere a solid is authored or observed, a layer or patch value that supplies no `corner_mask`,
  a `corner_mask` without a `material`, an air patch value that carries a `material` or `corner_mask`, a `column` range that is empty or inverted, a handle of another kind or another
  instance, open's options that are not `nil` or a record of at most `storage_bytes`, an allowance (`storage_bytes`, `new_bytes`) that
  is not a Lua integer, is below 64 MiB, is not a whole number of MiB or is above [the largest](#storage-status-growth-and-recovery-tra-23),
  a growth or a retry through a lease that is not the arena's creator lease, a replacement or acknowledgment refused as
  [replacement](#replacement-and-acknowledgment) states, and a copy over the bounds (`argumentLimits`: 2 MiB of encoding beside the profile's depth and element limits, the
  tighter of each applies).
* *The validator* (`hetoimasia-terrain`'s `mkSource`) refuses a definition that decoded completely as the expected `definition`
  failure: an empty or inverted interval, overlapping or unordered layers, overlapping patches, an unknown material (a zero-mask record's
  included), a duplicate
  material identifier, a material identifier with a control character, and a definition over 256 KiB or 8,192 authored runs.

**Expected failures** are `not_found`, `arena_closed`, `stale_view`, `definition`, `source_failure`, `too_large` and `name_in_use`, and
the storage codes `source_complexity`, `storage_unsupported`, `reservation_failed`, `storage_full`, `storage_io`, `storage_integrity` and
`storage_size_not_increased`, `edit_capacity` (a removal, narrowing or replacement whose change the arena cannot hold: nothing changed,
and the script may ask again), a replacement's `may_seal` (no longer produced), `identity_conflict` and `receipt_capacity`, and `generator_failure` (a read, a regional read, a removal,
narrowing or replacement of [an arena over the game's generator](#an-arena-over-a-generator) whose ground the generator failed to give:
nothing changed. A script is given the code and one fixed message; which region or column failed, and why, stays inside the engine).
Each request declares only the codes the service's classification of its command can settle it
with (`terrainCodesFor`); one it does not declare is a defect there:

| Request | Codes it declares beyond the seven earlier ones |
| --- | --- |
| open | `source_complexity`, `storage_unsupported`, `reservation_failed`, `storage_io` |
| attach, attach_host | none |
| cell, column, surface | `storage_io`, `storage_integrity`, and `generator_failure` |
| remove, narrow | `storage_full`, `storage_io`, `storage_integrity`, `edit_capacity`, and `generator_failure` |
| replace | `storage_full`, `storage_io`, `storage_integrity`, `edit_capacity`, `may_seal`, `identity_conflict`, `receipt_capacity`, and `generator_failure` |
| status, incarnation | none (their only expected failure is `arena_closed`) |
| grow_storage | `storage_unsupported`, `reservation_failed`, `storage_io`, `storage_size_not_increased` (and `arena_closed`) |
| retry_storage | `storage_io`, an earlier extra's failed release (and `arena_closed`) |
| region | `generator_failure` (and `arena_closed`) |

The seven earlier codes are declared as before by the calls that had them.
Terrain requests are `OptionalRequest`s: these settle as structured results and do not fail the instance, read or unread. A lease
whose arena was closed by someone else (the creator released its owner lease or ended) is not a retired handle: its new requests are
admitted and its in-flight ones settle `arena_closed`; releasing it stays safe. Only the caller's own released lease, and a foreign,
wrong-kind or forged handle, is an ordinary error; ownership is positive and per instance (an instance may use or release only the
handles it was issued, and another instance's handle is refused however many have been issued since and whether or not its issuer
still lives). Any other outcome of the service (an unknown code, a revision that is not a Lua
integer (above the VM's validated profile ceiling, not only Int64's), an answer over the declared ceilings) is a provider defect and fails the owner; it is never given a code, never busy and
never air. A storage outcome carries its code and a fixed message: the service's detail (pages, offsets, operations, figures) is its
diagnostics and never reaches a script.

**Who may call, and when.** An instance of the facade, in `init` and in an update, while the session's admission is open; refused (an
ordinary error, never busy) at a module's top level (through a captured facade or an import that a hook started included), in
`shutdown` and after a stop; the storage calls and `acknowledge` likewise. `release` and `cancel` are finite-hook cleanup and are available in `shutdown` and after a stop;
`request.wait` is update-only and cooperative.

**Time.** A presentation instance's requests settle on arrival. A gameplay instance's request is due at the next logical tick
(`init` originates at tick 0), ordered by assigned sequence, with no `tick_offset`: a request whose tick is granted commits only when every earlier place of that tick that is still waiting for its answer has been answered, whichever provider path or arena answered first. A logical request is **eligible** only when its
due tick has been granted and waits, unbegun, at the boundary for this request: the terrain owner then commits the edit and settles
the request in one transaction (below), and the tick begins. Until then nothing is committed, so an early prepared removal changes
neither terrain nor `ready` or `take`, and a cancel before the position leaves terrain unchanged. A request that is late holds the
gameplay owner's due tick: that tick and later ticks and updates do not begin until the request completes, is cancelled or its
requester ends. No Lua callback waits for it; the presentation VM, the terrain owner's other admitted work, `cancel`, `release`
and the drain carry on.

**Admission.** The host reserves request places, the result lease (open and attach) and the session's gate in its one atomic
admission; the terrain service's own admission is the next step of the same masked hand-off, and when it is busy (arenas, leases,
clients, any bank) the hand-off declines (`SubmissionDeclined`) and the host takes the whole admission back: no handle, no
lease, no credit, no name claim, no edit, and `nil, busy`. A permanent fact that changed since the argument check is declined the
same way and read as an ordinary error. A full request bank is therefore the same immediate busy, never a final refusal, and
nothing already committed is evicted. On the backed service no total-history RAM credit makes a mutation busy: an arena whose allowance
cannot take the next transaction, or whose storage failed, settles its accepted and new removals `storage_full`, `storage_io` or
`storage_integrity` at once while it is paused, and a status, a growth or a retry is still admitted when its places fit. Permanent
validation, ownership and stop refusals are decided before any bank.

#### Storage, status, growth and recovery (TRA-23)

**The allowance.** `open`'s `storage_bytes` names the arena's allowance: a Lua integer of at least 64 MiB and a whole number of MiB. An
omitted, `nil` or empty options record, or an absent or `nil` `storage_bytes`, is the service's own allowance (`configStore`, 1 GiB in the
production configuration). The largest a script may name, for `open` and for `grow_storage`, is the service's configured offset limit or
the VM's integer ceiling, whichever is smaller, rounded down to a whole MiB: 2^63 − 2^20 on the M1 profile. Larger is an ordinary error, as
is an open's allowance the service's store rules refuse beside its other figures. Whether a growth is larger than the arena's allowance is
decided when it executes, never at the call. The options are copied at the call: changing the table afterwards changes nothing.

**Status** is no work of the service's: one transaction reads the arena's coherent status, through any of the caller's live leases of
it, at the call, and the host settles the request with that copied record (on logical time it holds it for the request's position, like
any answer). `storage.state` is `ready` or `paused`; `reason` is present exactly while it is paused: the most severe recorded condition,
`storage_integrity` before `storage_io` before `storage_full`. `reserved_bytes` is the committed allowance; `used_bytes` counts live,
staged and retired pages and overhead, never free preallocated space; `pending_reclaim_bytes` (retired, not yet reclaimed) is part of
it; `pending_reserved_bytes` is extra reservation not yet spendable (a growth executing, or an extra whose give-back failed).
`discovery.state` is `idle`, `pending` (obligations left) or `paused` (obligations left while storage is paused); `pending_items` counts
them. It holds no history, coordinates or file authority and promises nothing later; it discovers nothing and clears no pause. A status
whose arena's allowance is above the VM's integer ceiling is refused before any bank; a count or revision above it is a host defect.

**Growth and retry** are the service's creator commands, attached to the same settlement arbitration as a removal: the service reserves
a growth's extra only once the request is eligible (on logical time, at its position), and commits the larger cap and the success in
one transaction; until then the old allowance stands and a cancel wins. After the commit a cancel answers `already_settled`. Two growths
are decided in order against the cap as it is then, so the second of two larger sizes may settle `storage_size_not_increased`. An extra
a cancelled growth reserved is given back; one whose give-back failed stays charged and visible in `pending_reserved_bytes`, and the next
creator command releases it first. `changed` says whether a growth committed a larger allowance. A retry re-tests every recorded failure
of each condition (a read again, a write by a probe it abandons) and clears, in its own settlement, what it verified gone: `cleared`,
`remaining` and `until_closed` (conditions no retry can clear) list codes most severe first, and `changed` says whether it cleared
anything. Growth clears only `storage_full`; neither repeats a failed removal, resets the arena or replays anything.

#### Replacement and acknowledgment

`replace(arena, {operation = INT, incarnation = INT, revision = INT, cells = {ENTRY [, ENTRY [, ENTRY]]}} [, pick])` is the service's
[conditional replacement](../terrain-runtime/README.md#conditional-replacement). An `ENTRY` is `{x=, y=, z=, observed = VALUE, final = VALUE}`
and a `VALUE` is a patch value, `{air = true}` or `{material = TEXT, corner_mask = INT}`, or [exact corner contents](#exact-corner-contents), `{corner_mask = INT, corners = CORNERS}`, so air and every mask stay different, in the observed and in the final cell alike, and a `shape` in either is refused. `operation` is 1 to 2^63 − 1 (and no more than the VM's integer ceiling). `incarnation`
is what `incarnation` answers and `revision` what a read of the cells answered. With a `pick`, both are left out and the pick supplies
them. The cells are distinct, may each lie in another region, and their order means nothing. All change, or none. Any live lease of the
calling instance may replace.

One or two cells may be asked of any arena. Three may be asked only of an arena the host opened over its generator to accept exact corner
contents (`openGeneratedArenaCorners` with `AcceptExactCorners`, by a service configured with `configFundExactCorners`), even when every
cell is an ordinary one, and only under limits that hold them
([three cells of a function arena](../terrain-runtime/README.md#three-cells-of-a-function-arena)). A script reaches such an arena with
`attach` or `attach_host`. An arena of `open`, over a recipe, takes two. Three cells take one request place and one receipt, as one does.

The [receipt](../terrain-runtime/README.md#edit-receipts) is the arena's, shared with native clients: asking again with the same operation
and the same cells, incarnation and revision, from either side and in any order, answers the original receipt whatever has changed
since; a retry that used a pick passes a pick carrying the same observation. A script records what an operation is worth under its
identity, credits it once on success, and only then acknowledges. A lost or discarded result is recovered by asking again.

One corner of a granite block at (15, 15, 1) falls in two parts, each onto a cell of another region:

```lua
-- made once, when the strike is decided, and kept until it is acknowledged; observed.* are what region or cell reads
-- answered at this incarnation and revision
self.strike = {
  operation = 41, incarnation = observed.incarnation, revision = observed.revision,
  cells = {
    {x = 15, y = 15, z = 1, observed = {material = "granite", corner_mask = 15}, final = {material = "granite", corner_mask = 14}},
    {x = 16, y = 15, z = 1, observed = {air = true}, final = {material = "gravel", corner_mask = 8}},
    {x = 15, y = 16, z = 1, observed = {air = true}, final = {corner_mask = 2, corners = {ne = {material = "gravel", fill = 1}}}},
  },
}

-- in update, until the strike is over
if not self.request then
  self.request = api.terrain.replace(arena, self.strike)      -- nil, busy: ask again in a later update
elseif api.request.ready(self.request) then
  local taken = api.request.take(self.request)
  self.request = nil
  if taken.status == "success" then
    credit_once(taken.value.operation)                        -- the game's own ledger, keyed by the operation
    api.terrain.acknowledge(arena, taken.value.operation)     -- only now may the receipt go
    self.strike = nil
  elseif taken.error and taken.error.code ~= "receipt_capacity" then
    self.strike = nil                                         -- no cell changed; after stale_view, read again and decide anew
  end                                                         -- receipt_capacity: the same request is asked again
end
```

A game that lost the reply, a native client of the arena included, asks the same `self.strike` and gets the original receipt.

| Condition | Outcome |
| --- | --- |
| A wrong arity, type or field; malformed [exact contents](#exact-corner-contents); `operation` below 1 or above the VM's ceiling; a negative, missing or (with a pick) present `incarnation` or `revision`; no entry, more than three, or one cell twice; a malformed value; a material that is not a terrain material identifier; a cell outside the supported range; a forged, foreign, released or wrong-kind handle or pick; for a free identity, what the service refuses as invalid: a corner solid of mask `0`, a material the arena does not hold, exact contents or three cells in an arena that does not accept exact contents, more shape changes than the discovery limits hold or more cells or generated chunks than the service's edit limits (`EditTooLarge`), a cell outside the service's extent | an ordinary error: no request, receipt or reservation |
| The request places, or the service's other banks, are full | `nil, busy` |
| No receipt slot is free, or the identical request is still in flight | settles `receipt_capacity`: nothing reserved. After an acknowledgment, or once the first settles, ask again |
| The identity is held for a different request | settles `identity_conflict` |
| The incarnation, the revision, an observed cell or the pick is no longer true | settles `stale_view` |
| A cell that gains solid may seal a way through | the service [seals](../terrain-runtime/README.md#conditional-replacement) it: success with the same receipt, once its closure is built. `may_seal` is no longer produced |
| The arena or its storage cannot take it | settles `edit_capacity`, `storage_full`, `storage_io` or `storage_integrity`, as a removal does |
| The arena closed | settles `arena_closed` |
| The script cancels before the commit | settles cancelled |
| Success | `{operation, incarnation, revision, changed}`; `changed = false` when every cell already held what was asked, and the receipt is kept all the same |

A failed or cancelled replacement changes no cell, knowledge, revision or retained receipt, and its identity is as free as before.

Which of these a request meets is the service's decision, in its own order: a held identity answers by the table whatever its cells
are. For one or two cells the edit's cell and chunk limits and the extent are judged only for a request whose observation is current; for three they are
judged before a receipt slot is looked for, so three cells that could never be taken are an ordinary error whatever is full or stale. The check asks the service
(`replacementRefusalSTM`) before any bank, so a full request bank never answers busy for a request the service refuses for good; the
hand-off decides again.

`acknowledge(arena, operation)` is no request: it acts at the call, on either clock, takes no request place, is never busy and has
nothing to take or cancel. Any live lease of the calling instance may acknowledge any identity of the arena, one a native client asked
under included. `operation` is 1 to 2^63 − 1. It answers one string:

| Answer | Meaning |
| --- | --- |
| `"acknowledged"` | the receipt is freed, and the identity is free |
| `"not_retained"` | no receipt is held under it (one already acknowledged included): nothing changed |
| `"not_settled"` | its request has not settled: nothing is freed |
| `"arena_closed"` | the arena has closed, and its receipts with it |

An `operation` below 1, a forged, foreign, released or wrong-kind handle and a closed service are ordinary errors.

#### A regional read

`api.terrain.region(arena, {x = rx, y = ry, z = rz})`, in either role and through any of the caller's live leases, requests exactly one
region by its region indices (a region is 16 × 16 × 32 cells; each index must name a region whose every cell is a supported
coordinate). The reply is a fresh record from one native regional snapshot (`regionsWith`): `content_revision` and `knowledge_revision`
are the two revisions of the one committed version the service's build pinned, and the only statement of which version the copy is. The
copy is never recomputed or re-read at its logical position, so the call promises no order against another request of the same tick.
`terrain` and `knowledge` are independent: each is `{state = "ready", cells = ...}` or `{state = "unavailable"}`, with no `cells`. A part is
unavailable when a page its build needed failed or read back invalid; that is not a failure of the request, and the arena is paused for
the cause as for any read. A ready unknown void is distinct from unavailable knowledge and from air.

`cells` is a dense list of 8,192 entries; for zero-based local coordinates the Lua index is `1 + x + 16 * y + 256 * z`. A terrain cell is
the stock cell without its revision, `{air = BOOL, material = TEXT?, corner_mask = INT?, corner_data = TEXT?}`: a solid has its `corner_mask` and
either its `material` or, for [exact corner contents](#exact-corner-contents), their compact text. A knowledge cell is exactly `{solid = K, void = K}` with `K` one of `"none"`, `"known"` or `"unknown"`
(`NoSolid`/`SolidKnown`/`SolidUnknown`, `NoVoidHere`/`VoidKnown`/`VoidUnknown`). No other field is added: every solid has three fields, so no reply exceeds what admission judged. A worst-case region is
57,355 of the fixed M1 profile's 65,536 elements, at depth 5 of 8, and about 1.5 MB of 16 MiB; in an arena that accepts exact contents it is
3,227,859 bytes, every terrain cell at 268 bytes of `corner_data`.

| Condition | Outcome |
| --- | --- |
| An index outside the supported region indices, a malformed record, a foreign, forged, wrong-kind or released handle, a service whose extent is not a whole region or whose hold admits no region, a worst-case reply the VM's copied-value limits cannot carry | an ordinary error before any bank is asked: no request, place, lease or charge (the reply is judged by `m1ReplyCheck` as for every call, over the worst region) |
| The request places, or the service's retained bank or hold records, are full | `nil, busy`; nothing is reserved |
| The arena closed (the creator's final owner lease released, the service closed) before the copy settled | the request settles `arena_closed`, once |
| Over the game's generator, the chunk of the region, or one across its faces, could not be given | the request settles `generator_failure`, once, and nothing of the copy is held |
| The script cancels, releases the lease, or the instance ends | the request settles cancelled, once; the borrow is released |
| A revision that is not a Lua integer | the host defect every terrain answer has |

**The borrow.** The service owns the borrow from admission. The copy into Lua values is made by the service's owner in the settlement
preparation (`endpointPrepare`), outside every transaction and while the request still owns the borrow; it is neither a Lua thread nor a
new pool. The transaction that commits the request then takes the borrow (`takeSTM`), settles the copy and releases the borrow
(`releaseRegionBorrowSTM`), so its charge is back before Lua takes the result, and an untaken result holds nothing of the snapshot. A
borrow the service released before that take (`TakeReleased`) is never read or partly delivered: the request settles `arena_closed`. The
take needs the service's request, which the hand-off records after admission, so the request is not eligible before it is recorded.
Nothing else gates its commit: the revisions of the copy are the pinned snapshot's, judged in its reply (one that is not a Lua integer is
the host defect every terrain answer has), never the live arena's, so an arena that moved on after the copy was staged does not keep it
from settling. A request that ends while its build or delivery runs leaves its borrow with the service until the owner's safe point
(`borrowHeldSTM`): the request's places are not returned, and its work is not reported over, before that release. A completed copy is plain
data: it stays coherent through later edits and the arena's closure.

**The commit point.** The service's `Endpoint` is attached to the host's `Settling` seam: the service reads the request's
eligibility, commits the edit and delivers the settlement in one transaction that also decides cancellation, the parent session's
admission and the arena's closure, so exactly one of a script's cancel and the commit wins: cancel first leaves no edit, commit first
answers `already_settled`. Nothing runs Lua or terrain IO inside the host's STM and nothing waits for the terrain owner on a Lua
thread.

**Leases and names.** A successful open, attach or host attach offers the service's lease to the request; the host builds it into the lease the
request reserved (the adoption) on the owner's thread and settles then. A request cancelled or ended between the offer and the build
leaves the offered lease with the adapter, which releases it at that very cancel: no arena, name or lease is left to Lua's
collection, a finalizer, `shutdown` or a successful `take`. The creator's owner lease is the only owner lease: the service marks an
attach by the creator's own client as an owner lease, so the adapter makes each instance's attachments through a second client of its
own (registered on first use), and releasing the open's lease, or the creator's end, closes the arena whatever the creator attached
to. Releasing an attachment ends only that client's interest. A name is claimed in the admission of its open, blocks duplicates
(`name_in_use`) while the open is pending (a gameplay open held for its position included) and is invisible to attach until the host has
built the lease: an attach decided against an open the service committed but the host has not adopted answers `not_found` at once, in
every VM, and never waits for it. The provider takes a last look in the very transaction that settles the open or the attach once the
host has built the resource: the arena is still live (otherwise the request settles `arena_closed` and the lease built is released) and
the name stops being held back in that same transaction. A failed or cancelled open frees its name from the host's terminal settlement
(not from the later telling of the service), even while the result is untaken and also when the service had already offered its
lease: an open that finds the name still claimed by a request the host settled without the service's telling tells the service first.
The lease is then `Revoking` until the service's release has completed (the arena is still the open's: attach finds `not_found`, the
claim stands, and another opener finishes the revocation itself), then `Disposed`. The claims are kept only for opens in flight and are
pruned as they end, so the registry is empty once every instance is forgotten. A successful open holds the name until the arena closes. The service keeps one name table: the adapter prefixes the session and the instance's content root, so a name
that exists only under another root or session is `not_found` and says nothing of it.

**The revision ceiling.** A revision reaches a script only if the VM's profile holds it. A read is refused as a host defect, with nothing committed, when the arena's revision is above the ceiling; a removal, a narrowing or a replacement when it would need a revision above it. Whether a removal changes anything is the service's to say once it has staged the removal (`Terrain.stagedRemovalChanges`, a read-only query of the service's public interface): a removal of air commits as unchanged at the revision it finds, so it succeeds at the ceiling; one that changes content needs the next revision and is refused there as a defect, with nothing committed. A narrowing that wins always needs the next revision, and so does a replacement that changes a cell; one that changes none needs none beyond the arena's own. A replay of a receipt is judged on the receipt's own figures, whatever revision the arena has reached; one the VM cannot hold (committed natively above the ceiling) is a host defect, which commits nothing and does not fail the service. One the service finds will fail (`stale_view`, `identity_conflict`) carries no revision, so the ceiling never holds it back (`Terrain.stagedEditEffect` tells them apart). A replacement also hands the arena's incarnation, which the same rule bounds. The defect is recorded where it is first known, when the service stages the request (the readiness callback, a transaction that commits), because a settlement the host rejects *at the commit* abandons the transaction that would have recorded it and fails the service as a whole while the host's request is never told. Below the ceiling every removal passes.

**What the host can carry.** A reply the VM's copied-value limits (bytes, depth, elements) could never carry is a host defect at the settlement, and the settlement of a removal cannot be rejected without abandoning its commit. So the largest answer a call can have (the arena's greatest revision, every field present, a material of the greatest length, and for a column as many runs as the range has levels and the service returns; in an arena opened to accept [exact contents](#exact-corner-contents), and only there, four corners of such materials in every solid) is judged **before any of the host's banks are asked**, in the call's permanent checks (`m1ReplyCheck` over `preflightDeliverable`, from the call's decoded arguments), by the host's own judgement of a reply (`Settling.settlingJudge`, the pure form of what `settlingSettle` checks): one the limits could not carry is refused as an ordinary error naming the range (*narrow the range*), never busy because a bank is full, with nothing reserved and no work reaching the service. The hand-off judges it once more (`settlingJudge`). On the fixed M1 profile every such answer fits: a column of 1,024 exact runs is 18,437 elements at depth 6 and about 0.6 MB. The widest replacement, three cells with four raised corners of the longest identifiers on both sides, is copied in as 3,328 bytes and 109 elements at depth 6 (3,301 and 107 with a pick); its reply holds no cell and is the same for one cell as for three. The cost is conservative for a small profile: a range whose worst answer does not fit is refused although its actual answer would. A read's settlement the host rejects anyway keeps its recorded defect (it commits nothing, so nothing is abandoned) and the owner fails with it.

**The service's extent.** The columns, rows and levels of a region that may ever be loaded: a cell, a removal's or a replacement's cell, or a range of a column that names a level of a region beyond it is refused by the service's own admission, permanently. The adapter decides it in the same permanent checks, from the same extent and the same decomposition of a cell, before any bank; for a replacement it asks the service instead ([replacement](#replacement-and-acknowledgment)). (The default extent is a whole region and refuses nothing.) A surface's extent depends on the arena's content and is the service's alone. The service's own limits on a column's range are decided the same way: the most levels one range may name (`limitRangeLevels`) and the most regions one request may demand (`limitQueryRegions`, the model's `DemandTooLarge`). Every permanent refusal a call can know is enumerated, with its code site and its example, in the pull request for TRA-5 (the classification of every `Residency` invalid reason included); the ones that cannot occur from Lua (an empty or duplicate demand, an unsupported region, a counter at the end of its range) are stated there with the reason.

**A closed service.** A service that is closed, or whose parent session has ended, is a permanent refusal decided in the call's permanent checks (`Terrain.serviceAdmitting`, a read-only query), before any of the host's own banks: a closed service never reads as busy because a bank of the host's is full. It is a precheck only: the service decides its own admission again, atomically with it, and a service that closes between the check and the hand-off refuses the hand-off the same way and leaves nothing reserved.

<a id="the-host-published-arena"></a>
**The host-published arena.** `terrainInjectionWithArena ∷ TerrainFacade → RootKey → ArenaLease → IO (Either Refused TerrainInjection)` is
the `terrainInjection` of the same facade whose instances of one content root can also call `api.terrain.attach_host()`. It validates the
host's lease against the facade's service and borrows it: the lease must be, then, a live creator (owner) lease of a live arena, and one
of another service, an attachment, or one already released or closed is refused (`RefusedAuthority`; a closed service `RefusedClosed`). The arena may be over a recipe or over [the game's
generator](#an-arena-over-a-generator).
It acquires no lease, never releases the host's and keeps no arena alive; closing the arena's last creator lease closes it with Lua
attached, and the attachments' requests settle `arena_closed`. The key names the root exactly: an instance is in it when the UTF-8
encoding of its content root equals `rootKeyBytes`; a key matching no root of the session refuses nothing, and every instance there is
in an unpublished root. The facade and the injections made from it before keep their behavior and tables; names keep their scoped
meaning. An attachment issued this way belongs to the calling instance (issued through the instance's own client: the service never makes it an owner lease, so no attach client is needed) and is never an owner lease, so
releasing it, or the instance's end, ends only that interest, and `grow_storage` and `retry_storage` through it are ordinary errors as
for any attachment. The service validates the source lease when the request is admitted and again where the destination lease is issued
(`attachArenaFrom`, [terrain runtime](../terrain-runtime/README.md)): a grant that expired (released, its client ended, its arena closed)
settles `not_found`, however it is found, and a reused name cannot redirect it. A declined (busy) or cancelled request holds no
reservation and no lease. An unpublished root settles `not_found` at the hand-off, with no client made and nothing of the service's
touched.
That `not_found` is the stock adapter's: a provider composed through `TerrainServices` takes part in host attachment only by declaring the
`terrain_attach_host` endpoint (`terrainHostAttachEndpoint`), and one that does not has no host publication, so `attach_host()` is an ordinary
refusal at the call's check, before admission, with no call into the provider. A provider that opts in is asked through its ordinary attach
operations (`tsAttachCheck`, `tsAttachStart`) with the calling instance's identity, its content root and, in place of an arena name, the empty
name `terrainHostAttachName`, which no script can pass.

**Visibility of a pending open.** Every open request is its own incarnation of its name: what holds a name back from attach, from the service's commit of the open until the host has adopted or let go of its lease, is that incarnation's entry. An open lets go only of its own, so the late cleanup of an earlier open of the name (the release of an arena the script let go of, a cancelled open's revocation) never shows a later open's arena before it has settled.

**An open stays revocable until it is published.** The host's build moves the offered lease to *adopting*; only the settling transaction's last look makes it *adopted* (published). Until then a cancellation that wins (a script's cancel, an epoch, the instance's end) can still revoke the lease and free the name, whoever finds the host's settlement first, so another VM's open of the name never waits for the first owner's next boundary. **Retirement follows the service.** A request cancelled while the owner prepares its answer is retained by the service as a ghost, with its borrowed data and credits, until the owner's safe point; the adapter reports its work over only when the service holds no ghost (the census, public), so a cancelled and taken request keeps its place charged until then. The census does not say which request a ghost is: any ghost holds every retirement back, never early.

**A settlement the service makes while it holds a ghost does not end the work.** A request failed while the owner prepares its answer (an arena closed, the service closed) is a ghost until the owner's safe point; the adapter then settles it through `Settling.settlingSettleKeeping`, which does not prove the provider's work over, so the request's places return only when `retirement` says the service holds no ghost. A failure made before the request's logical position is held for its tick, and the held completion keeps the work owed through the tick's service, a cancel, an epoch change, the instance's end and the owner's close (`recHeldKeeps`, `completedHeld`). **A failed open holds its name until the host settles it.** The service holds no claim for an open it fails at admission (an invalid definition), and on logical time the host holds that failure for the request's assigned tick: another open of the name, from any VM, is answered `name_in_use` by the adapter until the host's settlement, as it is while a successful open stands (`tfFailedOpens`). The arbitration of an open's name is one critical section of the facade (`tfOpenLock`), in this order: the release of every claim the host has settled as cancelled without the service's being told (`releaseStale`), the consultation of that registry, the service's admission of the open (the failed hold is registered inside the admission's own transaction), and the registration of the open's claim; so no open is admitted between another's consultation and its registration, whatever the VM, and a name a cancelled open still holds is free to the next open. Everything under the lock is non-waiting (the service's `cancel` and `releaseLease` are plain transactions), so nothing waits there on the owner or another VM; a non-Lua client opening names directly on the service is outside the arbitration. The arbitration (`arbitrateOpen`, the claims, the failed-open registry and their sweeps) is an implementation module, `Hetoimasia.LuaEngine.Terrain.Internal.Arbitration`, in a private sub-library of the package (`terrain-names`) that only the adapter depends on; the adapter's public interface is unchanged. **Nothing is queued for a later call:** a request's result, and a lease the service made for an attach the host answered without publishing, are given back to the service in the transaction that gives the request's credit back (`retireSTM`, `releaseArenaLeaseSTM`), so an idle VM that took a completed read holds no capacity for another VM to wait on; the terrain lifecycle model (bounded random operations over two VMs, both roles) checks that the service's use equals what the live handles account for. **The Lua caps follow no configuration:** the adapter reads every limit it applies from the service's own configuration (`inspectConfig`; `newTerrainFacade` and `terrainLeaseCapacity` take the service, not a `Config`), and a service configured above a cap the Lua contract fixes (1,024 returned runs, an 8,192-level range, 8,192 authored runs, a 256 KiB definition) is refused at composition with `TerrainCompositionRefused`; a service configured below one enforces its own tighter value. The arena name's 128 characters, the 4,095 materials and the copied-value ceilings are constants of the facade, the validator and the profile, which no configuration reaches. The registry is swept whole at every entry, drain and forget: it holds one entry per failed open the host has not yet settled, never one per name used, and nothing after the instance is forgotten.

**Narrowing.** `narrow(arena, pos, expected, target_mask [, pick])` asks the service's native conditional edit to clear some of the high corners of the solid at `pos` that the script observed. `expected` is a record of exactly `material` and `corner_mask = 1..15`, or of [exact corner contents](#exact-corner-contents); `target_mask` is `0..15`, a strict subset of the observed corners. To build `expected` from a cell read, copy the `corner_mask` and the `material` or `corners` that the read carries into a new record (the read itself also holds `revision` and `air`, and is refused like any record with a field it lacks). A target of `0` clears every corner: the cell becomes air. The surviving corners keep their materials and fills; when they are all full of one material the cell is the ordinary solid. A well-formed pair settles `stale_view` when the cell now differs in material (a material the arena never declared included), mask or any corner's material or fill, when the same successful narrowing is repeated, and when the `pick` is stale; nothing is committed and the revision stays. Every malformed or invalid input is an ordinary error decided before any request and whatever the cell holds: a wrong arity, type or field, a `shape` field, a `corner_mask` outside `1..15` or missing, a `target_mask` outside `0..15`, equal to the observed corners or setting a corner they lack, a material that is not a terrain material identifier, malformed exact contents or exact contents observed in an arena that does not accept them, a cell outside the supported range, and a forged, foreign, released or wrong-kind handle. Any live lease of the calling instance (creator, `attach` or `attach_host`) may narrow, as for a removal, and the request is cancelled, stored, paused and settled like one: it declares a removal's expected codes, and a cancel that wins before publication leaves the cell and the revision as they were.

**Pick.** The optional third argument of `remove` and of `replace`, and the optional fifth of `narrow`, is an opaque `terrain_pick` capability. The facade checks the type; the adapter
checks that it is a live authority of the calling instance and forwards its incarnation and revision to the service as the
edit's content precondition (for a replacement, the observation its request states), so a stale one is the recoverable `stale_view` and nothing changes. There is no Lua constructor
and no view, camera or picking: TRA-10 issues the real token. The adapter's `issuePick` is a host fixture for the seam.

**State, owner, lifetime.**

| State | Owner and writer | Lifetime |
| --- | --- | --- |
| the terrain `Service`, its owner thread | the assembly | borrowed; closed after the session |
| the VM's lending and lease scope | the session, one per VM, shared with graphics | the owner's |
| an instance's terrain clients (owner, attach) | the adapter; written when the facade declares and forgets the instance | the instance's |
| the host's publication (a content root and the host's creator lease) | the host, once, at composition (`terrainInjectionWithArena`); read by every VM of the session | the composition's; the facade borrows the lease and never releases it |
| the typed ask of a request in flight | the adapter, by ticket | from the binding's start to the hand-off |
| an offered lease | the adapter until adopted or released | `Offered`, then `Adopted`, or `Revoking` and `Disposed` |
| the service's untaken result of a request | the service | until the host's record is taken or discarded and its work is over (`tsDrain` returns it) |
| a regional read's borrow and its copy | the service until the settling transaction takes it; the copy is made by the service's owner in the settlement preparation | the borrow ends in the settling transaction (take, then release). A request that ends earlier (a cancel, a lease release, the arena's closure) releases it at once, unless its build or delivery is running: then it stays charged until the owner drains the build or finishes the delivery, and the request's places return only then. The copy is the host's result and holds no snapshot |

The lease capacity one instance needs in the shared scope is `configMaxLeases + RequestsPerInstance + 1` (`terrainLeaseCapacity`):
every lease the service can hold at once, the places that reserve one before the service admits it, and one of headroom. With
graphics injected the scope is graphics' own with its capacity grown by that; with terrain alone it is made by the session.

**What proves it.** `lua-engine-tests` (`test.lua-engine`), `Test.LuaEngine.Terrain.*`: real Lua instances of real supervised owners
over the real terrain service, with the service owner's probe holding the commit where an example needs a race decided. A host, a
native client of the service, opens each arena over ground a Haskell function states and keeps its creator lease; a script takes its
own attachment by the arena's name or through the arena the host published, and no script of the suite opens an arena. Covered are
both attachment paths and both roles, with what the script reads compared with the host's own reads; every copy and decode rejection
of the calls a script makes on an attachment; two instances sharing an arena with separate leases and losing it when the host
closes it; a name found only under its own content root and session; corner masks, air gaps, an absent surface and implicit ground;
`narrow` and `replace` with their receipts, ceilings, failed writes and recovery; regional copies with their holds, charges and
limits; cancel against commit, a late removal holding its tick and cancel windows (before preparation, between preparation and
publication, before a logical position, an epoch change); the 1,024-run boundary, a full request bank, the client and lease banks and
a smaller validated profile's limits; windows between an attach's hand-off and its settlement (the closure after the host built the
lease, a failed adoption, a failed init or shutdown, a stopped instance, a service that closes between the precheck and the hand-off);
the revision ceiling with a removal of air at it; every expected failure a script can reach, read and unread; retained removals across
real eviction and reload; storage growth and retry refused to an attachment, and the storage failures, the pause and the host's
recovery as a script's status reports them; and the composition of the shared scope. The open's own calls, definitions and names
have no example in this suite. The settlement seam and the declining hand-off are `lua-runtime-tests`'
`Test.LuaRuntime.Admission.Seam`.

### Content roots

Two calls name content, and their default roots are different on purpose.

* `import(path [, root_id])` belongs to a **module**. Its default root is the root of the module whose code makes the call,
  captured when that module was evaluated: a shared helper keeps it whichever instance's hook runs it. A path is from the root,
  never from the source directory or the caller. `import` is installed by the Lua host's loader before any authored code and
  resolved by `lexicalResolver` (made for the coordinator with `inventoryResolver`); the loader's rules apply
  ([import outside module evaluation](../scripting-lua/README.md#import-outside-module-evaluation)). Called in a hook, a ready
  identity returns its cached table; an identity that was never asked for or has not finished raises the string
  `import: module_not_ready: ROOT:PATH` (so `pcall` code tells it from an argument error, which is `import: REASON`), starts no
  work, allocates no identity, joins no job and never waits; a known failed identity raises an ordinary error and latches the
  required failure of the running instance, caught or not. An invalid `import` while a module is evaluated is an ordinary
  error: uncaught, it fails that required load as any error in a module does; caught, it fails nothing.
* `content.module(path [, options])` and `content.data(path [, options])` belong to an **instance**. Their default root is
  the facade's `content_id`.

An explicit root overrides either default. A root is an identifier of 1 to 64 ASCII characters of `[a-z][a-z0-9_-]*`; an
identifier the session does not enable (in M1 only the game's root is enabled) and an enabled one it holds no content for are
both argument errors, decided without looking at a file. A path follows the content layer's identity policy and nothing else:
valid UTF-8, each segment in NFC, exact case, literal `/` separators, no empty, leading or trailing separator, no `.` or `..`
segment, no backslash, colon or control character, no absolute, URL or expansion form, at most 32 segments, 1,024 bytes and
255 bytes a segment on the supplied and the normalized forms. There is no extension fallback, no search of another place and
no native case lookup.

### Requests and their records

`content.module` takes `tick_offset` (a Lua integer from 1 to 2^63 - 1, default 1) from a gameplay instance and refuses the
field from a presentation instance, even as 1; `content.data` also takes `optional` (a boolean, default `false`). A gameplay
request is placed at the tick the instance is at (0 in `init`) plus the offset, checked against the numeric ceiling before
admission. The records are the request adapter's, unchanged: `take` answers `{status = "pending"}`, `{status = "success", value =
VALUE}`, `{status = "failure", error = {code, message, root, path}}` or `{status = "cancelled"}`, with only the fields of the
variant, a fresh table each time. A module's `VALUE` is the very table the VM caches (functions, cycles and all), so the
envelope is a copy and the value is shared state; a data request's is the file's bytes as a Lua string. Failure codes are the
services': `not_found`, `content_changed`, `io_error`, `too_large`, `module_error`, `module_cycle`, `module_limit`.
Because a binding declares one result shape, the operations exist for each kind of request handle (`module_request`,
`data_request`) and the facade's closures pick the right one by the handle they were returned for; any other value is refused by
the host's handle check like any wrong-kind handle.

### Clocks and waits

* **Gameplay** reads the logical tick: `tick()` is a Lua integer, 0 in a root's `init`, read live from the owner's scheduler
  through the injected endpoint, so only a begun tick advances it and no load or native delay can; `tick_seconds()` is the
  fixed tick duration as numeric seconds. A tick no Lua integer holds is never wrapped or clamped: it is an engine failure,
  reported through the injected failure boundary and raised from the call.
* **Presentation** reads `seconds()`, the elapsed time since an origin set when the VM begins its first instance's
  initialization (so that instance's first segment reads `0.0`; a second instance shares the origin). It is **sampled**: the
  facade is told at every hook entry and every resumed segment (`instanceOnSegment`, wired by `facadeInstanceConfig`), and
  every read inside the segment answers that sample however the clock moves meanwhile. A finite `init` or `shutdown` is sampled
  too. A sample is a finite approximation, never an authority for a deadline, and sampling does not redefine the cadence's
  origin or `dt`.
* `wait_ticks(n)` takes a Lua integer from 1 whose target tick is itself a Lua integer; `wait_seconds(seconds)` takes an
  integer or a float that is finite and positive; a string, `NaN`, an infinity, zero and a negative number are errors. The
  exact value the number represents times 1,000,000,000, rounded **upward** (a tiny positive value is one nanosecond, never
  zero; `0.1` is `100000001` ns), must be a positive 64-bit count, and the injected clock now plus that count must be
  representable: otherwise the call is an ordinary error before anything is suspended. The count reaches the scheduler as the
  two 32-bit halves of the number (a wait through 2^64 - 1 ns is accepted though a Lua integer stops at 2^63 - 1). The deadline
  is placed when the wait is requested, not from the segment's sample; an early wake resumes nothing and resumption may be late;
  the update's `dt` is fixed when it begins and is unchanged by its own waits, and a resumed update starts no second one.
  The check reads the clock once and the scheduler places the wait against a later reading: if the clock moved on so that the
  deadline is no longer representable, the scheduler refuses the wait, and that is **the engine's fact and not the script's**:
  the application's `scheduledRefusedWait` (set to `facadeRefusedWait facade`), called the moment the scheduler applies the refused
  segment's report and before anything else runs (before the coroutine's own `__close` handlers, before the boundary, before an
  accounting wait can be answered, before another segment), reports it through the injected failure boundary and
  raises it, ending the owner as a tick no Lua integer holds does, where the generic scheduler would have isolated an instance for a
  refusal no script caused. If the report of an engine failure itself raises, the engine failure stays primary and what the
  report raised is retained beside it (the primary and its cleanup evidence are composed, neither is dropped).
* `yield()` gives control back; all three waits are refused outside an update before anything is suspended.

### Output

`print` converts its arguments with `tostring`, joins them with a tab and writes the line to the stdout sink with no prefix.
`warn` does the same to the stderr sink, each line marked by an engine-made prefix that names the role, the content and the
instance whose hook is running (`lua warning role=ROLE content=CONTENT instance=ID: `), or, while a module is evaluated, the
role and the module (`lua warning role=ROLE module=ROOT:PATH: `): a shared helper called in a hook is attributed to the
executing instance, and a module evaluation invents no instance. The context comes from the engine and never from a field a
script can write. `@on` and `@off` are plain text. One complete call writes at most the profile's `PrintWarnBytes` (4,096)
bytes of UTF-8, prefixes, escapes, line ends and the visible truncation marker included: the Lua side cuts the text before it
crosses, and the Haskell side decodes it (invalid UTF-8 replaced), splits it at its line breaks, escapes the control
characters but a tab, prefixes each line and bounds the whole again (`Hetoimasia.Scripting.Lua.Output`, the runner's own
mechanism, whose output is unchanged). A `tostring` that raises is an ordinary error with nothing written.

**Every line of a warning begins with the whole of its prefix, whatever is cut.** When a `warn` is longer than its bound, the
lines that fit are kept with room beside them for a prefixed marker; the first line that does not fit is cut at a character,
after its prefix, and ends in the marker (`...`); nothing follows it. So the marker is never a line of its own and never follows
a half prefix: a call of 4,027 characters and a second line writes one prefixed line ending in `...`, and no `next`. (`print`
has no prefix and is cut as the runner's own output is, where the marker may stand alone on a line.) A bound too small to hold
one prefix, the marker and a line end, which no validated profile gives, is the first bytes of the prefix and the marker: the
bound wins over the format.

The sinks are the session's `Output` (`withOutput`, one for every VM): a whole call is written under one lock and flushed before
the lock is released, so calls never interleave, a call is in order with the same owner's others and cross-VM order is the order
of execution; there is no queue, drop, retry or rate limit, and a slow sink blocks its writers. A sink that raises is a failure of
the host: the call raises it, so it ends the owner whatever Lua did with the stand-in error, and no later call is written or
retried through a sink that has failed; nothing is reported through it. The failure is checked and recorded **under the lock**: a
writer that was waiting for the lock behind the one whose sink failed finds the failure when it holds the lock and touches
neither sink, so a failed output has exactly one failed write and none after it. The failure is kept whole, with the context
it was raised with, inside the `OutputFailure` that reports it. Returning does not promise the bytes are durable. A call that
the owner's cancellation interrupts inside a sink may have written only some of its lines (the write is not masked, so that a
stuck sink cannot make its writer uninterruptible); the interruption is not a sink failure and is not remembered as one.
Authored output bypasses log filtering and cannot suppress an engine failure's diagnostics.

`withOutput` is a `withResourceLabelled` scope ([resource contract](../../docs/resources.md)): the body's failure is primary and
keeps every cleanup failure the owners and the coordinator inside it retained, the close and drain is its release (uninterruptible,
as every release is), and what the release raises would be retained beside the body's failure and not instead of it. Nothing in
the facade catches an exception and throws it again plainly; a failure is rethrown with the context it was caught with.

### What an assembly does

```haskell
withOutput out err $ \output →                -- the sinks' scope: outermost
  withModuleCoordinator spec{specResolve = inventoryResolver inventory [gameRoot], specPhase = Just phase} $ \coordinator → do
    facade ← newFacade FacadeSpec{..}         -- role, request policy, coordinator, data service, output, endpoints, phase, roots
    config ← installFacade facade [] [] (vmProfileConfig LibraryProfileM1)
    -- grant (facadeRequestEndpoints facade); scheduledInstances = Just (facadeInstanceConfig facade ...);
    -- scheduledRefusedWait = facadeRefusedWait facade
    declared ← declareInstance facade gameRoot -- then admit (behaviorRequest ... (declaredFacade declared) ...)
```

**The bounds the facade formats with are refused by the profile's own validation** (`LimitBelowMinimum`; the facade's `newFacade` keeps `LimitBelowFormatting NAME GIVEN LEAST` as a guard that no validated profile reaches), each against what the facade's own format needs:

| Limit | Least | Why | Boundary examples (`Facade.Limits`) |
| --- | --- | --- | --- |
| `InstanceIdBytes` | 6 (`minimumInstanceIdBytes`: `inst-1`) | the first identity the session issues; a later identity that does not fit is refused when it is declared (`IdTooLong`), never written | 5 refused; 6 makes a facade whose first instance is `inst-1`, and the tenth identity is refused |
| `PrintWarnBytes` | `minimumPrintWarnBytes idBytes`: the longest warning prefix, `...` and a line end (242 + 4 for `InstanceIdBytes` 128; 167 + 4 for 6) | every line of a cut warning keeps the whole prefix and the marker ends the last of them; the longest prefix is an instance's (`lua warning role=presentation content=` + 64 + ` instance=` + `InstanceIdBytes`) or a module's with its label (the host keeps at most 128 bytes of it) | one below refused; the least keeps the format end to end, from a hook and from a module at the longest label |
| `CopiedValueBytes` | `minimumCopiedValueBytes idBytes printBytes failureTexts`: the largest of everything the facade makes cross, each with the host's header: one `print`/`warn` text (`PrintWarnBytes + 5`), an identity (`InstanceIdBytes + 5`), the builder's context record (`minimumContextBytes`: 142 for an identity bound of 6, 264 for 128) and the largest status record (`minimumStatusBytes failureTexts`: 491 bytes and two failures' texts, where `failureTexts` is `failureTextBytes` of the message, traceback, identity, path and record bounds, at most the record bound) | a text or record crosses as its payload and a header; the longest `out`/`err` call is the output bound and five bytes | one below refused; the least cuts and writes the longest `print` and `warn`, builds an instance's `api`, and turns a path or `import` too large to cross into an ordinary, catchable error |
| `CopiedValueElements`, `CopiedValueDepth` | `minimumStatusElements` (30) and `minimumStatusDepth` (3), the status record's (the elements are at least a scene of one sprite's 12 as well) | the largest status record: a record, `stopping`, and for each role its table, four fields and a failure of eight | one below each refused (`Facade.Limits`); at all three least values the host copies the largest status record the profile's bounds admit, whole |
| `InstancesPerVm`, `LuaIntegerMaximum`, `MessageBytes` | 1 | positive suffices: a one-instance VM, a tick ceiling of 1 and the message bound the facade does not format with | the profile's own positivity check |

`installFacade` registers the hidden namespace and the two request handle types, adds the initial chunk that rebinds `print`
and `warn` and defines the builder, adds the builder's export module and sets the export and copied-value ceilings from the
profile. The facade's own module takes one place beyond the profile's 256 authored identities in the loader (the coordinator,
not the loader, enforces the 256). The scopes nest as the owners need them: the **owner stops first**, so a `shutdown` that
prints still finds its sink, then the coordinator and pool, then the output. `forgetInstance` removes an instance's record and
sample once its settlement is observed.

### State, owners and lifetimes

| State | Owner and thread | Written by | Read by | Bound | Released when |
| --- | --- | --- | --- | --- | --- |
| `Registry` (declared and bound instances) | the facade; STM | `declareInstance` and `forgetInstance` (the application), the builder's one `bind` call (the owner's thread) | every binding a hook calls | `InstancesPerVm` (2) records | `forgetInstance`, or the facade's scope |
| presentation origin and per-instance samples | the facade; STM | `instanceOnSegment` on the owner's thread | `seconds()` | one origin; one sample per declared instance | `forgetInstance`; the origin with the facade |
| `Output` (sinks' lock, in-flight count, first failure) | `withOutput`'s scope | every authored call, on its owner's thread | the scope's drain | the sinks' own | the scope closes the output to new calls and waits for calls in a sink to return |
| the hidden namespace, the builder and the facade closures | the VM; Lua | the initial chunk, once; the builder, once per instance | the hooks | one builder per VM | the builder takes itself out of the globals when taken; closures and their weak request-kind table are collected with the facade table |
| the module being evaluated (`ModulePhase`) | the Lua host's loader | the loader, around every segment of a module's code | `warn`'s prefix, the facade's module-phase refusals | one | put back as it was however the segment ends |

### What proves it

`Test.LuaEngine.Facade.*` (group `test.lua-engine`) run real instances on real supervised scheduled owners over a real content
root, inventory and read pool, the real data service and module coordinator, an injected clock and fake timer and recording sinks
(no example sleeps): the accepted P-72 example with a forced `busy`, an explicit retry from a later update and one load delivered
at its fixed offset (`Authoring`); every schema of every call table-driven, in every role and phase, with nil against false,
`1` against `1.0`, numeric strings, metatables, consumed and wrong-kind handles and a stopping session (`Validation`); two
instances sharing a VM, a facade or handle passed between them, overwritten metadata and hooks, and a facade kept by a module
(`Ownership`); the lexical resolver over supplied contexts, a shared helper, `module_not_ready` with no work, a latched failed
import, NFC and case, no extension fallback and refusals before any provider (`Imports`); every record and its omissions, a wait
that consumes nothing, cancellation, the shared table in a fresh envelope, bytes kept as they are, busy and stopping
(`Requests`); the clocks, held loads and the shared origin (`Clocks`); wait endpoints, conversions, deadlines, early and late
wakes and exhaustion (`Waits`); print, warn, context, escaping and the exact bound (`Output`); serialization, flushing, slow and
failing sinks, shutdown output and a facade made in part (`Sinks`); and a separately compiled client (`Client`). The Lua host's
own examples prove what it added for this: the caller's instance, the segment notification, the named module phase, the
two-word elapsed wait and the shared bounded output.

## The terrain adapter

`library terrain` of this package (`Hetoimasia.LuaEngine.Terrain`, `packages/lua-engine/terrain/`) is the concrete composition of the
facade's abstract terrain operations over the terrain service: `terrainInjection` builds the `TerrainInjection` a session is composed
with from a `TerrainFacade` (the profile, the assembly's `Service` and the `Config` it was made with, the pick authorities, the test
hooks). It depends on the facade, the request adapter, the host's public runtime modules and the two terrain packages, imports no
game, window, GPU or console package, and neither terrain package imports Lua. See [the terrain calls](#the-terrain-calls-tra-5-tra-23)
for what a script sees and what the adapter does for each request. Its examples run the production backed service; the storage faults
and causal gates are injected through the terrain service's test-only library (`hetoimasia-terrain-runtime:testing`), which only the
test suite depends on.

## The session coordinator (LFE-13)

`Hetoimasia.LuaEngine.Session` (the `session` sublibrary) composes one or two roles' VMs into one **session**: how the
roles start, advance, fail and stop together. It is the CPU Lua-engine layer's coordinator: it builds each selected role's
VM from the pieces above (a [module coordinator](#the-module-coordinator-lfe-11), the [data service](#the-raw-data-provider-lfe-10),
the [facade](#the-authoring-facade-lfe-12) and a supervised scheduled owner that hosts instances), evaluates the selected entries,
admits the roots, runs the roots' `init`s and the clocks over the Lua host's own scheduler, applies the failure policy and tears
down through one protected protocol that ends in actual retirement. It adds no scheduling, no world, no progress channel and no event API; it installs no signal handler,
exits no process and writes nothing to a standard stream. The Lua status, quit and unavailable-state bindings are [LFE-26's](#the-session-controls-lfe-26), which
consume the endpoints below (`sessionEndpoints` hands a facade exactly three of them); the launcher that opens the content root, makes the checkpoint and maps an outcome to an exit status is LFE-22's.
[D-82](https://github.com/coghex/hetoimasia/blob/19bc8adea4325c1271f09a37d1efb65bbc5f9621/docs/archive/designs/lua_first_engine_design.md) (the teardown protocol), D-83 (the first two host seams), D-84 (the third), D-85 (the fourth), D-86 (the fifth) and D-87 (diagnostics go through a session-owned writer that the session abandons, without waiting for it, once every role has retired) are normative for this section.

```haskell
runSession           ∷ SessionSpec → (Session → IO ()) → IO SessionOutcome   -- on the thread that owns the supervision control
sessionStatus        ∷ Session → STM SessionStatus                            -- nonblocking, coherent, bounded
sessionOutcomeNow    ∷ Session → STM SessionOutcome                           -- failure over interruption over success, as it stands
sessionHistory       ∷ Session → STM History                                  -- what each settlement proved, and the stop receipts
requestStop          ∷ Session → StopKind → IO ()                             -- StopQuit | StopInterrupt: no slot, idempotent
latchTerminalFailure ∷ Session → RoleFailure → IO Bool                        -- the unavailable-state guard's latch; True the first time
```

`runSession` makes the session's **lifecycle record** first and hands the `Session` to the callback before any VM exists, so a stop, a status read
or a terminal-failure latch can be wired to whoever needs them without waiting on a VM; the callback must not block. It then runs
the session on the calling thread, which must be the thread that owns the supervision control, because its waits are supervised
ones, and returns only once **every role has actually retired** (or, when a release failed, stays `stopping` and says so). The handle's endpoints are safe from any thread, so a native
event loop never waits for an `init` or a tick: the control and progress seam is the handle, not the driver. The record is fresh for each session, is never reset,
outlives every role's scope and stays readable through an already published handle after the call returns or throws. An entry that is
uninterruptibly masked is refused before anything is acquired: the protocol's waits must stay interruptible, and no mask can be undone from inside one.

### What a composition injects

`SessionSpec` holds, and the coordinator passes on narrowed, the services it is given; it reaches no global, no environment record and no registry.

| Field | What it is |
| --- | --- |
| `sxProfile`, `sxCheckpoint` | the validated profile every bound is read from, and the boot checkpoint: the manifest and the entry each selected role loads, validated against the content scan before any Lua |
| `sxInventory`, `sxPool` | the anchored content and the session's pool of verified reads, which outlives every owner and is **borrowed**: `runSession` awaits its own outstanding interests and the read pool's sink deliveries (not the diagnostics writer's, which it never waits for) and never closes the pool, the root or the output |
| `sxLogger`, `sxOutput` | the coordinator's diagnostics (lifecycle at info, a failure once at error, component `luaengine.session`), and the authored output, the caller's scope. The logger is **borrowed**, and the session's own **writer thread** is the only caller of it, until that writer ends, which can be after the call returned (`sessionDiagnosticsEnded`; whoever owns the logger, the assembly after the producers have stopped, joins it before releasing the logger). No step of the driver, no stop pass and no step of the teardown calls it: so a logger that holds a write holds that thread and nothing else, and a writer still in the sink when the roles have retired is abandoned and its undelivered diagnostics recorded in the outcome (the module coordinator's own warning for a failure nobody waits for goes through the same logger on the owner's thread, as an owner's authored `print` goes to the output) |
| `sxClock`, `sxTimer` | the monotonic clock the owners, the facades and the pacing share, and what sleeps (the threaded runtime's timer manager in production, a hand-fired one in a test). The backend's arm and cancel run under the repository's uninterruptible discipline, so they must be finite and non-waiting, like a release; what either raises, of whatever type, is raised by the timer as a failure of that cleanup (or of the host, for an arm) and never mistaken for a cancellation of the caller |
| `sxRuntime`, `sxControl` | the Lua runtime the owners start on, and the supervision control of the driving thread |
| `sxHarness` | `noHarness` for a real composition; see [the harness](#the-harness) |
| `sxGraphics` | the graphics a composition injects (LFE-21): `Nothing` for every CPU-only caller, whose facades are exactly as before, or a `GraphicsInjection`, the abstract function the session calls once for each role's VM, over that VM's own request policy (already gated on the session's admission) and a transaction that says whether the role still takes new work (the authority a publication commits with), to make its `GraphicsServices` (its lending and lease scope, its handle types, its request endpoints and the four operations). The pipeline, the window provider and everything under them are the assembly's, made before the session and closed after it; the session never closes them. The concrete injection is [the graphics adapter's](../lua-engine-graphics/README.md#the-graphics-facade-lfe-21) |
| `sxTerrain` | the terrain a composition injects (TRA-5): `Nothing` for every caller without it, whose facades are exactly as before, or a `TerrainInjection` (the lease capacity its services need per instance, and the function the session calls once for each role's VM to make its `TerrainServices`). A VM has exactly one lending and one lease scope (`composeVmServices`): graphics makes it when it is injected, with room for terrain's leases beside its own; with terrain alone the session makes it; with neither a VM has none. The service is the assembly's and is never closed by the session. The concrete injection is [the terrain adapter's](#the-terrain-adapter) |

The pool, the anchored root and the output belong to the assembly outside `runSession`, which closes and drains the actual pool before it releases the inventory and the root, and closes the output last, after the producers have stopped. A pool shutdown failure after `runSession` returns is the assembly's evidence and makes the eventual exit fail. A session-local `retired` does not claim that these shared services were destroyed.

The content identifier an instance requests under, and the one root the facades enable, is the inventory's root. The roles are the
checkpoint's: gameplay (with the manifest's exact tick), presentation, or both, whatever order the manifest listed them in.

### What a session does, in order

1. **Preflight, before any Lua.** A harness asking for a second instance of a role the session lacks, and a first logical deadline the clock cannot count (the reading plus one tick), are refused here as an engine failure.
2. **Build each role's VM**, gameplay first. Each component (the module coordinator, the data bank, the facade, the scheduled owner) is acquired and **registered with the lifecycle record in the same masked step**, with its finite stop or drain proof and its finite release, before any probe, callback or further acquisition. The scopes still nest, outermost first, so that what a component borrows outlives it; they hold nothing the protocol below depends on.
3. **Evaluate each selected entry and its imports** in its own VM (a common entry separately in each), running no root. A module that does not evaluate is a boot failure attributed to the module, with no instance and with the traceback the module system recorded. Every entry is asked before any is waited for, and each outcome is applied the moment it arrives, whichever entry that is: a failure is latched and the stops owed while the other entry is still being read.
4. **Admit the roots.** Each admission is *intended* in the session's state (a commit with no probe inside it, resolved exactly once, by being tracked or abandoned, whatever follows it, the probe beside it included), *issued* to the owner and *tracked*; the owner constructs and validates the behavior (the export, hook, captured schema and cadence) and, at the point its `init` would begin, the host asks the session whether to **hold** the instance there (`instanceHoldInit`): the session records the instance as validated and answers yes, and the owner goes on to the instances behind it, so no owner is parked and no authored line has run.
5. **Open the dispatch gate** when *every* admitted instance of every role (a harness's second instance included) has been validated and admission is complete. The driver then releases every held instance together (`releaseHeldInstance`), so both `init`s are dispatched to their own owners without either waiting for the other, and nothing an `init` does can change what another instance captured. A failure or stop before the gate opens aborts it: nothing is released, and a held instance settles as stopped with its owner, its `init` never having run.
6. **Observe the `init`s succeed.** The presentation role is `running` as soon as its own `init` has succeeded (its cadence starts there). The gameplay role is `ready` and waits. The **start gate** opens in the transaction that records the last selected `init`'s success, if no role has failed and no stop was asked; a one-role session needs only its own.
7. **Tick.** The pacing origin is the clock reading when the start gate opened. Tick *n* is due *n* tick durations after it. Each tick is granted by itself, at its own due time or as soon after as the owner is free: none is skipped, merged or shortened, and a slow hook or a late assigned result delays the next grant without advancing time. After each tick the coordinator watches for the owner's *accounting* (the endings the tick began, their shutdowns, escalations and retirements) before granting the next, as one more alternative of the driver's single lifecycle wait (D-86): the driver takes the snapshot when the tick finishes (`watchScheduledAccounting`), and `scheduledAccountingStep` is read in the same transaction as every stop owed, role step and instance event, after all of them, so a retirement a provider owes that extends the accounting delays only the next grant and never another role's accounting or retirement. No wait of the driver's loop is a call that such a retirement can extend. The check that the logical role takes ticks (its admission is open, the session is not stopping, the start gate is open) and the scheduler's acceptance of the grant (`grantScheduledStepSTM`, D-85) are one transaction, so no tick is granted once the closure has committed, whether or not the logical stop has been handed to the owner; the transaction runs no IO, probe, clock, logger or sink, holds no lock and never retries, and a closed role grants nothing and returns at once. A grant accepted before a closure that the owner then discards when it stops is accounted as the owner ending, never as a completed tick.
8. **End.** A stop, a failure of a policy that ends the session, an owner that ended, or an exception on the driving thread each close admission and owe the owners their stops; the [teardown protocol](#the-teardown-protocol-d-82) then runs, for every way out, and each role retires when retirement is proven.

### The gates

| Gate | Waits for | Opens | Aborted or shut by |
| --- | --- | --- | --- |
| Dispatch | every admitted instance of every selected role constructed and validated, and admission complete | once, in the transaction that records the last of them | any stop, any failure; an aborted gate never opens, and a late validation cannot reopen it |
| Start | every selected role's own `init` (every admitted instance of it) to have succeeded, the dispatch gate open | once, in the transaction of the last success, when nothing has failed or stopped | any stop, any failure that arrives first (a boot failure); a late success is remembered and cannot reopen it |

### Phases, admission and the status record

`sessionStatus` publishes the facts LFE-26 copies into a UI segment: whole-session `stopping`, each role's presence (an absent role is `Nothing`), `initialized` (its own `init` succeeded, every instance of it; historical, it never becomes false), `phase` and an independent latched `failure`.

| Phase | Meaning | Reached |
| --- | --- | --- |
| `starting` | the role's own `init` has not succeeded | at the start |
| `ready` | gameplay: its `init` succeeded, the start gate is closed | gameplay, on its own success |
| `running` | presentation: at its own success; gameplay: when the start gate opens | never for a failed or stopping role |
| `stopping` | admission closed, by a stop or by the role's own failure | in the transition that closes admission |
| `retired` | retirement is **proven** (below): no admission intent outstanding, the owner's raw completion and every settlement accounted, the coordinator drained of every read it started, and every release the role registered attempted without one failing | by the protocol, in one commit, never by a stop request, a worker's exit, a cancellation acknowledgement or an exited scope |

A role whose release failed stays `stopping`: retirement is unproven, the failure is accounted, and `outRetired` says false. A role's admission (`endpointAdmission` of its facade) is `open`, `stopping` or `closed`; a content request in a stopping or closed role is an ordinary Lua error before any action, never `busy`. A failure latches once per role and the first stays; a failed role's phase is `stopping` and then `retired`, never `ready` or `running`.

### The failure policy (D-42)

| What failed | Effect |
| --- | --- |
| an `init` of either role, an entry module, or the presentation role before the start gate opened | **boot failure**: both roles' admission closes and both owners are owed their stops in the same transition, without waiting for the other `init` to report; both gates close |
| a logical script, module or required-request failure after the start | the logical role's admission and tick grants close and every instance of its owner is stopped; the logical role retires through the protocol **while the presentation role goes on** with its own services until the whole session exits; the session is not `stopping` |
| a presentation failure, or the failure of a session's only role | the whole session stops |
| an engine, host, provider, output-sink or cleanup failure of any owner (and an arithmetic limit: a tick past 2^63 − 1, a deadline past the clock) | the whole session stops, and the stop set widens to every owner not yet asked before the next wait; the failure is that role's if its owner is known |
| an owner that ended and nothing asked it to (an external stop) | the whole session stops; it is neither a failure nor a quit. An unexpected cancellation of an owner is a failure of the host |
| `latchTerminalFailure` | the whole session stops; it is the guard's, not an ordinary role failure |
| `requestStop` | the whole session stops; nothing is a failure |

An eventual stop cannot erase an earlier failure: the outcome ranks **failure over interruption over a normal quit over success**, whatever order they arrive in, and the quit and interruption flags are kept beside it. A required request's failure latches at its eligible position whether or not Lua ever polled the request (the host's rule), and it is the instance's primary failure over an uncaught script error that a running invocation raised on it, in whichever order the two arrived (the script's error is a secondary of the settled record, accounted once beside it); the coordinator is told as the failing instance's ending begins and acts then, whatever a provider is slow to retire.

### The failure record and the engine report

A role's failure (`RoleFailure`) is the approved schema: `code` (`lua_error`, `module_error`, `required_request`, `host_failure`, `cleanup_failure`, `state_unavailable`), `message`, `role`, `stage` (`module`, `init`, `update`, `shutdown`, `request`, `cleanup`, `engine`), and, when known, `content_id`, `instance_id`, `path` and `traceback`; an unknown one is absent and no instance is invented for module-only work. Every text is cut at a UTF-8 code point to its own bound and a cut ends in a visible `...`: message 2 KiB, traceback 8 KiB, instance identity 128 bytes, path `PathBytes`, and content identifier 64 bytes (the longest the manifest admits; it is the manifest's number and not a profile one). The whole record, which counts the UTF-8 bytes of **every** text it holds, the schema's words (`code`, `stage`, `role`) included, is held to 16 KiB by shortening the traceback first, then the message, then the path, then the instance identity, then the content identifier; only a record bound smaller than the schema's own words cannot be met. The state bounds the failure that **any** event carries when it takes the event in (`boundEvent`, idempotent), so no caller owes the bound: the public terminal-failure endpoint, a latched role failure and an instance's early notice publish, store and say only a bounded record, whatever built it.

The **engine report** accounts for every failure the session was told of: the first failure of any kind is its primary, at most `SecondarySummaries` (16) later ones are kept as summaries of at most `SecondarySummaryBytes` (2 KiB), and the rest are counted in `erOmitted`; the report stays within `EngineReportBytes` (64 KiB) whatever the primary's text. `outFailures` lists each failed role's first failure in the order they latched. These bound what is rendered and published; the foundation's structured exception context and the raw evidence the session keeps for the exception it raises are not copied into the status or the effect queues.

### The clocks

* **Logical.** The pacing arithmetic is checked and pure ("Hetoimasia.LuaEngine.Session.Pacing"): a due time the clock cannot count and a tick past the largest a Lua integer holds (2^63 − 1; the first tick is 1) end the session as an engine failure, never a wrapped value. A first deadline that is already impossible is refused before any Lua. The tick a script reads is the owner's tick plus a base that is zero outside the harness. The origin is committed in the transaction that opens the start gate, from a reading taken just before it, before any diagnostic; teardown reads no clock.
* **Elapsed.** The presentation role's cadence, `dt` and coalescing are the host's; its public `seconds()` origin is the root `init`'s start (the point the dispatch gate opened), its cadence starts from its own `init`'s success, and the two are never conflated.

### The teardown protocol (D-82)

There is one protocol, for every way out; it does not depend on which scope an exception was caught in, and the record it works from outlives them all.

**Own the unwind before exposing anything.** The outer masked continuation is installed before the handle is given to the callback and before any diagnostic, clock or construction. A component is registered with the record in the masked step that acquires it (the registration and the fact `Acquired` are one transaction), so a stop or a failure that follows finds it; an owner that is registered late is handed any stop that was owed, at once. A construction or an admission is *intended*, *accepted and tracked* or *abandoned*; closure forbids a new intent, an earlier one resolves, and an accepted ticket is not forgotten before its settlement is accounted. If an owner's own start fails or is cancelled while it is made ready, the starter's protected obligation is to stop that one worker and wait for it to end before it raises. The session's D-84 callback (`scheduledOnStartAbandoned`) runs on the starter's thread after the starter's own stop request and before its wait: it commits the closure and runs the finite stop pass for every already registered owner and coordinator, then tells the point `StartAbandoned`, and nothing it does can raise into the host (its own failure is accounted as a failure of the host; a cancellation that lands in it is retained for the end). So a worker held in its initialization delays nothing the barrier owes, and a stop requested at the same time finds the pass done.

**Select the stop set, then complete the barrier.**

| Trigger | Stop set and continuation |
| --- | --- |
| a normal quit, an interrupt, an external owner stop, or the body finishing | the whole session closes; every constructed owner is stopped, even a completed one; the protocol below runs and returns the ranked outcome |
| an ordinary logical failure after the start gate, with a healthy presentation role | the failure latches; the logical role's admission and grants close and all its owner's instances stop; the logical role retires through the protocol while the presentation role is still serviced; nothing the presentation role needs is closed |
| a boot, validation or init failure; a presentation or one-role failure; an engine, host, provider, output-sink or cleanup fault (a failure of the diagnostics sink is evidence, not one of these) | the whole session closes at once; a fault during the logical role's retirement widens the stop set to every role before the next wait |
| the driver, the callback, a probe or the clock throws, including before or during construction | the exception is captured with its context, the session closes, the protocol runs for everything actually acquired, and the exception is raised at the end |
| the driving thread is cancelled at any step | the first cancellation and its context are retained, the session closes and the protocol resumes from the recorded obligations; the cancellation is not itself a failure of the engine |

**The barrier order.** (1) The affected admission, tick grants and unopened gates close, and each stop is *owed*, in one commit. (2) Every constructed owner in the stop set is asked to stop, in stable role order (logical, then presentation), including those of outer or nested scopes: the owner's request to stop, the close of its module coordinator's admission and the withdrawal of the reads no worker took, all finite and non-waiting. (3) Each handoff is committed. Only then does anything wait for any owner, provider or coordinator. Between the first and last stop there is no logging, clock, probe, Lua, waiting lock, `throwTo`, callback or drain, and the pass has no hook inside it; a test observes it through the stop receipts (`historyStopped`) at the first wait. The pass is repeated for an owner constructed late, after a wait ended and after a new fatal entry widens the set, and repeating it is harmless. A stop primitive that raises is recorded once and the pass still attempts every other stop; that stop stays owed, is not retried and is never declared handed. Every scope a body leaves runs the whole protocol for every registered owner, first, so the order of the scopes does not decide it.

**Drain, account, release, publish.** Each role proceeds as its own steps become possible, so a slow role never holds back accounting a peer already terminal, and the driver of a surviving role is never blocked on a retiring one:

1. *Observe and account.* The owner's **raw completion** (never a supervised wait, which redelivers a latched fault) and the settlement of every tracked instance are read, and one recovery commit records the claim that the completion is accounted, how the owner ended, every cleanup failure it retained (by the identity it already had), a settlement that is missing as a fault of the host's contract, and the historical facts the settlements prove. No clock, sink or probe is needed to derive or commit it.
2. *Prove the drain.* The coordinator's own drained predicate (no outstanding slot or charged byte, including VM-lifetime module work with no waiter left) is awaited; the owner's completion alone is not this proof.
3. *Release.* The role's registered finite releases (the last acquired first) run once each, uninterruptibly, and never wait; each that raises is retained and accounted and the others still run. The pacing timer's disposal and the outermost scope's release are session-level releases run once after every role has finished.
4. *Publish.* `retired` is committed, with these facts, only if retirement is proven (`retirable`); a release that failed leaves it unproven and the role `stopping`.

Waits run through the enclosing `restore` with a handler installed: an interruption is retained with its context, the barrier pass is made again and the one outstanding wait is resumed, never turned into a receipt. No drain, probe or arbitrary backend wait sits inside an uninterruptible release.

**Masks.** `mask` covers ownership transfer, exception capture, each complete evidence bundle, the outer continuation and every finite pass; the commit itself uses no `retry`, lock or injected IO. `restore` restores the incoming mask rather than guaranteeing `Unmasked`, and no `uninterruptibleMask` surrounds a session, an owner wait or a coordinator drain, and nothing waits for the diagnostics writer (unless the composition asked for `CloseDelivered`, below). This removes teardown-induced uninterruptible hangs; it promises no termination of trusted non-yielding Lua, a stuck native provider or a release that breaks its contract, and a timeout would prove neither completion nor permission to destroy a resource.

**What is raised.** The first committed role failure is that role's primary failure, and the session's first failure is the primary of the engine report, whatever cleanup fails afterwards. The exception record keeps `ExceptionWithContext`: on **every** caught exit, a cancellation included, the cleanup failures in its context are accounted before anything else, once each by their identity, so the same cleanup seen on a worker's completion and in a propagated scope context is one entry, and two distinct failures with the same text are two. An exception thrown *by a release* is a cleanup failure whatever its type, and so is one the timer's backend raises, which the timer raises as a failure of that backend's call; only an exception delivered to the driving thread is a cancellation. Wherever the session catches a failure of its own cleanup, a stop, a sink or a settlement, the cleanup failures that failure carries are accounted with it, each by its identity. If a cancellation arrived, the first one is raised as itself with every other retained exception and cleanup failure not already in its context beside it (kept raw, at most a bounded number of whole exceptions); otherwise the driver's or the construction's own exception is raised the same way; a normal exit returns the ranked outcome after accounting. A failure after a quit or an interrupt wins the outcome. An uninterruptible second stop that forces process exit is D-20's, outside this suite.

### The one commit

Every change to the session is one `Event` committed by one masked, non-retrying primitive (`commit`), and `step` in `Session.State` is the only function that changes a `SessionState`. In one STM transaction the event changes everything it means: the failure latch, the phase, the gates, the marker that an instance's failure was already told, the claim that an owner's completion is accounted, the evidence it carries and the identities that evidence already had, and the historical facts it proves (an `init` that succeeded, how a shutdown ended). The same transaction appends to the state the effects it owes: the stop of an owner whose admission it closed (`stStops`, coalesced by role) and the diagnostics it means (`stDiags`, each under a stable identity and *pending*, *in flight* or *interrupted*). Nothing the event means is left to a step after it, so a claim never precedes its payload.

* A **recovery or cancellation path only commits.** Completion accounting, unwind, captured cleanup, historical reconciliation and retirement use the primitive and run no effect: no probe inside it, no logger, no clock, no stop wrapper and no queue runner. The harness's probes sit beside the commit in protected boundary wrappers; what one raises or blocks with is retained, and the next mandatory step runs. A probe is never told again to retry the cleanup it observed.
* A **stop** is owed until its handoff succeeded or the owner's completion made it unnecessary; the finite stop pass (above) pays it, on whichever thread commits (a callback on an owner's thread, `requestStop`, the driver), and never waits for itself or writes anything.
* **Diagnostics never gate the lifecycle** (D-82/T4 as D-87 decides it). A diagnostic is *data* in the lifecycle record, under a stable identity and *pending*, *in flight* or *interrupted*, and the session's **writer** is the only caller of the sink: it claims a pending diagnostic (so no other caller issues the same attempt), writes it, acknowledges it.
  * **The start.** The writer is started in a masked step after the outer continuation is installed and before the first diagnostic. If it cannot be started that is a failure of the composition (a driver, caller or probe that throws, under T2), not of a sink, and a writer that was never started is never cancelled. It is not in the stop set and nothing in the stop pass touches it.
  * **While the session runs, and the forwarding point.** The driver, the callbacks, the stop pass, `requestStop`, `latchTerminalFailure` and the recovery commits only commit entries to the queue; none writes to the sink or waits for the writer. The writer drains the queue **continuously, including during the teardown**: this replaces the earlier rule that the driver writes, holds the queue from the first stop or failure to a final path and makes one final attempt. So a logger that holds a write holds the writer and nothing else: a stop is handed, an owner's end accounted, its drain proven, its releases run and its retirement published while it is held, ticks and updates go on, and the bounded failure record is available at once through `sessionOutcomeNow`.
  * **The writer is a state machine with one handler.** *idle* (waits for a pending diagnostic or for the cut-off) → *writing* (claims it, calls the sink; the only call in a session) → *delivered* (the sink returned and the write was acknowledged: not counted) and back to *idle*; or → *failed-undelivered* (the sink raised: one commit marks the diagnostic failed, which keeps it for the undelivered accounting, and records the failure; the writer ends); or → *cancelled-undelivered* (the sink's own cancellation, not the session's: the diagnostic is kept, interrupted, the cancellation is evidence, the writer ends); and from any of *idle*, *writing* or between two writes → *abandoned* (the cut-off): one handler at the thread's boundary wraps the whole loop, so the abandonment is caught wherever it lands and never escapes the thread to the process's uncaught-exception handler (which would write to a standard stream); an exception that is not the abandonment is evidence. Every non-success outcome (a synchronous failure, the sink's cancellation, an abandonment mid-write, an entry never claimed) is counted in the undelivered record, once.
  * **A failing sink is evidence.** A sink that raises, or whose write is cancelled, is counted in the outcome's `outDiagnostics` (`deSinkFailures`, the exact count, and `deSinkFirst`, the first entries, with the cleanup failures its exception carried; the texts are paid for out of the budget below). It is not a role failure: it never becomes the engine report's primary, never displaces or precedes another failure, takes no secondary-summary slot and no part of `erOmitted`, makes no diagnostic of its own (so a sink that always raises cannot loop), and neither closes the session nor ranks the outcome as failure. After it the writer makes **no further write to that sink**: what is meant later stays in the queue and is counted as undelivered at the cut-off. (The authored `print`/`warn` output sink, `sxOutput`, is another sink and is unchanged: its fault still ends the owner and the whole session.)
  * **The cut-off.** Once every role's retirement is published, or its unproven retirement committed as `stopping`, and before the outcome is read or an exception raised, the call commits the "session ended" note (unless it was cancelled), gives the writer the scheduler a bounded number of times (1000 yields and no clock: a poll that always ends, so that a writer that is not blocked can write the last notes; nothing depends on it; `runSession`, and so every caller that does not choose), and then makes **one recovery commit** (`DiagCutOff`, with its cause) that closes the queue and records every entry not yet acknowledged (pending, claimed or in the sink) in the undelivered-diagnostics entry. After it a diagnostic the session produces is counted there directly (none is dropped), and a late acknowledgement or sink failure from the writer changes no outcome, status or history field. Each entry ends as exactly one of delivered or undelivered; an undelivered one may still have written bytes (no exactly-once output and no replay are promised). The entry is `deUndelivered` (the exact count), `deUndeliveredFirst` (the first messages, each cut visibly at a UTF-8 boundary) and `deCause`, all paid for out of the budget below, on every outcome kind (success and interruption included), through `sessionOutcomeNow` and after `runSession` returns.
  * **Delivering the closing notes.** A composition that owns its sink's lifetime and has an answer for a stuck sink (the `run` command: a second signal, the application's quit watchdog) runs its session with `runSessionWith CloseDelivered` (`SessionSpec` is unchanged). The call replaces the bounded poll by an interruptible wait until the writer has acknowledged every note or has ended (a sink that raised, or whose own write was cancelled, ends it after recording that), through the caller's `restore`, and then cuts off as above, so a healthy sink has been handed every note, `session ended` included, before the call returns. A sink that never returns holds that call until the caller is cancelled; a cancellation of the caller ends the wait and is raised. The bounded poll alone can leave the last notes undelivered under a healthy sink whenever the writer needs more scheduler turns than the poll gives it.
  * **The cancellation.** The writer is cut off, never waited for: the cancellation is delivered from a helper thread (as the foundation's `requestCancel` delivers it), because delivery can block for as long as the writer is inside an uninterruptible region or a foreign call, so it never runs on the requesting thread; the session never uses `throwTo` or `killThread` on the driver for it, never cancels and waits, never uses a `withAsync`-style scope exit and never drains a worker group. An interruptible write is cancelled where it is; one inside an uninterruptible region finishes by itself and the writer ends then. On a cancellation of the caller the same steps run, at once, and the original cancellation then escapes (T5).
  * **After the call returns.** The writer can outlive the call, and so can the helper that cancels it, so the logger stays borrowed until they end: `sessionDiagnosticsEnded` says when, and whoever owns the logger (the assembly, which closes it after the producers have stopped) joins it before releasing it; a sink stuck for good is then the application quit watchdog's case, not the engine's (V-3). The writer's end, failure or cancellation never reaches the driver as a supervision delivery or an unexpected-exit failure, never becomes the exception that propagates and never causes a report on the driver's thread (it is not a supervised worker).
* The queues are bounded by the fixed set of roles, instances and transitions, and by the report limits, however long a writer stays stuck: no per-tick or per-update entry exists, repeated stop, repeated notice, sink failure or repeated cancellation cannot grow them, and an exception kept raw for the end is capped. **One bound, `EngineReportBytes`, for every text of the report and the evidence, for every validated profile.** The engine report keeps at most a first entry (cut to what is left of the bound once the secondary summaries are paid for, and never more than a record) and `SecondarySummaries` secondary summaries of `SecondarySummaryBytes` each; whatever is left of the bound, the evidence budget, is divided evenly between every text the diagnostics' evidence can keep (at most `SecondarySummaries` undelivered messages, half as many failed writes, and the cause), so the whole is within `EngineReportBytes` whatever order and mix the texts arrive in. A text is cut visibly to its share (at most `SecondarySummaryBytes`, the cause at most 256 bytes), or not kept at all when the share is nothing, as for a profile whose summaries fill the report; the counts are exact in every case. The smallest legal profile (a report of one byte, one summary of one byte) keeps the counts and no text. The evidence takes no secondary-summary slot and no part of `erOmitted`.

### Evidence and history

* **Evidence is counted by identity.** A cleanup failure the foundation retained carries an identity, issued once; the session accounts it once however many routes reach it (a worker's completion, a scope's context, the exception that carried it), and a distinct failure with identical text is a distinct entry. No exception is stringified to deduplicate it. The mark an exception carries (`Accounted`) tells the scopes of the run that made it not to account it again, and carries that run's own identity (never a counter that every run restarts): an exception another run raised, which this one catches and raises again from a callback or a nesting, is not one this run has accounted, and is accounted and raised as its own. The same holds for what the timer's backend raised (`BackendRaised`), which names the run whose timer it was: from another run it is an exception like any other.
* **History does not depend on the driver having seen it.** For every admitted instance the actual shutdown disposition and how it ended are kept once, and `initialized` is derived from the host's settlement that proves it (including an absent optional `init`), even if the instance went on to fail, was stopped or the driver was cancelled before it saw it run. `ShutdownSkippedNoInit` means no successful init; `ShutdownSkippedUnsafe` after a successful init does not undo it. A role is `initialized` only when every expected instance's init is proven. Facts are monotone, and teardown reads no clock, opens no gate and admits no tick.

### Stop and drain

`requestStop` is one commit and then the finite stop pass: it takes no request, task or result slot, and a second request changes nothing. Admission is closed *before* an owner is asked to stop, so a grant that raced it is refused or was accepted before it, and a content request is admitted only while the session takes new work, decided by a gate on the request policy in the transaction that admits it (a closure that commits between the facade's early read and the admission refuses the request for good, as an ordinary error a script may catch, never as busy). Work already inside a Lua segment finishes (nothing is preempted) and its calls to release, cancel and write output still work. Each eligible `shutdown` runs once, with `stopped` for a normal or peer-driven stop and `failed` for the instance's own failure, and is skipped for a failed `init` and where Lua is unsafe; a missing or failing hook never suppresses engine cleanup. A held provider read, a shared module job or a sink delivery keeps its role live and unretired until it retires, and the provider's guards, the anchored root and the sinks stay alive through that use.

### State, owners and lifetimes

| State | Owner | Writers | Readers | Thread | Lifetime and disposal |
| --- | --- | --- | --- | --- | --- |
| the session state (`SessionState`, one `TVar`) | the `runSession` call | every event is one transaction: the owners' threads (the dispatch hook, the failure and escalation callbacks, an engine failure), the driving thread (admission, `init` success, accounting, retirement, a fault, the unwind), any thread (a stop, the terminal latch) | the status, outcome and history endpoints, each facade's admission endpoint, the hook waiting at the dispatch gate, the driver | any | the call; none to dispose |
| the registry (`TVar Registry`) | the call | the driving thread, in the masked step that acquires a component, in the same transaction as `Acquired` | the stop pass, the retirement protocol | any, driving | the call; each component's finite release is run once by the protocol |
| the stops owed, the diagnostics and their states, the evidence identities, the markers (`stStops`, `stStopDefects`, `stDiags`, `stEvidence`, `stEarly`; in the session state) | the call | the one commit, the transition that means them; the writer (claim, acknowledge, interrupt, a sink failure) until the cut-off | the stop pass; the writer; the transitions that decide whether a settlement adds anything | any | the call; bounded by roles, instances and transitions |
| the diagnostics' evidence and the queue's cut-off (`stDiagEvidence`, `stDiagClosed`; in the session state) | the call | `DiagSinkFailed` (the writer), `DiagCutOff` (the call, once), and every diagnostic meant after the cut-off | the outcome (`outDiagnostics`), `sessionOutcomeNow`, the status and history endpoints (unchanged by anything after the cut-off) | any | the call; bounded as above |
| the diagnostics writer (its phase *open* or *closed*, its thread, whether it and the helper that cancels it have ended) | the `runSession` call, which starts it in a masked step before the first diagnostic and cuts it off after the last role has retired (or at once if the caller is cancelled) | the call (phase, cancellation), the writer's own thread and the helper (ended) | the writer; the call (`sessionDiagnosticsEnded`) | the writer's own thread; the helper's; any thread reads the end | the call, and then past it: **it can outlive the call**, which never waits for it. Its end is observable through `sessionDiagnosticsEnded`, and whoever owns the logger it borrows joins it before releasing the logger. It finishes the write in hand by itself only if the sink cannot be cancelled, and writes nothing more. It is not supervised, so its end never reaches the driver |
| the retained exceptions and raw evidence | the call | the thread that caught an exception on a protected path | the end of `runSession`, which composes what it raises | the driving thread | the call; capped |
| the pacing origin (`stOrigin`, in the session state) | the call | the transition that opens the start gate, once, from the clock reading taken just before it | the driver, which derives the schedule from it | the driving thread | the call |
| the seen set, the tracked instances | the call | the owners' threads (first hook), the driving thread (tracking) | the owners' hooks and callbacks, the driver | owners, driving | the call; at most two instances per role |
| the driver (mode, schedule, grant in flight, observed instances) and the pacing timer | the driving thread | the driving thread only | the driving thread | the driving thread | the `operate` scope; the timer's disposal is a registered session release |
| a role's coordinator, data bank, facade and owner | the role's scopes | the driving thread builds; the owner's thread runs in it | the services above | per owner | registered at acquisition; the owner's end and the coordinator's drain proved before any release |

### The order of a turn, a stop and a failure

| Sequence | In order |
| --- | --- |
| an instance's failure | the segment fails and the scheduler marks the task failed → at the boundary the instance layer begins the ending → **the coordinator is told** (one commit: failure latched, admission closed, the stops owed; the finite stop pass hands them over) → the `shutdown` hook (`failed`) → release and drain → the retirements providers owe (the ending waits parked) → the instance settles → the escalation (accounts what else failed, never a second failure) → the owner's accounting is acknowledged → the driver's wait for the tick's accounting returns → no further grant |
| a stop | one commit (flags, every admission closed, gates aborted or shut, every stop owed) → the stop pass (every owner asked to stop, every coordinator closed) → a running segment returns → each `shutdown` (`stopped`) → release and drain → providers retire → the owner's worker ends → the completion and settlements are accounted in one commit → the coordinator is proved drained → the role's releases run → `retired` |
| a tick | the timer is armed for the due time → the wake → the clock is read → the check of the logical role's admission and the acceptance of the grant, in one transaction → the grant in flight → the scheduler finishes it (or the owner ends) → the owner's accounting → the schedule advances (a deadline the clock cannot count ends the session) |
| startup | preflight → the roles built and registered → entries evaluated → admissions intended, issued, tracked → admission complete → each owner constructs and validates each instance and holds it → the dispatch gate opens → the driver releases every held instance → `init`s run → the driver observes the successes (or, for one it did not see run, the host's record of it) → the start gate opens in the transaction of the last success, with the clock reading taken just before it as the origin → the driver derives the schedule from the origin → ticks |
| an exit by an exception | the exception is accounted whole (the first failure the session knows) → the session closes → the stop pass → each role: completion and settlements accounted, drain proved, releases run, retirement published → the session-level releases → the cut-off: the "session ended" note (unless cancelled), a bounded poll of the writer, one commit that closes the queue and records what was not acknowledged with its cause, and the non-waiting cancellation of the writer from a helper thread (a cancellation of the caller does the same at once) → the exception raised |

### The host's seams (D-83, D-84, D-85, D-86)

Three of the five are hooks and opt-in, with a default of no notice and no hold (`instanceOnFailing`, `instanceHoldInit` with `releaseHeldInstance`, and `scheduledOnStartAbandoned`); the other two are additive exports with no default, no callback and no hold (`grantScheduledStepSTM` and the three parts of `awaitScheduledAccounting`), and every existing caller of either is unchanged. All are documented where they live, in [the Lua host](../scripting-lua/README.md). `instanceOnFailing` tells the application once, as an ending begins with a failure, with the primary failure alone, before the `shutdown`, the release and the retirements the instance's providers owe; the settled record `instanceEscalate` is told adds what else failed. The coordinator acts on the first (a finite commit and the stop pass, never a sink) and accounts the second. `instanceHoldInit` and `releaseHeldInstance` let the session validate every instance it admitted before any of them runs: the rest of the start is registered before the application is asked, a release is idempotent and coalesced into at most one resume job, and a stop wins over a late release. `scheduledOnStartAbandoned` (D-84) is told once on the starter's thread when a start that has not handed out an owner is abandoned, after its worker was asked to stop and before the starter waits for it; the session answers it with the closure and the stop pass, then the point `StartAbandoned`. `watchScheduledAccounting`, `scheduledAccountingStep` and `unwatchScheduledAccounting` (D-86) are the three parts of `awaitScheduledAccounting` as transactions, which is a wrapper over them with its behaviour unchanged; the driver observes the accounting of a finished tick in its one wait instead of blocking in that call. `grantScheduledStepSTM` (D-85) is an additive export, the scheduler's tick grant as a transaction (`grantScheduledStep` is `atomically` of it); it has no default and no callback. The driver reads whether the logical role takes ticks and grants in one transaction, so a closure committed before it is seen and a grant it accepts was accepted before a closure, whatever the closing thread has or has not yet handed its owner; no lock is held and the stop owed is not deferred.

### The harness

`Hetoimasia.LuaEngine.Session.Harness` is what a test composes. It is in a private sublibrary, `session-harness`, that no public library exposes and no one outside the package can depend on; the public `Hetoimasia.LuaEngine.Session` shows `Harness` as an abstract type and `noHarness`, so a composition outside the package can pass the one and cannot build another or read a field. None of it is reachable from a manifest or from Lua, and no real composition sets any of it. It names the points of a session's life (`Acquiring`, `Built`, `StartAbandoned`, `Intended`, `Issued`, `Tracking`, `Validating`, `Dispatched`, `Resumed`, `GrantIntent`, `GrantChecked`, `RequestChecked`, `GrantIssued`, `AccountingWait`, `WriterStarting`, `WriterStarted`, `WriterBetween`, `CuttingOff`, `WriterCutOff`, `WriterWait`, `Unwinding`, `Awaiting`, `OwnerEnded`, `Draining`, `Committed`, `Released`) so a test can hold the thread that reaches one, or make it raise, to place a stop or a failure in an exact window; a probe is never called with a lock held that a stop needs and never inside a commit, a release, the stop pass or a transaction: the points `GrantChecked` (told only with `ProtectGrantAtomic` removed) and `GrantIssued` lie outside the single transaction that checks and grants, and `RequestChecked` outside the admission of a request. A release (`harnessRelease`) is finite and may raise but must not block: it is how a test injects a failure of a registered release. It asks for the second instance of a role on the same VM that the design keeps for qualifying reusable bindings (never public spawning), which is admitted, constructed and validated like the first and counts toward its role's gates and status; it sets the tick counter's base, so the Lua integer ceiling is reached without granting 2^63 ticks; it hands the test what another party could do to an owner (stop it, cancel it); it can inject the loss of a settlement; it can run a chunk of Lua in a role's VM initialization, after the facade rebinds `print`, so that a test holds that role's start in its readiness wait by holding the authored output; and it can **remove one protection** (`harnessRemoved`; `ProtectOffDriver` puts the diagnostics back on the driver, `ProtectAbandon` makes the call wait for the writer, and `ProtectAcknowledge`, `ProtectKeepFailed`, `ProtectCancelEvidence`, `ProtectWriterCatch` and `ProtectWriterRegistration` each break one transition of the writer once), at one production site each, so that a negative control shows its proof detects the absence of that protection.

### What proves it

`Test.LuaEngine.Session.*` (group `test.lua-engine`) run real Lua on real supervised owners the coordinator starts, over a real content root, manifest, boot checkpoint, inventory and read pool, an injected clock and a fake timer, recording sinks and gates, and no sleep. The T9 families of D-82:

| Family | What it proves | Control |
| --- | --- | --- |
| `Model` | every gate, phase, admission, stop, evidence and retirement transition and the invariants after every step of every sequence of five events (atomic facts and claims, monotone history, no reopening, a stop owed until handed over or unnecessary, bounded effects, retirement eligibility, identities counted once); each text field of the failure record alone beyond its bound, every record bound from the schema's words up, the content identifier shortened last, and the failure each of the four events that carries one stores bounded; the diagnostics' evidence kept as a count and the first sixteen within the report's bound, and never a failure | each protection removed in a mutant of the transition, which the same checks detect; the content identifier left uncut, out of the record's count, or the events left unbounded, each detected |
| `Construction` | a throw or a cancellation before and after every acquisition of every role, the callback and the first diagnostic (a sink that fails it is evidence and the session goes on; a sink that holds it is cancelled, once, and the note recorded undelivered, when the caller is cancelled; D-87), and the diagnostics writer's own start (a failure at `WriterStarting` is a failure of the composition with the sink unasked and nothing built; a cancellation right after `WriterStarted` escapes with the writer cut off): every constructed owner found and stopped, every release run once and none for what was never acquired; an owner registered in the step that starts it; the peer stopped from inside an abandoned start while the starter's wait is held; the intent of an admission resolved when the probe beside its commit throws or is cancelled; a held module read, data read or sink keeping a role unretired | the registration put after the probe; the abandonment not told |
| `Startup` | validation before either init (an invalid second instance runs no init), a boot failure latched the moment its entry answers with its traceback, stop and failure on each side of every gate, a late success unable to reopen | (the host hold model, below) |
| `Stop` | every owner has its stop before the first wait, in either nesting, with either role slow (each barrier example holds the owner it observes outstanding, so the wait it names is certain to begin); waits stay interruptible through repeated cancellation; an entry refused when uninterruptibly masked | the barrier and the interruptible wait each removed |
| `Failures` | the other workers' failures a delivery carries, each accounted by its own worker's identity beside a failing owner of the session that supervision committed in the same batch (the primary's and the retained ones, once each); a provider's retirement held (the second instance's read, not returned by the pool) after a logical tick has finished: no further tick granted, the presentation role updating, every owner's stop receipt and the presentation role's history and retirement published without the gate opened, the logical role unretired, and a cancellation of the driver unwinding through the watched accounting; a logical failure retiring while the presentation role updates; a cleanup fault during that retirement stopping it; boot, presentation, one-role and provider failures, and a sink that raises for each of the lifecycle's diagnostics (D-87: evidence in `outDiagnostics`, never an entry of the engine report, beside the driver's failure and every retained cleanup); the terminal failure the guard latches, with each of its texts built far beyond its bound and with all of them, published within the record's bound; independently failing timer, local and outermost releases; quit, interrupt, an owner stopped or cancelled by someone else and a throwing driver in every arrangement of roles | the first-failure release attempts, and the release-source classification, each removed |
| `Evidence` | the first failure and attribution kept, bounds, ranking, the cleanup a cancellation carries counted by identity and once (equal text twice), the cleanup a failed release or the timer's backend carries accounted with it, and the cleanup a failing sink's exception carries kept in the diagnostics evidence (D-87), a release's asynchronous-typed exception as that cleanup, more than sixteen failures, a missing settlement as a fault of the host, the shutdown dispositions | the accounting of a cancellation's cleanup, and the raw completion, each removed |
| `Commit` | an owner's end, its evidence and its facts committed together, observed right after the commit; a composition failure with its cleanup; the stop cancelled right after its commit and paid by the driver; a probe that always fails not recursing or repeating; a sink that raises (D-87) written once, then no more, with the later diagnostics undelivered and the session going on; a diagnostic the writer holds when the caller is cancelled cancelled once and recorded as not delivered, not written again, with the unwinding stopping and retiring the owners meanwhile | the bundle split, and the recovery path allowed to write, each by removing the protection |
| `Diagnostics` | D-87's gated proofs, with the logger held at a gate the example owns and the facts read before it is let go: **a sink blocked during the teardown**, from before a stop, as an interruptible block and as an uninterruptible region (every owner's stop receipt, accounting, drain proof, retirement and the call's return complete with the gate shut; the outcome has the exact undelivered record, its first entries in order and its cause; opening the gate after the return lets the writer end, observed through `sessionDiagnosticsEnded`, and changes nothing the outcome, status or history show); from before a failure (latched, published, retired, the call returned); **a sink blocked while the session is healthy** (ticks and the presentation role's updates go on); **a sink that raises** (the session goes on and ends as it would have, the failure never primary and absent from the engine report, no write after it, the later diagnostics counted); **a free sink** (what was acknowledged before the cut-off is not counted); the first note, the diagnostic the start gate opened with a stop from another thread and no cancellation, a role's failure, an engine failure, the final note, the closure when the caller is cancelled (the write cancelled once, the cause recorded), each with the call returned; **the writer's start** (a failure before it exists is a failure of the composition, the sink unasked; a cancellation right after it is registered cuts it off); the module coordinator's warning and an owner's authored `print`, on the owner's own thread (both stops handed at once; the roles retire when the write returns); the authored output sink's fault still ends the session (`Failures`, *ends the session when the host fails while the entries are still being evaluated*); the logger is called in one place of the session sublibrary (`Boundary`); the writer transition by transition (*writing → failed-undelivered*, *→ cancelled-undelivered*, *→ delivered*, *idle → abandoned*, *delivered → abandoned*, each with the sink held or failed at a gate and synchronized on its entry or exit, the driver held at the cut-off, `CuttingOff`, until the writer is where the example means it to be); the smallest legal profile (counts exact, no text kept, the record within the one byte); the pure cut-off, the failed write kept, the report-and-evidence bound over five validated profiles down to the smallest, one example for each kind of text (the undelivered diagnostics and their cause before and after the cut-off, the sink failures, the cause alone, the report's first entry, the cleanup entries, the secondary summaries, all together), the undelivered record and its bounds in `Model` | the writer removed (`ProtectOffDriver`, the driver writes where it did): the whole session held at its first note, before anything is built, and both roles unretired though their owners ended; the abandonment removed (`ProtectAbandon`, point `WriterWait`): the call has not returned, though every role has retired, while the sink holds a write; each transition of the writer broken once (`ProtectAcknowledge`: what was written is counted as not delivered; `ProtectKeepFailed`: the diagnostic the sink raised for is missing from the record; `ProtectCancelEvidence`: the sink's own cancellation leaves no evidence; `ProtectWriterCatch`: the abandonment of a writer parked between two writes escapes its thread; `ProtectWriterRegistration`: the cut-off finds no thread to cancel, told by `WriterCutOff`) and, in `Model`, a cut-off that forgets the entries nobody had claimed; the cancellation delivered on the requesting thread (checked by hand): the uninterruptible examples fail |
| `Clocks` | exact ticks, the origin taken from the gate's opening and no tick delayed by a logger held at it, first in first out, no overlap, coalescing, the two origins, the Lua ceiling; no tick granted and no content request admitted once the closure has committed, even while nothing has handed an owner its stop (the closing thread held after its commit, the driver held while the tick runs) | the near-limit arithmetic in the model; the grant check and the acceptance made in two transactions (`ProtectGrantAtomic`); the request policy with no session gate (`ProtectRequestGate`); the driver waiting for the accounting by itself (`ProtectAccountingEvent`, point `AccountingWait`) |
| `Client` | a separately compiled client composes a session through public modules alone; the harness and its fields are out of its reach | the clients that must fail to compile |

and the host's `Instance.Behavior` and `Instance.Failure` examples (group `test.scripting-lua-runtime`) for the first two seams: every instance validated before any runs, a release that races the callback's return, repeated releases coalesced into one resume, a stop that wins over a late release or a late success, a callback that throws as a failure of the host, the early notice once and before the shutdown, and defaults that change nothing; with a model of the hold's three protections removed one at a time. The lua-runtime-tests examples `Scheduled.Creation` prove the D-84 field (the callback told once, after the stop request and before the starter's wait; a raising or asynchronous-typed callback kept beside the start's failure; the worker's own terminal failure kept beside it; nothing told when the start is not abandoned; the default unchanged), and `Accounting.Waits` the D-86 parts (the step is the completion the wait returns, composes with a caller's own state in one supervised wait, and clearing the watch is harmless when repeated), and `Scheduled.Settlement` the D-85 export (it answers what the grant answers, composes with a caller's own state in one atomic step, undoes the caller's write with a refused grant, and serializes a closure with grants decided from it).

## The session controls (LFE-26)

The facade binds three things to the [session coordinator](#the-session-coordinator-lfe-13), over narrow endpoints the coordinator
hands it and nothing wider: a copied status for the presentation role, a request for a normal whole-session stop, and the terminal
unavailable-state guard. They add no coordinator, no store, no queue, no event and no alias: there is no global `quit` or `status`, no
public lifecycle grant, restart, pause, per-instance stop, reason or exit code, and no change to the generic host or the runner.
D-70 (status), D-72 (quit), D-76 and P-73 sections 4 and 5 are normative.

```haskell
data SessionEndpoints = SessionEndpoints
  { endpointStatus   ∷ STM StatusSample                    -- one coherent, bounded, nonblocking read of the status
  , endpointQuit     ∷ IO ()                               -- a normal stop: idempotent, no slot, no result, never waits
  , endpointTerminal ∷ TerminalContext → IO Bool           -- the guard's latch; True the first time, which is when it writes
  }
sessionEndpoints ∷ Session → SessionEndpoints              -- requestStop session StopQuit, latchTerminalFailure, sessionStatus
```

A facade is given them in its `FacadeSpec` (`fsSession`); `Hetoimasia.LuaEngine.Session.Control` (pure) converts the coordinator's own
records into the plain samples the facade marshals, so a record the running Lua might never read (a fatal one, a module's, a final phase)
is converted and checked without a VM.

### What a script sees

| Spelling | Caller | Result |
| --- | --- | --- |
| `api.session.status()` | a **presentation** instance's `init`, update (any serving segment, a callback included) and `shutdown` | a fresh plain table, below |
| `api.session.quit()` | either role's instance, in `init`, update and `shutdown` | no results |
| `state(...)` and `api.state(...)` | anything, anywhere: a module's top level, every hook of both roles, after a quit, through any captured facade | raises the one fixed error, after latching the whole session's failure |

`status` and `quit` are exact zero-argument dot calls. An extra argument (an explicit `nil` included), a mistaken colon call, the wrong
role, a module's top level, and another instance's captured facade are **ordinary Lua errors** raised before the coordinator is observed
or a stop is requested (`pcall` catches them, and a healthy session stays healthy); what the facade checks is the running instance the
host names, never `api.role`, `api.content_id` or any field a script can overwrite. `state` is the explicit exception: it takes any
arguments, inspects none (no `tostring`, no traversal, no metamethod of theirs runs; the closure drops them unread), and no role, phase or
arity check stands before it. It is a global before any authored module is evaluated (the engine's initial chunk installs it) and the same
closure is every facade's `api.state`. Rebinding a global (`state`, `print`, `warn`) changes nothing a retained closure does.

### The status record

```lua
{
  stopping = false,
  gameplay = {present=true, initialized=true, phase="running", failed=false},
  presentation = {present=true, initialized=true, phase="running", failed=false}
}
```

| Field | Meaning |
| --- | --- |
| `stopping` | the whole session is stopping (a quit, an interrupt, a boot failure, a presentation or engine failure, the guard): **not** a failed logical role |
| `gameplay`, `presentation` | an absent role is exactly `{present=false}`; a present role always has `present=true`, `initialized`, `phase`, `failed` |
| `initialized` | the role's own `init` succeeded (every instance of it); historical, it stays true through stopping and retirement |
| `phase` | `"starting"`, `"ready"` (gameplay's `init` succeeded, the start gate is closed; **not** assets or game work), `"running"`, `"stopping"` or `"retired"` (published only after actual retirement under LFE-13) |
| `failed`, `failure` | `failed` is true exactly when the role has a latched failure, and then `failure` is present: `code`, `message`, `role`, `stage` always; `content_id`, `instance_id`, `path`, `traceback` only when known |

`code` is `lua_error`, `module_error`, `required_request`, `host_failure`, `cleanup_failure` or `state_unavailable`; `stage` is `module`,
`init`, `update`, `shutdown`, `request`, `cleanup` or `engine`; `role` is `gameplay` or `presentation`. A failed role is never `ready` or `running`.
No stack locals, authored payload, world, progress counter or recursive error graph is ever shown, and no instance is invented for module-only
work. Every text is the coordinator's, already bounded when its state took the failure in (message 2 KiB, traceback 8 KiB, opaque instance
identity 128 UTF-8 bytes, the whole record 16 KiB, each cut at a code point and ending in a visible `...`); the adapter rebuilds none of it, so
the copied status stays within the 16 MiB, depth 8 and 65,536-element ceilings (three levels deep, a few dozen elements). The **first** failure
of a role stays as the phase advances; a later cleanup error is in the engine report and can end the session, and the status shows no history.
The guard's own terminal failure is the session's, not a role's: it shows as `stopping=true` and in the outcome (`outTerminal`).

**The bounds the status needs are in the profile's own validation.** The status crosses to Lua under the profile's copied-value bounds like every
result, so a bound below the largest status record the profile's other bounds admit would be a promise the engine cannot keep. The derived
minimums count it (`minimumStatusBytes`, `minimumStatusDepth`, `minimumStatusElements`; see [the least each limit may be](#the-least-each-limit-may-be-hetoimasialuaengineprofileminimum)):
at least 3 levels, 30 values, and the bytes of two failed roles (491 and two failures' texts, `failureTextBytes` of the message, traceback, identity,
path and record bounds, never more than the record bound: 565 at the smallest bounds, 23,477 at the fixed profile's), so a validated profile refuses
a copied-value bound below them (`LimitBelowMinimum`) and the facade keeps `LimitBelowFormatting` as a guard that none reaches. The fixed M1
profile's numbers are unchanged (16 MiB, depth 8, 65,536 values).

### Sample timing

A presentation facade reads the status **once at the entry of every hook and every resumed segment**, in the same transaction that stores it
(`captureStatus`, wired by `facadeInstanceConfig` beside the presentation clock's sample, so a finite `init` and `shutdown` have captures of
their own, and a resumed update after a wait, a request wait or a yield has a new one, with its `dt` unchanged). A call to `status` never reads
the coordinator: it returns a fresh Lua copy of the stored capture. So every read inside a segment describes the same moment however the
coordinator changes meanwhile (**including a read after `quit()` in the same segment, which shows the entry's `stopping=false`**), editing
a returned table, nested ones included, changes nothing another read or another instance sees, and a long segment may keep an old capture.
Polling creates no subscription, wake, history or cross-VM synchronous call: an event-driven instance with no scheduled hook is not run
because the status changed, intermediate phases may be missed, and nothing waits for a request, a readiness, a retirement or the logical
owner. The gameplay facade never captures (logical Lua cannot read this wall-time-sensitive cross-role status).

### Quit

`quit()` calls the coordinator's idempotent normal-stop endpoint directly (`requestStop session StopQuit`): no task, request or result
reservation, no handle, no busy answer, no hidden queue. The endpoint closes the whole session's admission and every future logical tick grant
before the call returns, so a content request after it is an ordinary error (never `busy`) and a tick is never granted; release, cancel and
authored output stay available under their existing rules. Statements after `quit()` still run until the segment returns or yields, nothing
resumes after the stop is applied, a Lua error caught afterwards cannot cancel it, an uncaught error after it (or a shutdown or cleanup failure)
still makes the outcome a failure, an `init` that quits cannot open the startup gate even if it succeeds, repeated calls (shutdown's included)
reopen nothing and run no `shutdown` twice, and the caller never waits for the other role's owner, a held provider or any retirement.
Either role's request ends the entire session; an individual instance is ended through Haskell, not this operation.

### The unavailable-state guard

`state(...)` and `api.state(...)` are one terminal boundary, not an ordinary role failure. In this order, on the calling owner's thread:

1. **Latch.** `endpointTerminal` latches the whole session's failure and orderly stop (`latchTerminalFailure`): code `state_unavailable`,
   message `state service not available in this milestone`, the executing role, and the stage of the context that was running: `module` for
   any authored module's top level (evaluation resumed from an import chain included; no instance, and the content and **path** of the module whose code is running,
   read from the loader's canonical identity for it, so a dependency's guard names the dependency's path and not the entry that imported it), otherwise the running hook's
   `init`, `update` or `shutdown` with that instance's content and identity, and attributed to the executing instance even through another
   instance's captured facade. Nothing is latched before this, and a failure here is the host's.
2. **Claim and write, once.** Only the call whose latch answered *first* writes, through the session's own `Output` stderr sink (not the Lua
   `print`/`warn`, which a script may have rebound): **exactly one line, the phrase and nothing else** (no engine prefix; the sink supplies the line
   terminator), flushed under the output's lock like any authored call. The claim is the session's: one diagnostic across both VMs and both
   spellings, no retry loop. A sink that fails is the output's failure, fatal to the owner and not retried, and cannot lose the latch, which
   was committed first, or displace an earlier primary failure (an earlier failure stays the engine report's primary; the guard's is secondary). The authored write is interruptible, as every authored write is (a stuck sink must not make its writer uninterruptible): a hard
   cancellation of the owner that lands between the latch and the write loses the line and nothing else, because the failure and the stop are the
   session's and the outcome (`outTerminal`, the engine report) carries them.
3. **Raise.** The Lua closure raises the **string** `state service not available in this milestone`, with no position, as an ordinary
   catchable error. `pcall`/`xpcall` can catch it but cannot clear the latch, reopen admission, start a closed gate or turn the eventual
   failure into success. It is the same text whichever VM, phase or spelling.

A stronger host failure (the latch or the sink failing) takes the place of the Lua error. Signal installation, exit status 1 and the
second-signal force exit remain LFE-22's assembly work; this slice proves the outcome (`VerdictFailure`, `outTerminal`) consumed there. No
`state.create`, query, schema or store function exists.

### State, owners and lifetimes

| State | Owner and thread | Written by | Read by | Bound | Released when |
| --- | --- | --- | --- | --- | --- |
| a presentation instance's status capture (`StatusState`, one `TVar` map by host instance number) | the facade; STM | `captureStatus` on the owner's thread, at a hook's or resumed segment's entry, in the transaction that reads the coordinator | `status` on the owner's thread | one immutable sample per declared presentation instance | `forgetInstance`, or the facade's scope; a returned table is ordinary Lua with no obligation |
| the session-control endpoints (`SessionEndpoints`) | the facade, from `fsSession`; closures over one session | the session (`sessionEndpoints`), once per role's VM | the bindings | three closures | the facade's scope; they own nothing |
| the unavailable-state latch and its claim | the session's state (`stTerminal`) | `latchTerminalFailure` on any thread | the outcome, the report | one record, bounded by the state | the session; never reset |
| the hidden namespace's three bindings and the closures built over them | the VM; Lua | the initial chunk (once), the builder (once per instance) | the hooks | one set per VM | the builder takes itself out of the globals when taken; the closures are collected with the facade table |

### What proves it

`Test.LuaEngine.Facade.Control` (group `test.lua-engine`) runs the bindings over **injected** endpoints on real Lua in real instances: the exact
example and every phase, history fact, absent role and failure field and omission; the capture taken at entry (a change while the init is parked
in its output is seen by no read of it, and shutdown has its own); a returned table edited without effect; every misuse refused before the
coordinator is asked; the same refused for the wrong role, another instance's captured facade and a module's top level; quit from either role's
every hook; the guard from a module's top level, every hook of both roles, through a kept facade and after a quit, attributed exactly, with
cyclic and metatable-bearing arguments that no metamethod touches, with a rebound `print`/`warn`/`state`, with a failing sink (the latch is
asked for first and the line handed once) and with a failing latch (no line); the surface (`api` has exactly the added fields; no helper
namespace or global alias) and the bounds (`Facade.Limits`: the status record's least bytes, depth and values written out by hand and equal to the host's own
count of the largest record the fixed profile admits, each refused one below by the profile's validation, and the largest record read whole at all three
least values). `Test.LuaEngine.Session.Api` runs them over the **real coordinator**: the status at each hook of a session of the
presentation role alone, with the logical init held, and when `ready`; an ordinary logical failure shown with `stopping=false` while a held
provider keeps the role unretired and unchanged once it retires; a failure message cut at its bound; reads stable while a gated peer stops the
session; a refresh on resumption with an unchanged `dt`; an event-driven instance that is not run; two instances' captures; quit from both roles'
init, update and shutdown with every place taken, a held provider and a held peer (neither waited for nor falsely retired); and the guard caught
at a module's top level and in an imported dependency (both VMs claim one line, the path is the running module's), an update, both inits, a shutdown and an update after a quit, preserving an earlier failure,
with a held diagnostic (the latch precedes the write, and survives a cancelled caller) and a failing sink. `Test.LuaEngine.Session.Control`
checks the pure conversions with no VM, with the bounds. The Boundary and Client examples keep the package and its public clients in step.

## Integrated qualification (LFE-23)

`Test.LuaEngine.Integrated.*` (group `test.lua-engine`, `--match Integrated`) qualify the assembled M1 services across instance, VM
and role boundaries, with real Lua on the production composition and only the clock, timer, sinks and read gates injected. They
add no production code, no command, no provider switch and no public Lua capability; they use the public composition points
(`declareInstance`, `admitBehaviorInstance`, `requestInstanceControl`, `runSession`) and, for the session's second instance of a
role, the harness of this package's own suite. The acceptance map, what each example injects and the windows that are not
reachable at this boundary are in [the evidence record](https://github.com/coghex/hetoimasia/blob/f4e65f495f1ebb076542386d00f1b23d8e117e13/docs/evidence/lfe23-integrated-qualification.md).

| Family | What it proves |
| --- | --- |
| `Instances` | two UI instances and a logical owner: distinct identities and capabilities, one export table inside the UI VM and a separate evaluation in the logical VM, a peer's facade and handle refused with no read, first-in first-out with a yield and no interleaving, an instance ended with a read in flight |
| `Jobs` | a logical result held at its assigned tick while the UI is served, a late read holding its tick, an importer at tick ten with its dependency requested for twelve, the chain's dependency read ahead of queued prefetch, module waiters leaving, a no-waiter failure that fails nobody, a VM stop with a borrowed read |
| `Roles` | through the public `runSession` composition alone: both initialization orders around the joint gate, a UI instance's init failing before it, a logical failure beside a healthy UI instance, a UI instance failing, the caught guard, a quit with every place held, one-role sessions, every assembly shape, a status that is one copy per segment |
| `Capacity` | busy answered atomically, a place freed only at the work's actual boundary, an ended instance's room returned once |

The graphics-linked families (`M1 integrated texture, window and scene ownership across two instances`) are in
`lua-engine-graphics-tests`, and the application-composition ones (`Integrated endings (LFE-23)`) in the root `hetoimasia-tests`.

## Deferred, by design

Not here, and not claimed: the CLI `run` dispatch and exit mapping (LFE-22), which will
consume the boot checkpoint and retain the same anchored root;
the concrete GPU upload and registration, native budgets, scene holds and the atomic publication of a prepared scene (LFE-17 to LFE-20), the public Lua graphics binding (LFE-21, [the graphics calls](#the-graphics-calls-lfe-21)),
the graphics service facades (the content, request, time and output surface is [the facade](#the-authoring-facade-lfe-12), the status,
quit and unavailable-state guard are [the session controls](#the-session-controls-lfe-26); the texture pipeline's typed endpoint is still its own),
the launcher that opens the content root, makes the checkpoint, installs the signal handlers and maps the outcome to an exit status (LFE-22); live codec, texture and GPU budgets and their
enforcement; real pacing; mods, metadata extensions, alternate manifest formats, defaults or relaxed parsing.

## Tests

`lua-engine-tests` (validation group `test.lua-engine`, the CPU project, Hspec):

```sh
cabal test --project-file cabal.project.cpu hetoimasia-lua-engine:lua-engine-tests --test-show-details=direct
```

The manifest, profile and behavior examples perform no IO and start no Lua; the boot checkpoint's
examples scan real temporary folders through the content package and evaluate nothing (the Lua host's behavior
mechanism is tested in its own suites); the request adapter's examples start real Lua instances on a real
supervised owner, with controlled fake providers, and no window or GPU; the raw-data provider's examples do the same over a real
content root, inventory and read pool (see above), the module coordinator's run real modules through real VMs over the
same (see above), and the texture pipeline's over that and the real bounded PNG decoder with an
injected upload backend (see above). It covers the accepted
examples, every syntax and schema refusal with the limits at their boundary and
one past, the exact tick endpoints and forbidden forms, every fixed value against
an independently written expectation, valid smaller profiles and refused ones,
the behavior selection's cadence rules and numeric boundaries, the boot checkpoint (see above), the request adapter (see above), the raw-data provider (see above), the module coordinator (see above), the texture pipeline (see above), the scene schema (see above), the authoring facade (see above), the session coordinator (see above), the session controls (see above), and this package's dependency and import boundary.
