// SPDX-License-Identifier: MIT
//! R10 Production ECS Archetype/Chunk Column Storage, Persistent Work-Stealing Thread Pool,
//! Dynamic Schema-Driven SoA ECS World, Static Conflict-Graph Scheduler, and Batch SIMD
//! Query Interpreter (Zero Compiler Dependency).
//!
//! Top-level facade re-exporting all public ECS & job-system symbols from `runtime/ecs/`.
pub const legacy_world = @import("ecs/legacy-world.zig");
pub const archetype_storage = @import("ecs/archetype-storage.zig");
pub const tweak_tx = @import("ecs/tweak-tx.zig");
pub const work_stealing_pool = @import("ecs/work-stealing-pool.zig");
pub const isa_dispatch = @import("ecs/isa-dispatch.zig");
pub const query_filters = @import("ecs/query-filters.zig");
pub const command_buffer = @import("ecs/command-buffer.zig");
pub const query_engine = @import("ecs/query-engine.zig");
pub const coro_scheduler = @import("ecs/coro-scheduler.zig");
pub const fixed_blob_storage = @import("ecs/fixed-blob-storage.zig");
pub const lookup_api = @import("ecs/lookup-api.zig");
pub const relations_hierarchy = @import("ecs/relations-hierarchy.zig");
pub const event_bus = @import("ecs/event-bus.zig");
pub const stage_scheduler = @import("ecs/stage-scheduler.zig");
pub const prefab_loader = @import("ecs/prefab-loader.zig");
pub const world_snapshot_cow = @import("ecs/world-snapshot-cow.zig");
pub const replay_recorder = @import("ecs/replay-recorder.zig");
pub const net_delta_codec = @import("ecs/net-delta-codec.zig");
pub const accumulate_channel = @import("ecs/accumulate-channel.zig");
pub const spatial_grid = @import("ecs/spatial-grid.zig");
pub const static_bvh = @import("ecs/static-bvh.zig");
pub const spatial_builtins = @import("ecs/spatial-builtins.zig");

// Core types & legacy fixed-schema ECS world
pub const EcsError = legacy_world.EcsError;
pub const EntityHandle = legacy_world.EntityHandle;
pub const CompMask = legacy_world.CompMask;
pub const COMP_POS = legacy_world.COMP_POS;
pub const COMP_VEL = legacy_world.COMP_VEL;
pub const COMP_TAG = legacy_world.COMP_TAG;
pub const Position = legacy_world.Position;
pub const Velocity = legacy_world.Velocity;
pub const Tag = legacy_world.Tag;
pub const CHUNK_CAP = legacy_world.CHUNK_CAP;
pub const Chunk = legacy_world.Chunk;
pub const EcsWorld = legacy_world.EcsWorld;

// Dynamic schema-driven SoA ECS world
pub const ComponentFieldKind = archetype_storage.ComponentFieldKind;
pub const FieldValue = archetype_storage.FieldValue;
pub const ComponentFieldInit = archetype_storage.ComponentFieldInit;
pub const ComponentFieldSpec = archetype_storage.ComponentFieldSpec;
pub const ComponentSchema = archetype_storage.ComponentSchema;
pub const DynamicComponentDesc = archetype_storage.DynamicComponentDesc;
pub const DynamicColumn = archetype_storage.DynamicColumn;
pub const DynamicChunk = archetype_storage.DynamicChunk;
pub const DynamicEcsWorld = archetype_storage.DynamicEcsWorld;
pub const TweakRawValue = tweak_tx.TweakRawValue;
pub const ComponentFieldTweak = tweak_tx.ComponentFieldTweak;
pub const TweakTxStats = tweak_tx.TweakTxStats;
pub const tweakErrorCode = tweak_tx.tweakErrorCode;
pub const coerceTweakValue = tweak_tx.coerceTweakValue;

