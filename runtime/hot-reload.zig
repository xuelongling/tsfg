// SPDX-License-Identifier: MIT
//! R09 Production FunctionCell Hot-Reload Runtime, Epoch Reclamation, and
//! Explicit Transactional Module Reload (Zero Compiler Dependency).
//!
//! Top-level facade re-exporting all public R09 hot-reload symbols from
//! `runtime/hot-reload/`.
const types = @import("hot-reload/types.zig");
const manager = @import("hot-reload/manager.zig");

pub const HotReloadError = types.HotReloadError;
pub const Tier = types.Tier;
pub const FunctionKind = types.FunctionKind;
pub const NativeAbiKind = types.NativeAbiKind;
pub const TsfgVal = types.TsfgVal;
pub const TsfgHotNativeFn = types.TsfgHotNativeFn;
pub const HOT_CALL_CAP_ID = types.HOT_CALL_CAP_ID;
pub const R09RtCallbacks = types.R09RtCallbacks;
pub const NativeI32Fn = types.NativeI32Fn;
pub const AotModuleBindings = types.AotModuleBindings;
pub const NativePatchHandle = types.NativePatchHandle;
pub const OwnedBcModule = types.OwnedBcModule;
pub const SlotDescriptor = types.SlotDescriptor;
pub const WebTableSlotAllocator = types.WebTableSlotAllocator;
pub const globalWebTableSlots = types.globalWebTableSlots;
pub const cross_tier = @import("hot-reload/cross-tier.zig");
pub const SlotLease = types.SlotLease;
pub const FunctionContract = types.FunctionContract;
pub const ZERO_DIGEST = types.ZERO_DIGEST;
pub const HotClosure = types.HotClosure;
pub const StaticStateBlock = types.StaticStateBlock;
pub const SlotCopyMapping = types.SlotCopyMapping;
pub const SlotDefaultTyped = types.SlotDefaultTyped;
pub const ModuleReloadTx = types.ModuleReloadTx;
pub const BatchTier = types.BatchTier;
pub const BatchFnSpec = types.BatchFnSpec;
pub const BytecodeModuleBatchInput = types.BytecodeModuleBatchInput;
pub const StagedSlotSwap = types.StagedSlotSwap;
pub const EcsMigrationHook = types.EcsMigrationHook;
pub const BatchCommitStats = types.BatchCommitStats;
pub const StagedBatch = types.StagedBatch;
pub const CallOutcome = types.CallOutcome;
pub const ValCallOutcome = types.ValCallOutcome;
pub const RollbackOutcome = types.RollbackOutcome;
pub const ReclaimStats = types.ReclaimStats;
pub const FunctionCell = types.FunctionCell;
pub const HotReloadRuntime = manager.HotReloadRuntime;
pub const tpak_loader = @import("hot-reload/tpak-loader.zig");
pub const TpakManager = tpak_loader.TpakManager;
pub const TpakError = tpak_loader.TpakError;
pub const coroutine_migrate = @import("hot-reload/coroutine-migrate.zig");
pub const CoroReloadFallback = coroutine_migrate.CoroReloadFallback;
pub const CoroReloadMode = coroutine_migrate.CoroReloadMode;
pub const CoroReloadTier = coroutine_migrate.CoroReloadTier;
pub const CoroMigrationPlan = coroutine_migrate.CoroMigrationPlan;
pub const CoroFrameSlot = coroutine_migrate.CoroFrameSlot;
pub const CoroMigrationStats = coroutine_migrate.CoroMigrationStats;

test {
    _ = @import("hot-reload/types.zig");
    _ = @import("hot-reload/cross-tier.zig");
    _ = @import("hot-reload/publish-cell.zig");
    _ = @import("hot-reload/batch-publish.zig");
    _ = @import("hot-reload/dll-lifecycle.zig");
    _ = @import("hot-reload/reclaim.zig");
    _ = @import("hot-reload/schema-migrate.zig");
    _ = @import("hot-reload/coroutine-migrate.zig");
    _ = @import("hot-reload/tpak-loader.zig");
    _ = @import("hot-reload/manager.zig");
    _ = @import("hot-reload/tests-core.zig");
    _ = @import("hot-reload/tests-regressions.zig");
    _ = @import("hot-reload/tests-s5-batch.zig");
    _ = @import("hot-reload/tests-s12-tpak.zig");
}
