// SPDX-License-Identifier: MIT
//! Core R09 Hot-Reload types, C-ABI value definitions, immutable `SlotDescriptor`,
//! `SlotLease`, `FunctionCell`, `StaticStateBlock`, `ModuleReloadTx`, and GC root state.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");

pub const HMODULE = platform.DynLibHandle;

pub const HotReloadError = error{
    FunctionNotFound,
    FunctionAlreadyRegistered,
    SignatureMismatch,
    EffectContractMismatch,
    CaptureLayoutMismatch,
    DataMigrationForbidden,
    StaleCodeVersion,
    PatchVerificationFailed,
    DllDigestMismatch,
    AbiHandshakeMismatch,
    TargetTripleMismatch,
    ArityMismatch,
    LibraryLoadFailed,
    SymbolNotFound,
    BytecodeVerificationFailed,
    NoRollbackHistory,
    VTableNotFound,
    VTableSlotOutOfBounds,
    ClosureNotFound,
    ReloadTxAlreadyActive,
    NoActiveReloadTx,
    ReloadTxNotStaged,
    InvalidMigrationEpoch,
    MigrationTransformFailed,
    ExecutionBusy,
    EmptyBatch,
    DuplicateBatchFunction,
    SchemaMigrationFailed,
    InvalidBatchDescriptor,
    RuntimeStopped,
    CapabilityDenied,
    OutOfMemory,
};

pub const Tier = enum(u8) {
    bytecode = 0,
    native = 1,
};

pub const FunctionKind = enum(u8) {
    function = 0,
    internal_helper = 1,
    method = 2,
    getter = 3,
    setter = 4,
    constructor = 5,
    static_method = 6,
    closure = 7,
    module_init = 8,
    ecs_system = 9,
    gpu_kernel = 10,

    pub fn parse(s: []const u8) FunctionKind {
        if (std.mem.eql(u8, s, "internal_helper") or std.mem.eql(u8, s, "helper")) return .internal_helper;
        if (std.mem.eql(u8, s, "method")) return .method;
        if (std.mem.eql(u8, s, "getter")) return .getter;
        if (std.mem.eql(u8, s, "setter")) return .setter;
        if (std.mem.eql(u8, s, "constructor")) return .constructor;
        if (std.mem.eql(u8, s, "static_method")) return .static_method;
        if (std.mem.eql(u8, s, "closure")) return .closure;
        if (std.mem.eql(u8, s, "module_init")) return .module_init;
        if (std.mem.eql(u8, s, "ecs_system")) return .ecs_system;
        if (std.mem.eql(u8, s, "gpu_kernel")) return .gpu_kernel;
        return .function;
    }
};

pub const NativeAbiKind = enum(u8) {
    none = 0,
    legacy_i32 = 1,
    unified_val = 2,
    aot_module_val = 3,
};

