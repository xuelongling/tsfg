// SPDX-License-Identifier: MIT
// Unified R05 Zig VM top-level facade re-exporting public VM types, interpreter, and cross-tier bridge.

const std = @import("std");
pub const types = @import("vm/types.zig");
pub const predecode = @import("vm/predecode.zig");
pub const superinstructions = @import("vm/superinstructions.zig");
pub const dispatch_super = @import("vm/dispatch-super.zig");
pub const interpreter = @import("vm/interpreter.zig");
pub const eval_bridge = @import("vm/eval-bridge.zig");
pub const patch_manager = @import("vm/patch-manager.zig");
pub const dispatch_numeric = @import("vm/dispatch-numeric.zig");
pub const dispatch_objects = @import("vm/dispatch-objects.zig");
pub const dispatch_collections = @import("vm/dispatch-collections.zig");
pub const profiler_pgo = @import("vm/profiler-pgo.zig");
pub const dispatch_macro = @import("vm/dispatch-macro.zig");
pub const PgoProfiler = profiler_pgo.PgoProfiler;
pub const PgoProfile = profiler_pgo.PgoProfile;
pub const PgoDeoptState = profiler_pgo.PgoDeoptState;

pub const DIGEST_LEN = types.DIGEST_LEN;
pub const DigestBuf = types.DigestBuf;
pub const DEFAULT_REG_STACK_SLOTS = types.DEFAULT_REG_STACK_SLOTS;
pub const PatchTier = types.PatchTier;
pub const NativeAotCreateFn = types.NativeAotCreateFn;
pub const NativeAotDestroyFn = types.NativeAotDestroyFn;
pub const NativeAotTrapFn = types.NativeAotTrapFn;
pub const NativeAotHasExcFn = types.NativeAotHasExcFn;
pub const NativeAotTakeExcTagFn = types.NativeAotTakeExcTagFn;
pub const NativeAotTakeExcPayFn = types.NativeAotTakeExcPayFn;
pub const NativeAotClearCallStateFn = types.NativeAotClearCallStateFn;
pub const NativeAotStrMetaFn = types.NativeAotStrMetaFn;
pub const NativeAotModGlobalCountFn = types.NativeAotModGlobalCountFn;
pub const NativeAotGlobalCountFn = types.NativeAotGlobalCountFn;
pub const NativeAotGlobalIsInitFn = types.NativeAotGlobalIsInitFn;
pub const NativeAotGlobalGetTagFn = types.NativeAotGlobalGetTagFn;
pub const NativeAotGlobalGetPayFn = types.NativeAotGlobalGetPayFn;
pub const NativeAotGlobalSetFn = types.NativeAotGlobalSetFn;
pub const NativeAotStrLenFn = types.NativeAotStrLenFn;
pub const NativeAotStrGetU16Fn = types.NativeAotStrGetU16Fn;
pub const NativeAotStrFromU16Fn = types.NativeAotStrFromU16Fn;
pub const NativeGenericTypedFn = types.NativeGenericTypedFn;
pub const HotPatchError = types.HotPatchError;
pub const PatchContract = types.PatchContract;
pub const HotPatchEntry = types.HotPatchEntry;
pub const OwnedPatchMod = types.OwnedPatchMod;
pub const OwnedNativePatch = types.OwnedNativePatch;
pub const HotPatchSlot = types.HotPatchSlot;
pub const ValTag = types.ValTag;
pub const Op = types.Op;
pub const CANON_NAN_F64 = types.CANON_NAN_F64;
pub const CANON_NAN_F32 = types.CANON_NAN_F32;
pub const TypedVal = types.TypedVal;
pub const HotDispatchResult = types.HotDispatchResult;
pub const HotDispatchHook = types.HotDispatchHook;
pub const HostFnHook = types.HostFnHook;
pub const EcsColKind = types.EcsColKind;
pub const EcsColSlice = types.EcsColSlice;
pub const EcsChunkContext = types.EcsChunkContext;
pub const DebugBreakpoint = types.DebugBreakpoint;
pub const DebugLocalSnapshot = types.DebugLocalSnapshot;
pub const DebugPauseEvent = types.DebugPauseEvent;
pub const DebugHook = types.DebugHook;
pub const RequestLimits = types.RequestLimits;
pub const OutcomeStatus = types.OutcomeStatus;
pub const ExecutionOutcome = types.ExecutionOutcome;
pub const FieldInlineCache = types.FieldInlineCache;
pub const MethodInlineCache = types.MethodInlineCache;

pub const VmInstance = interpreter.VmInstance;
pub const eval_bytecode_with_inits = eval_bridge.eval_bytecode_with_inits;
pub const eval_bytecode_with_init = eval_bridge.eval_bytecode_with_init;
pub const eval_bytecode = eval_bridge.eval_bytecode;
pub const TierBridgeContext = eval_bridge.TierBridgeContext;
pub const NativeCallBridge = eval_bridge.NativeCallBridge;
pub const callNativeFromVm = eval_bridge.callNativeFromVm;
pub const invokeVmFromNativeArgs = eval_bridge.invokeVmFromNativeArgs;
pub const invokeVmFromNative = eval_bridge.invokeVmFromNative;
pub const PredecodedInst = predecode.PredecodedInst;
pub const PredecodeMemoryStats = predecode.PredecodeMemoryStats;
pub const FusionHistogram = predecode.FusionHistogram;

test {
    std.testing.refAllDecls(predecode);
    std.testing.refAllDecls(superinstructions);
    std.testing.refAllDecls(dispatch_super);
    std.testing.refAllDecls(@import("vm/dispatch-fast.zig"));
}