// Persistent work-stealing thread pool & job system
pub const DEFAULT_WORKER_SCRATCH_BYTES = work_stealing_pool.DEFAULT_WORKER_SCRATCH_BYTES;
pub const WorkerValueArena = work_stealing_pool.ValueArena;
pub const CancelToken = work_stealing_pool.CancelToken;
pub const JobStats = work_stealing_pool.JobStats;
pub const PersistentThreadPool = work_stealing_pool.PersistentThreadPool;
pub const WorkStealingJobSystem = work_stealing_pool.WorkStealingJobSystem;

// Batch SIMD query interpreter & static conflict-graph scheduler
pub const BatchExecOutcome = query_engine.BatchExecOutcome;
pub const runScalarIntegrateChunk = query_engine.runScalarIntegrateChunk;
pub const runBatchSimdIntegrateChunk = query_engine.runBatchSimdIntegrateChunk;
pub const runBatchSimdCheckedDivI32 = query_engine.runBatchSimdCheckedDivI32;
pub const AccessMode = query_engine.AccessMode;
pub const ColumnAccess = query_engine.ColumnAccess;
pub const FieldRef = query_engine.FieldRef;
pub const ChunkBatchOpKind = query_engine.ChunkBatchOpKind;
pub const ChunkBatchOp = query_engine.ChunkBatchOp;
pub const ChunkKernelCtx = query_engine.ChunkKernelCtx;
pub const ChunkCallbackFn = query_engine.ChunkCallbackFn;
pub const NativeScaleAdd1DFn = query_engine.NativeScaleAdd1DFn;
pub const NativeIntegrate2DFn = query_engine.NativeIntegrate2DFn;
pub const NativeGenericSoaFn = query_engine.NativeGenericSoaFn;
pub const SystemKernel = query_engine.SystemKernel;
pub const SystemDesc = query_engine.SystemDesc;
pub const SystemConflictEdge = query_engine.SystemConflictEdge;
pub const SystemSchedule = query_engine.SystemSchedule;
pub const ScheduleStats = query_engine.ScheduleStats;
pub const buildConflictGraphSchedule = query_engine.buildConflictGraphSchedule;
pub const executeChunkBatchOps = query_engine.executeChunkBatchOps;
pub const executeSchedule = query_engine.executeSchedule;

// E5 query filters, change-tick tracking, and deterministic CommandBuffer
pub const QueryFilter = query_filters.QueryFilter;
pub const FilteredQueryStats = query_filters.FilteredQueryStats;
pub const queryFilteredChunks = query_filters.queryFilteredChunks;
pub const SystemTickTracker = query_filters.SystemTickTracker;
pub const parseFilterComponentIdsJson = query_filters.parseFilterComponentIdsJson;
pub const PENDING_HANDLE_GENERATION = command_buffer.PENDING_HANDLE_GENERATION;
pub const CommandKey = command_buffer.CommandKey;
pub const CommandKind = command_buffer.CommandKind;
pub const ComponentPayload = command_buffer.ComponentPayload;
pub const CommandReplayStats = command_buffer.CommandReplayStats;
pub const WorkerCommandBuffer = command_buffer.WorkerCommandBuffer;
pub const ChunkCommandRecorder = command_buffer.ChunkCommandRecorder;
pub const WaveCommandQueue = command_buffer.WaveCommandQueue;
pub const computeWorldStateDigest = command_buffer.computeWorldStateDigest;
pub const formatDigestHex = command_buffer.formatDigestHex;
pub const countSoaPackedMismatches = command_buffer.countSoaPackedMismatches;