/// Frozen 16-byte C-ABI Value Representation (`include/tsfg_runtime.h`).
/// Matches `r05-bytecode.ValTag` 1:1 (0=undef, 1=null, 2=bool, 3=i32, 4=f64, 5=ref,
/// 6=closure, 7=array, 8=span, 9=string, 10=i64, 11=u32, 12=u64, 13=f32, 14=map, 15=set).
pub const TsfgVal = extern struct {
    tag: u16 = 0,
    flags: u16 = 0,
    aux: u32 = 0,
    payload: u64 = 0,

    pub fn undef() TsfgVal {
        return .{ .tag = 0 };
    }
    pub fn nullVal() TsfgVal {
        return .{ .tag = 1 };
    }
    pub fn fromBool(v: bool) TsfgVal {
        return .{ .tag = 2, .payload = if (v) 1 else 0 };
    }
    pub fn fromI32(v: i32) TsfgVal {
        return .{ .tag = 3, .payload = @as(u32, @bitCast(v)) };
    }
    pub fn fromF64(v: f64) TsfgVal {
        return .{ .tag = 4, .payload = @bitCast(v) };
    }
    pub fn fromF64Bits(bits: u64) TsfgVal {
        return .{ .tag = 4, .payload = bits };
    }
    pub fn fromObj(obj: *gc_mod.GcObject) TsfgVal {
        return .{ .tag = 5, .payload = @intFromPtr(obj) };
    }
    pub fn fromClosure(fn_id: u32, env_obj: ?*gc_mod.GcObject) TsfgVal {
        return .{ .tag = 6, .aux = fn_id, .payload = if (env_obj) |p| @intFromPtr(p) else 0 };
    }
    pub fn fromString(str_id: u64) TsfgVal {
        return .{ .tag = 9, .payload = str_id };
    }
    pub fn fromI64(v: i64) TsfgVal {
        return .{ .tag = 10, .payload = @bitCast(v) };
    }
    pub fn fromU32(v: u32) TsfgVal {
        return .{ .tag = 11, .payload = v };
    }
    pub fn fromU64(v: u64) TsfgVal {
        return .{ .tag = 12, .payload = v };
    }
    pub fn fromF32(v: f32) TsfgVal {
        return .{ .tag = 13, .payload = @as(u32, @bitCast(v)) };
    }
    pub fn fromF32Bits(bits: u32) TsfgVal {
        return .{ .tag = 13, .payload = bits };
    }

    pub fn asBool(self: TsfgVal) bool {
        return self.payload != 0;
    }
    pub fn asI32(self: TsfgVal) i32 {
        return @bitCast(@as(u32, @truncate(self.payload)));
    }
    pub fn asU32(self: TsfgVal) u32 {
        return @truncate(self.payload);
    }
    pub fn asI64(self: TsfgVal) i64 {
        return @bitCast(self.payload);
    }
    pub fn asF32(self: TsfgVal) f32 {
        return @bitCast(@as(u32, @truncate(self.payload)));
    }
    pub fn asF64(self: TsfgVal) f64 {
        return @bitCast(self.payload);
    }
    pub fn isManaged(self: TsfgVal) bool {
        return switch (self.tag) {
            5, 6, 7, 8, 9, 14, 15 => true,
            else => false,
        };
    }

    pub fn asObj(self: TsfgVal) ?*gc_mod.GcObject {
        if (!self.isManaged() or self.payload == 0) return null;
        const addr: usize = @intCast(self.payload);
        // Legacy pre-M2 VM string/array/span/closure table handles are small integer indices,
        // whereas real GenGc object pointers are page-above and @alignOf(GcObject)-aligned.
        if (addr < 0x10000 or (addr % @alignOf(gc_mod.GcObject)) != 0) return null;
        return @ptrFromInt(addr);
    }

    pub fn toTypedVal(self: TsfgVal) vm.TypedVal {
        const vt = std.enums.fromInt(bc.ValTag, @as(u8, @truncate(self.tag))) orelse .@"undefined";
        if (vt.isManagedRef()) {
            if (self.asObj()) |obj| {
                return .{ .tag = vt, .payload = obj.id, .obj_ptr = obj };
            }
            if (vt == .ref) return vm.TypedVal.nullVal();
            return .{ .tag = vt, .payload = self.payload, .obj_ptr = null };
        }
        return .{ .tag = vt, .payload = self.payload, .obj_ptr = null };
    }

    pub fn fromTypedVal(tv: vm.TypedVal) TsfgVal {
        if (tv.tag.isManagedRef()) {
            if (tv.obj_ptr) |obj| {
                return .{
                    .tag = @intFromEnum(tv.tag),
                    .flags = 0,
                    .aux = obj.aux_u32,
                    .payload = @intFromPtr(obj),
                };
            }
            if (tv.tag == .ref) return TsfgVal.nullVal();
            return .{ .tag = @intFromEnum(tv.tag), .payload = tv.payload };
        }
        return .{ .tag = @intFromEnum(tv.tag), .payload = tv.payload };
    }
};

comptime {
    if (@sizeOf(TsfgVal) != 16) @compileError("TsfgVal must be exactly 16 bytes");
    if (@offsetOf(TsfgVal, "tag") != 0) @compileError("TsfgVal.tag offset must be 0");
    if (@offsetOf(TsfgVal, "flags") != 2) @compileError("TsfgVal.flags offset must be 2");
    if (@offsetOf(TsfgVal, "aux") != 4) @compileError("TsfgVal.aux offset must be 4");
    if (@offsetOf(TsfgVal, "payload") != 8) @compileError("TsfgVal.payload offset must be 8");
}

