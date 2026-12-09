-- | Managed rendering resources and the scoped recorder above the roots and
-- the generations (VK-11): the renderer-facing boundary of D-26, P-1 and
-- D-28.
--
-- A renderer never holds a native handle. It holds opaque managed handles —
-- a 'PipelineLayout', a 'Pipeline', a frame slot's 'FrameStorage', a
-- 'Readback' buffer — each naming one generation of one managed resource by
-- the GPU model's 'ResourceId', and it records through a 'Recorder' that
-- 'recordFrame' lends it for one consumer action. Every native call goes
-- through an open native layer, 'RecordingOps', whose production form is
-- "Hetoimasia.GPU.Vulkan.Native.Recording.Vulkan"; the headless examples
-- supply a stand-in.
--
-- = Retention
--
-- Every recording operation first validates the calling thread, the handles
-- it names, the frame's generation and the recorder's state, and then
-- registers the exact resource generations it references — its own and the
-- transitive dependencies of the binding, such as a pipeline's layout — as
-- recorded references of the batch in the model ('extendBatch'), before the
-- native call that could capture them. A refusal at any of those steps makes
-- no native call. The union is taken per operation, so a subject used by
-- several commands, or reached through several bindings, is retained once. A
-- batch never looks a resource up again: a replacement published after
-- recording leaves the batch naming the generation it recorded, and a
-- released handle, or one whose generation was replaced, records nothing more.
--
-- = Batches
--
-- 'recordFrame' reserves one batch in the model against an acquired frame,
-- retaining the frame's swapchain generation and its frame slot's storage,
-- begins that storage's command buffer, runs the consumer exactly once, and
-- seals the batch. Each frame slot has one storage and one live batch at a
-- time. A consumer that raises, a cancellation, or rendering left open leaves
-- the batch partial: its commands and every reference it took stay owned, it
-- can never be submitted, and only 'discardBatch' or 'resetFrameRecorder'
-- ends it. Both invalidate the native commands first — the storage's pool is
-- reset — and only then discharge the batch's own references in the model; an
-- invalidation that raised retains everything, the session fails with
-- 'CleanupFailed', and 'BatchInvalidationFailed' is raised. Neither settles
-- any acquisition or presentation obligation of the frame.
--
-- A frame-less batch (GRS-12) is recorded the same way, through the frames'
-- scope ('Hetoimasia.GPU.Vulkan.Native.Frames.recordFramelessIn'), into the
-- storage of a frame-less slot of the session, with no swapchain image: every
-- command that needs one is refused, and it renders into a managed color
-- target instead. Its 'BatchTicket' reports it pending,
-- complete, discarded or lost; 'readTicket' reads it from any thread, and
-- 'awaitTicket' waits for it with a deadline anywhere but the graphics
-- owner's thread. A discard settles it as discarded.
--
-- = Offscreen color targets
--
-- GRS-5 renders into a managed 'ColorTarget' image, in a frame batch or a
-- frame-less one: 'beginRenderingInto' begins a pass with the target's owned
-- view as its one color attachment, cleared across its whole extent, either
-- keeping its color-attachment use ('ClearTarget') or transitioning it from
-- undefined ('ClearFromUndefined'), which initializes a new target. The open
-- pass's attachment governs the pipeline, viewport and scissor checks, and a
-- draw checks them again against it. 'copyTargetToReadback' copies a target
-- the consumer moved to its 'TransferRead' use whole into a readback buffer,
-- four bytes a pixel in the target's own byte order, tightly packed and
-- unconverted, readable once the copying batch's submission has completed.
-- 'copyTargetToTexture' copies mip level 0 of a 'ColorTarget' in
-- 'TransferRead' into mip level 0 of a matching single-mip 'TextureImage' in
-- 'TransferWrite' on the GPU, with no CPU readback or host wait, so a later
-- pass in the same batch can sample it once both images return to rest.
--
-- = Depth attachments (GRS-10)
--
-- A pass into a managed color target can take a managed 'DepthTarget' image of
-- the same extent as its depth attachment: 'beginRenderingWithDepth' clears it
-- to a value ('defaultDepthClear', 1.0, unless the 'DepthPass' names another)
-- under #335's rules, in its depth-attachment use, which it rests in, with its
-- own 'PassStart'. A pipeline declares the depth it renders with
-- ('createPipelineWithDepth', 'createDepthCheckedPipeline', 'PipelineDepth'):
-- the depth-only format of the attachment, whether it tests and writes depth,
-- and the comparison ('depthTested', less-or-equal). A pipeline is drawn only
-- in a pass whose depth attachment has exactly the format it declares, and one
-- that declares none only in a pass that has none, checked when it is bound and
-- again by every draw. The depth-only format the backend uses is the device's
-- first supported of 'depthFormatPreference', which 'selectDepthFormat' asks of
-- it; no format has a stencil aspect. Depth is Vulkan's convention (D-36):
-- clip-space Y points down and depth runs 0 to 1. Every refusal makes no native
-- call. 'clearDepthRect' clears the open pass's depth attachment to a value
-- within a rectangle of the render area, leaving depth outside it as it was, in
-- either kind of depth pass (R2D-17).
--
-- = Windowed depth (GRS-13)
--
-- A session can ask for a depth image with every swapchain generation of its
-- windows ('supplyRecordingWindowDepth', which the host calls when its
-- configuration asked for windowed depth). The generation's construction makes
-- it, of the generation's extent and in 'selectDepthFormat''s format, as an
-- ordinary managed 'DepthTarget' image, and releases it with the generation;
-- no handle releases it, and a recorded batch that used it keeps it until the
-- batch has completed. A frame of the generation takes it through
-- 'windowDepthOf', and 'beginFrameRenderingWithDepth' begins rendering into
-- the frame's image with it as the depth attachment, with the rules
-- 'beginRenderingWithDepth' has for a managed color target: the frames in
-- flight of the generation share the one image, and #335's boundary barriers
-- order them.
--
-- = Names and labels
--
-- When the roots offer naming ('readRootsInstrumentation'), every managed
-- resource's native objects are named from its 'ResourceId'
-- ("Hetoimasia.GPU.Vulkan.Native.Naming") — a frame storage's pool and command
-- buffer with the target and slot they serve too — once the model has issued
-- that identity and before the handle is returned, so no batch can reference
-- an unnamed object. A pipeline's two shader modules exist only while it is
-- built, before that identity is issued, so they are named, as each is created,
-- under the identity the model is about to issue — every model operation that
-- issues one is this owner's, so it is the one issued — and a module whose
-- name could not be set fails the pipeline's construction: the native layer
-- destroys what it made, and the reservation is given back. A naming call that raised releases the generation it was
-- naming, which the owner's disposal then destroys like any other released
-- generation, and re-raises: the handle is never returned, and a replacement
-- whose new generation could not be named leaves neither generation
-- recordable.
--
-- Recording on such a device brackets each batch, and each dynamic-rendering
-- pass inside it, in a command-buffer label naming the batch and the target and
-- generation of its frame: the batch's label opens right after its command
-- buffer begins and closes right before it ends, and a pass's label opens
-- right before rendering begins and closes right after it ends. Whatever else
-- happens, every label a batch opened is closed before 'recordFrame' returns or
-- raises — a consumer that raised, was cancelled, left rendering open or had a
-- command fail included — and a batch whose labels could not all be closed is
-- partial, never sealed, with the consumer's own failure, where there was one,
-- still the one raised. Without naming nothing is labelled, and recording and
-- sealing are otherwise unchanged. Label commands are recorded through the
-- native layer's 'opsRecord' like any other, and count as commands.
--
-- = Release and destruction
--
-- 'releaseManaged' ends a handle's logical use and its CPU use in the model
-- together: nothing can record through it, or read it, again. Batches that
-- already recorded it are untouched. 'disposeResources' destroys, on the
-- owner's thread, every released generation the model reports every hold of
-- ended — never a pipeline layout while a pipeline built over it remains — and
-- records each disposal with the model; a destruction that raised is
-- uncertain, never retried, and fails the session.
--
-- = Readback
--
-- A readback buffer is host-visible memory, mapped once. 'copyToReadback'
-- records the copy of the frame's image — which its generation must have made
-- a transfer source, as only generations built for a verification capture do
-- ("Hetoimasia.GPU.Vulkan.Native.Generations.newGenerationsCapturing"), and
-- which must already be in the transfer-source layout — and after it a buffer
-- barrier from the transfer write to the host read. Bytes are exposed only
-- with completion evidence: the batch that wrote them was recorded as
-- submitted ('noteBatchSubmitted'), and the buffer owes no recorded reference
-- and no submitted use. Its memory is the device allocator's
-- ("Hetoimasia.GPU.Vulkan.Native.Allocator"), under the readback usage, and
-- is charged as the allocator holds it: the buffer's own size is never
-- charged. Non-coherent memory is invalidated over the bytes read before they
-- are read, and flushed over the buffer after 'fillReadback' writes it, each
-- as a range of the buffer's own allocation that the allocator aligns. A
-- write while any batch or submission holds the buffer is refused.
--
-- = Buffers and images
--
-- 'createBuffer' and 'createImage' (GRS-2) make a 'Buffer' or an 'Image' of an
-- engine-defined kind, which fixes its usage flags and the memory usage its
-- allocation is made under ('bufferKindUse', 'imageKindUse'); a consumer never
-- passes raw flags. An image is described by its kind, format, extent and mip
-- levels, and is refused before anything is created — 'RefusedImageUnsupported'
-- naming both, or 'RefusedOutOfBounds' — if its kind does not take the format,
-- its description is empty or beyond its full mip chain, its format needs a
-- device feature the device was not created with, or the device does not
-- support it for the kind's use or at that size. Each image owns one view of
-- its whole resource, created, named and destroyed with it. Their memory is the
-- device allocator's, charged as its blocks; each reserves its objects — two
-- for a buffer, three for an image — and no bytes. Nothing writes a managed
-- buffer from the host yet; a batch records barriers over both (see
-- Ordering), and binds a vertex, index or instance buffer (see Drawing from
-- buffers). Disposal destroys an image's view, then the image, then its
-- allocation.
--
-- = Drawing from buffers (GRS-4)
--
-- A pipeline layout may declare push-constant ranges
-- ('createPipelineLayoutWith'), and a pipeline a vertex input
-- ('createPipelineWith'): bindings that advance per vertex or per instance
-- with a stride, and the attributes read from them. Each is validated against
-- the device's limits ('RecordingLimits') and Vulkan's rules before any native
-- call, and the pipeline keeps what it declares with its generation, so a
-- batch checks what it pushes, binds and draws against the pipeline it has
-- bound now. 'pushConstants' pushes bytes into the bound layout's declared
-- ranges. 'bindVertexBuffer' and 'bindIndexBuffer' bind data from a managed
-- buffer of a fitting kind, or from a region of the session's shared ring the
-- batch claimed; a bind is a use of the buffer under the ordering rules, and
-- the batch's first touch of a buffer — its entry barrier — cannot be inside
-- rendering. 'draw' and 'drawIndexed' draw instanced, and indexed and
-- instanced, once every binding the pipeline declares is bound with enough
-- data, at an offset its attributes can be read from, from a buffer still
-- recordable and still in the use it was bound in. An indexed draw bounds
-- per-vertex reads by the largest index in the ring region it reads, which
-- the batch can then no longer write, and refuses per-vertex reads through
-- index data the recording cannot read. Every bind retains exactly its
-- buffer's generation, or the ring's.
--
-- = Pipelines from checked shaders (GRS-16)
--
-- A pipeline over shaders compiled by the checked splices of
-- "Hetoimasia.GPU.Vulkan.Native.Shader" takes its push-constant ranges and its
-- vertex input from their descriptions: 'createPipelineLayoutFor' makes the
-- layout the descriptions need ('checkedRanges'), and 'createCheckedPipeline'
-- and 'replaceCheckedPipeline' refuse a layout that declares anything else,
-- and stages whose descriptions disagree, before any native call.
--
-- = The shared ring (GRS-4, D-33)
--
-- A session has at most one ring ('createRing'): a host-visible buffer of the
-- size the application configured, validated once ('validateRingSize') and
-- never clamped. While a batch records it claims regions ('claimRegion'),
-- aligned as asked and, on non-coherent memory, to the device's atom and
-- padded to it, and writes them ('writeClaim'), flushing what it wrote on
-- non-coherent memory; its submission makes the writes visible. A region is
-- the batch's until its submission completes or it is discarded or reset; a
-- claim that does not fit now is backpressure ('RingBudget'), and one larger
-- than the ring is refused for good. A claim's number is never reissued, so a
-- claim whose region was reclaimed is refused, not mistaken for the new one.
--
-- The ring is also a storage buffer (R2D-15): 'createRingWith' makes it with a
-- storage-table window, validated once ('validateStorageWindow'), as a tail of
-- that many bytes no claim uses, and the storage table's set 2
-- ("Hetoimasia.GPU.Vulkan.Native.TextureTable") lets a draw read a table the
-- batch wrote ('claimTable') at a dynamic offset.
--
-- = Ordering
--
-- 'transitionResource' (GRS-3) moves a managed buffer or image between the
-- uses of its kind within a batch, under the GPU model's pure ordering rules
-- ("Hetoimasia.GPU.Model.Access"); 'useScope' and 'useLayout' map each use
-- onto Vulkan's stages, accesses and layouts. Every resource rests, between
-- batches, in its kind's resting use. A batch's first touch of a resource
-- records an entry barrier out of that resting use, and its seal an exit
-- barrier back into it for every resource it touched — mechanical barriers no
-- consumer records, which on the one graphics queue chain each batch's
-- accesses to the batches submitted before it. Between them the consumer moves
-- a resource only by an explicit transition, from the use the batch left it
-- in: anything else is refused with no native call. A batch that leaves a
-- resource away from rest is refused its seal and left partial, as one that
-- leaves rendering open is; its exit barriers never stand in for a
-- transition the consumer omitted. A barrier that raised, at entry, in a
-- transition or at the seal, leaves the batch partial with every reference it
-- took, until a discard or reset invalidates it.
--
-- A new image awaits initialization. The first batch that touches it must
-- initialize it, by a transition from undefined contents; any other first
-- touch, or one by another batch before the initializing batch has been
-- submitted, is 'RefusedUninitialized'. Only a submission the queue accepted
-- publishes the initialization: recording, sealing, a fence reset, a no-effect
-- failure, an unknown effect, a discard and a reset never do, and a dropped
-- initializing batch leaves its image awaiting initialization again. Swapchain
-- images keep 'transitionImage' and 'supportedTransition' unchanged.
--
-- = State
--
-- The recording's state is three maps the 'Recording' holds, the shared ring
-- once it is made, and each recorder's own references. Module names below are relative to
-- @Hetoimasia.GPU.Vulkan.Native.Internal.Recording@, the package's private
-- implementation of this module, which clients cannot import.
--
-- +-------------------+--------------+------------------------------------+--------+-----------------------------+-----------------------------+
-- | State             | Owner        | Readers and writers                | Thread | Lifetime                    | Reset or disposal           |
-- +===================+==============+====================================+========+=============================+=============================+
-- | Managed records   | @State@,     | @Construction@ inserts, releases   | Owner  | Construction until the      | Removed once the model      |
-- |                   | which        | and replaces; @Recorder@,          |        | model records the disposal  | records it; kept uncertain  |
-- |                   | creates them | @Batches@ and @Readback@ advance a |        |                             |                             |
-- |                   |              | readback's contents; @Disposal@    |        |                             |                             |
-- |                   |              | advances and removes               |        |                             |                             |
-- +-------------------+--------------+------------------------------------+--------+-----------------------------+-----------------------------+
-- | Frame storages    | @State@,     | @Construction@ inserts;            | Owner  | As its managed record       | As its managed record       |
-- |                   | which        | @Disposal@ removes                 |        |                             |                             |
-- |                   | creates them |                                    |        |                             |                             |
-- +-------------------+--------------+------------------------------------+--------+-----------------------------+-----------------------------+
-- | Batch records     | @State@,     | @Recorder@'s 'recordFrame' inserts | Owner  | Recording until invalidated | Removed after the native    |
-- |                   | which        | and advances; @Batches@ advances,  |        |                             | invalidation returned       |
-- |                   | creates them | and removes on discard and reset;  |        |                             |                             |
-- |                   |              | @Disposal@ removes with a storage  |        |                             |                             |
-- +-------------------+--------------+------------------------------------+--------+-----------------------------+-----------------------------+
-- | The shared ring   | @State@,     | @Construction@'s 'createRing'      | Owner  | From 'createRing' until its | Its generation released by  |
-- | and its regions   | which        | makes it; @Recorder@ adds a        |        | buffer is disposed of;      | 'retireRecording', and the  |
-- |                   | creates it   | batch's claims, and reclaims those |        | each region from its claim  | ring forgotten with its     |
-- |                   |              | of completed batches for room;     |        | until its batch completes   | disposal; regions released  |
-- |                   |              | @Batches@ and @Disposal@ release a |        | or is invalidated           | with their batch's record   |
-- |                   |              | dropped batch's                    |        |                             |                             |
-- +-------------------+--------------+------------------------------------+--------+-----------------------------+-----------------------------+
-- | A recorder        | @Recorder@'s | The consumer, inside 'recordFrame' | Owner  | One consumer action         | Closed when the action ends |
-- |                   | 'recordFrame'|                                    |        |                             |                             |
-- +-------------------+--------------+------------------------------------+--------+-----------------------------+-----------------------------+
--
-- @Layer@ is the native layer's shape and holds no state. No other state
-- exists: no module keeps a registry, a worker or a ledger of its own.
--
-- Every operation belongs to the thread that created the 'Recording' — the
-- graphics owner — and any other thread is refused with 'RefusedNotOwner'.
module Hetoimasia.GPU.Vulkan.Native.Recording
  ( -- * The native layer
    RecordingOps (..)
  , PipelineRequest (..)
  , PipelineBlend (..)
  , PipelineShaders (..)
  , ReadbackAllocation (..)
  , NativeCommand (..)
  , ImageLayout (..)
  , ClearColor (..)
  , DepthClear (..)
  , Viewport (..)
  , Rect (..)
  , ImageQuery (..)
  , ImageLimits (..)
  , ViewRequest (..)
  , AccessScope (..)
  , BarrierObject (..)
  , RecordingLimits (..)
  , TableSampler (..)
  , tableSamplerIndex
  , tableSamplerBinding
  , tableTextureBinding
  , lookupBinding
  , storageBinding
  , SetLayoutRequest (..)
  , PoolRequest (..)
  , DescriptorWrite (..)

    -- * The recording
  , Recording
  , newRecording
  , Refusal (..)

    -- * Depth (GRS-10)
  , CompareOp (..)
  , compareOpCode
  , PipelineDepth (..)
  , depthTested
  , depthFormatPreference
  , selectDepthFormat
  , imageFormatOf
  , DepthPass (..)
  , clearedDepth
  , defaultDepthClear
  , createPipelineWithDepth
  , createDepthCheckedPipeline

    -- * Windowed depth (GRS-13)
  , supplyRecordingWindowDepth
  , windowDepthOf

    -- * Managed resources
  , PipelineLayout
  , Pipeline
  , FrameStorage
  , Readback
  , Managed (managedResource)
  , createPipelineLayout
  , createPipeline
  , replacePipeline
  , createFrameStorage
  , createReadback
  , releaseManaged

    -- * Buffers and images (GRS-2)
  , Buffer
  , BufferKind (..)
  , bufferKindUse
  , BufferDescription (..)
  , createBuffer
  , Image
  , ImageKind (..)
  , ImageUse (..)
  , imageKindUse
  , ImageFormat (..)
  , formatCode
  , formatNeedsCompressionBC
  , kindFormats
  , ImageDescription (..)
  , fullMipChain
  , FormatBlock (..)
  , formatBlock
  , levelExtent
  , levelRows
  , levelBytes
  , createImage

    -- * Ordering (GRS-3)
  , Ordered
  , ResourceUse (..)
  , TransitionSource (..)
  , bufferResourceKind
  , imageResourceKind
  , useScope
  , useLayout
  , transitionResource

    -- * Recording
  , Recorder
  , recorderBatch
  , recordFrame
  , transitionImage
  , supportedTransition
  , beginRendering
  , PassStart (..)
  , beginRenderingInto
  , beginRenderingWithDepth
  , beginFrameRenderingWithDepth
  , clearDepthRect
  , endRendering
  , bindPipeline
  , setViewport
  , setScissor
  , draw
  , copyToReadback
  , copyTargetToReadback
  , copyTargetToTexture
  , copyLevelToReadback
  , readbackBytesFor

    -- * Pipeline interfaces and drawing from buffers (GRS-4)
  , PushStage (..)
  , pushStageBit
  , PushConstantRange (..)
  , createPipelineLayoutWith
  , InputRate (..)
  , VertexFormat (..)
  , vertexFormatCode
  , vertexFormatBytes
  , vertexFormatComponentBytes
  , VertexBinding (..)
  , VertexAttribute (..)
  , VertexInput (..)
  , noVertexInput
  , createPipelineWith
  , replacePipelineWith
  , pushConstants
  , IndexType (..)
  , indexTypeBytes
  , BufferSource (..)
  , bindVertexBuffer
  , bindIndexBuffer
  , drawIndexed

    -- * Pipelines from checked shaders (GRS-16)
  , CheckedShader (..)
  , CheckedShaders (..)
  , checkedRanges
  , createPipelineLayoutFor
  , createCheckedPipeline
  , createBlendedCheckedPipeline
  , replaceCheckedPipeline

    -- * The shared ring (GRS-4)
  , RingSize
  , ringSizeBytes
  , RingSizeRefused (..)
  , validateRingSize
  , StorageWindow
  , storageWindowBytes
  , StorageWindowRefused (..)
  , validateStorageWindow
  , createRing
  , createRingWith
  , RingClaim
  , claimSize
  , claimRegion
  , writeClaim
  , ClaimRecord (..)
  , RingView (..)
  , readRing

    -- * Tickets (GRS-12)
  , BatchTicket
  , ticketBatch
  , TicketState (..)
  , readTicket
  , awaitTicket

    -- * Batches
  , discardBatch
  , resetFrameRecorder
  , noteBatchSubmitted

    -- * Readback
  , readReadback
  , fillReadback

    -- * Disposal
  , disposeResources
  , retireRecording

    -- * Observation
  , ManagedStanding (..)
  , ManagedView (..)
  , readManaged
  , BatchStanding (..)
  , BatchView (..)
  , readBatch
  , readBatches

    -- * Failures
  , BatchInvalidationFailed (..)
  , ResourceDestructionFailed (..)
  , ResourcesRetained (..)

    -- * Allocation recovery (VK-14)
  , AllocationNotRecovered (..)
  , RecoveryEnd (..)
  ) where