pub const IsaTier = isa_dispatch.IsaTier;
pub const DEFAULT_ISA_TIER = isa_dispatch.DEFAULT_ISA_TIER;
pub const IsaProbeResult = isa_dispatch.IsaProbeResult;
pub const ResolvedKernelSymbol = isa_dispatch.ResolvedKernelSymbol;
pub const DualIsaKernelPair = isa_dispatch.DualIsaKernelPair;
pub const probeHostIsa = isa_dispatch.probeHostIsa;
pub const detectHostIsa = isa_dispatch.detectHostIsa;
pub const activeIsa = isa_dispatch.activeIsa;
pub const refreshActiveIsa = isa_dispatch.refreshActiveIsa;
pub const selectIsaForEnv = isa_dispatch.selectIsaForEnv;
pub const resolveKernelSymbol = isa_dispatch.resolveKernelSymbol;
pub const resolveKernelSymbolForIsa = isa_dispatch.resolveKernelSymbolForIsa;

// Frame-driven stackless coroutine ABI & SoA/AoS ECS batch scheduler
pub const CORO_STATE_CREATED = coro_scheduler.STATE_CREATED;
pub const CORO_MAX_SUSPEND_STATE = coro_scheduler.MAX_SUSPEND_STATE;
pub const CORO_STATE_RUNNING = coro_scheduler.STATE_RUNNING;
pub const CORO_STATE_CANCELLED = coro_scheduler.STATE_CANCELLED;
pub const CORO_STATE_COMPLETED = coro_scheduler.STATE_COMPLETED;
pub const CORO_STATE_DONE = coro_scheduler.STATE_DONE;
pub const CORO_STATE_FAULTED = coro_scheduler.STATE_FAULTED;
pub const CoroWaitKind = coro_scheduler.WaitKind;
pub const YieldWait = coro_scheduler.YieldWait;
pub const CoroFrameHeader = coro_scheduler.CoroFrameHeader;
pub const CoroFrameLayout = coro_scheduler.CoroFrameLayout;
pub const CoroSignalEvent = coro_scheduler.SignalEvent;
pub const CoroBatch = coro_scheduler.CoroBatch;
pub const prefilterCoroReadyRows = coro_scheduler.prefilterReadyRows;
pub const prefilterCoroDynamicChunk = coro_scheduler.prefilterDynamicChunk;
pub const syncCoroDynamicChunkDirtyRows = coro_scheduler.syncDynamicChunkDirtyRows;

// Wave 2 ECS v3: fixed_blob, Lookup<Read/Write<T>>, Pair<Rel, Target> hierarchy,
// double-buffered events & observers, Res/ResMut & @stage scheduler, and .tprefab loader
pub const DEFAULT_BLOB_ALIGN = fixed_blob_storage.DEFAULT_BLOB_ALIGN;
pub const MAX_FLATTEN_FIXED_ARRAY_LEAVES = fixed_blob_storage.MAX_FLATTEN_FIXED_ARRAY_LEAVES;
pub const TaggedUnionColumnSpec = fixed_blob_storage.TaggedUnionColumnSpec;
pub const TaggedUnionValue = fixed_blob_storage.TaggedUnionValue;
pub const registerTaggedUnionComponent = fixed_blob_storage.registerTaggedUnionComponent;
pub const setTaggedUnionValue = fixed_blob_storage.setTaggedUnionValue;
pub const getTaggedUnionValue = fixed_blob_storage.getTaggedUnionValue;
pub const ReadLookup = lookup_api.ReadLookup;
pub const WriteLookup = lookup_api.WriteLookup;
pub const LookupAccess = lookup_api.LookupAccess;
pub const lookupTrapCode = lookup_api.lookupTrapCode;
pub const lookupTrapId = lookup_api.lookupTrapId;
pub const PairKey = relations_hierarchy.PairKey;
pub const REL_CHILD_OF = relations_hierarchy.REL_CHILD_OF;
pub const REL_PREFAB_OF = relations_hierarchy.REL_PREFAB_OF;
pub const packPair = relations_hierarchy.packPair;
pub const pairRelation = relations_hierarchy.pairRelation;
pub const pairTarget = relations_hierarchy.pairTarget;
pub const RelationStore = relations_hierarchy.RelationStore;
pub const DepthBuckets = relations_hierarchy.DepthBuckets;
pub const propagateHierarchy = relations_hierarchy.propagateHierarchy;
pub const despawnCascade = relations_hierarchy.despawnCascade;
pub const EventReaderCursor = event_bus.EventReaderCursor;
pub const EventSortKey = event_bus.EventSortKey;
pub const EventChannel = event_bus.EventChannel;
pub const RawEventChannel = event_bus.RawEventChannel;
pub const ObserverKind = event_bus.ObserverKind;
pub const ObserverRegistry = event_bus.ObserverRegistry;
pub const SYSTEM_CYCLE_DIAG_CODE = stage_scheduler.SYSTEM_CYCLE_DIAG_CODE;
pub const Stage = stage_scheduler.Stage;
pub const ResourceStore = stage_scheduler.ResourceStore;
pub const ResGuard = stage_scheduler.ResGuard;
pub const ResMutGuard = stage_scheduler.ResMutGuard;
pub const StageDiagnostic = stage_scheduler.StageDiagnostic;
pub const StageSystemDesc = stage_scheduler.StageSystemDesc;
pub const StageSchedule = stage_scheduler.StageSchedule;
pub const buildStageSchedule = stage_scheduler.buildStageSchedule;
pub const executeStagePipeline = stage_scheduler.executeStagePipeline;
pub const PREFAB_MAGIC = prefab_loader.PREFAB_MAGIC;
pub const PREFAB_VERSION = prefab_loader.PREFAB_VERSION;
pub const PrefabWriteSpec = prefab_loader.PrefabWriteSpec;
pub const PrefabLoadOptions = prefab_loader.PrefabLoadOptions;
pub const PrefabLoadResult = prefab_loader.PrefabLoadResult;
pub const writePrefab = prefab_loader.writePrefab;
pub const loadPrefab = prefab_loader.loadPrefab;