/// Frozen unified native hot-patch ABI (`include/tsfg_runtime.h`).
/// Shares the exact `TsfgEngineHandle` (`GenGc` heap + `StaticStateBlock` + `HotReloadRuntime`).
/// Returns 0 on success, >0 on trap/managed exception.
pub const TsfgHotNativeFn = *const fn (
    eng: ?*anyopaque,
    env_obj: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: *TsfgVal,
) callconv(.c) i32;

/// Built-in capability ID registered for VM bytecode -> HotReloadRuntime cross-tier dispatch.
pub const HOT_CALL_CAP_ID: u32 = 0x54534647;

pub const R09RtCallbacks = extern struct {
    gc_alloc: *const fn (*anyopaque, u64, u64, u64) callconv(.c) ?*anyopaque,
    obj_read_scalar: *const fn (*anyopaque, ?*anyopaque, u64) callconv(.c) i64,
    obj_write_scalar: *const fn (*anyopaque, ?*anyopaque, u64, i64) callconv(.c) void,
    gc_safepoint: *const fn (*anyopaque, u64, u32, [*]u8, i32) callconv(.c) void,
    call_hot_i32: *const fn (*anyopaque, i32, i32) callconv(.c) i32,
    set_trap: *const fn (*anyopaque, i32) callconv(.c) void,
};

pub const NativeI32Fn = *const fn (*anyopaque, *const R09RtCallbacks, i32, i32) callconv(.c) i32;

/// Bound symbols for a compiled AOT module shared library (`tsfg_val_<sym>` + `tsfg_aot_*`).
pub const AotModuleBindings = struct {
    ctx: *anyopaque,
    entry_fn: vm.NativeGenericTypedFn,
    trap_fn: vm.NativeAotTrapFn,
    has_exc_fn: vm.NativeAotHasExcFn,
    take_exc_tag_fn: vm.NativeAotTakeExcTagFn,
    take_exc_pay_fn: vm.NativeAotTakeExcPayFn,
    clear_call_state_fn: vm.NativeAotClearCallStateFn,
    global_count_fn: ?vm.NativeAotGlobalCountFn = null,
    global_is_init_fn: ?vm.NativeAotGlobalIsInitFn = null,
    global_get_tag_fn: ?vm.NativeAotGlobalGetTagFn = null,
    global_get_pay_fn: ?vm.NativeAotGlobalGetPayFn = null,
    global_set_fn: ?vm.NativeAotGlobalSetFn = null,
    str_len_fn: vm.NativeAotStrLenFn,
    str_get_u16_fn: vm.NativeAotStrGetU16Fn,
    str_from_u16_fn: vm.NativeAotStrFromU16Fn,
};

/// SpinLock using atomics (portable across Zig 0.16 Windows without std.Thread.Mutex churn).
pub const SpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.state.store(0, .release);
    }
};

/// Reference-counted handle owning a loaded Patch DLL/SO + registered AOT GC stackmap ID +
/// optional AOT module context. Unloaded ONLY when `refcount` reaches 0 (meaning every owning
/// `SlotDescriptor` has been retired AND drained to `active_frames == 0`).
pub const NativePatchHandle = struct {
    handle: ?HMODULE,
    code_id: u64,
    code_version: u64,
    has_stackmap: bool,
    aot_ctx: ?*anyopaque = null,
    aot_destroy: ?vm.NativeAotDestroyFn = null,
    unloaded: bool = false,
    refcount: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    pub fn retain(self: *NativePatchHandle) void {
        _ = self.refcount.fetchAdd(1, .acq_rel);
    }

    pub fn unload(self: *NativePatchHandle, gc: *gc_mod.GenGc) bool {
        if (self.unloaded) return false;
        const had_dll = self.handle != null;
        if (self.has_stackmap) {
            gc.unregisterAotStackMap(self.code_id);
        }
        if (self.aot_ctx) |c| {
            if (self.aot_destroy) |df| df(c);
            self.aot_ctx = null;
        }
        if (self.handle) |h| {
            platform.closeLibrary(h);
            self.handle = null;
        }
        self.unloaded = true;
        return had_dll;
    }

    pub fn release(self: *NativePatchHandle, allocator: std.mem.Allocator, gc: *gc_mod.GenGc) bool {
        const prev = self.refcount.fetchSub(1, .acq_rel);
        if (prev == 1) {
            const unloaded_dll = self.unload(gc);
            allocator.destroy(self);
            return unloaded_dll;
        }
        return false;
    }
};