import Hetoimasia.GPU.Model.Access (ResourceUse (..), TransitionSource (..))
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.Batches (discardBatch, noteBatchSubmitted, resetFrameRecorder)
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.Construction
  ( createBuffer
  , createFrameStorage
  , createImage
  , createPipeline
  , createPipelineLayout
  , createPipelineLayoutWith
  , createPipelineWith
  , createPipelineWithDepth
  , createDepthCheckedPipeline
  , selectDepthFormat
  , imageFormatOf
  , createReadback
  , createRing
  , createRingWith
  , checkedRanges
  , createPipelineLayoutFor
  , createCheckedPipeline
  , createBlendedCheckedPipeline
  , replaceCheckedPipeline
  , releaseManaged
  , replacePipeline
  , replacePipelineWith
  )
import Hetoimasia.GPU.Vulkan.Native.Internal.Reclamation (AllocationNotRecovered (..), RecoveryEnd (..))
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.Disposal (disposeResources, newRecording, retireRecording)
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.Layer
  ( AccessScope (..)
  , BarrierObject (..)
  , DescriptorWrite (..)
  , PoolRequest (..)
  , SetLayoutRequest (..)
  , TableSampler (..)
  , lookupBinding
  , storageBinding
  , tableSamplerBinding
  , tableSamplerIndex
  , tableTextureBinding
  , BufferDescription (..)
  , BufferKind (..)
  , ClearColor (..)
  , CompareOp (..)
  , DepthClear (..)
  , PipelineDepth (..)
  , compareOpCode
  , depthFormatPreference
  , depthTested
  , ImageDescription (..)
  , ImageFormat (..)
  , ImageKind (..)
  , ImageLayout (..)
  , ImageLimits (..)
  , ImageQuery (..)
  , ImageUse (..)
  , IndexType (..)
  , InputRate (..)
  , PushConstantRange (..)
  , PushStage (..)
  , RecordingLimits (..)
  , VertexAttribute (..)
  , VertexBinding (..)
  , VertexFormat (..)
  , VertexInput (..)
  , ViewRequest (..)
  , indexTypeBytes
  , noVertexInput
  , pushStageBit
  , vertexFormatBytes
  , vertexFormatCode
  , vertexFormatComponentBytes
  , bufferKindUse
  , formatCode
  , formatNeedsCompressionBC
  , fullMipChain
  , FormatBlock (..)
  , formatBlock
  , levelBytes
  , levelExtent
  , levelRows
  , imageKindUse
  , kindFormats
  , NativeCommand (..)
  , PipelineRequest (..)
  , PipelineBlend (..)
  , PipelineShaders (..)
  , ReadbackAllocation (..)
  , RecordingOps (..)
  , Rect (..)
  , Viewport (..)
  , bufferResourceKind
  , imageResourceKind
  , supportedTransition
  , useLayout
  , useScope
  )
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.Readback (fillReadback, readReadback)
import Hetoimasia.GPU.Vulkan.Native.Shader.Interface (CheckedShader (..), CheckedShaders (..))
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.WindowDepth
  ( supplyRecordingWindowDepth
  , windowDepthOf
  )
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.Recorder
  ( Recorder
  , BufferSource (..)
  , DepthPass (..)
  , PassStart (..)
  , beginRendering
  , beginRenderingWithDepth
  , beginFrameRenderingWithDepth
  , bindIndexBuffer
  , bindVertexBuffer
  , claimRegion
  , drawIndexed
  , pushConstants
  , writeClaim
  , beginRenderingInto
  , bindPipeline
  , copyTargetToReadback
  , copyTargetToTexture
  , copyLevelToReadback
  , copyToReadback
  , defaultDepthClear
  , clearedDepth
  , clearDepthRect
  , draw
  , endRendering
  , readbackBytesFor
  , recordFrame
  , recorderBatch
  , setScissor
  , setViewport
  , transitionImage
  , transitionResource
  )
import Hetoimasia.GPU.Vulkan.Native.Internal.Recording.State
  ( BatchInvalidationFailed (..)
  , BatchStanding (..)
  , BatchTicket (ticketBatch)
  , BatchView (..)
  , Buffer
  , ClaimRecord (..)
  , FrameStorage
  , Image
  , Managed (managedResource)
  , ManagedStanding (..)
  , ManagedView (..)
  , Ordered
  , Pipeline
  , PipelineLayout
  , Readback
  , Recording
  , Refusal (..)
  , ResourceDestructionFailed (..)
  , ResourcesRetained (..)
  , RingClaim
  , RingSize
  , RingSizeRefused (..)
  , RingView (..)
  , StorageWindow
  , StorageWindowRefused (..)
  , TicketState (..)
  , awaitTicket
  , claimSize
  , readRing
  , ringSizeBytes
  , storageWindowBytes
  , validateRingSize
  , validateStorageWindow
  , readTicket
  , readBatch
  , readBatches
  , readManaged
  )