// Wave 3 P1-A: Paged CoW Rollback Snapshots & `@net_*` Bit-Delta Codec
pub const DIR_PAGE_SIZE = world_snapshot_cow.DIR_PAGE_SIZE;
pub const DEFAULT_SNAPSHOT_RING_CAP = world_snapshot_cow.DEFAULT_SNAPSHOT_RING_CAP;
pub const RollbackError = world_snapshot_cow.RollbackError;
pub const CompactEntityRecord = world_snapshot_cow.CompactEntityRecord;
pub const DirPage = world_snapshot_cow.DirPage;
pub const PagedEntityDirectory = world_snapshot_cow.PagedEntityDirectory;
pub const RollbackToken = world_snapshot_cow.RollbackToken;
pub const SnapshotStats = world_snapshot_cow.SnapshotStats;
pub const SnapshotRing = world_snapshot_cow.SnapshotRing;
pub const worldStateHash = world_snapshot_cow.worldStateHash;
pub const TREPLAY_MAGIC = replay_recorder.TREPLAY_MAGIC;
pub const TREPLAY_VERSION = replay_recorder.TREPLAY_VERSION;
pub const TREPLAY_HEADER_SIZE = replay_recorder.TREPLAY_HEADER_SIZE;
pub const TREPLAY_FLAG_HAS_BASE_SNAPSHOT = replay_recorder.TREPLAY_FLAG_HAS_BASE_SNAPSHOT;
pub const TREPLAY_FLAG_HAS_EVENTS = replay_recorder.TREPLAY_FLAG_HAS_EVENTS;
pub const TREPLAY_FLAG_HAS_DIGESTS = replay_recorder.TREPLAY_FLAG_HAS_DIGESTS;
pub const TREPLAY_FLAG_HAS_FULL_HIERARCHY = replay_recorder.TREPLAY_FLAG_HAS_FULL_HIERARCHY;
pub const DEFAULT_REPLAY_RING_CAP = replay_recorder.DEFAULT_REPLAY_RING_CAP;
pub const MAX_REPLAY_RING_CAP = replay_recorder.MAX_REPLAY_RING_CAP;
pub const ReplayDigestMode = replay_recorder.ReplayDigestMode;
pub const ReplayEventKind = replay_recorder.ReplayEventKind;
pub const ReplayError = replay_recorder.ReplayError;
pub const TReplayHeader = replay_recorder.TReplayHeader;
pub const ReplayEventInput = replay_recorder.ReplayEventInput;
pub const ReplayEvent = replay_recorder.ReplayEvent;
pub const EntityFieldDigest = replay_recorder.EntityFieldDigest;
pub const ColumnDigest = replay_recorder.ColumnDigest;
pub const SystemDigest = replay_recorder.SystemDigest;
pub const StageDigest = replay_recorder.StageDigest;
pub const FrameDigest = replay_recorder.FrameDigest;
pub const SystemCaptureSpec = replay_recorder.SystemCaptureSpec;
pub const StageCaptureSpec = replay_recorder.StageCaptureSpec;
pub const DigestDivergence = replay_recorder.DigestDivergence;
pub const ReplayTrace = replay_recorder.ReplayTrace;
pub const ReplayRing = replay_recorder.ReplayRing;
pub const captureColumnDigest = replay_recorder.captureColumnDigest;
pub const captureSystemDigest = replay_recorder.captureSystemDigest;
pub const captureFrameDigest = replay_recorder.captureFrameDigest;
pub const findFirstDivergentField = replay_recorder.findFirstDivergentField;
pub const encodeTReplay = replay_recorder.encodeTReplay;
pub const decodeTReplay = replay_recorder.decodeTReplay;
pub const writePerfettoJson = replay_recorder.writePerfettoJson;
pub const executeStagePipelineProfiled = stage_scheduler.executeStagePipelineProfiled;
pub const NetCodecError = net_delta_codec.NetCodecError;
pub const NetFieldKind = net_delta_codec.NetFieldKind;
pub const NetFieldSpec = net_delta_codec.NetFieldSpec;
pub const NetValue = net_delta_codec.NetValue;
pub const BitWriter = net_delta_codec.BitWriter;
pub const BitReader = net_delta_codec.BitReader;
pub const zigzagEncode = net_delta_codec.zigzagEncode;
pub const zigzagDecode = net_delta_codec.zigzagDecode;
pub const quantizeF64 = net_delta_codec.quantizeF64;
pub const dequantizeF64 = net_delta_codec.dequantizeF64;
pub const encodeField = net_delta_codec.encodeField;
pub const decodeField = net_delta_codec.decodeField;
pub const encodeRowDelta = net_delta_codec.encodeRowDelta;
pub const decodeRowDelta = net_delta_codec.decodeRowDelta;
pub const encodeChunkDelta = net_delta_codec.encodeChunkDelta;
pub const decodeChunkDelta = net_delta_codec.decodeChunkDelta;
pub const encodeDynamicColumnDelta = net_delta_codec.encodeDynamicColumnDelta;
pub const decodeDynamicColumnDelta = net_delta_codec.decodeDynamicColumnDelta;

test {
    _ = @import("ecs/isa-dispatch.zig");
    _ = @import("ecs/coro-scheduler.zig");
    _ = @import("ecs/fixed-blob-storage.zig");
    _ = @import("ecs/lookup-api.zig");
    _ = @import("ecs/relations-hierarchy.zig");
    _ = @import("ecs/event-bus.zig");
    _ = @import("ecs/stage-scheduler.zig");
    _ = @import("ecs/prefab-loader.zig");
    _ = @import("ecs/world-snapshot-cow.zig");
    _ = @import("ecs/replay-recorder.zig");
    _ = @import("ecs/net-delta-codec.zig");
    _ = @import("ecs/accumulate-channel.zig");
    _ = @import("ecs/spatial-grid.zig");
    _ = @import("ecs/static-bvh.zig");
    _ = @import("ecs/spatial-builtins.zig");
    _ = @import("ecs/tests.zig");
    _ = @import("ecs/tests-e5.zig");
}