/// Reference-counted verified bytecode module owned by `HotReloadRuntime`.
pub const OwnedBcModule = struct {
    mod: bc.VerifiedModule,
    refcount: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    pub fn retain(self: *OwnedBcModule) void {
        _ = self.refcount.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *OwnedBcModule, allocator: std.mem.Allocator) void {
        const prev = self.refcount.fetchSub(1, .acq_rel);
        if (prev == 1) {
            self.mod.deinit();
            allocator.destroy(self);
        }
    }
};

/// Immutable published descriptor for one version of a FunctionCell.
/// Swapped atomically via a single pointer store so callers NEVER observe torn fields.
pub const SlotDescriptor = struct {
    function_id: u32,
    code_version: u64,
    tier: Tier,
    is_base: bool = false,
    kind: FunctionKind = .function,
    is_exported: bool = true,
    native_abi: NativeAbiKind = .none,
    signature_hash: [71]u8,
    effect_hash: [71]u8,
    capture_layout_hash: [71]u8,
    static_schema_hash: [71]u8,
    native_entry: ?NativeI32Fn = null,
    hot_native_entry: ?TsfgHotNativeFn = null,
    aot_native: ?AotModuleBindings = null,
    native_patch: ?*NativePatchHandle = null,
    bc_module: ?*const bc.VerifiedModule = null,
    bc_module_owned: ?*OwnedBcModule = null,
    bc_fn_id: [32]u8 = [_]u8{0} ** 32,
    bc_fn_idx: u32 = 0,
    /// Active `__indirect_function_table` slot index (`0` = none) on `wasm32-web`.
    web_table_slot: u32 = 0,
    active_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    retired_epoch: u64 = 0,
    retired: bool = false,

    pub fn serveTierName(self: *const SlotDescriptor) []const u8 {
        return switch (self.tier) {
            .bytecode => if (self.is_base) "base_bytecode" else "patch_bytecode",
            .native => "patch_native",
        };
    }

    pub fn destroyOwned(self: *SlotDescriptor, allocator: std.mem.Allocator, gc: *gc_mod.GenGc) bool {
        var unloaded_dll = false;
        if (self.native_patch) |np| {
            unloaded_dll = np.release(allocator, gc);
            self.native_patch = null;
        }
        if (self.bc_module_owned) |bm| {
            bm.release(allocator);
            self.bc_module_owned = null;
            self.bc_module = null;
        }
        allocator.destroy(self);
        return unloaded_dll;
    }
};

/// Free-list allocator managing retired `u32` `__indirect_function_table` slots on `wasm32-web`.
/// Returns `INVALID_SLOT` (`0xFFFF_FFFF`) when empty so JS `WebTableSlotManager` executes `table.grow(1)`
/// without overlapping static compiled function table indices.
pub const WebTableSlotAllocator = struct {
    pub const INVALID_SLOT: u32 = 0xFFFF_FFFF;

    lock: SpinLock = .{},
    free_list: std.ArrayListUnmanaged(u32) = .empty,
    retired_list: std.ArrayListUnmanaged(u32) = .empty,

    pub fn deinit(self: *WebTableSlotAllocator, allocator: std.mem.Allocator) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.free_list.deinit(allocator);
        self.retired_list.deinit(allocator);
    }

    pub fn allocSlot(self: *WebTableSlotAllocator) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.free_list.pop() orelse INVALID_SLOT;
    }

    pub fn freeSlot(self: *WebTableSlotAllocator, allocator: std.mem.Allocator, slot: u32) bool {
        if (slot == 0 or slot == INVALID_SLOT) return false;
        self.lock.lock();
        defer self.lock.unlock();
        for (self.free_list.items) |existing| {
            if (existing == slot) return true;
        }
        self.free_list.append(allocator, slot) catch return false;
        return true;
    }

    pub fn retireSlot(self: *WebTableSlotAllocator, allocator: std.mem.Allocator, slot: u32) bool {
        if (slot == 0 or slot == INVALID_SLOT) return false;
        self.lock.lock();
        defer self.lock.unlock();
        for (self.retired_list.items) |existing| {
            if (existing == slot) return true;
        }
        self.retired_list.append(allocator, slot) catch return false;
        return true;
    }

    /// Moves all retired slots into the free-list for reuse and returns the count reclaimed.
    /// Reserves capacity upfront so slots are NEVER silently dropped on OOM.
    pub fn reclaimRetiredSlots(self: *WebTableSlotAllocator, allocator: std.mem.Allocator) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.retired_list.items.len == 0) return 0;
        self.free_list.ensureUnusedCapacity(allocator, self.retired_list.items.len) catch return 0;
        var reclaimed: u32 = 0;
        while (self.retired_list.pop()) |slot| {
            var dup = false;
            for (self.free_list.items) |existing| {
                if (existing == slot) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                self.free_list.appendAssumeCapacity(slot);
            }
            reclaimed += 1;
        }
        return reclaimed;
    }
};

var g_unified_web_table_slots: WebTableSlotAllocator = .{};

/// Single unified process/instance-wide `__indirect_function_table` slot pool shared by
/// `reclaim.zig` (epoch-quiescent release) and `web-exports.zig` (`tsfg_web_table_*`).
pub fn globalWebTableSlots() *WebTableSlotAllocator {
    return &g_unified_web_table_slots;
}

/// Active execution lease pinning a `SlotDescriptor` across the entire call (or delayed call).
/// While ANY `SlotLease` is alive, `desc.active_frames > 0` and epoch reclamation WILL NOT
/// unload the native DLL or free the bytecode module or unregister AOT GC stackmaps.
pub const SlotLease = struct {
    desc: *SlotDescriptor,
    released: bool = false,

    pub fn release(self: *SlotLease) void {
        if (self.released) return;
        self.released = true;
        _ = self.desc.active_frames.fetchSub(1, .acq_rel);
    }

    pub fn codeVersion(self: SlotLease) u64 {
        return self.desc.code_version;
    }

    pub fn tier(self: SlotLease) Tier {
        return self.desc.tier;
    }
};

pub const FunctionContract = struct {
    signature_hash: []const u8,
    effect_hash: []const u8,
    capture_layout_hash: []const u8,
    static_schema_hash: []const u8,
};

pub const ZERO_DIGEST: [71]u8 = "sha256:0000000000000000000000000000000000000000000000000000000000000000".*;

pub fn copyDigest71(src: []const u8) HotReloadError![71]u8 {
    if (src.len != 71) return error.PatchVerificationFailed;
    var out: [71]u8 = undefined;
    @memcpy(&out, src);
    return out;
}

/// Closure value: stores stable `function_id` + either a generation-checked `ResourceHandle`
/// or GC-managed environment object pointer (relocated safely across moving minor GC).
/// NEVER stores raw native function pointers, so hot reload updates closure targets automatically.
pub const HotClosure = struct {
    function_id: u32,
    env_obj: ?*gc_mod.GcObject = null,
    env_handle: ?rt_mod.ResourceHandle = null,
    capture_layout_hash: [71]u8,
};

/// Move-safe pinned GC root holder for `HotReloadRuntime` so moving `HotReloadRuntime` by value
/// (e.g. during `TsfgEngine.create`) never invalidates the `GenGc` `HandleHook` pointer.
pub const HotRootState = struct {
    allocator: std.mem.Allocator,
    closures: std.ArrayListUnmanaged(HotClosure) = .empty,
    static_typed: std.ArrayListUnmanaged(TsfgVal) = .empty,

    pub fn visitRoots(ctx: *anyopaque, updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void, gc: *gc_mod.GenGc) gc_mod.GcError!void {
        const self: *HotRootState = @ptrCast(@alignCast(ctx));
        for (self.closures.items) |*cl| {
            if (cl.env_obj != null) {
                try updater(gc, &cl.env_obj);
            }
        }
        for (self.static_typed.items) |*sv| {
            if (sv.isManaged()) {
                if (sv.asObj()) |obj| {
                    var ptr: ?*gc_mod.GcObject = obj;
                    try updater(gc, &ptr);
                    sv.payload = if (ptr) |p| @intFromPtr(p) else 0;
                }
            }
        }
    }

    pub fn deinit(self: *HotRootState) void {
        self.closures.deinit(self.allocator);
        self.static_typed.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

/// Static module state block separated from function code, guarded by `static_schema_hash` & `epoch`.
pub const StaticStateBlock = struct {
    schema_hash: [71]u8,
    epoch: u64,
    values: []i64,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, schema_hash: []const u8, epoch: u64, initial: []const i64) HotReloadError!StaticStateBlock {
        const vals = allocator.dupe(i64, initial) catch return error.OutOfMemory;
        errdefer allocator.free(vals);
        return .{
            .schema_hash = try copyDigest71(schema_hash),
            .epoch = epoch,
            .values = vals,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *StaticStateBlock) void {
        self.allocator.free(self.values);
        self.* = undefined;
    }
};

pub const SlotCopyMapping = struct {
    from_slot: u32,
    to_slot: u32,
};

pub const SlotDefaultTyped = struct {
    slot: u32,
    value: vm.TypedVal,
};

/// Explicit transactional module reload for schema-breaking state migration.
pub const ModuleReloadTx = struct {
    from_epoch: u64,
    to_epoch: u64,
    new_schema_hash: [71]u8,
    staged_values: ?[]i64 = null,
    staged_vm_mod: ?*OwnedBcModule = null,
    staged_preserve: ?[]SlotCopyMapping = null,
    staged_defaults: ?[]SlotDefaultTyped = null,
    staged_init_fns: ?[]u32 = null,
    staged_tmeta_json: ?[]u8 = null,
    validated: bool = false,

    pub fn freeStaged(self: *ModuleReloadTx, allocator: std.mem.Allocator) void {
        if (self.staged_values) |sv| {
            allocator.free(sv);
            self.staged_values = null;
        }
        if (self.staged_vm_mod) |sm| {
            sm.release(allocator);
            self.staged_vm_mod = null;
        }
        if (self.staged_preserve) |sp| {
            allocator.free(sp);
            self.staged_preserve = null;
        }
        if (self.staged_defaults) |sd| {
            allocator.free(sd);
            self.staged_defaults = null;
        }
        if (self.staged_init_fns) |si| {
            allocator.free(si);
            self.staged_init_fns = null;
        }
        if (self.staged_tmeta_json) |tm| {
            allocator.free(tm);
            self.staged_tmeta_json = null;
        }
        self.validated = false;
    }
};

pub const CallOutcome = struct {
    status: rt_mod.BoundaryStatus,
    value: i32 = 0,
    code_version: u64 = 0,
    tier: Tier = .native,
    trap_code: i32 = 0,
};

pub const ValCallOutcome = struct {
    status: rt_mod.BoundaryStatus,
    value: TsfgVal = TsfgVal.undef(),
    code: []const u8 = "",
    code_version: u64 = 0,
    tier: Tier = .native,
    serve_tier: []const u8 = "patch_native",
    trap_code: i32 = 0,
    fuel_remaining: u64 = 0,
};

pub const RollbackOutcome = struct {
    function_id: u32,
    code_version: u64,
    tier: Tier,
    serve_tier: []const u8,
    reclaim: ReclaimStats,
};

pub const ReclaimStats = struct {
    reclaimed_descriptors: u64 = 0,
    unloaded_dlls: u64 = 0,
    deferred_active: u64 = 0,
    ecs_components_migrated: u32 = 0,
};

pub const FunctionCell = struct {
    function_id: u32,
    kind: FunctionKind = .function,
    is_exported: bool = true,
    name_buf: [128]u8 = [_]u8{0} ** 128,
    name_len: u8 = 0,
    current: std.atomic.Value(*SlotDescriptor),
    history: std.ArrayListUnmanaged(*SlotDescriptor) = .empty,

    pub fn setName(self: *FunctionCell, n: []const u8) void {
        const len: usize = @min(n.len, self.name_buf.len);
        @memcpy(self.name_buf[0..len], n[0..len]);
        self.name_len = @intCast(len);
    }

    pub fn name(self: *const FunctionCell) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

// ============================================================================
// Phase 3 S5: Atomic BatchReloadTx & Frame-End Quiescent Commit Types
// ============================================================================
pub const BatchTier = enum(u8) {
    bytecode = 0,
    native = 1,
};

pub const BatchFnSpec = struct {
    function_id: u32,
    patch_fn_idx: u32 = 0,
    bc_fn_id: ?[32]u8 = null,
    symbol_name: ?[:0]const u8 = null,
    native_entry: ?TsfgHotNativeFn = null,
    code_version: u64 = 0,
    contract: FunctionContract,
};

pub const BytecodeModuleBatchInput = struct {
    bytecode_bytes: []const u8,
    specs: []const BatchFnSpec,
};

pub const StagedSlotSwap = struct {
    function_id: u32,
    expected_old_version: u64,
    new_desc: *SlotDescriptor,
};

/// Optional ECS schema migration hook plugged in by `S6` (`runtime/ecs/schema-migrate.zig`)
/// or host embeddings to execute dual-layer `SoA+AoS` column migration atomically during
/// frame-end quiescent commit BEFORE function dispatch pointers flip.
pub const EcsMigrationHook = struct {
    ctx: ?*anyopaque = null,
    migrate_fn: *const fn (ctx: ?*anyopaque, batch_id: u64, tmeta_json: []const u8) HotReloadError!u32,
};

pub const BatchCommitStats = struct {
    batch_id: u64 = 0,
    epoch_before: u64 = 0,
    epoch_after: u64 = 0,
    functions_committed: u32 = 0,
    modules_committed: u32 = 0,
    ecs_components_migrated: u32 = 0,
    reclaimed_descriptors: u64 = 0,
    unloaded_dlls: u64 = 0,
    deferred_active: u64 = 0,
};

/// Pre-validated, self-contained atomic batch staged in `HotReloadRuntime.pending_batch`
/// until the host invokes frame-end quiescent commit (`commitPendingBatch`).
pub const StagedBatch = struct {
    batch_id: u64,
    tier: BatchTier,
    module_count: u32 = 1,
    swaps: []StagedSlotSwap,
    shared_bc_mods: []*OwnedBcModule = &.{},
    shared_native_patches: []*NativePatchHandle = &.{},
    tmeta_json: ?[]u8 = null,
    migration_hook_fn_ids: []u32 = &.{},

    /// Full teardown for an uncommitted / discarded / superseded batch (releases all staged descriptors + handles).
    pub fn deinit(self: *StagedBatch, allocator: std.mem.Allocator, gc: *gc_mod.GenGc) void {
        for (self.swaps) |sw| {
            _ = sw.new_desc.destroyOwned(allocator, gc);
        }
        allocator.free(self.swaps);
        for (self.shared_bc_mods) |bm| bm.release(allocator);
        if (self.shared_bc_mods.len > 0) allocator.free(self.shared_bc_mods);
        for (self.shared_native_patches) |np| _ = np.release(allocator, gc);
        if (self.shared_native_patches.len > 0) allocator.free(self.shared_native_patches);
        if (self.tmeta_json) |tm| allocator.free(tm);
        if (self.migration_hook_fn_ids.len > 0) allocator.free(self.migration_hook_fn_ids);
        allocator.destroy(self);
    }

    /// Post-commit teardown AFTER every `swaps[i].new_desc` has been transferred to live `FunctionCell`s.
    pub fn deinitAfterCommit(self: *StagedBatch, allocator: std.mem.Allocator, gc: *gc_mod.GenGc) void {
        allocator.free(self.swaps);
        for (self.shared_bc_mods) |bm| bm.release(allocator);
        if (self.shared_bc_mods.len > 0) allocator.free(self.shared_bc_mods);
        for (self.shared_native_patches) |np| _ = np.release(allocator, gc);
        if (self.shared_native_patches.len > 0) allocator.free(self.shared_native_patches);
        if (self.tmeta_json) |tm| allocator.free(tm);
        if (self.migration_hook_fn_ids.len > 0) allocator.free(self.migration_hook_fn_ids);
        allocator.destroy(self);
    }
};
