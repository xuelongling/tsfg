// SPDX-License-Identifier: MIT
//! R09 Production FunctionCell Hot-Reload Runtime, Epoch Reclamation, and
//! Explicit Transactional Module Reload (Zero Compiler Dependency).
//!
//! Guarantees:
//!   - Atomic single-pointer publication of immutable `SlotDescriptor` (callers
//!     NEVER observe mixed entry/tier/version/metadata).
//!   - Full-function `FunctionCell` dispatch for ALL function units (exported functions,
//!     non-exported internal helpers, class methods/overrides via vtable FunctionId,
//!     getters/setters, static methods, constructors, and live closures) across arbitrary
//!     typed signatures via frozen 16-byte C-ABI `TsfgVal` / `TsfgHotNativeFn`.
//!   - Strict 3-phase hot reload: Old Native DLL -> Verified R05 Bytecode -> New Native DLL
//!     across ALL 4 cross-tier directions (VM->VM, VM->Native, Native->VM, Native->Native)
//!     on ONE shared `R06Runtime` / `GenGc` heap and `StaticStateBlock`.
//!   - Active-frame & delayed-lease reference counting: old DLLs, bytecode modules, and AOT GC
//!     stackmaps are NEVER unregistered/unloaded until `active_frames == 0`.
//!   - Closures store `function_id` + GC env object (NEVER raw code addresses), automatically
//!     routing existing live closures to hot-reloaded bodies across moving minor GC.
//!   - Exact compatibility enforcement on `signature_hash`, Published Call Contract
//!     `effect_hash`, `capture_layout_hash`, and `static_schema_hash` (function-level
//!     patch ALWAYS rejects static schema change with `DataMigrationForbidden`).
//!   - Monotonic-version rollback to previous healthy descriptor version with immediate
//!     reclamation of discarded descriptors/DLLs once `active_frames == 0`.
//!   - Explicit transactional `ModuleReloadTx` (`begin` -> `stage` -> `validate` -> `commit` | `rollback`)
//!     for static state schema evolution.
const std = @import("std");
const r04_id = @import("r04-identity.zig");
const proto = @import("r04-protocols.zig");
const bc = @import("r05-bytecode.zig");
const vm = @import("r05-vm.zig");
const gc_mod = @import("r06-gen-gc.zig");
const rt_mod = @import("r06-runtime.zig");
const platform = @import("tsfg-platform.zig");

const HMODULE = platform.DynLibHandle;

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
    RuntimeStopped,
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
const SpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn lock(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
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
    active_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    retired_epoch: u64 = 0,
    retired: bool = false,

    pub fn serveTierName(self: *const SlotDescriptor) []const u8 {
        return switch (self.tier) {
            .bytecode => if (self.is_base) "base_bytecode" else "patch_bytecode",
            .native => "patch_native",
        };
    }

    fn destroyOwned(self: *SlotDescriptor, allocator: std.mem.Allocator, gc: *gc_mod.GenGc) bool {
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

fn copyDigest71(src: []const u8) HotReloadError![71]u8 {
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
const HotRootState = struct {
    allocator: std.mem.Allocator,
    closures: std.ArrayListUnmanaged(HotClosure) = .empty,
    static_typed: std.ArrayListUnmanaged(TsfgVal) = .empty,

    fn visitRoots(ctx: *anyopaque, updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void, gc: *gc_mod.GenGc) gc_mod.GcError!void {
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

    fn deinit(self: *HotRootState) void {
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
    validated: bool = false,

    fn freeStaged(self: *ModuleReloadTx, allocator: std.mem.Allocator) void {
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

const HostCallbackState = struct {
    table: *HotReloadRuntime,
    trap_code: i32 = 0,
    safepoints_hit: u32 = 0,
};

fn hrCbGcAlloc(raw: *anyopaque, type_id: u64, scalars: u64, edges: u64) callconv(.c) ?*anyopaque {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    const obj = st.table.rt.gc.alloc(type_id, .class_instance, @intCast(scalars), @intCast(edges)) catch {
        st.trap_code = 12;
        return null;
    };
    return obj;
}

fn hrCbObjReadScalar(_: *anyopaque, obj_raw: ?*anyopaque, field_idx: u64) callconv(.c) i64 {
    const obj: *gc_mod.GcObject = @ptrCast(@alignCast(obj_raw orelse return 0));
    return @bitCast(obj.scalars[@intCast(field_idx)]);
}

fn hrCbObjWriteScalar(_: *anyopaque, obj_raw: ?*anyopaque, field_idx: u64, val: i64) callconv(.c) void {
    const obj: *gc_mod.GcObject = @ptrCast(@alignCast(obj_raw orelse return));
    obj.scalars[@intCast(field_idx)] = @bitCast(val);
}

fn hrCbGcSafepoint(raw: *anyopaque, code_id: u64, pc_offset: u32, frame_ptr: [*]u8, frame_size: i32) callconv(.c) void {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    st.safepoints_hit += 1;
    const aligned_ptr: [*]align(8) u8 = @alignCast(frame_ptr);
    const frame_slice: []align(8) u8 = aligned_ptr[0..@intCast(frame_size)];
    st.table.rt.gc.collectAtAotSafepoint(code_id, pc_offset, frame_slice) catch {
        st.trap_code = 13;
        return;
    };
}

fn hrCbCallHotI32(raw: *anyopaque, cell_slot: i32, arg0: i32) callconv(.c) i32 {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    const fid: u32 = @intCast(cell_slot);
    const out = st.table.invokeI32(fid, arg0, 0) catch {
        st.trap_code = 7;
        return 0;
    };
    if (out.status != .ok) {
        st.trap_code = if (out.trap_code != 0) out.trap_code else 8;
        return 0;
    }
    return out.value;
}

fn hrCbSetTrap(raw: *anyopaque, code: i32) callconv(.c) void {
    const st: *HostCallbackState = @ptrCast(@alignCast(raw));
    if (st.trap_code == 0) st.trap_code = code;
}

const VmHotBridgeCtx = struct {
    hr: *HotReloadRuntime,
    vm_inst: ?*vm.VmInstance = null,
    pending_status: rt_mod.BoundaryStatus = .ok,
    pending_value: TsfgVal = TsfgVal.undef(),
    pending_code: []const u8 = "",
    pending_trap_code: i32 = 0,
};

fn vmHostCallHotCallback(ctx: *anyopaque, fn_id_i64: i64, arg0_i64: i64) i64 {
    const bctx: *VmHotBridgeCtx = @ptrCast(@alignCast(ctx));
    if (bctx.pending_status != .ok) {
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    }
    if (fn_id_i64 < 0) {
        bctx.pending_status = .trap;
        bctx.pending_code = "r09-invalid-function-id";
        bctx.pending_trap_code = 7;
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    }
    const fid: u32 = @intCast(fn_id_i64);
    const arg_val = TsfgVal.fromI32(@truncate(arg0_i64));
    const res = bctx.hr.invokeVal(fid, null, &.{arg_val}) catch |err| {
        bctx.pending_status = .trap;
        bctx.pending_code = @errorName(err);
        bctx.pending_trap_code = 7;
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    };
    if (res.status != .ok) {
        bctx.pending_status = res.status;
        bctx.pending_value = res.value;
        bctx.pending_code = res.code;
        bctx.pending_trap_code = if (res.trap_code != 0) res.trap_code else @intFromEnum(res.status);
        if (bctx.vm_inst) |v| v.failed = true;
        return 0;
    }
    return res.value.asI32();
}

/// Pre-M2 bridge allowing `attached_vm` intra-VM bytecode callers (`call_direct`) to
/// seamlessly dispatch into a `.unified_val` (`TsfgHotNativeFn`) FunctionCell with zero split-brain.
const HotValVmBridge = struct {
    hr: *HotReloadRuntime,
    fn_id: u32,
    last_trap: u32 = 0,
    has_exc: bool = false,
    last_exc_tag: u16 = 0,
    last_exc_pay: u64 = 0,
};

fn hotValVmBridgeInvoke(
    ctx_raw: *anyopaque,
    out_tag: *u16,
    out_pay: *u64,
    argc: u32,
    arg_tags: [*]const u16,
    arg_pays: [*]const u64,
) callconv(.c) void {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    br.last_trap = 0;
    br.has_exc = false;
    br.last_exc_tag = 0;
    br.last_exc_pay = 0;
    var vals: [64]TsfgVal = undefined;
    const n: usize = @min(@as(usize, argc), 64);
    for (0..n) |i| {
        vals[i] = .{ .tag = arg_tags[i], .payload = arg_pays[i] };
    }
    const res = br.hr.invokeVal(br.fn_id, null, vals[0..n]) catch {
        br.last_trap = 13;
        out_tag.* = 0;
        out_pay.* = 0;
        return;
    };
    if (res.status == .managed_exception) {
        br.has_exc = true;
        br.last_exc_tag = res.value.tag;
        br.last_exc_pay = res.value.payload;
        out_tag.* = 0;
        out_pay.* = 0;
        return;
    }
    if (res.status != .ok) {
        br.last_trap = if (res.trap_code > 0) @intCast(res.trap_code) else 13;
        out_tag.* = 0;
        out_pay.* = 0;
        return;
    }
    out_tag.* = res.value.tag;
    out_pay.* = res.value.payload;
}

fn hotValVmBridgeTrap(ctx_raw: *const anyopaque) callconv(.c) u32 {
    const br: *const HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    return br.last_trap;
}

fn hotValVmBridgeHasExc(ctx_raw: *const anyopaque) callconv(.c) i32 {
    const br: *const HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    return if (br.has_exc) 1 else 0;
}

fn hotValVmBridgeTakeExcTag(ctx_raw: *const anyopaque) callconv(.c) u16 {
    const br: *const HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    return br.last_exc_tag;
}

fn hotValVmBridgeTakeExcPay(ctx_raw: *anyopaque) callconv(.c) u64 {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    br.has_exc = false;
    return br.last_exc_pay;
}

fn hotValVmBridgeClear(ctx_raw: *anyopaque, _: u64, _: u32) callconv(.c) void {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    br.last_trap = 0;
    br.has_exc = false;
    br.last_exc_tag = 0;
    br.last_exc_pay = 0;
}

fn hotValVmBridgeStrLen(_: *anyopaque, handle: u64) callconv(.c) u32 {
    if (handle == 0) return 0;
    const obj: *gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(handle)));
    if (obj.kind != .string_obj) return 0;
    return rt_mod.stringLenU16(obj);
}

fn hotValVmBridgeStrGetU16(_: *anyopaque, handle: u64, idx: u32) callconv(.c) u16 {
    if (handle == 0) return 0;
    const obj: *gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(handle)));
    if (obj.kind != .string_obj) return 0;
    return rt_mod.stringCharCodeAt(obj, idx) catch 0;
}

fn hotValVmBridgeStrFromU16(ctx_raw: *anyopaque, units: [*]const u16, len: u32) callconv(.c) u64 {
    const br: *HotValVmBridge = @ptrCast(@alignCast(ctx_raw));
    const slice: []const u16 = if (len == 0) &.{} else units[0..len];
    const obj = br.hr.rt.allocStringU16(slice) catch return 0;
    return @intFromPtr(obj);
}

/// Unified R09 Hot-Reload Runtime managing FunctionCells, VTable dispatch, Live Closures,
/// Epoch Reclamation, All 4 Cross-Tier Directions, and Explicit Transactional Module Reload.
pub const HotReloadRuntime = struct {
    allocator: std.mem.Allocator,
    rt: *rt_mod.R06Runtime,
    caps: rt_mod.CapabilityTable,
    roots: *HotRootState,
    cells: std.AutoHashMapUnmanaged(u32, *FunctionCell) = .empty,
    vtables: std.AutoHashMapUnmanaged(u64, []u32) = .empty,
    retired: std.ArrayListUnmanaged(*SlotDescriptor) = .empty,
    /// Owned migrated base modules (retained while closures in attached_vm may reference them).
    owned_migrated_mods: std.ArrayListUnmanaged(*OwnedBcModule) = .empty,
    /// Pre-M2 bridge contexts allowing attached_vm intra-VM calls to enter `.unified_val` cells.
    hot_val_bridges: std.AutoHashMapUnmanaged(u32, *HotValVmBridge) = .empty,
    static_state: StaticStateBlock,
    active_tx: ?ModuleReloadTx = null,
    publish_lock: SpinLock = .{},
    global_epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    next_code_id: u64 = 5000,
    max_rollback_depth: u32 = 0,
    /// Optional host engine handle passed as `eng` to `TsfgHotNativeFn` (defaults to `self`).
    engine_handle: ?*anyopaque = null,
    /// Optional shared-host C-ABI runtime function table bound into shared-host hot-patch DLLs.
    host_api: ?*const rt_mod.TsfgHostApi = null,
    /// Re-entrancy nesting counter for `.unified_val` native calls on `engine_handle`.
    unified_call_depth: u32 = 0,
    /// Owning `NativePatchHandle` of the currently executing `.unified_val` hot-patch DLL frame,
    /// retained by dynamically allocated post-start closures to prevent DLL-unload UAF.
    active_native_patch: ?*NativePatchHandle = null,
    next_dynamic_cell_id: u32 = 0x1000_0000,
    /// Optional attached `VmInstance` for `--serve` / `TsfgEngine` unified hot dispatch.
    /// Integration seam: pre-M2 `VmInstance.hot_slots` mirrors non-owning entry views from `cells`.
    attached_vm: ?*vm.VmInstance = null,
    attached_abi_hash: [71]u8 = ZERO_DIGEST,
    has_attached_abi: bool = false,
    stopped: bool = false,
    total_reclaimed: u64 = 0,
    total_dlls_unloaded: u64 = 0,
    total_publishes: u64 = 0,
    total_patches: u64 = 0,
    total_rejections: u64 = 0,
    total_rollbacks: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        rt: *rt_mod.R06Runtime,
        initial_schema_hash: []const u8,
        initial_static_values: []const i64,
    ) HotReloadError!HotReloadRuntime {
        const state = try StaticStateBlock.init(allocator, initial_schema_hash, 1, initial_static_values);
        errdefer {
            var tmp = state;
            tmp.deinit();
        }
        const roots = allocator.create(HotRootState) catch return error.OutOfMemory;
        errdefer allocator.destroy(roots);
        roots.* = .{ .allocator = allocator };
        rt.gc.registerHandleHook(.{
            .ctx = roots,
            .visit_fn = &HotRootState.visitRoots,
        }) catch return error.OutOfMemory;
        return .{
            .allocator = allocator,
            .rt = rt,
            .caps = rt_mod.CapabilityTable.init(allocator),
            .roots = roots,
            .static_state = state,
        };
    }

    pub fn stop(self: *HotReloadRuntime) void {
        self.publish_lock.lock();
        self.stopped = true;
        if (self.active_tx) |*tx| {
            tx.freeStaged(self.allocator);
            self.active_tx = null;
        }
        self.publish_lock.unlock();
        _ = self.reclaimRetired();
    }

    pub fn deinit(self: *HotReloadRuntime) void {
        self.stopped = true;
        self.rt.gc.unregisterHandleHook(self.roots);

        if (self.active_tx) |*tx| {
            tx.freeStaged(self.allocator);
            self.active_tx = null;
        }
        // Reclaim all retired descriptors & unload their DLLs
        for (self.retired.items) |desc| {
            if (desc.destroyOwned(self.allocator, &self.rt.gc)) {
                self.total_dlls_unloaded += 1;
            }
            self.total_reclaimed += 1;
        }
        self.retired.deinit(self.allocator);

        // Destroy all active cells, their rollback history, & unload remaining DLLs on exit
        var it = self.cells.valueIterator();
        while (it.next()) |cell_ptr| {
            const cell = cell_ptr.*;
            for (cell.history.items) |hdesc| {
                _ = hdesc.destroyOwned(self.allocator, &self.rt.gc);
            }
            cell.history.deinit(self.allocator);
            const desc = cell.current.load(.acquire);
            _ = desc.destroyOwned(self.allocator, &self.rt.gc);
            self.allocator.destroy(cell);
        }
        self.cells.deinit(self.allocator);

        var vt_it = self.vtables.valueIterator();
        while (vt_it.next()) |slots_ptr| {
            self.allocator.free(slots_ptr.*);
        }
        self.vtables.deinit(self.allocator);

        for (self.owned_migrated_mods.items) |om| {
            om.release(self.allocator);
        }
        self.owned_migrated_mods.deinit(self.allocator);

        var br_it = self.hot_val_bridges.valueIterator();
        while (br_it.next()) |bp| {
            self.allocator.destroy(bp.*);
        }
        self.hot_val_bridges.deinit(self.allocator);

        self.roots.deinit();
        self.caps.deinit();
        self.static_state.deinit();
    }

    pub fn setRollbackHistoryDepth(self: *HotReloadRuntime, depth: u32) void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        self.max_rollback_depth = depth;
    }

    pub fn setEngineHandle(self: *HotReloadRuntime, handle: ?*anyopaque) void {
        self.engine_handle = handle;
    }

    pub fn setHostApi(self: *HotReloadRuntime, api: ?*const rt_mod.TsfgHostApi) void {
        self.host_api = api;
    }

    /// Register (or deduplicate by `entry` pointer) a dynamically allocated native closure
    /// helper (e.g. post-start lambda inside a hot-patch DLL), retaining the currently active
    /// `NativePatchHandle` so the owning DLL is NEVER unloaded while any live closure references it.
    pub fn registerOrReuseDynamicHotNative(self: *HotReloadRuntime, entry: TsfgHotNativeFn) HotReloadError!u32 {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        // Deduplicate by raw function entry pointer among existing dynamic cells
        var it = self.cells.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= 0x1000_0000) {
                const cur = kv.value_ptr.*.current.load(.acquire);
                if (cur.tier == .native and cur.native_abi == .unified_val and cur.hot_native_entry == entry) {
                    return kv.key_ptr.*;
                }
            }
        }

        const id = self.next_dynamic_cell_id;
        self.next_dynamic_cell_id +%= 1;
        if (self.next_dynamic_cell_id < 0x1000_0000 or self.next_dynamic_cell_id >= 0x7FFF_0000) {
            self.next_dynamic_cell_id = 0x1000_0000;
        }

        const owned_np = self.active_native_patch;
        if (owned_np) |np| np.retain();
        errdefer if (owned_np) |np| {
            _ = np.release(self.allocator, &self.rt.gc);
        };

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = id,
            .code_version = 1,
            .tier = .native,
            .kind = .closure,
            .is_exported = false,
            .native_abi = .unified_val,
            .signature_hash = ZERO_DIGEST,
            .effect_hash = ZERO_DIGEST,
            .capture_layout_hash = ZERO_DIGEST,
            .static_schema_hash = self.static_state.schema_hash,
            .hot_native_entry = entry,
            .native_patch = owned_np,
        };
        try self.insertNewCellLocked(id, .closure, false, "", desc);
        return id;
    }

    pub fn registerDynamicHotNative(self: *HotReloadRuntime, function_id: u32, entry: TsfgHotNativeFn) HotReloadError!void {
        _ = function_id;
        _ = try self.registerOrReuseDynamicHotNative(entry);
    }

    fn findOwnedBcModuleLocked(self: *const HotReloadRuntime, mod_ptr: *const bc.VerifiedModule) ?*OwnedBcModule {
        var it = self.cells.iterator();
        while (it.next()) |kv| {
            const cell = kv.value_ptr.*;
            if (cell.current.load(.acquire).bc_module_owned) |bm| {
                if (&bm.mod == mod_ptr) return bm;
            }
            for (cell.history.items) |hd| {
                if (hd.bc_module_owned) |bm| {
                    if (&bm.mod == mod_ptr) return bm;
                }
            }
        }
        for (self.retired.items) |rd| {
            if (rd.bc_module_owned) |bm| {
                if (&bm.mod == mod_ptr) return bm;
            }
        }
        return null;
    }

    /// Register (or deduplicate by `(mod_ptr, local_fn_idx)`) a dynamically allocated
    /// `patch_bytecode` closure helper in the non-colliding `>= 0x1000_0000` cell namespace,
    /// retaining its owning `*OwnedBcModule` so cross-tier `patch_native -> patch_bytecode`
    /// closure calls NEVER collide with base cell IDs `0..N-1` or trigger UAF.
    pub fn registerOrReuseDynamicHotBytecode(
        self: *HotReloadRuntime,
        mod_ptr: *const bc.VerifiedModule,
        local_fn_idx: u32,
    ) HotReloadError!u32 {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (local_fn_idx >= mod_ptr.functions.len) return error.FunctionNotFound;

        var it = self.cells.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= 0x1000_0000) {
                const cur = kv.value_ptr.*.current.load(.acquire);
                if (cur.tier == .bytecode and cur.bc_module == mod_ptr and cur.bc_fn_idx == local_fn_idx) {
                    return kv.key_ptr.*;
                }
            }
        }

        const id = self.next_dynamic_cell_id;
        self.next_dynamic_cell_id +%= 1;
        if (self.next_dynamic_cell_id < 0x1000_0000 or self.next_dynamic_cell_id >= 0x7FFF_0000) {
            self.next_dynamic_cell_id = 0x1000_0000;
        }

        const owned_bm = self.findOwnedBcModuleLocked(mod_ptr);
        if (owned_bm) |bm| bm.retain();
        errdefer if (owned_bm) |bm| bm.release(self.allocator);

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = id,
            .code_version = mod_ptr.code_version,
            .tier = .bytecode,
            .is_base = false,
            .kind = .closure,
            .is_exported = false,
            .native_abi = .none,
            .signature_hash = ZERO_DIGEST,
            .effect_hash = ZERO_DIGEST,
            .capture_layout_hash = ZERO_DIGEST,
            .static_schema_hash = self.static_state.schema_hash,
            .bc_module = mod_ptr,
            .bc_module_owned = owned_bm,
            .bc_fn_id = mod_ptr.functions[local_fn_idx].function_id,
            .bc_fn_idx = local_fn_idx,
        };
        try self.insertNewCellLocked(id, .closure, false, "", desc);
        return id;
    }

    fn vmRegisterDynamicBcClosure(
        ctx: *anyopaque,
        mod_ptr: *const bc.VerifiedModule,
        local_fn_idx: u32,
    ) ?u32 {
        const self: *HotReloadRuntime = @ptrCast(@alignCast(ctx));
        return self.registerOrReuseDynamicHotBytecode(mod_ptr, local_fn_idx) catch null;
    }

    /// Zero-circular-import `VmInstance.HotDispatchHook` callback routing ALL `.unified_val`
    /// native hot cells (exported functions, internal helpers, class methods/getters/setters/statics,
    /// AND closures with `env_obj`!) plus out-of-range cells cleanly on ONE shared `GenGc` heap.
    fn vmHotDispatchHook(
        ctx: *anyopaque,
        vm_inst: *vm.VmInstance,
        cell_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const vm.TypedVal,
        is_explicit_hot: bool,
    ) vm.HotDispatchResult {
        _ = is_explicit_hot;
        const self: *HotReloadRuntime = @ptrCast(@alignCast(ctx));
        const cell = self.cells.get(cell_id) orelse return .{ .handled = false };
        if (cell_id < vm_inst.hot_slots.len) {
            const desc = cell.current.load(.acquire);
            // Bytecode cells and legacy standalone `.aot_module_val` cells run via `vm_inst.hot_slots`;
            // ALL `.unified_val` native cells dispatch directly on ONE shared `GenGc` heap!
            if (desc.tier == .bytecode or desc.native_abi == .aot_module_val) {
                return .{ .handled = false };
            }
        }
        var tv_args: [64]TsfgVal = undefined;
        const argc = @min(args.len, tv_args.len);
        for (0..argc) |i| {
            tv_args[i] = TsfgVal.fromTypedVal(args[i]);
        }
        var lease = self.acquireLease(cell_id) catch return .{ .handled = false };
        defer lease.release();
        if (vm_inst.depth >= vm_inst.limits.call_depth) {
            return .{ .handled = true, .trapped = true, .trap_code = "r01-t-depth" };
        }
        var call_limits = vm_inst.limits;
        call_limits.semantic_fuel = vm_inst.fuel;
        call_limits.call_depth = vm_inst.limits.call_depth - vm_inst.depth;
        const outcome = self.invokeWithLeaseVal(lease, env_obj, tv_args[0..argc], call_limits, null);
        return switch (outcome.status) {
            .ok => .{ .handled = true, .value = outcome.value.toTypedVal() },
            .managed_exception => .{ .handled = true, .threw = true, .exc_val = outcome.value.toTypedVal() },
            .trap, .execution_abort => .{
                .handled = true,
                .trapped = true,
                .trap_code = if (outcome.code.len > 0) outcome.code else "r01-t-native-trap",
            },
        };
    }

    pub fn detachVmInstance(self: *HotReloadRuntime) void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.attached_vm) |vm_inst| {
            vm_inst.hot_dispatch_hook = null;
            self.attached_vm = null;
        }
    }

    /// Attach a `VmInstance` to this `HotReloadRuntime` so `--serve` and `TsfgEngine`
    /// manage ALL exported functions, internal helpers, methods, and closures through `self.cells`.
    pub fn attachVmInstance(self: *HotReloadRuntime, vm_inst: *vm.VmInstance, abi_hash_opt: ?[]const u8) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (self.attached_vm) |prev_vm| {
            if (prev_vm != vm_inst) prev_vm.hot_dispatch_hook = null;
        }
        self.attached_vm = vm_inst;
        vm_inst.hot_dispatch_hook = .{
            .ctx = self,
            .dispatch_fn = &vmHotDispatchHook,
            .register_bc_closure_fn = &vmRegisterDynamicBcClosure,
        };
        if (abi_hash_opt) |ah| {
            if (ah.len == 71) {
                @memcpy(&self.attached_abi_hash, ah);
                self.has_attached_abi = true;
            }
        } else {
            self.attached_abi_hash = r04_id.formatDigest(vm_inst.mod.abi_hash);
            self.has_attached_abi = true;
        }
        // Sync static_state schema hash from module if still at default zero digest
        const mod_schema = r04_id.formatDigest(vm_inst.mod.static_schema_hash);
        if (std.mem.eql(u8, &self.static_state.schema_hash, &ZERO_DIGEST)) {
            self.static_state.schema_hash = mod_schema;
        }
        if (self.static_state.values.len != vm_inst.mod.global_count) {
            const new_vals = self.allocator.alloc(i64, vm_inst.mod.global_count) catch return error.OutOfMemory;
            @memset(new_vals, 0);
            self.allocator.free(self.static_state.values);
            self.static_state.values = new_vals;
        }
    }

    /// Mirror a non-owning dispatch view of `desc` into `attached_vm.hot_slots` (pre-M2 seam).
    /// `attached_vm` NEVER owns patch modules, DLL handles, or rollback history — `self` owns everything.
    fn mirrorToAttachedVmLocked(self: *HotReloadRuntime, function_id: u32, desc: *const SlotDescriptor) void {
        const vm_inst = self.attached_vm orelse return;
        if (function_id >= vm_inst.hot_slots.len) return;
        const slot = &vm_inst.hot_slots[function_id];
        if (desc.tier == .bytecode) {
            slot.current = .{
                .tier = if (desc.is_base) .base_bytecode else .patch_bytecode,
                .code_version = desc.code_version,
                .patch_mod = desc.bc_module,
                .patch_fn_idx = desc.bc_fn_idx,
            };
        } else if (desc.native_abi == .aot_module_val) {
            if (desc.aot_native) |aot| {
                slot.current = .{
                    .tier = .patch_native,
                    .code_version = desc.code_version,
                    .native_ctx = aot.ctx,
                    .native_fn = aot.entry_fn,
                    .native_trap = aot.trap_fn,
                    .native_has_exc = aot.has_exc_fn,
                    .native_take_exc_tag = aot.take_exc_tag_fn,
                    .native_take_exc_pay = aot.take_exc_pay_fn,
                    .native_clear_call_state = aot.clear_call_state_fn,
                    .native_global_count = aot.global_count_fn,
                    .native_global_is_init = aot.global_is_init_fn,
                    .native_global_get_tag = aot.global_get_tag_fn,
                    .native_global_get_pay = aot.global_get_pay_fn,
                    .native_global_set = aot.global_set_fn,
                    .native_str_len = aot.str_len_fn,
                    .native_str_get_u16 = aot.str_get_u16_fn,
                    .native_str_from_u16 = aot.str_from_u16_fn,
                };
            }
        } else if (desc.native_abi == .unified_val) {
            const br = self.hot_val_bridges.get(function_id) orelse blk: {
                const created = self.allocator.create(HotValVmBridge) catch return;
                created.* = .{ .hr = self, .fn_id = function_id };
                self.hot_val_bridges.put(self.allocator, function_id, created) catch {
                    self.allocator.destroy(created);
                    return;
                };
                break :blk created;
            };
            br.hr = self;
            br.fn_id = function_id;
            slot.current = .{
                .tier = .patch_native,
                .code_version = desc.code_version,
                .native_ctx = br,
                .native_fn = &hotValVmBridgeInvoke,
                .native_trap = &hotValVmBridgeTrap,
                .native_has_exc = &hotValVmBridgeHasExc,
                .native_take_exc_tag = &hotValVmBridgeTakeExcTag,
                .native_take_exc_pay = &hotValVmBridgeTakeExcPay,
                .native_clear_call_state = &hotValVmBridgeClear,
                .native_str_len = &hotValVmBridgeStrLen,
                .native_str_get_u16 = &hotValVmBridgeStrGetU16,
                .native_str_from_u16 = &hotValVmBridgeStrFromU16,
            };
        }
    }

    // ========================================================================
    // Static State Helpers (Shared Across VM & Native Tiers!)
    // ========================================================================
    pub fn getStaticI64(self: *const HotReloadRuntime, slot: usize) i64 {
        if (slot >= self.static_state.values.len) return 0;
        return self.static_state.values[slot];
    }

    pub fn setStaticI64(self: *HotReloadRuntime, slot: usize, val: i64) void {
        if (slot < self.static_state.values.len) {
            self.static_state.values[slot] = val;
        }
    }

    pub fn setStaticVal(self: *HotReloadRuntime, slot: usize, val: TsfgVal) HotReloadError!void {
        while (self.roots.static_typed.items.len <= slot) {
            self.roots.static_typed.append(self.allocator, TsfgVal.undef()) catch return error.OutOfMemory;
        }
        self.roots.static_typed.items[slot] = val;
    }

    pub fn getStaticVal(self: *const HotReloadRuntime, slot: usize) TsfgVal {
        if (slot >= self.roots.static_typed.items.len) return TsfgVal.undef();
        return self.roots.static_typed.items[slot];
    }

    // ========================================================================
    // Class VTable Registry (VTable slots map to FunctionId -> FunctionCell!)
    // ========================================================================
    pub fn registerClassVTable(self: *HotReloadRuntime, type_id: u64, slot_fn_ids: []const u32) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        const copy = self.allocator.dupe(u32, slot_fn_ids) catch return error.OutOfMemory;
        if (self.vtables.fetchRemove(type_id)) |old| {
            self.allocator.free(old.value);
        }
        self.vtables.put(self.allocator, type_id, copy) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
    }

    pub fn resolveVTableSlot(self: *HotReloadRuntime, type_id: u64, vtable_slot: u32) HotReloadError!u32 {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        const slots = self.vtables.get(type_id) orelse return error.VTableNotFound;
        if (vtable_slot >= slots.len) return error.VTableSlotOutOfBounds;
        return slots[vtable_slot];
    }

    // ========================================================================
    // GC-Rooted Closure Allocation & Invocation (NEVER stores code pointers!)
    // ========================================================================
    pub fn createClosure(
        self: *HotReloadRuntime,
        function_id: u32,
        env_obj: ?*gc_mod.GcObject,
        capture_layout_hash: []const u8,
    ) HotReloadError!u32 {
        const cap = try copyDigest71(capture_layout_hash);
        const cl = HotClosure{
            .function_id = function_id,
            .env_obj = env_obj,
            .env_handle = null,
            .capture_layout_hash = cap,
        };
        const id: u32 = @intCast(self.roots.closures.items.len);
        self.roots.closures.append(self.allocator, cl) catch return error.OutOfMemory;
        return id;
    }

    pub fn getClosureEnv(self: *const HotReloadRuntime, closure_id: u32) HotReloadError!?*gc_mod.GcObject {
        if (closure_id >= self.roots.closures.items.len) return error.ClosureNotFound;
        return self.roots.closures.items[closure_id].env_obj;
    }

    // ========================================================================
    // Lease Acquisition & Full Cross-Tier Invocation
    // ========================================================================
    /// Acquire an atomic, immutable `SlotLease` for `function_id`.
    /// Callers may hold this lease across delayed execution; the descriptor's
    /// native DLL / bytecode / GC stackmaps remain pinned until `lease.release()`.
    pub fn acquireLease(self: *HotReloadRuntime, function_id: u32) HotReloadError!SlotLease {
        self.publish_lock.lock();
        const cell = self.cells.get(function_id) orelse {
            self.publish_lock.unlock();
            return error.FunctionNotFound;
        };
        const desc = cell.current.load(.acquire);
        _ = desc.active_frames.fetchAdd(1, .acq_rel);
        self.publish_lock.unlock();
        return .{ .desc = desc };
    }

    fn mapAotTrapCode(code: u32) []const u8 {
        return switch (code) {
            1 => "r01-t-fuel",
            2 => "r01-t-depth",
            3 => "r01-t-divide-zero",
            4 => "r01-t-bounds",
            5 => "r01-t-borrow-conflict",
            6 => "r01-t-span-expired",
            7 => "r01-t-span-readonly",
            8 => "r01-t-span-escape",
            9 => "r01-t-undefined-numeric",
            10 => "r01-t-tdz",
            11 => "r01-t-narrow",
            13 => "r01-t-invalid-handle",
            14 => "r01-t-remainder-zero",
            15 => "r01-t-shift-count",
            16 => "r01-t-invalid-utf8",
            else => "r01-t-native-trap",
        };
    }

    fn marshalAotStringToVm(vm_inst: *vm.VmInstance, aot: AotModuleBindings, handle: u64) !vm.TypedVal {
        const slen = aot.str_len_fn(aot.ctx, handle);
        const buf = try vm_inst.rt.allocator.alloc(u16, slen);
        defer vm_inst.rt.allocator.free(buf);
        for (0..slen) |si| buf[si] = aot.str_get_u16_fn(aot.ctx, handle, @intCast(si));
        return try vm_inst.allocString(buf);
    }

    fn syncGlobalsFromAotModule(vm_inst: *vm.VmInstance, aot: AotModuleBindings) bool {
        const gcnt_fn = aot.global_count_fn orelse return true;
        const ginit_fn = aot.global_is_init_fn orelse return true;
        const gtag_fn = aot.global_get_tag_fn orelse return true;
        const gpay_fn = aot.global_get_pay_fn orelse return true;
        const ng = @min(@as(usize, gcnt_fn(aot.ctx)), vm_inst.globals.len);
        for (0..ng) |gi| {
            if (ginit_fn(aot.ctx, @intCast(gi)) == 0) continue;
            const nt = gtag_fn(aot.ctx, @intCast(gi));
            const np = gpay_fn(aot.ctx, @intCast(gi));
            if (nt == @intFromEnum(bc.ValTag.string)) {
                const sv = marshalAotStringToVm(vm_inst, aot, np) catch return false;
                vm_inst.globals[gi] = sv;
                vm_inst.global_init[gi] = true;
            } else if (std.enums.fromInt(bc.ValTag, @as(u8, @truncate(nt)))) |vt| {
                if (vt != .ref and vt != .array and vt != .span and vt != .closure) {
                    vm_inst.globals[gi] = .{ .tag = vt, .payload = np };
                    vm_inst.global_init[gi] = true;
                }
            }
        }
        return true;
    }

    /// Execute a pinned `.aot_module_val` `SlotDescriptor` directly (NEVER routing through
    /// mutable `vm_inst.hot_slots`), syncing persistent `attached_vm` globals & strings.
    fn invokeAotModuleDirect(
        self: *HotReloadRuntime,
        vm_inst: *vm.VmInstance,
        desc: *const SlotDescriptor,
        args: []const TsfgVal,
        limits: vm.RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ValCallOutcome {
        const aot = desc.aot_native orelse return .{
            .status = .execution_abort,
            .code = "r09-missing-aot-native",
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
            .trap_code = 97,
        };
        if (args.len > 32) {
            return .{
                .status = .trap,
                .code = "r09-native-abi-unsupported",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 13,
            };
        }

        aot.clear_call_state_fn(aot.ctx, limits.semantic_fuel, limits.call_depth);

        // Pre-sync persistent VM globals into AOT module context
        if (aot.global_count_fn) |gcnt_fn| {
            if (aot.global_set_fn) |gset_fn| {
                const ng = @min(@as(usize, gcnt_fn(aot.ctx)), vm_inst.globals.len);
                for (0..ng) |gi| {
                    if (!vm_inst.global_init[gi]) continue;
                    const gv = vm_inst.globals[gi];
                    if (gv.tag == .string) {
                        if (vm.VmInstance.getStringObj(gv)) |sobj| {
                            if (rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch null) |units| {
                                defer self.rt.allocator.free(units);
                                const nh = aot.str_from_u16_fn(aot.ctx, units.ptr, @intCast(units.len));
                                gset_fn(aot.ctx, @intCast(gi), @intFromEnum(bc.ValTag.string), nh);
                            }
                        }
                    } else if (gv.tag != .ref and gv.tag != .array and gv.tag != .span and gv.tag != .closure) {
                        gset_fn(aot.ctx, @intCast(gi), @intFromEnum(gv.tag), gv.payload);
                    }
                }
            }
        }

        var arg_tags: [32]u16 = [_]u16{0} ** 32;
        var arg_pays: [32]u64 = [_]u64{0} ** 32;
        for (0..args.len) |i| {
            if (args[i].tag == 5 or args[i].tag == 6 or args[i].tag == 7 or args[i].tag == 8) {
                return .{
                    .status = .trap,
                    .code = "r09-native-abi-unsupported",
                    .code_version = desc.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .trap_code = 13,
                };
            }
            arg_tags[i] = args[i].tag;
            if (args[i].tag == @intFromEnum(bc.ValTag.string)) {
                if (args[i].asObj()) |sobj| {
                    if (rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch null) |units| {
                        defer self.rt.allocator.free(units);
                        arg_pays[i] = aot.str_from_u16_fn(aot.ctx, units.ptr, @intCast(units.len));
                    } else {
                        arg_pays[i] = 0;
                    }
                } else {
                    arg_pays[i] = 0;
                }
            } else {
                arg_pays[i] = args[i].payload;
            }
        }

        var out_tag: u16 = 0;
        var out_pay: u64 = 0;
        aot.entry_fn(aot.ctx, &out_tag, &out_pay, @intCast(args.len), &arg_tags, &arg_pays);

        const native_tc = aot.trap_fn(aot.ctx);
        const native_has_exc = aot.has_exc_fn(aot.ctx) != 0;
        var exc_val = TsfgVal.undef();
        var exc_oom = false;
        var exc_unsupported = false;
        if (native_tc == 0 and native_has_exc) {
            const etag = aot.take_exc_tag_fn(aot.ctx);
            const epay = aot.take_exc_pay_fn(aot.ctx);
            if (etag == @intFromEnum(bc.ValTag.string)) {
                if (marshalAotStringToVm(vm_inst, aot, epay)) |sv| {
                    exc_val = TsfgVal.fromTypedVal(sv);
                } else |_| {
                    exc_oom = true;
                }
            } else if (etag == 5 or etag == 6 or etag == 7 or etag == 8) {
                exc_unsupported = true;
            } else {
                exc_val = .{ .tag = etag, .payload = epay };
            }
        }

        if (native_tc != 0 or native_has_exc) {
            aot.clear_call_state_fn(aot.ctx, limits.semantic_fuel, limits.call_depth);
        }
        if (!syncGlobalsFromAotModule(vm_inst, aot) or exc_oom) {
            return .{
                .status = .execution_abort,
                .code = "r05-execution-abort-oom",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 12,
            };
        }
        if (exc_unsupported) {
            return .{
                .status = .trap,
                .code = "r09-native-abi-unsupported",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 13,
            };
        }
        if (native_tc == 12) {
            return .{
                .status = .execution_abort,
                .code = "r05-execution-abort-oom",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 12,
            };
        }
        if (native_tc != 0) {
            return .{
                .status = .trap,
                .code = mapAotTrapCode(native_tc),
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = @intCast(native_tc),
            };
        }
        if (native_has_exc) {
            return .{
                .status = .managed_exception,
                .value = exc_val,
                .code = "r01-e-uncaught",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 1,
            };
        }

        if (out_tag == @intFromEnum(bc.ValTag.string)) {
            const sv = marshalAotStringToVm(vm_inst, aot, out_pay) catch {
                return .{
                    .status = .execution_abort,
                    .code = "r05-execution-abort-oom",
                    .code_version = desc.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .trap_code = 12,
                };
            };
            if (out_str_utf8) |dst_buf| {
                if (vm.VmInstance.getStringObj(sv)) |sobj| {
                    if (rt_mod.stringDecodeU16Alloc(vm_inst.rt.allocator, sobj) catch null) |units| {
                        defer vm_inst.rt.allocator.free(units);
                        const utf8 = std.unicode.utf16LeToUtf8Alloc(vm_inst.rt.allocator, units) catch null;
                        if (utf8) |u8s| {
                            defer vm_inst.rt.allocator.free(u8s);
                            dst_buf.appendSlice(vm_inst.rt.allocator, u8s) catch {};
                        }
                    }
                }
            }
            return .{
                .status = .ok,
                .value = TsfgVal.fromTypedVal(sv),
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
            };
        }
        if (out_tag == 5 or out_tag == 6 or out_tag == 7 or out_tag == 8) {
            return .{
                .status = .trap,
                .code = "r09-native-abi-unsupported",
                .code_version = desc.code_version,
                .tier = .native,
                .serve_tier = "patch_native",
                .trap_code = 13,
            };
        }
        return .{
            .status = .ok,
            .value = .{ .tag = out_tag, .payload = out_pay },
            .code_version = desc.code_version,
            .tier = .native,
            .serve_tier = "patch_native",
        };
    }

    /// Unified cross-tier execution supporting arbitrary `TsfgVal` arguments, `env_obj`
    /// closures, GC root pinning across moving minor GC (for ALL managed tags 5,6,7,8,9,14,15),
    /// direct execution of `lease.desc` (never bypassed via mutable `hot_slots`),
    /// all 4 cross-tier directions (`VM->VM`, `VM->Native`, `Native->VM`, `Native->Native`),
    /// trap/exception propagation, and optional VM `DebugHook`.
    pub fn invokeWithLeaseVal(
        self: *HotReloadRuntime,
        lease: SlotLease,
        env_obj: ?*gc_mod.GcObject,
        args: []const TsfgVal,
        limits: vm.RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ValCallOutcome {
        const desc = lease.desc;

        // Root `env_obj` and ALL managed `TsfgVal` arguments (tags 5,6,7,8,9,14,15) in `GenGc`!
        var root_slots: [65]gc_mod.RootSlot = [_]gc_mod.RootSlot{.{}} ** 65;
        const arg_root_count: usize = @min(args.len, 64);
        root_slots[0] = if (env_obj) |e| .{ .kind = .live_ref, .ptr = e } else .{ .kind = .scalar, .ptr = null };
        for (0..arg_root_count) |i| {
            if (args[i].isManaged()) {
                if (args[i].asObj()) |obj| {
                    root_slots[1 + i] = .{ .kind = .live_ref, .ptr = obj };
                }
            }
        }
        var root_frame = gc_mod.RootFrame{ .slots = root_slots[0 .. 1 + arg_root_count] };
        self.rt.gc.pushRootFrame(&root_frame);
        defer self.rt.gc.popRootFrame(&root_frame);

        if (desc.tier == .native) {
            switch (desc.native_abi) {
                .unified_val => {
                    const hot_fn = desc.hot_native_entry orelse return .{
                        .status = .execution_abort,
                        .code = "r09-missing-hot-native",
                        .code_version = desc.code_version,
                        .tier = .native,
                        .serve_tier = "patch_native",
                        .trap_code = 99,
                    };
                    var local_args: [64]TsfgVal = undefined;
                    const n = @min(args.len, 64);
                    for (0..n) |i| {
                        local_args[i] = args[i];
                        if (args[i].isManaged() and root_slots[1 + i].ptr != null) {
                            local_args[i].payload = @intFromPtr(root_slots[1 + i].ptr.?);
                        }
                    }

                    // Keep `local_args` managed payloads updated IN PLACE across minor GC during the native call!
                    const LocalArgsHook = struct {
                        slice: []TsfgVal,
                        fn visit(ctx: *anyopaque, updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void, gc: *gc_mod.GenGc) gc_mod.GcError!void {
                            const h: *@This() = @ptrCast(@alignCast(ctx));
                            for (h.slice) |*av| {
                                if (av.isManaged()) {
                                    if (av.asObj()) |o| {
                                        var p: ?*gc_mod.GcObject = o;
                                        try updater(gc, &p);
                                        av.payload = if (p) |np| @intFromPtr(np) else 0;
                                    }
                                }
                            }
                        }
                    };
                    var args_hook = LocalArgsHook{ .slice = local_args[0..n] };
                    const hooked = if (n > 0) blk: {
                        self.rt.gc.registerHandleHook(.{
                            .ctx = &args_hook,
                            .visit_fn = &LocalArgsHook.visit,
                        }) catch break :blk false;
                        break :blk true;
                    } else false;
                    defer if (hooked) self.rt.gc.unregisterHandleHook(&args_hook);

                    var out_val = TsfgVal.undef();
                    const eng_ptr: ?*anyopaque = self.engine_handle orelse @as(?*anyopaque, self);
                    const use_host_api = (self.host_api != null and self.engine_handle != null);
                    const is_outer_native = (self.unified_call_depth == 0);
                    var nested_prev_max_depth: u32 = 0;
                    var entered_nested_budget = false;
                    if (use_host_api) {
                        const api = self.host_api.?;
                        const eff_depth = if (limits.call_depth == 0) 64 else limits.call_depth;
                        if (is_outer_native) {
                            api.reset_call(eng_ptr, limits.semantic_fuel, eff_depth);
                        } else {
                            nested_prev_max_depth = api.enter_nested_budget(eng_ptr, limits.semantic_fuel, eff_depth);
                            entered_nested_budget = true;
                        }
                    }
                    defer if (entered_nested_budget) {
                        self.host_api.?.leave_nested_budget(eng_ptr, nested_prev_max_depth);
                    };
                    self.unified_call_depth += 1;
                    defer self.unified_call_depth -= 1;
                    const prev_np = self.active_native_patch;
                    self.active_native_patch = desc.native_patch;
                    defer self.active_native_patch = prev_np;

                    const rc = hot_fn(
                        eng_ptr,
                        if (root_slots[0].ptr) |p| @as(?*anyopaque, p) else null,
                        if (n > 0) &local_args else null,
                        @intCast(n),
                        &out_val,
                    );

                    var out_fuel: u64 = limits.semantic_fuel;
                    if (use_host_api) {
                        const api = self.host_api.?;
                        const remaining_fuel = api.get_fuel(eng_ptr);
                        out_fuel = remaining_fuel;
                        if (self.attached_vm) |vm_inst| {
                            if (vm_inst.depth > 0) vm_inst.fuel = remaining_fuel;
                        }
                        const tr = api.get_trap(eng_ptr);
                        const has_ex = api.has_exc(eng_ptr) != 0;
                        if (tr != 0) {
                            // ONLY reset outer AOT state when unwinding the outermost native frame!
                            // Resetting during nested re-entrant `Native -> VM -> Native` would zero
                            // `eng.aot.cur_depth` while an outer `tsfg_rt_call_hot` still holds `defer cur_depth -= 1`.
                            if (is_outer_native) {
                                api.reset_call(eng_ptr, remaining_fuel, if (limits.call_depth == 0) 64 else limits.call_depth);
                            }
                            if (tr == 12) {
                                return .{
                                    .status = .execution_abort,
                                    .code = "r05-execution-abort-oom",
                                    .code_version = desc.code_version,
                                    .tier = .native,
                                    .serve_tier = "patch_native",
                                    .trap_code = 12,
                                    .fuel_remaining = remaining_fuel,
                                };
                            }
                            return .{
                                .status = .trap,
                                .value = TsfgVal.undef(),
                                .code = mapAotTrapCode(@intCast(tr)),
                                .code_version = desc.code_version,
                                .tier = .native,
                                .serve_tier = "patch_native",
                                .trap_code = tr,
                                .fuel_remaining = remaining_fuel,
                            };
                        }
                        if (has_ex) {
                            const exc_v: TsfgVal = @bitCast(api.take_exc(eng_ptr));
                            return .{
                                .status = .managed_exception,
                                .value = exc_v,
                                .code = "r01-e-uncaught",
                                .code_version = desc.code_version,
                                .tier = .native,
                                .serve_tier = "patch_native",
                                .trap_code = 1,
                                .fuel_remaining = remaining_fuel,
                            };
                        }
                    }

                    if (rc != 0) {
                        return .{
                            .status = .trap,
                            .value = out_val,
                            .code = "r09-native-trap",
                            .code_version = desc.code_version,
                            .tier = .native,
                            .serve_tier = "patch_native",
                            .trap_code = rc,
                            .fuel_remaining = out_fuel,
                        };
                    }
                    if (out_val.tag == @intFromEnum(bc.ValTag.string)) {
                        if (out_str_utf8) |dst_buf| {
                            if (out_val.asObj()) |sobj| {
                                if (sobj.kind == .string_obj) {
                                    const utf8 = rt_mod.stringToLossyUtf8Alloc(self.rt.allocator, sobj) catch null;
                                    if (utf8) |u8s| {
                                        defer self.rt.allocator.free(u8s);
                                        dst_buf.appendSlice(self.rt.allocator, u8s) catch {};
                                    }
                                }
                            }
                        }
                    }
                    return .{
                        .status = .ok,
                        .value = out_val,
                        .code_version = desc.code_version,
                        .tier = .native,
                        .serve_tier = "patch_native",
                        .fuel_remaining = out_fuel,
                    };
                },
                .legacy_i32 => {
                    const a0: i32 = if (args.len > 0) args[0].asI32() else 0;
                    const a1: i32 = if (args.len > 1) args[1].asI32() else if (root_slots[0].ptr) |e| @intCast(@as(i64, @bitCast(e.scalars[0]))) else 0;
                    const leg = self.invokeLegacyNative(desc, a0, a1);
                    return .{
                        .status = leg.status,
                        .value = TsfgVal.fromI32(leg.value),
                        .code_version = leg.code_version,
                        .tier = .native,
                        .serve_tier = "patch_native",
                        .trap_code = leg.trap_code,
                    };
                },
                .aot_module_val => {
                    if (self.attached_vm) |vm_inst| {
                        return self.invokeAotModuleDirect(vm_inst, desc, args, limits, out_str_utf8);
                    }
                    return .{
                        .status = .execution_abort,
                        .code = "r09-no-attached-vm",
                        .code_version = desc.code_version,
                        .tier = .native,
                        .serve_tier = "patch_native",
                        .trap_code = 97,
                    };
                },
                .none => return .{
                    .status = .execution_abort,
                    .code = "r09-invalid-native-abi",
                    .code_version = desc.code_version,
                    .tier = .native,
                    .serve_tier = "patch_native",
                    .trap_code = 99,
                },
            }
        }

        // Bytecode tier execution: ALWAYS resolve target from `lease.desc`!
        const mod = desc.bc_module orelse return .{
            .status = .execution_abort,
            .code = "r09-missing-bytecode",
            .code_version = desc.code_version,
            .tier = .bytecode,
            .serve_tier = desc.serveTierName(),
            .trap_code = 98,
        };

        const fn_idx = mod.findFunctionIndex(desc.bc_fn_id) orelse return .{
            .status = .trap,
            .code = "r05-request-function",
            .code_version = desc.code_version,
            .tier = .bytecode,
            .serve_tier = desc.serveTierName(),
            .trap_code = 2,
        };
        const expected_params = mod.functions[fn_idx].param_count;

        var typed_args: [65]vm.TypedVal = undefined;
        var argc_out: usize = 0;
        const prepend_env = (root_slots[0].ptr != null and expected_params == args.len + 1);
        if (prepend_env) {
            typed_args[0] = vm.TypedVal.fromObj(root_slots[0].ptr.?);
            argc_out = 1;
        }
        const copy_n = @min(args.len, 64);
        for (0..copy_n) |i| {
            typed_args[argc_out] = args[i].toTypedVal();
            if (args[i].isManaged() and root_slots[1 + i].ptr != null) {
                typed_args[argc_out].obj_ptr = root_slots[1 + i].ptr;
                typed_args[argc_out].payload = root_slots[1 + i].ptr.?.id;
            }
            argc_out += 1;
        }
        const pass_n = @min(argc_out, expected_params);

        // When attached to a persistent `VmInstance`, execute directly via `lease.desc`'s pinned
        // `bc_module` + `bc_fn_idx` (temporarily pinning `hot_slots[fn_id]` when executing a
        // delayed lease so it NEVER executes a newer version published after `acquireLease`!).
        if (self.attached_vm) |vm_inst| {
            var bridge_ctx = VmHotBridgeCtx{ .hr = self, .vm_inst = vm_inst };
            var local_caps = rt_mod.CapabilityTable.init(self.allocator);
            defer local_caps.deinit();
            for (vm_inst.caps.grants.items) |g| {
                local_caps.grant(g.id, g.name, g.ctx, g.callback) catch {};
            }
            for (self.caps.grants.items) |g| {
                local_caps.grant(g.id, g.name, g.ctx, g.callback) catch {};
            }
            local_caps.grant(HOT_CALL_CAP_ID, "tsfg.call_hot", &bridge_ctx, &vmHostCallHotCallback) catch {};
            const saved_caps = vm_inst.caps;
            vm_inst.caps = &local_caps;
            defer vm_inst.caps = saved_caps;

            const was_reentrant = vm_inst.depth > 0;
            const res = if (desc.function_id < vm_inst.mod.functions.len and
                vm_inst.mod.functions[desc.function_id].param_count == expected_params and
                desc.function_id < vm_inst.hot_slots.len) blk: {
                const slot = &vm_inst.hot_slots[desc.function_id];
                const saved_entry = slot.current;
                const needs_pin = (saved_entry.tier == .patch_native) or
                    (saved_entry.patch_mod != desc.bc_module) or
                    (saved_entry.patch_fn_idx != desc.bc_fn_idx) or
                    (saved_entry.code_version != desc.code_version);
                if (needs_pin) {
                    slot.current = .{
                        .tier = if (desc.is_base) .base_bytecode else .patch_bytecode,
                        .code_version = desc.code_version,
                        .patch_mod = desc.bc_module,
                        .patch_fn_idx = desc.bc_fn_idx,
                    };
                }
                defer if (needs_pin) {
                    slot.current = saved_entry;
                };
                break :blk vm_inst.callFunctionReentrant(
                    vm_inst.mod.functions[desc.function_id].function_id,
                    typed_args[0..pass_n],
                    limits,
                    out_str_utf8,
                );
            } else vm_inst.callFunctionInModuleReentrant(
                mod,
                fn_idx,
                typed_args[0..pass_n],
                limits,
                out_str_utf8,
            );
            if (bridge_ctx.pending_status != .ok) {
                if (!was_reentrant) vm_inst.failed = false;
                return .{
                    .status = bridge_ctx.pending_status,
                    .value = bridge_ctx.pending_value,
                    .code = bridge_ctx.pending_code,
                    .code_version = desc.code_version,
                    .tier = .bytecode,
                    .serve_tier = desc.serveTierName(),
                    .trap_code = bridge_ctx.pending_trap_code,
                    .fuel_remaining = vm_inst.fuel,
                };
            }
            return mapVmOutcome(res, desc);
        }

        // Standalone bytecode execution with stack-managed `VmInstance` + `VmHotBridgeCtx` so
        // callee traps/exceptions/aborts halt `temp_vm` IMMEDIATELY at the next opcode boundary!
        var bridge_ctx = VmHotBridgeCtx{ .hr = self };
        var local_caps = rt_mod.CapabilityTable.init(self.allocator);
        defer local_caps.deinit();
        for (self.caps.grants.items) |g| {
            local_caps.grant(g.id, g.name, g.ctx, g.callback) catch {};
        }
        local_caps.grant(HOT_CALL_CAP_ID, "tsfg.call_hot", &bridge_ctx, &vmHostCallHotCallback) catch {};

        const temp_vm = vm.VmInstance.create(self.rt, mod, &local_caps, limits) catch {
            return .{
                .status = .execution_abort,
                .code = "r05-execution-abort-oom",
                .code_version = desc.code_version,
                .tier = .bytecode,
                .serve_tier = desc.serveTierName(),
                .trap_code = 12,
            };
        };
        defer temp_vm.destroy();
        bridge_ctx.vm_inst = temp_vm;

        const exec_res = temp_vm.callFunction(
            desc.bc_fn_id,
            typed_args[0..pass_n],
            limits,
            out_str_utf8,
        );
        if (bridge_ctx.pending_status != .ok) {
            return .{
                .status = bridge_ctx.pending_status,
                .value = bridge_ctx.pending_value,
                .code = bridge_ctx.pending_code,
                .code_version = desc.code_version,
                .tier = .bytecode,
                .serve_tier = desc.serveTierName(),
                .trap_code = bridge_ctx.pending_trap_code,
                .fuel_remaining = temp_vm.fuel,
            };
        }
        return mapVmOutcome(exec_res, desc);
    }

    fn mapVmOutcome(res: vm.ExecutionOutcome, desc: *const SlotDescriptor) ValCallOutcome {
        const st: rt_mod.BoundaryStatus = switch (res.status) {
            .ok => .ok,
            .managed_exception => .managed_exception,
            .trap => .trap,
            .execution_abort, .invalid_request => .execution_abort,
        };
        return .{
            .status = st,
            .value = if (st == .ok or st == .managed_exception) TsfgVal.fromTypedVal(res.value) else TsfgVal.undef(),
            .code = res.code,
            .code_version = desc.code_version,
            .tier = desc.tier,
            .serve_tier = desc.serveTierName(),
            .trap_code = if (st == .ok) 0 else 1,
            .fuel_remaining = res.fuel_remaining,
        };
    }

    fn invokeLegacyNative(self: *HotReloadRuntime, desc: *const SlotDescriptor, arg0: i32, arg1: i32) CallOutcome {
        const entry = desc.native_entry orelse return .{
            .status = .execution_abort,
            .code_version = desc.code_version,
            .tier = .native,
            .trap_code = 99,
        };
        var host = HostCallbackState{ .table = self };
        const cbs = R09RtCallbacks{
            .gc_alloc = &hrCbGcAlloc,
            .obj_read_scalar = &hrCbObjReadScalar,
            .obj_write_scalar = &hrCbObjWriteScalar,
            .gc_safepoint = &hrCbGcSafepoint,
            .call_hot_i32 = &hrCbCallHotI32,
            .set_trap = &hrCbSetTrap,
        };
        const rv = entry(&host, &cbs, arg0, arg1);
        if (host.trap_code != 0) {
            return .{
                .status = .trap,
                .value = 0,
                .code_version = desc.code_version,
                .tier = .native,
                .trap_code = host.trap_code,
            };
        }
        return .{
            .status = .ok,
            .value = rv,
            .code_version = desc.code_version,
            .tier = .native,
        };
    }

    /// Execute a function using an already-acquired `SlotLease` (supports testing
    /// delayed calls that obtained an old entry before a hot-reload published!).
    pub fn invokeWithLease(self: *HotReloadRuntime, lease: SlotLease, arg0: i32, arg1: i32) CallOutcome {
        const desc = lease.desc;
        if (desc.tier == .native and desc.native_abi == .legacy_i32) {
            return self.invokeLegacyNative(desc, arg0, arg1);
        }
        const args = [_]TsfgVal{ TsfgVal.fromI32(arg0), TsfgVal.fromI32(arg1) };
        const vr = self.invokeWithLeaseVal(lease, null, &args, .{}, null);
        return .{
            .status = vr.status,
            .value = if (vr.status == .ok) vr.value.asI32() else 0,
            .code_version = vr.code_version,
            .tier = vr.tier,
            .trap_code = vr.trap_code,
        };
    }

    /// Standard typed call through FunctionCell: atomically acquires lease, executes, releases lease.
    pub fn invokeVal(
        self: *HotReloadRuntime,
        function_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        return self.invokeValWithLimits(function_id, env_obj, args, .{});
    }

    pub fn invokeValWithLimits(
        self: *HotReloadRuntime,
        function_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const TsfgVal,
        limits: vm.RequestLimits,
    ) HotReloadError!ValCallOutcome {
        var lease = try self.acquireLease(function_id);
        defer lease.release();
        return self.invokeWithLeaseVal(lease, env_obj, args, limits, null);
    }

    /// Full-featured VM-aware call through FunctionCell (used by `tsfg-runtime --serve` & debug hooks).
    pub fn invokeVmFunction(
        self: *HotReloadRuntime,
        function_id: u32,
        typed_args: []const vm.TypedVal,
        limits: vm.RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) HotReloadError!ValCallOutcome {
        var lease = try self.acquireLease(function_id);
        defer lease.release();
        var vargs: [64]TsfgVal = undefined;
        const n = @min(typed_args.len, 64);
        for (0..n) |i| {
            vargs[i] = TsfgVal.fromTypedVal(typed_args[i]);
        }
        return self.invokeWithLeaseVal(lease, null, vargs[0..n], limits, out_str_utf8);
    }

    /// Unified C-ABI hot-reload dispatch matching frozen `tsfg_rt_call_hot` semantics:
    /// acquires `SlotLease`, executes target function (Native or Bytecode), releases lease.
    /// Returns 0 on success, >0 on trap/exception/not-found.
    pub fn callHot(
        self: *HotReloadRuntime,
        fn_id: u32,
        env_obj: ?*anyopaque,
        args: []const TsfgVal,
        out_val: *TsfgVal,
    ) i32 {
        const env_gc: ?*gc_mod.GcObject = if (env_obj) |p| @ptrCast(@alignCast(p)) else null;
        const res = self.invokeVal(fn_id, env_gc, args) catch return 7;
        out_val.* = res.value;
        if (res.status != .ok) {
            return if (res.trap_code != 0) res.trap_code else @intFromEnum(res.status);
        }
        return 0;
    }

    /// C-ABI callable trampoline for `TsfgHotNativeFn` callers to invoke another `FunctionCell`.
    pub fn callHotC(
        raw_hr: ?*anyopaque,
        fn_id: u32,
        env_obj: ?*anyopaque,
        args: ?[*]const TsfgVal,
        argc: u32,
        out_val: *TsfgVal,
    ) callconv(.c) i32 {
        const hr: *HotReloadRuntime = @ptrCast(@alignCast(raw_hr orelse return 7));
        const slice: []const TsfgVal = if (args) |p| p[0..argc] else &.{};
        return hr.callHot(fn_id, env_obj, slice, out_val);
    }

    /// Standard call through FunctionCell: atomically acquires lease, executes, releases lease.
    pub fn invokeI32(self: *HotReloadRuntime, function_id: u32, arg0: i32, arg1: i32) HotReloadError!CallOutcome {
        var lease = try self.acquireLease(function_id);
        defer lease.release();
        return self.invokeWithLease(lease, arg0, arg1);
    }

    /// Dynamic virtual method / getter / setter dispatch via `receiver.type_id` -> `vtable_slot` -> `FunctionId`.
    /// NEVER caches raw code addresses: hot-reloading a method or override immediately updates live instances!
    pub fn invokeMethodVal(
        self: *HotReloadRuntime,
        receiver: *gc_mod.GcObject,
        vtable_slot: u32,
        extra_args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        const fn_id = try self.resolveVTableSlot(receiver.type_id, vtable_slot);
        var full_args: [64]TsfgVal = undefined;
        full_args[0] = TsfgVal.fromObj(receiver);
        const n = @min(extra_args.len, 63);
        for (0..n) |i| full_args[1 + i] = extra_args[i];
        return self.invokeVal(fn_id, null, full_args[0 .. 1 + n]);
    }

    /// Invoke a GC-rooted `HotClosure` registered in `self.roots.closures` by ID.
    /// Automatically uses the relocated `env_obj` after moving minor GC AND routes to the
    /// latest hot-reloaded body for `closure.function_id`!
    pub fn invokeClosureById(
        self: *HotReloadRuntime,
        closure_id: u32,
        args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        if (closure_id >= self.roots.closures.items.len) return error.ClosureNotFound;
        const cl = self.roots.closures.items[closure_id];
        return self.invokeClosureVal(cl, args);
    }

    /// Invoke a `HotClosure` with arbitrary typed `TsfgVal` arguments.
    pub fn invokeClosureVal(
        self: *HotReloadRuntime,
        closure: HotClosure,
        args: []const TsfgVal,
    ) HotReloadError!ValCallOutcome {
        var lease = try self.acquireLease(closure.function_id);
        defer lease.release();
        if (!std.mem.eql(u8, &lease.desc.capture_layout_hash, &closure.capture_layout_hash)) {
            return error.CaptureLayoutMismatch;
        }
        const resolved_obj: ?*gc_mod.GcObject = if (closure.env_handle) |h|
            self.rt.handles.resolve(h, null) catch null
        else
            closure.env_obj;
        return self.invokeWithLeaseVal(lease, resolved_obj, args, .{}, null);
    }

    /// Invoke a `HotClosure` indirectly via its stable `function_id` (NEVER a raw code address).
    /// Resolves `env_handle` through `R06Runtime.handles` when present (relocation-safe across minor GC!),
    /// falling back to `env_obj` for pinned/direct test fixtures.
    pub fn invokeClosureI32(self: *HotReloadRuntime, closure: HotClosure, arg0: i32) HotReloadError!CallOutcome {
        var lease = try self.acquireLease(closure.function_id);
        defer lease.release();
        if (!std.mem.eql(u8, &lease.desc.capture_layout_hash, &closure.capture_layout_hash)) {
            return error.CaptureLayoutMismatch;
        }
        const resolved_obj: ?*gc_mod.GcObject = if (closure.env_handle) |h|
            self.rt.handles.resolve(h, null) catch null
        else
            closure.env_obj;
        if (lease.desc.tier == .native and lease.desc.native_abi == .unified_val) {
            const vr = self.invokeWithLeaseVal(lease, resolved_obj, &.{TsfgVal.fromI32(arg0)}, .{}, null);
            return .{
                .status = vr.status,
                .value = if (vr.status == .ok) vr.value.asI32() else 0,
                .code_version = vr.code_version,
                .tier = vr.tier,
                .trap_code = vr.trap_code,
            };
        }
        const env_val: i32 = if (resolved_obj) |o| @intCast(@as(i64, @bitCast(o.scalars[0]))) else 0;
        return self.invokeWithLease(lease, arg0, env_val);
    }

    // ========================================================================
    // Registration & Publishing (All Function Units & All 3 Native ABIs)
    // ========================================================================
    fn insertNewCellLocked(
        self: *HotReloadRuntime,
        function_id: u32,
        kind: FunctionKind,
        is_exported: bool,
        name_opt: []const u8,
        desc: *SlotDescriptor,
    ) HotReloadError!void {
        const cell = self.allocator.create(FunctionCell) catch return error.OutOfMemory;
        cell.* = .{
            .function_id = function_id,
            .kind = kind,
            .is_exported = is_exported,
            .current = std.atomic.Value(*SlotDescriptor).init(desc),
        };
        if (name_opt.len > 0) cell.setName(name_opt);
        self.cells.put(self.allocator, function_id, cell) catch {
            self.allocator.destroy(cell);
            return error.OutOfMemory;
        };
        self.mirrorToAttachedVmLocked(function_id, desc);
        self.total_publishes += 1;
    }

    /// Register a base bytecode function from `attached_vm.mod` into `self.cells`.
    pub fn registerVmBaseFunction(
        self: *HotReloadRuntime,
        fn_idx: u32,
        kind: FunctionKind,
        is_exported: bool,
        fn_name: []const u8,
        contract: FunctionContract,
    ) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        const vm_inst = self.attached_vm orelse return error.FunctionNotFound;
        if (fn_idx >= vm_inst.mod.functions.len) return error.FunctionNotFound;

        const sig = if (contract.signature_hash.len == 71) try copyDigest71(contract.signature_hash) else ZERO_DIGEST;
        const eff = if (contract.effect_hash.len == 71) try copyDigest71(contract.effect_hash) else ZERO_DIGEST;
        const cap = if (contract.capture_layout_hash.len == 71) try copyDigest71(contract.capture_layout_hash) else ZERO_DIGEST;
        const sch = if (contract.static_schema_hash.len == 71) try copyDigest71(contract.static_schema_hash) else self.static_state.schema_hash;

        if (self.cells.get(fn_idx)) |cell| {
            // Update metadata/contract on an already-registered base cell (e.g. from `--exports` after default fill)
            const cur = cell.current.load(.acquire);
            cell.kind = kind;
            cell.is_exported = is_exported;
            if (fn_name.len > 0) cell.setName(fn_name);
            if (cur.is_base) {
                const updated = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
                updated.* = cur.*;
                updated.kind = kind;
                updated.is_exported = is_exported;
                updated.signature_hash = sig;
                updated.effect_hash = eff;
                updated.capture_layout_hash = cap;
                updated.static_schema_hash = sch;
                updated.active_frames = std.atomic.Value(u32).init(0);
                cell.current.store(updated, .release);
                _ = cur.destroyOwned(self.allocator, &self.rt.gc);
                self.mirrorToAttachedVmLocked(fn_idx, updated);
            }
            return;
        }

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = fn_idx,
            .code_version = 1,
            .tier = .bytecode,
            .is_base = true,
            .kind = kind,
            .is_exported = is_exported,
            .native_abi = .none,
            .signature_hash = sig,
            .effect_hash = eff,
            .capture_layout_hash = cap,
            .static_schema_hash = sch,
            .bc_module = vm_inst.mod,
            .bc_module_owned = null,
            .bc_fn_id = vm_inst.mod.functions[fn_idx].function_id,
            .bc_fn_idx = fn_idx,
        };
        try self.insertNewCellLocked(fn_idx, kind, is_exported, fn_name, desc);
    }

    /// Register an initial function cell backed by a unified `TsfgHotNativeFn` (supports ALL function kinds & signatures!).
    pub fn registerHotNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        kind: FunctionKind,
        is_exported: bool,
        fn_name: []const u8,
        contract: FunctionContract,
        entry: TsfgHotNativeFn,
    ) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (self.cells.contains(function_id)) return error.FunctionAlreadyRegistered;

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .native,
            .kind = kind,
            .is_exported = is_exported,
            .native_abi = .unified_val,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = try copyDigest71(contract.static_schema_hash),
            .hot_native_entry = entry,
        };
        try self.insertNewCellLocked(function_id, kind, is_exported, fn_name, desc);
    }

    /// Publish a unified `TsfgHotNativeFn` replacement (with optional simulated AOT stackmap handle).
    pub fn publishHotNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: TsfgHotNativeFn,
    ) HotReloadError!void {
        return self.publishHotNativeWithStackMap(function_id, code_version, contract, entry, &.{});
    }

    /// Publish a unified `TsfgHotNativeFn` replacement and register AOT GC StackMaps BEFORE publish.
    pub fn publishHotNativeWithStackMap(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: TsfgHotNativeFn,
        stack_map: []const proto.SafepointEntry,
    ) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
        const old_desc = cell.current.load(.acquire);
        try self.verifyCompatibleUpgrade(old_desc, code_version, contract);

        var np: ?*NativePatchHandle = null;
        if (stack_map.len > 0) {
            const code_id = self.next_code_id;
            self.next_code_id += 1;
            self.rt.gc.registerAotStackMap(code_id, stack_map) catch return error.OutOfMemory;
            errdefer self.rt.gc.unregisterAotStackMap(code_id);
            const handle_ptr = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
            handle_ptr.* = .{
                .handle = null,
                .code_id = code_id,
                .code_version = code_version,
                .has_stackmap = true,
            };
            np = handle_ptr;
        }
        errdefer if (np) |p| {
            _ = p.release(self.allocator, &self.rt.gc);
        };

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .native,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .unified_val,
            .signature_hash = old_desc.signature_hash,
            .effect_hash = old_desc.effect_hash,
            .capture_layout_hash = old_desc.capture_layout_hash,
            .static_schema_hash = self.static_state.schema_hash,
            .hot_native_entry = entry,
            .native_patch = np,
        };
        try self.swapAndRetireLocked(cell, old_desc, new_desc);
    }

    /// Register an initial function cell backed by a legacy in-process `NativeI32Fn` (backward compatible).
    pub fn registerInProcessNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: NativeI32Fn,
    ) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (self.cells.contains(function_id)) return error.FunctionAlreadyRegistered;

        const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(desc);
        desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .native,
            .native_abi = .legacy_i32,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = try copyDigest71(contract.static_schema_hash),
            .native_entry = entry,
        };
        try self.insertNewCellLocked(function_id, .function, true, "", desc);
    }

    fn verifyCompatibleUpgrade(
        self: *HotReloadRuntime,
        old_desc: *const SlotDescriptor,
        new_version: u64,
        contract: FunctionContract,
    ) HotReloadError!void {
        if (new_version <= old_desc.code_version) {
            self.total_rejections += 1;
            return error.StaleCodeVersion;
        }
        if (!r04_id.isValidDigest(contract.static_schema_hash) or !std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash)) {
            self.total_rejections += 1;
            return error.DataMigrationForbidden;
        }
        if (!r04_id.isValidDigest(contract.signature_hash)) {
            self.total_rejections += 1;
            return error.SignatureMismatch;
        }
        if (!std.mem.eql(u8, &old_desc.signature_hash, &ZERO_DIGEST) and !std.mem.eql(u8, &old_desc.signature_hash, contract.signature_hash)) {
            self.total_rejections += 1;
            return error.SignatureMismatch;
        }
        if (!r04_id.isValidDigest(contract.effect_hash)) {
            self.total_rejections += 1;
            return error.EffectContractMismatch;
        }
        if (!std.mem.eql(u8, &old_desc.effect_hash, &ZERO_DIGEST) and !std.mem.eql(u8, &old_desc.effect_hash, contract.effect_hash)) {
            self.total_rejections += 1;
            return error.EffectContractMismatch;
        }
        if (!r04_id.isValidDigest(contract.capture_layout_hash)) {
            self.total_rejections += 1;
            return error.CaptureLayoutMismatch;
        }
        if (!std.mem.eql(u8, &old_desc.capture_layout_hash, &ZERO_DIGEST) and !std.mem.eql(u8, &old_desc.capture_layout_hash, contract.capture_layout_hash)) {
            self.total_rejections += 1;
            return error.CaptureLayoutMismatch;
        }
    }

    /// Publish an in-process legacy `NativeI32Fn` replacement (backward compatible).
    pub fn publishInProcessNative(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        entry: NativeI32Fn,
    ) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
        const old_desc = cell.current.load(.acquire);
        try self.verifyCompatibleUpgrade(old_desc, code_version, contract);

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .native,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .legacy_i32,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = self.static_state.schema_hash,
            .native_entry = entry,
        };
        try self.swapAndRetireLocked(cell, old_desc, new_desc);
    }

    /// Phase 2 (or initial): Verify `TSFGR05B` bytecode BEFORE publishing, enforce exact
    /// signature/effect/capture/static-schema compatibility, and atomically publish `.bytecode` tier!
    pub fn publishBytecode(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        contract: FunctionContract,
        bytecode_bytes: []const u8,
        bc_fn_id: [32]u8,
    ) HotReloadError!void {
        return self.publishBytecodeEx(function_id, code_version, .function, true, "", contract, bytecode_bytes, bc_fn_id);
    }

    pub fn publishBytecodeEx(
        self: *HotReloadRuntime,
        function_id: u32,
        code_version: u64,
        kind: FunctionKind,
        is_exported: bool,
        fn_name: []const u8,
        contract: FunctionContract,
        bytecode_bytes: []const u8,
        bc_fn_id: [32]u8,
    ) HotReloadError!void {
        if (self.stopped) return error.RuntimeStopped;
        // Pre-load strict bytecode verification BEFORE acquiring publish lock!
        const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(owned_mod);
        owned_mod.* = .{
            .mod = bc.verifyAndPredecode(self.allocator, bytecode_bytes, null) catch {
                self.recordReject();
                return error.BytecodeVerificationFailed;
            },
        };
        errdefer owned_mod.mod.deinit();

        const fn_idx = owned_mod.mod.findFunctionIndex(bc_fn_id) orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };

        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        if (self.cells.get(function_id)) |cell| {
            const old_desc = cell.current.load(.acquire);
            try self.verifyCompatibleUpgrade(old_desc, code_version, contract);

            const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            new_desc.* = .{
                .function_id = function_id,
                .code_version = code_version,
                .tier = .bytecode,
                .is_base = false,
                .kind = old_desc.kind,
                .is_exported = old_desc.is_exported,
                .native_abi = .none,
                .signature_hash = try copyDigest71(contract.signature_hash),
                .effect_hash = try copyDigest71(contract.effect_hash),
                .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
                .static_schema_hash = self.static_state.schema_hash,
                .bc_module = &owned_mod.mod,
                .bc_module_owned = owned_mod,
                .bc_fn_id = bc_fn_id,
                .bc_fn_idx = fn_idx,
            };
            try self.swapAndRetireLocked(cell, old_desc, new_desc);
        } else {
            if (!std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash)) {
                self.total_rejections += 1;
                return error.DataMigrationForbidden;
            }
            const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(desc);
            desc.* = .{
                .function_id = function_id,
                .code_version = code_version,
                .tier = .bytecode,
                .is_base = false,
                .kind = kind,
                .is_exported = is_exported,
                .native_abi = .none,
                .signature_hash = try copyDigest71(contract.signature_hash),
                .effect_hash = try copyDigest71(contract.effect_hash),
                .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
                .static_schema_hash = try copyDigest71(contract.static_schema_hash),
                .bc_module = &owned_mod.mod,
                .bc_module_owned = owned_mod,
                .bc_fn_id = bc_fn_id,
                .bc_fn_idx = fn_idx,
            };
            try self.insertNewCellLocked(function_id, kind, is_exported, fn_name, desc);
        }
    }

    /// Unified `--serve` bytecode hot-patch routed directly through `self.cells` (no separate shadow table!).
    pub fn publishVmBytecodePatch(
        self: *HotReloadRuntime,
        function_id: u32,
        bytecode_bytes: []const u8,
        patch_fn_idx: u32,
        contract: FunctionContract,
        abi_hash: []const u8,
        target_triple: []const u8,
        code_version: u64,
    ) HotReloadError!void {
        if (self.stopped) return error.RuntimeStopped;
        const vm_inst = self.attached_vm orelse return error.FunctionNotFound;

        // Fail-closed pre-checks: target triple, ABI hash, static schema, contract hashes, version
        if (target_triple.len == 0 or !std.mem.eql(u8, target_triple, platform.TARGET_NAME)) {
            self.recordReject();
            return error.TargetTripleMismatch;
        }
        if (self.has_attached_abi and (!r04_id.isValidDigest(abi_hash) or !std.mem.eql(u8, &self.attached_abi_hash, abi_hash))) {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        }

        // Check contract compatibility under lock BEFORE verifying bytecode so contract errors surface directly
        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            const cell = self.cells.get(function_id) orelse {
                self.total_rejections += 1;
                return error.FunctionNotFound;
            };
            const old_desc = cell.current.load(.acquire);
            try self.verifyCompatibleUpgrade(old_desc, code_version, contract);
        }

        // Strict R05 bytecode verification BEFORE publish lock
        const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(owned_mod);
        owned_mod.* = .{
            .mod = bc.verifyAndPredecode(self.allocator, bytecode_bytes, vm_inst.mod.abi_hash) catch {
                self.recordReject();
                return error.BytecodeVerificationFailed;
            },
        };
        errdefer owned_mod.mod.deinit();

        if (patch_fn_idx >= owned_mod.mod.functions.len or
            function_id >= vm_inst.mod.functions.len or
            owned_mod.mod.functions[patch_fn_idx].param_count != vm_inst.mod.functions[function_id].param_count)
        {
            self.recordReject();
            return error.ArityMismatch;
        }

        const mod_schema = r04_id.formatDigest(owned_mod.mod.static_schema_hash);
        if (owned_mod.mod.global_count != vm_inst.mod.global_count or
            !std.mem.eql(u8, &mod_schema, &self.static_state.schema_hash))
        {
            self.recordReject();
            return error.DataMigrationForbidden;
        }

        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
        const old_desc = cell.current.load(.acquire);
        try self.verifyCompatibleUpgrade(old_desc, code_version, contract);

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .bytecode,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .none,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = self.static_state.schema_hash,
            .bc_module = &owned_mod.mod,
            .bc_module_owned = owned_mod,
            .bc_fn_id = owned_mod.mod.functions[patch_fn_idx].function_id,
            .bc_fn_idx = patch_fn_idx,
        };
        try self.swapAndRetireLocked(cell, old_desc, new_desc);
    }

    /// Unified `--serve` native AOT module DLL/SO hot-patch routed directly through `self.cells`.
    /// Prefers zero-split-brain shared-host hot-patch DLLs (`tsfg_hot_bind_host_api` + `TsfgHotNativeFn`,
    /// sharing the host's ONE `GenGc` heap and live VM globals across all functions, helpers, methods,
    /// and closures!), with backward-compatible fallback for standalone `tsfg_aot_create` DLLs.
    pub fn publishVmAotNativePatch(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        dll_path: []const u8,
        expected_sha256: []const u8,
        symbol_name: [:0]const u8,
        contract: FunctionContract,
        abi_hash: []const u8,
        target_triple: []const u8,
        code_version: u64,
    ) HotReloadError!void {
        return self.publishVmAotNativePatchWithMap(
            io,
            function_id,
            dll_path,
            expected_sha256,
            symbol_name,
            null,
            contract,
            abi_hash,
            target_triple,
            code_version,
        );
    }

    pub fn publishVmAotNativePatchWithMap(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        dll_path: []const u8,
        expected_sha256: []const u8,
        symbol_name: [:0]const u8,
        cell_map: ?[]const u32,
        contract: FunctionContract,
        abi_hash: []const u8,
        target_triple: []const u8,
        code_version: u64,
    ) HotReloadError!void {
        if (self.stopped) return error.RuntimeStopped;
        const vm_inst = self.attached_vm orelse return error.FunctionNotFound;

        if (target_triple.len == 0 or !std.mem.eql(u8, target_triple, platform.TARGET_NAME)) {
            self.recordReject();
            return error.TargetTripleMismatch;
        }
        if (self.has_attached_abi and (!r04_id.isValidDigest(abi_hash) or !std.mem.eql(u8, &self.attached_abi_hash, abi_hash))) {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        }

        // Pre-validate contract under lock before loading DLL
        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            const cell = self.cells.get(function_id) orelse {
                self.total_rejections += 1;
                return error.FunctionNotFound;
            };
            const old_desc = cell.current.load(.acquire);
            try self.verifyCompatibleUpgrade(old_desc, code_version, contract);
        }

        if (!r04_id.isValidDigest(expected_sha256)) {
            self.recordReject();
            return error.DllDigestMismatch;
        }
        const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.allocator, .limited(64 * 1024 * 1024)) catch {
            self.recordReject();
            return error.LibraryLoadFailed;
        };
        defer self.allocator.free(dll_bytes);
        const actual_sha = r04_id.sha256Parts(&.{dll_bytes});
        if (!std.mem.eql(u8, &actual_sha, expected_sha256)) {
            self.recordReject();
            return error.DllDigestMismatch;
        }

        const handle = platform.openLibrary(self.allocator, dll_path) orelse {
            self.recordReject();
            return error.LibraryLoadFailed;
        };
        var keep = false;
        defer if (!keep) platform.closeLibrary(handle);

        const dll_abi_raw = platform.lookupSymbol(handle, "tsfg_aot_abi_hash") orelse {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        };
        const dll_schema_raw = platform.lookupSymbol(handle, "tsfg_aot_static_schema_hash") orelse {
            self.recordReject();
            return error.DataMigrationForbidden;
        };
        const dll_gcnt_raw = platform.lookupSymbol(handle, "tsfg_aot_module_global_count") orelse {
            self.recordReject();
            return error.DataMigrationForbidden;
        };
        const dll_abi_fn: vm.NativeAotStrMetaFn = @ptrCast(@alignCast(dll_abi_raw));
        const dll_schema_fn: vm.NativeAotStrMetaFn = @ptrCast(@alignCast(dll_schema_raw));
        const dll_gcnt_fn: vm.NativeAotModGlobalCountFn = @ptrCast(@alignCast(dll_gcnt_raw));

        const expected_abi = r04_id.formatDigest(vm_inst.mod.abi_hash);
        const actual_dll_abi = std.mem.span(dll_abi_fn());
        const actual_dll_schema = std.mem.span(dll_schema_fn());
        if (!std.mem.eql(u8, actual_dll_abi, &expected_abi)) {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        }
        if (dll_gcnt_fn() != vm_inst.mod.global_count or !std.mem.eql(u8, actual_dll_schema, &self.static_state.schema_hash)) {
            self.recordReject();
            return error.DataMigrationForbidden;
        }

        // Canonical Shared-Host Hot-Patch DLL path (ZERO duplicate TsfgEngine; ONE shared GenGc heap!)
        if (platform.lookupSymbol(handle, "tsfg_hot_bind_host_api")) |bind_host_raw| {
            const api = self.host_api orelse {
                self.recordReject();
                return error.AbiHandshakeMismatch;
            };
            const BindHostFn = *const fn (*const rt_mod.TsfgHostApi) callconv(.c) i32;
            const bind_host_fn: BindHostFn = @ptrCast(@alignCast(bind_host_raw));
            if (bind_host_fn(api) != 0) {
                self.recordReject();
                return error.AbiHandshakeMismatch;
            }
            if (platform.lookupSymbol(handle, "tsfg_hot_bind_cell_map")) |bind_map_raw| {
                const BindMapFn = *const fn (?[*]const u32, u32) callconv(.c) void;
                const bind_map_fn: BindMapFn = @ptrCast(@alignCast(bind_map_raw));
                if (cell_map) |cm| {
                    bind_map_fn(if (cm.len > 0) cm.ptr else null, @intCast(cm.len));
                } else {
                    bind_map_fn(null, 0);
                }
            }
            const fn_raw = platform.lookupSymbol(handle, symbol_name.ptr) orelse {
                self.recordReject();
                return error.SymbolNotFound;
            };

            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            if (self.stopped) return error.RuntimeStopped;

            const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
            const old_desc = cell.current.load(.acquire);
            try self.verifyCompatibleUpgrade(old_desc, code_version, contract);

            const code_id = self.next_code_id;
            self.next_code_id += 1;

            const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(np);
            np.* = .{
                .handle = handle,
                .code_id = code_id,
                .code_version = code_version,
                .has_stackmap = false,
                .aot_ctx = null,
                .aot_destroy = null,
            };

            const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(new_desc);
            new_desc.* = .{
                .function_id = function_id,
                .code_version = code_version,
                .tier = .native,
                .is_base = false,
                .kind = old_desc.kind,
                .is_exported = old_desc.is_exported,
                .native_abi = .unified_val,
                .signature_hash = try copyDigest71(contract.signature_hash),
                .effect_hash = try copyDigest71(contract.effect_hash),
                .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
                .static_schema_hash = self.static_state.schema_hash,
                .hot_native_entry = @ptrCast(@alignCast(fn_raw)),
                .native_patch = np,
            };
            try self.swapAndRetireLocked(cell, old_desc, new_desc);
            keep = true;
            return;
        }

        // Legacy standalone AOT DLL path (`mode: 'dll'` exporting `tsfg_aot_create`)
        const create_raw = platform.lookupSymbol(handle, "tsfg_aot_create") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const destroy_raw = platform.lookupSymbol(handle, "tsfg_aot_destroy") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const fn_raw = platform.lookupSymbol(handle, symbol_name.ptr) orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };

        const create_fn: vm.NativeAotCreateFn = @ptrCast(@alignCast(create_raw));
        const destroy_fn: vm.NativeAotDestroyFn = @ptrCast(@alignCast(destroy_raw));
        const entry_fn: vm.NativeGenericTypedFn = @ptrCast(@alignCast(fn_raw));
        if (vm_inst.mod.global_count > 64) {
            self.recordReject();
            return error.DataMigrationForbidden;
        }

        const trap_raw = platform.lookupSymbol(handle, "tsfg_aot_trap") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const has_exc_raw = platform.lookupSymbol(handle, "tsfg_aot_has_exc") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const take_exc_tag_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_tag") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const take_exc_pay_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_payload") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const clear_call_raw = platform.lookupSymbol(handle, "tsfg_aot_clear_call_state") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const str_len_raw = platform.lookupSymbol(handle, "tsfg_aot_str_len") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const str_get_raw = platform.lookupSymbol(handle, "tsfg_aot_str_get_u16") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };
        const str_from_raw = platform.lookupSymbol(handle, "tsfg_aot_str_from_u16") orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };

        const g_cnt_fn: ?vm.NativeAotGlobalCountFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_count")) |p| @ptrCast(@alignCast(p)) else null;
        const g_init_fn: ?vm.NativeAotGlobalIsInitFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_is_init")) |p| @ptrCast(@alignCast(p)) else null;
        const g_tag_fn: ?vm.NativeAotGlobalGetTagFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_tag")) |p| @ptrCast(@alignCast(p)) else null;
        const g_pay_fn: ?vm.NativeAotGlobalGetPayFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_payload")) |p| @ptrCast(@alignCast(p)) else null;
        const g_set_fn: ?vm.NativeAotGlobalSetFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_set")) |p| @ptrCast(@alignCast(p)) else null;
        if (vm_inst.mod.global_count > 0 and (g_cnt_fn == null or g_init_fn == null or g_tag_fn == null or g_pay_fn == null or g_set_fn == null)) {
            self.recordReject();
            return error.SymbolNotFound;
        }

        const ctx = create_fn() orelse {
            self.recordReject();
            return error.LibraryLoadFailed;
        };
        errdefer destroy_fn(ctx);

        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
        const old_desc = cell.current.load(.acquire);
        try self.verifyCompatibleUpgrade(old_desc, code_version, contract);

        const code_id = self.next_code_id;
        self.next_code_id += 1;

        const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(np);
        np.* = .{
            .handle = handle,
            .code_id = code_id,
            .code_version = code_version,
            .has_stackmap = false,
            .aot_ctx = ctx,
            .aot_destroy = destroy_fn,
        };

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(new_desc);
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_version,
            .tier = .native,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .aot_module_val,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = self.static_state.schema_hash,
            .aot_native = .{
                .ctx = ctx,
                .entry_fn = entry_fn,
                .trap_fn = @ptrCast(@alignCast(trap_raw)),
                .has_exc_fn = @ptrCast(@alignCast(has_exc_raw)),
                .take_exc_tag_fn = @ptrCast(@alignCast(take_exc_tag_raw)),
                .take_exc_pay_fn = @ptrCast(@alignCast(take_exc_pay_raw)),
                .clear_call_state_fn = @ptrCast(@alignCast(clear_call_raw)),
                .global_count_fn = g_cnt_fn,
                .global_is_init_fn = g_init_fn,
                .global_get_tag_fn = g_tag_fn,
                .global_get_pay_fn = g_pay_fn,
                .global_set_fn = g_set_fn,
                .str_len_fn = @ptrCast(@alignCast(str_len_raw)),
                .str_get_u16_fn = @ptrCast(@alignCast(str_get_raw)),
                .str_from_u16_fn = @ptrCast(@alignCast(str_from_raw)),
            },
            .native_patch = np,
        };
        try self.swapAndRetireLocked(cell, old_desc, new_desc);
        keep = true;
    }

    /// Phase 1 / Phase 3 (Legacy `NativeI32Fn`): Load a REAL Windows x64 LLD `.dll` + `.tpatch`,
    /// verify envelope, verify DLL SHA-256, check `tsfg_patch_abi_hash` handshake, register AOT GC
    /// StackMaps BEFORE publishing, enforce compatibility, and atomically publish `.native` tier!
    pub fn publishNativeDll(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        symbol_name: [:0]const u8,
        dll_path: []const u8,
        tpatch_path: []const u8,
        contract: FunctionContract,
    ) HotReloadError!u64 {
        return self.publishNativeDllInternal(io, function_id, symbol_name, dll_path, tpatch_path, contract, .legacy_i32);
    }

    /// Phase 1 / Phase 3 (Unified `TsfgHotNativeFn`): Load a REAL Windows x64 LLD `.dll` + `.tpatch`
    /// exporting `TsfgHotNativeFn` sharing the exact `GenGc` heap & `StaticStateBlock`!
    pub fn publishHotNativeDll(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        symbol_name: [:0]const u8,
        dll_path: []const u8,
        tpatch_path: []const u8,
        contract: FunctionContract,
    ) HotReloadError!u64 {
        return self.publishNativeDllInternal(io, function_id, symbol_name, dll_path, tpatch_path, contract, .unified_val);
    }

    fn publishNativeDllInternal(
        self: *HotReloadRuntime,
        io: std.Io,
        function_id: u32,
        symbol_name: [:0]const u8,
        dll_path: []const u8,
        tpatch_path: []const u8,
        contract: FunctionContract,
        native_abi: NativeAbiKind,
    ) HotReloadError!u64 {
        if (self.stopped) return error.RuntimeStopped;
        // 1. Read & verify R04 `.tpatch` envelope strictly BEFORE touching LoadLibraryW
        const tpatch_bytes = std.Io.Dir.cwd().readFileAlloc(io, tpatch_path, self.allocator, .limited(8 * 1024 * 1024)) catch {
            self.recordReject();
            return error.PatchVerificationFailed;
        };
        defer self.allocator.free(tpatch_bytes);

        proto.validateNativePatch(self.allocator, tpatch_bytes, null) catch {
            self.recordReject();
            return error.PatchVerificationFailed;
        };

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const env = r04_id.verifyEnvelope(a, tpatch_bytes, "tsfg.native-patch", 1, "1", r04_id.SCHEMA_NATIVE_PATCH, 8388608, 32) catch {
            self.recordReject();
            return error.PatchVerificationFailed;
        };
        const parsed = std.json.parseFromSlice(proto.NativePatchPayload, a, env.value.payload, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch {
            self.recordReject();
            return error.PatchVerificationFailed;
        };
        const patch = parsed.value;

        // 1b. Enforce `.tpatch` payload contract binding (staticSchemaHash + target symbol hashes!)
        if (!std.mem.eql(u8, patch.staticSchemaHash, contract.static_schema_hash)) {
            self.recordReject();
            return error.DataMigrationForbidden;
        }
        var found_fn_meta = false;
        for (patch.functions) |f| {
            if (std.mem.eql(u8, f.entrySymbol, symbol_name)) {
                found_fn_meta = true;
                if (!std.mem.eql(u8, f.signatureHash, contract.signature_hash)) {
                    self.recordReject();
                    return error.SignatureMismatch;
                }
                if (!std.mem.eql(u8, f.effectHash, contract.effect_hash)) {
                    self.recordReject();
                    return error.EffectContractMismatch;
                }
                if (!std.mem.eql(u8, f.captureLayoutHash, contract.capture_layout_hash)) {
                    self.recordReject();
                    return error.CaptureLayoutMismatch;
                }
                break;
            }
        }
        if (!found_fn_meta) {
            self.recordReject();
            return error.SymbolNotFound;
        }

        // 2. Verify DLL file bytes match `.tpatch` artifact SHA-256
        const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.allocator, .limited(16 * 1024 * 1024)) catch {
            self.recordReject();
            return error.LibraryLoadFailed;
        };
        defer self.allocator.free(dll_bytes);
        const actual_dll_sha = r04_id.sha256Parts(&.{dll_bytes});
        if (!std.mem.eql(u8, &actual_dll_sha, patch.artifact.sha256)) {
            self.recordReject();
            return error.DllDigestMismatch;
        }

        // 3. Load dynamic library (Win32 LoadLibraryW on Windows / POSIX dlopen on Linux)
        const hmod = platform.openLibrary(self.allocator, dll_path) orelse {
            self.recordReject();
            return error.LibraryLoadFailed;
        };
        var keep_loaded = false;
        defer if (!keep_loaded) {
            platform.closeLibrary(hmod);
        };

        // 4. Verify exported `tsfg_patch_abi_hash` symbol matches `.tpatch` abiHash AND attached runtime ABI!
        const abi_raw = platform.lookupSymbol(hmod, "tsfg_patch_abi_hash") orelse {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        };
        const abi_cstr: [*:0]const u8 = @ptrCast(abi_raw);
        if (!std.mem.eql(u8, std.mem.span(abi_cstr), patch.abiHash)) {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        }
        if (self.has_attached_abi and !std.mem.eql(u8, &self.attached_abi_hash, patch.abiHash)) {
            self.recordReject();
            return error.AbiHandshakeMismatch;
        }

        // 5. Resolve target function symbol
        const fn_raw = platform.lookupSymbol(hmod, symbol_name.ptr) orelse {
            self.recordReject();
            return error.SymbolNotFound;
        };

        // 6. Lock, verify upgrade compatibility, register AOT GC StackMaps BEFORE publish, atomic swap!
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;

        const code_ver: u64 = patch.codeVersion;
        const existing_cell = self.cells.get(function_id);
        if (existing_cell) |cell| {
            const old_desc = cell.current.load(.acquire);
            try self.verifyCompatibleUpgrade(old_desc, code_ver, contract);
        } else {
            if (!std.mem.eql(u8, &self.static_state.schema_hash, contract.static_schema_hash)) {
                self.total_rejections += 1;
                return error.DataMigrationForbidden;
            }
        }

        const code_id = self.next_code_id;
        self.next_code_id += 1;
        var has_sm = false;
        for (patch.functions) |f| {
            if (f.stackMap.len > 0) {
                self.rt.gc.registerAotStackMap(code_id, f.stackMap) catch return error.OutOfMemory;
                has_sm = true;
            }
        }
        errdefer if (has_sm) self.rt.gc.unregisterAotStackMap(code_id);

        const np = self.allocator.create(NativePatchHandle) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(np);
        np.* = .{
            .handle = hmod,
            .code_id = code_id,
            .code_version = code_ver,
            .has_stackmap = has_sm,
        };

        const new_desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(new_desc);
        new_desc.* = .{
            .function_id = function_id,
            .code_version = code_ver,
            .tier = .native,
            .native_abi = native_abi,
            .signature_hash = try copyDigest71(contract.signature_hash),
            .effect_hash = try copyDigest71(contract.effect_hash),
            .capture_layout_hash = try copyDigest71(contract.capture_layout_hash),
            .static_schema_hash = try copyDigest71(contract.static_schema_hash),
            .native_entry = if (native_abi == .legacy_i32) @ptrCast(@alignCast(fn_raw)) else null,
            .hot_native_entry = if (native_abi == .unified_val) @ptrCast(@alignCast(fn_raw)) else null,
            .native_patch = np,
        };

        if (existing_cell) |cell| {
            const old_desc = cell.current.load(.acquire);
            new_desc.kind = old_desc.kind;
            new_desc.is_exported = old_desc.is_exported;
            try self.swapAndRetireLocked(cell, old_desc, new_desc);
        } else {
            try self.insertNewCellLocked(function_id, .function, true, symbol_name, new_desc);
        }
        keep_loaded = true;
        return code_ver;
    }

    fn recordReject(self: *HotReloadRuntime) void {
        self.publish_lock.lock();
        self.total_rejections += 1;
        self.publish_lock.unlock();
    }

    fn swapAndRetireLocked(self: *HotReloadRuntime, cell: *FunctionCell, old_desc: *SlotDescriptor, new_desc: *SlotDescriptor) HotReloadError!void {
        const ep = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
        if (self.max_rollback_depth > 0) {
            cell.history.append(self.allocator, old_desc) catch return error.OutOfMemory;
            while (cell.history.items.len > self.max_rollback_depth) {
                const evicted = cell.history.orderedRemove(0);
                evicted.retired_epoch = ep;
                evicted.retired = true;
                self.retired.append(self.allocator, evicted) catch return error.OutOfMemory;
            }
        } else {
            old_desc.retired_epoch = ep;
            old_desc.retired = true;
            self.retired.append(self.allocator, old_desc) catch return error.OutOfMemory;
        }
        // Single atomic pointer release store!
        cell.current.store(new_desc, .release);
        self.mirrorToAttachedVmLocked(cell.function_id, new_desc);
        self.total_publishes += 1;
        self.total_patches += 1;
    }

    /// Roll back `function_id` to its previous healthy `SlotDescriptor` with strictly monotonic
    /// `code_version = current.code_version + 1`. Retires the discarded descriptor and immediately
    /// reclaims/unloads its DLL + AOT StackMap if `active_frames == 0`.
    pub fn rollbackFunction(self: *HotReloadRuntime, function_id: u32) HotReloadError!RollbackOutcome {
        var result_ver: u64 = 0;
        var result_tier: Tier = .bytecode;
        var result_serve_tier: []const u8 = "base_bytecode";
        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            if (self.stopped) return error.RuntimeStopped;

            const cell = self.cells.get(function_id) orelse return error.FunctionNotFound;
            if (cell.history.items.len == 0) return error.NoRollbackHistory;

            const discarded = cell.current.load(.acquire);
            const prev_desc = cell.history.pop().?;

            // Create a fresh IMMUTABLE SlotDescriptor cloning prev_desc's target with strictly monotonic code_version!
            const restored = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
            restored.* = .{
                .function_id = prev_desc.function_id,
                .code_version = discarded.code_version + 1,
                .tier = prev_desc.tier,
                .is_base = prev_desc.is_base,
                .kind = prev_desc.kind,
                .is_exported = prev_desc.is_exported,
                .native_abi = prev_desc.native_abi,
                .signature_hash = prev_desc.signature_hash,
                .effect_hash = prev_desc.effect_hash,
                .capture_layout_hash = prev_desc.capture_layout_hash,
                .static_schema_hash = self.static_state.schema_hash,
                .native_entry = prev_desc.native_entry,
                .hot_native_entry = prev_desc.hot_native_entry,
                .aot_native = prev_desc.aot_native,
                .native_patch = prev_desc.native_patch,
                .bc_module = prev_desc.bc_module,
                .bc_module_owned = prev_desc.bc_module_owned,
                .bc_fn_id = prev_desc.bc_fn_id,
                .bc_fn_idx = prev_desc.bc_fn_idx,
            };
            if (restored.native_patch) |np| np.retain();
            if (restored.bc_module_owned) |bm| bm.retain();

            const ep = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
            discarded.retired_epoch = ep;
            discarded.retired = true;
            prev_desc.retired_epoch = ep;
            prev_desc.retired = true;

            self.retired.append(self.allocator, discarded) catch {
                _ = restored.destroyOwned(self.allocator, &self.rt.gc);
                return error.OutOfMemory;
            };
            self.retired.append(self.allocator, prev_desc) catch {
                _ = self.retired.pop();
                _ = restored.destroyOwned(self.allocator, &self.rt.gc);
                return error.OutOfMemory;
            };

            cell.current.store(restored, .release);
            self.mirrorToAttachedVmLocked(function_id, restored);
            self.total_rollbacks += 1;
            result_ver = restored.code_version;
            result_tier = restored.tier;
            result_serve_tier = restored.serveTierName();
        }

        const rec = self.reclaimRetired();
        return .{
            .function_id = function_id,
            .code_version = result_ver,
            .tier = result_tier,
            .serve_tier = result_serve_tier,
            .reclaim = rec,
        };
    }

    fn isBcModHeldByVmClosuresLocked(self: *const HotReloadRuntime, mod_ptr: *const bc.VerifiedModule) bool {
        if (self.attached_vm == null) return false;
        const raw_ptr = @intFromPtr(mod_ptr);
        for (self.rt.gc.young.items) |o| {
            if (o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
        }
        for (self.rt.gc.old.items) |o| {
            if (o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
        }
        return false;
    }

    fn isClosureReferencingDynCell(o: *const gc_mod.GcObject, fn_id: u32) bool {
        if (o.kind != .closure_obj) return false;
        if (o.aux_u32 == fn_id) return true;
        if (o.scalars.len > 0 and (o.scalars[0] & 0x8000_0000) != 0 and (o.scalars[0] & 0x7FFF_FFFF) == fn_id) {
            return true;
        }
        return false;
    }

    fn isDynamicCellHeldByGcClosuresLocked(self: *const HotReloadRuntime, fn_id: u32) bool {
        for (self.rt.gc.young.items) |o| {
            if (isClosureReferencingDynCell(o, fn_id)) return true;
        }
        for (self.rt.gc.old.items) |o| {
            if (isClosureReferencingDynCell(o, fn_id)) return true;
        }
        for (self.roots.closures.items) |cl| {
            if (cl.function_id == fn_id) return true;
        }
        return false;
    }

    fn isNativePatchHeldByRegularOrRetiredLocked(self: *const HotReloadRuntime, target_np: *const NativePatchHandle) bool {
        var it = self.cells.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= 0x1000_0000) continue;
            const cell = kv.value_ptr.*;
            if (cell.current.load(.acquire).native_patch == target_np) return true;
            for (cell.history.items) |hd| {
                if (hd.native_patch == target_np) return true;
            }
        }
        for (self.retired.items) |rd| {
            if (rd.native_patch == target_np) return true;
        }
        return false;
    }

    fn isBcModHeldByRegularOrRetiredLocked(self: *const HotReloadRuntime, target_bm: *const OwnedBcModule) bool {
        var it = self.cells.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= 0x1000_0000) continue;
            const cell = kv.value_ptr.*;
            if (cell.current.load(.acquire).bc_module_owned == target_bm) return true;
            for (cell.history.items) |hd| {
                if (hd.bc_module_owned == target_bm) return true;
            }
        }
        for (self.retired.items) |rd| {
            if (rd.bc_module_owned == target_bm) return true;
        }
        return false;
    }

    fn hasQuiescentOldClosureCandidateLocked(self: *const HotReloadRuntime) bool {
        if (self.rt.gc.old.items.len == 0 and self.rt.gc.young.items.len == 0) return false;
        if (self.rt.gc.root_frame_top != null or self.rt.gc.aot_shadow_top != null or self.rt.gc.c_aot_shadow_top != null) return false;
        if (self.attached_vm) |vm_inst| {
            if (vm_inst.depth > 0) return false;
        }
        var cit = self.cells.iterator();
        while (cit.next()) |kv| {
            const fid = kv.key_ptr.*;
            if (fid < 0x1000_0000) continue;
            const desc = kv.value_ptr.*.current.load(.acquire);
            if (desc.active_frames.load(.acquire) > 0) continue;
            if (desc.native_patch) |np| {
                if (self.isNativePatchHeldByRegularOrRetiredLocked(np)) continue;
            } else if (desc.bc_module_owned) |bm| {
                if (self.isBcModHeldByRegularOrRetiredLocked(bm)) continue;
            } else if (desc.tier != .bytecode) {
                continue;
            }
            for (self.rt.gc.old.items) |o| {
                if (isClosureReferencingDynCell(o, fid)) return true;
            }
            for (self.rt.gc.young.items) |o| {
                if (isClosureReferencingDynCell(o, fid)) return true;
            }
        }
        return false;
    }

    /// Epoch reclamation: destroys retired descriptors & unloads old DLLs + AOT GC stackmaps
    /// ONLY for retired descriptors whose `active_frames == 0` (and not pinned by live VM closures).
    /// Also reclaims dead dynamically registered post-start native closure cells (including multi-closure
    /// DLLs and closures promoted to old-gen!) in a single call once zero regular/retired descriptors
    /// pin their owning `NativePatchHandle` and no live `GenGc` `.closure_obj` references them.
    pub fn reclaimRetired(self: *HotReloadRuntime) ReclaimStats {
        var stats = ReclaimStats{};
        var needs_major_gc = false;

        // 1. Reclaim unpinned regular retired descriptors FIRST so newly unpinned multi-closure
        //    NativePatchHandles become eligible for quiescent old-gen closure sweeping in the same call!
        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            var i: usize = 0;
            while (i < self.retired.items.len) {
                const desc = self.retired.items[i];
                const pinned_by_frame = desc.active_frames.load(.acquire) > 0;
                const pinned_by_closure = if (desc.bc_module_owned) |bm|
                    (bm.refcount.load(.acquire) == 1 and self.isBcModHeldByVmClosuresLocked(&bm.mod))
                else
                    false;

                if (!pinned_by_frame and !pinned_by_closure) {
                    const unloaded_dll = desc.destroyOwned(self.allocator, &self.rt.gc);
                    _ = self.retired.swapRemove(i);
                    stats.reclaimed_descriptors += 1;
                    self.total_reclaimed += 1;
                    if (unloaded_dll) {
                        stats.unloaded_dlls += 1;
                        self.total_dlls_unloaded += 1;
                    }
                } else {
                    stats.deferred_active += 1;
                    i += 1;
                }
            }
            needs_major_gc = self.hasQuiescentOldClosureCandidateLocked();
        }

        // 2. If quiescent and unpinned dynamic closures sit in old-gen, run major GC outside `publish_lock`.
        if (needs_major_gc) {
            self.rt.gc.collectMajorFull() catch {};
        }

        // 3. Reclaim dead dynamic closure cells whose owning DLL is no longer pinned by any regular
        //    cell or retired descriptor, and no live `GenGc` `.closure_obj` references them!
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        var dead_dyn: std.ArrayListUnmanaged(u32) = .empty;
        defer dead_dyn.deinit(self.allocator);
        var cit = self.cells.iterator();
        while (cit.next()) |kv| {
            const fid = kv.key_ptr.*;
            if (fid < 0x1000_0000) continue;
            const cell = kv.value_ptr.*;
            const desc = cell.current.load(.acquire);
            if (desc.active_frames.load(.acquire) > 0) continue;
            if (desc.native_patch) |np| {
                if (self.isNativePatchHeldByRegularOrRetiredLocked(np)) continue;
            } else if (desc.bc_module_owned) |bm| {
                if (self.isBcModHeldByRegularOrRetiredLocked(bm)) continue;
            } else if (desc.tier != .bytecode) {
                continue;
            }
            if (self.isDynamicCellHeldByGcClosuresLocked(fid)) continue;
            dead_dyn.append(self.allocator, fid) catch continue;
        }
        for (dead_dyn.items) |fid| {
            if (self.cells.fetchRemove(fid)) |kv| {
                const cell = kv.value;
                for (cell.history.items) |hd| {
                    if (hd.destroyOwned(self.allocator, &self.rt.gc)) {
                        stats.unloaded_dlls += 1;
                        self.total_dlls_unloaded += 1;
                    }
                    stats.reclaimed_descriptors += 1;
                    self.total_reclaimed += 1;
                }
                cell.history.deinit(self.allocator);
                const cur = cell.current.load(.acquire);
                if (cur.destroyOwned(self.allocator, &self.rt.gc)) {
                    stats.unloaded_dlls += 1;
                    self.total_dlls_unloaded += 1;
                }
                stats.reclaimed_descriptors += 1;
                self.total_reclaimed += 1;
                self.allocator.destroy(cell);
            }
        }
        return stats;
    }

    // ========================================================================
    // Explicit Transactional Module Reload & Schema Migration (NEVER silent!)
    // ========================================================================
    pub fn beginModuleReload(self: *HotReloadRuntime, new_schema_hash: []const u8, to_epoch: u64) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        if (self.active_tx != null) return error.ReloadTxAlreadyActive;
        if (to_epoch != self.static_state.epoch + 1) return error.InvalidMigrationEpoch;
        if (!r04_id.isValidDigest(new_schema_hash)) return error.PatchVerificationFailed;
        self.active_tx = .{
            .from_epoch = self.static_state.epoch,
            .to_epoch = to_epoch,
            .new_schema_hash = try copyDigest71(new_schema_hash),
        };
    }

    pub fn stageModuleMigration(
        self: *HotReloadRuntime,
        transform: *const fn ([]const i64, std.mem.Allocator) anyerror![]i64,
    ) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        var tx = &(self.active_tx orelse return error.NoActiveReloadTx);
        const transformed = transform(self.static_state.values, self.allocator) catch {
            // Automatic rollback on transform failure, preserving previous state intact!
            tx.freeStaged(self.allocator);
            self.active_tx = null;
            return error.MigrationTransformFailed;
        };
        if (tx.staged_values) |sv| self.allocator.free(sv);
        tx.staged_values = transformed;
        tx.validated = true;
    }

    /// Stage a full `.ts` VM module schema migration (`tsfg-runtime --serve`):
    /// verifies the new `TSFGR05B` bytecode against `tx.new_schema_hash`, validates all
    /// `preserve_slots` and `default_vals`, and automatically rolls back on ANY error!
    pub fn stageVmModuleMigration(
        self: *HotReloadRuntime,
        bytecode_bytes: []const u8,
        preserve_slots: []const SlotCopyMapping,
        default_vals: []const SlotDefaultTyped,
        init_fn_indices: []const u32,
        fail_transform: bool,
    ) HotReloadError!usize {
        if (self.stopped) return error.RuntimeStopped;
        const vm_inst = self.attached_vm orelse return error.NoActiveReloadTx;

        // Verify new bytecode strictly before taking publish lock
        const owned_mod = self.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(owned_mod);
        owned_mod.* = .{
            .mod = bc.verifyAndPredecode(self.allocator, bytecode_bytes, vm_inst.mod.abi_hash) catch {
                self.abortActiveTx();
                return error.BytecodeVerificationFailed;
            },
        };
        errdefer owned_mod.mod.deinit();

        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        var tx = &(self.active_tx orelse return error.NoActiveReloadTx);

        const fail_and_rollback = struct {
            fn abort(rt_hr: *HotReloadRuntime, t: *ModuleReloadTx, err: HotReloadError) HotReloadError {
                t.freeStaged(rt_hr.allocator);
                rt_hr.active_tx = null;
                rt_hr.total_rejections += 1;
                return err;
            }
        }.abort;

        if (fail_transform) {
            return fail_and_rollback(self, tx, error.MigrationTransformFailed);
        }

        const new_mod_schema = r04_id.formatDigest(owned_mod.mod.static_schema_hash);
        if (!std.mem.eql(u8, &new_mod_schema, &tx.new_schema_hash)) {
            return fail_and_rollback(self, tx, error.DataMigrationForbidden);
        }

        const old_gcount: usize = vm_inst.globals.len;
        const new_gcount: usize = owned_mod.mod.global_count;

        // Validate every preserve mapping & reject duplicates / out-of-bounds slots
        const seen_dst = self.allocator.alloc(bool, new_gcount) catch return fail_and_rollback(self, tx, error.OutOfMemory);
        defer self.allocator.free(seen_dst);
        @memset(seen_dst, false);

        for (preserve_slots) |m| {
            if (m.from_slot >= old_gcount or m.to_slot >= new_gcount) {
                return fail_and_rollback(self, tx, error.MigrationTransformFailed);
            }
            if (seen_dst[m.to_slot]) {
                return fail_and_rollback(self, tx, error.MigrationTransformFailed);
            }
            seen_dst[m.to_slot] = true;
        }
        for (default_vals) |d| {
            if (d.slot >= new_gcount) {
                return fail_and_rollback(self, tx, error.MigrationTransformFailed);
            }
        }
        for (init_fn_indices) |ii| {
            if (ii >= owned_mod.mod.functions.len) {
                return fail_and_rollback(self, tx, error.MigrationTransformFailed);
            }
        }

        const staged_i64 = self.allocator.alloc(i64, new_gcount) catch return fail_and_rollback(self, tx, error.OutOfMemory);
        @memset(staged_i64, 0);
        for (preserve_slots) |m| {
            staged_i64[m.to_slot] = vm_inst.globals[m.from_slot].asI64();
        }
        for (default_vals) |d| {
            staged_i64[d.slot] = d.value.asI64();
        }

        const copy_preserve = self.allocator.dupe(SlotCopyMapping, preserve_slots) catch {
            self.allocator.free(staged_i64);
            return fail_and_rollback(self, tx, error.OutOfMemory);
        };
        const copy_defaults = self.allocator.dupe(SlotDefaultTyped, default_vals) catch {
            self.allocator.free(copy_preserve);
            self.allocator.free(staged_i64);
            return fail_and_rollback(self, tx, error.OutOfMemory);
        };
        const copy_inits = self.allocator.dupe(u32, init_fn_indices) catch {
            self.allocator.free(copy_defaults);
            self.allocator.free(copy_preserve);
            self.allocator.free(staged_i64);
            return fail_and_rollback(self, tx, error.OutOfMemory);
        };

        tx.freeStaged(self.allocator);
        tx.staged_values = staged_i64;
        tx.staged_vm_mod = owned_mod;
        tx.staged_preserve = copy_preserve;
        tx.staged_defaults = copy_defaults;
        tx.staged_init_fns = copy_inits;
        tx.validated = true;
        return new_gcount;
    }

    fn abortActiveTx(self: *HotReloadRuntime) void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.active_tx) |*tx| {
            tx.freeStaged(self.allocator);
            self.active_tx = null;
        }
        self.total_rejections += 1;
    }

    pub fn commitModuleReload(self: *HotReloadRuntime) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        var tx = self.active_tx orelse return error.NoActiveReloadTx;
        if (!tx.validated or tx.staged_values == null) return error.ReloadTxNotStaged;

        // Swap static state block atomically; live SlotDescriptors remain 100% immutable!
        // Subsequent upgrades validate against `self.static_state.schema_hash` under `publish_lock`.
        self.allocator.free(self.static_state.values);
        self.static_state.values = tx.staged_values.?;
        tx.staged_values = null;
        self.static_state.schema_hash = tx.new_schema_hash;
        self.static_state.epoch = tx.to_epoch;
        tx.freeStaged(self.allocator);
        self.active_tx = null;
    }

    /// Atomically commit a staged VM module schema migration:
    ///   1. Snapshots preserved live VM global values (including GC-rooted `GcObject*`!).
    ///   2. Swaps `attached_vm.mod`, `attached_vm.globals`, `attached_vm.global_init`, `attached_vm.hot_slots`.
    ///   3. Runs new module initializers (`$moduleInit`) so newly added globals receive TS initializers.
    ///   4. Restores preserved live values and applies explicit `default_vals` overrides cleanly.
    ///   5. Retires old `FunctionCell` descriptors and binds new module's functions under new `staticSchemaHash`.
    pub fn commitVmModuleMigration(self: *HotReloadRuntime) HotReloadError!ReclaimStats {
        if (self.stopped) return error.RuntimeStopped;
        const vm_inst = self.attached_vm orelse return error.NoActiveReloadTx;

        var new_mod_owned: *OwnedBcModule = undefined;
        var preserve_slice: []SlotCopyMapping = &.{};
        var defaults_slice: []SlotDefaultTyped = &.{};
        var init_fns_slice: []u32 = &.{};
        var new_schema: [71]u8 = undefined;
        var to_epoch: u64 = 0;
        var staged_i64: []i64 = &.{};

        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();
            if (self.stopped) return error.RuntimeStopped;
            var tx = self.active_tx orelse return error.NoActiveReloadTx;
            if (!tx.validated or tx.staged_vm_mod == null or tx.staged_values == null) {
                return error.ReloadTxNotStaged;
            }
            new_mod_owned = tx.staged_vm_mod.?;
            tx.staged_vm_mod = null;
            staged_i64 = tx.staged_values.?;
            tx.staged_values = null;
            preserve_slice = tx.staged_preserve orelse &.{};
            tx.staged_preserve = null;
            defaults_slice = tx.staged_defaults orelse &.{};
            tx.staged_defaults = null;
            init_fns_slice = tx.staged_init_fns orelse &.{};
            tx.staged_init_fns = null;
            new_schema = tx.new_schema_hash;
            to_epoch = tx.to_epoch;
            self.active_tx = null;
        }
        defer if (preserve_slice.len > 0) self.allocator.free(preserve_slice);
        defer if (defaults_slice.len > 0) self.allocator.free(defaults_slice);
        defer if (init_fns_slice.len > 0) self.allocator.free(init_fns_slice);

        // Snapshot preserved live global values & root any `.ref` pointers across `$moduleInit` GC!
        const new_gcount: usize = new_mod_owned.mod.global_count;
        const snap_vals = self.allocator.alloc(vm.TypedVal, preserve_slice.len) catch {
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };
        defer self.allocator.free(snap_vals);
        const snap_init = self.allocator.alloc(bool, preserve_slice.len) catch {
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };
        defer self.allocator.free(snap_init);
        const snap_roots = self.allocator.alloc(gc_mod.RootSlot, preserve_slice.len) catch {
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };
        defer self.allocator.free(snap_roots);

        for (preserve_slice, 0..) |m, idx| {
            snap_vals[idx] = vm_inst.globals[m.from_slot];
            snap_init[idx] = vm_inst.global_init[m.from_slot];
            if (snap_vals[idx].tag.isManagedRef() and snap_vals[idx].obj_ptr != null) {
                snap_roots[idx] = .{ .kind = .live_ref, .ptr = snap_vals[idx].obj_ptr };
            } else {
                snap_roots[idx] = .{ .kind = .scalar, .ptr = null };
            }
        }
        var root_frame = gc_mod.RootFrame{ .slots = snap_roots };
        self.rt.gc.pushRootFrame(&root_frame);
        defer self.rt.gc.popRootFrame(&root_frame);

        // Allocate replacement slices for attached_vm using vm_inst.rt.allocator (matches VmInstance.deinitInternal!)
        const new_globals = vm_inst.rt.allocator.alloc(vm.TypedVal, new_gcount) catch {
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };
        @memset(new_globals, vm.TypedVal.undef());
        const new_global_init = vm_inst.rt.allocator.alloc(bool, new_gcount) catch {
            vm_inst.rt.allocator.free(new_globals);
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };
        @memset(new_global_init, false);
        const new_slots = vm_inst.rt.allocator.alloc(vm.HotPatchSlot, new_mod_owned.mod.functions.len) catch {
            vm_inst.rt.allocator.free(new_global_init);
            vm_inst.rt.allocator.free(new_globals);
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };
        for (new_slots, 0..) |*sl, fi| {
            sl.* = .{
                .current = .{
                    .tier = .base_bytecode,
                    .code_version = 1,
                    .patch_mod = &new_mod_owned.mod,
                    .patch_fn_idx = @intCast(fi),
                },
            };
        }

        // Retain new_mod_owned inside owned_migrated_mods so it outlives attached_vm until destroy!
        self.owned_migrated_mods.append(self.allocator, new_mod_owned) catch {
            vm_inst.rt.allocator.free(new_slots);
            vm_inst.rt.allocator.free(new_global_init);
            vm_inst.rt.allocator.free(new_globals);
            new_mod_owned.release(self.allocator);
            self.allocator.free(staged_i64);
            return error.OutOfMemory;
        };

        // Atomically swap VM module + globals + FunctionCells under publish_lock
        {
            self.publish_lock.lock();
            defer self.publish_lock.unlock();

            for (vm_inst.hot_slots) |*old_sl| old_sl.history.deinit(vm_inst.rt.allocator);
            if (vm_inst.hot_slots.len > 0) vm_inst.rt.allocator.free(vm_inst.hot_slots);
            vm_inst.rt.allocator.free(vm_inst.globals);
            vm_inst.rt.allocator.free(vm_inst.global_init);

            vm_inst.mod = &new_mod_owned.mod;
            vm_inst.globals = new_globals;
            vm_inst.global_init = new_global_init;
            vm_inst.hot_slots = new_slots;

            self.allocator.free(self.static_state.values);
            self.static_state.values = staged_i64;
            self.static_state.schema_hash = new_schema;
            self.static_state.epoch = to_epoch;

            // Retire all existing regular module cells' descriptors and history, preserving
            // dynamically registered closure cells (`>= 0x1000_0000`) until unreferenced in GC.
            const ep = self.global_epoch.fetchAdd(1, .acq_rel) + 1;
            var regular_ids: std.ArrayListUnmanaged(u32) = .empty;
            defer regular_ids.deinit(self.allocator);
            var cit = self.cells.keyIterator();
            while (cit.next()) |kp| {
                if (kp.* < 0x1000_0000) {
                    regular_ids.append(self.allocator, kp.*) catch {};
                }
            }
            for (regular_ids.items) |fid| {
                if (self.cells.fetchRemove(fid)) |kv| {
                    const cell = kv.value;
                    for (cell.history.items) |hd| {
                        hd.retired_epoch = ep;
                        hd.retired = true;
                        self.retired.append(self.allocator, hd) catch {};
                    }
                    cell.history.deinit(self.allocator);
                    const cur = cell.current.load(.acquire);
                    cur.retired_epoch = ep;
                    cur.retired = true;
                    self.retired.append(self.allocator, cur) catch {};
                    self.allocator.destroy(cell);
                }
            }

            for (0..new_mod_owned.mod.functions.len) |fi| {
                const fid_u32: u32 = @intCast(fi);
                const desc = self.allocator.create(SlotDescriptor) catch return error.OutOfMemory;
                desc.* = .{
                    .function_id = fid_u32,
                    .code_version = 1,
                    .tier = .bytecode,
                    .is_base = true,
                    .kind = .function,
                    .is_exported = false,
                    .native_abi = .none,
                    .signature_hash = ZERO_DIGEST,
                    .effect_hash = ZERO_DIGEST,
                    .capture_layout_hash = ZERO_DIGEST,
                    .static_schema_hash = new_schema,
                    .bc_module = &new_mod_owned.mod,
                    .bc_module_owned = null,
                    .bc_fn_id = new_mod_owned.mod.functions[fi].function_id,
                    .bc_fn_idx = fid_u32,
                };
                self.insertNewCellLocked(fid_u32, .function, false, "", desc) catch return error.OutOfMemory;
            }
        }

        // Run new module initializers so newly added globals receive their TS initializers!
        for (init_fns_slice) |ii| {
            if (ii < vm_inst.mod.functions.len) {
                _ = vm_inst.callFunction(vm_inst.mod.functions[ii].function_id, &.{}, .{}, null);
            }
        }

        // Restore snapshotted preserved live globals (with relocated GC pointers!) over initialized defaults!
        for (preserve_slice, 0..) |m, idx| {
            if (snap_init[idx]) {
                var v = snap_vals[idx];
                if (v.tag.isManagedRef() and snap_roots[idx].ptr != null) {
                    v.obj_ptr = snap_roots[idx].ptr;
                    v.payload = snap_roots[idx].ptr.?.id;
                }
                vm_inst.globals[m.to_slot] = v;
                vm_inst.global_init[m.to_slot] = true;
            }
        }
        // Apply explicit transform/default overrides!
        for (defaults_slice) |d| {
            vm_inst.globals[d.slot] = d.value;
            vm_inst.global_init[d.slot] = true;
        }

        return self.reclaimRetired();
    }

    pub fn rollbackModuleReload(self: *HotReloadRuntime) HotReloadError!void {
        self.publish_lock.lock();
        defer self.publish_lock.unlock();
        if (self.stopped) return error.RuntimeStopped;
        var tx = self.active_tx orelse return error.NoActiveReloadTx;
        tx.freeStaged(self.allocator);
        self.active_tx = null;
    }
};

// ============================================================================
// Embedded R09 Production Unit, Cross-Tier, Closure, VTable & Concurrency Tests
// ============================================================================
fn mockNativeV1(_: *anyopaque, _: *const R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a + b + 100;
}

fn mockNativeV2(_: *anyopaque, _: *const R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a * 2 + b + 200;
}

fn mockRecursiveV1(raw: *anyopaque, cbs: *const R09RtCallbacks, n: i32, _: i32) callconv(.c) i32 {
    if (n <= 0) return 1;
    return n + cbs.call_hot_i32(raw, 2, n - 1);
}

fn mockRecursiveV2(raw: *anyopaque, cbs: *const R09RtCallbacks, n: i32, _: i32) callconv(.c) i32 {
    if (n <= 0) return 10;
    return n * 2 + cbs.call_hot_i32(raw, 2, n - 1);
}

fn migrateAddSlot(old: []const i64, allocator: std.mem.Allocator) ![]i64 {
    const out = try allocator.alloc(i64, old.len + 1);
    @memcpy(out[0..old.len], old);
    out[old.len] = 999;
    return out;
}

fn migrateFail(_: []const i64, _: std.mem.Allocator) ![]i64 {
    return error.SimulatedMigrationFailure;
}

// Unified TsfgHotNativeFn test fixtures (sharing ONE R06Runtime / GenGc / StaticStateBlock!)
fn hotNativeLeafV1(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng orelse return 1));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const bonus: i32 = @intCast(hr.getStaticI64(0));
    out_val.* = TsfgVal.fromI32(x + 10 + bonus);
    return 0;
}

fn hotNativeLeafV3(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng orelse return 1));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const bonus: i32 = @intCast(hr.getStaticI64(0));
    // Allocate a young object on the SAME shared GenGc heap and read its field!
    const obj = hr.rt.gc.alloc(77, .class_instance, 1, 0) catch return 12;
    obj.scalars[0] = @intCast(x * 3 + bonus);
    out_val.* = TsfgVal.fromI32(@intCast(@as(i64, @bitCast(obj.scalars[0]))));
    return 0;
}

fn hotNativeCallerToCallee(eng: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    // Calls FunctionCell 10 (whether 10 is Bytecode OR Native!) via callHotC!
    var sub_out = TsfgVal.undef();
    const rc = HotReloadRuntime.callHotC(eng, 10, null, args, argc, &sub_out);
    if (rc != 0) return rc;
    out_val.* = TsfgVal.fromI32(sub_out.asI32() * 2);
    return 0;
}

fn hotNativeF64Double(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: f64 = if (argc > 0 and args != null) args.?[0].asF64() else 0.0;
    out_val.* = TsfgVal.fromF64(x * 2.5 + 1.25);
    return 0;
}

// Class method / override / getter / setter / static method fixtures (TsfgHotNativeFn!)
fn hotAnimalSpeakV1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    const delta = args.?[1].asI32();
    const base_hp: i32 = @intCast(@as(i64, @bitCast(recv.scalars[0])));
    out_val.* = TsfgVal.fromI32(base_hp + delta);
    return 0;
}

fn hotDogSpeakV1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    const delta = args.?[1].asI32();
    const base_hp: i32 = @intCast(@as(i64, @bitCast(recv.scalars[0])));
    out_val.* = TsfgVal.fromI32(base_hp * 2 + delta);
    return 0;
}

fn hotDogSpeakV3(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    const delta = args.?[1].asI32();
    const base_hp: i32 = @intCast(@as(i64, @bitCast(recv.scalars[0])));
    out_val.* = TsfgVal.fromI32(base_hp * 10 + delta);
    return 0;
}

fn hotGetHp(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 1 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    out_val.* = TsfgVal.fromI32(@intCast(@as(i64, @bitCast(recv.scalars[0]))));
    return 0;
}

fn hotSetHpV1(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    recv.scalars[0] = @bitCast(@as(i64, args.?[1].asI32()));
    out_val.* = TsfgVal.undef();
    return 0;
}

fn hotSetHpV2(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    if (argc < 2 or args == null) return 2;
    const recv = args.?[0].asObj() orelse return 3;
    // Hot-reloaded setter clamps minimum HP at 100!
    const v = @max(args.?[1].asI32(), 100);
    recv.scalars[0] = @bitCast(@as(i64, v));
    out_val.* = TsfgVal.undef();
    return 0;
}

fn hotStaticMakeV1(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out_val: *TsfgVal) callconv(.c) i32 {
    out_val.* = TsfgVal.fromI32(42);
    return 0;
}

fn hotStaticMakeV2(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, out_val: *TsfgVal) callconv(.c) i32 {
    out_val.* = TsfgVal.fromI32(84);
    return 0;
}

// Live closure body fixtures operating directly on GC-managed `env_obj`!
fn hotClosureNativeV1(_: ?*anyopaque, env_raw: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const env: *gc_mod.GcObject = @ptrCast(@alignCast(env_raw orelse return 4));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const cur: i32 = @intCast(@as(i64, @bitCast(env.scalars[0])));
    // Mutate captured env slot: cur += x
    const next = cur + x;
    env.scalars[0] = @bitCast(@as(i64, next));
    out_val.* = TsfgVal.fromI32(next);
    return 0;
}

fn hotClosureNativeV3(_: ?*anyopaque, env_raw: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const env: *gc_mod.GcObject = @ptrCast(@alignCast(env_raw orelse return 4));
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    const cur: i32 = @intCast(@as(i64, @bitCast(env.scalars[0])));
    // Hot-reloaded v3 body: cur += x * 10
    const next = cur + x * 10;
    env.scalars[0] = @bitCast(@as(i64, next));
    out_val.* = TsfgVal.fromI32(next);
    return 0;
}

fn makeHelperBytecode(allocator: std.mem.Allocator, fn_id: [32]u8, add_imm: i32) ![]u8 {
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{1} ** 32,
        .abi_hash = [_]u8{2} ** 32,
        .static_schema_hash = [_]u8{3} ** 32,
        .functions = &.{
            .{
                .function_id = fn_id,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = add_imm },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
}

fn makeVmCallerBytecode(allocator: std.mem.Allocator, fn_id: [32]u8, target_cell_id: i32) ![]u8 {
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{4} ** 32,
        .abi_hash = [_]u8{2} ** 32,
        .static_schema_hash = [_]u8{3} ** 32,
        .functions = &.{
            .{
                .function_id = fn_id,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = target_cell_id },
                    .{ .op = .host_call, .dst = 2, .a = 1, .b = 0, .imm32 = @bitCast(HOT_CALL_CAP_ID) },
                    .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
}

fn makeClosureBytecode(allocator: std.mem.Allocator, fn_id: [32]u8, mult_imm: i32) ![]u8 {
    // param0 = env_obj (*GcObject), param1 = x (i32)
    // Reads field 0 of env_obj (using r05-vm field layout: scalars[1+2*0] tag, scalars[1+2*0+1] payload)
    // Adds x * mult_imm, stores back into field 0, and returns new value!
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{5} ** 32,
        .abi_hash = [_]u8{2} ** 32,
        .static_schema_hash = [_]u8{3} ** 32,
        .functions = &.{
            .{
                .function_id = fn_id,
                .param_count = 2,
                .reg_count = 6,
                .ref_reg_mask = 1, // reg 0 is env_obj ref!
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 3, .imm32 = mult_imm },
                    .{ .op = .mul_i32, .dst = 4, .a = 1, .b = 3 },
                    .{ .op = .add_i32, .dst = 5, .a = 2, .b = 4 },
                    .{ .op = .field_set, .a = 0, .b = 0, .dst = 5, .imm32 = 0 },
                    .{ .op = .ret, .a = 5 },
                },
            },
        },
    });
}

test "R09 FunctionCell delayed lease protection, closure indirection, compatibility rejections, and module reload rollback/commit" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 2 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig1 = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const sig2 = "sha256:2222222222222222222222222222222222222222222222222222222222222222";
    const eff1 = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const eff2 = "sha256:4444444444444444444444444444444444444444444444444444444444444444";
    const cap1 = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const cap2 = "sha256:6666666666666666666666666666666666666666666666666666666666666666";
    const sch1 = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const sch2 = "sha256:8888888888888888888888888888888888888888888888888888888888888888";

    const contract = FunctionContract{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch1, &.{ 10, 20 });
    defer hr.deinit();

    try hr.registerInProcessNative(1, 1, contract, &mockNativeV1);
    try hr.registerInProcessNative(2, 1, contract, &mockRecursiveV1);

    // Closure stores stable FunctionId=1 + GC env object (captures 5), NEVER raw code address!
    const env_obj = try rt.gc.alloc(1, .closure_env, 1, 0);
    env_obj.scalars[0] = 5;
    const closure = HotClosure{
        .function_id = 1,
        .env_obj = env_obj,
        .capture_layout_hash = try copyDigest71(cap1),
    };
    const c1 = try hr.invokeClosureI32(closure, 7);
    try std.testing.expectEqual(@as(i32, 112), c1.value); // 7 + 5 + 100

    // Recursive v1: 3 + 2 + 1 + 1 = 7
    const r1 = try hr.invokeI32(2, 3, 0);
    try std.testing.expectEqual(@as(i32, 7), r1.value);

    // Acquire a DELAYED lease on v1 BEFORE publishing v2!
    var delayed_v1 = try hr.acquireLease(1);

    // Reject all incompatible upgrades while keeping v1 live!
    try std.testing.expectError(error.StaleCodeVersion, hr.publishInProcessNative(1, 1, contract, &mockNativeV2));
    try std.testing.expectError(error.SignatureMismatch, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig2,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    }, &mockNativeV2));
    try std.testing.expectError(error.EffectContractMismatch, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig1,
        .effect_hash = eff2,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    }, &mockNativeV2));
    try std.testing.expectError(error.CaptureLayoutMismatch, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap2,
        .static_schema_hash = sch1,
    }, &mockNativeV2));
    try std.testing.expectError(error.DataMigrationForbidden, hr.publishInProcessNative(1, 2, .{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch2,
    }, &mockNativeV2));

    // Publish valid v2 for both functions
    try hr.publishInProcessNative(1, 2, contract, &mockNativeV2);
    try hr.publishInProcessNative(2, 2, contract, &mockRecursiveV2);

    // Reclaim attempt while delayed_v1 is STILL ACTIVE must defer v1!
    const s1 = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 1), s1.reclaimed_descriptors); // fn 2 v1 reclaimed
    try std.testing.expectEqual(@as(u64, 1), s1.deferred_active); // fn 1 v1 still pinned!

    // New closure invocation immediately hits v2 WITHOUT rebuilding the closure!
    const c2 = try hr.invokeClosureI32(closure, 7);
    try std.testing.expectEqual(@as(i32, 219), c2.value); // 7*2 + 5 + 200
    try std.testing.expectEqual(@as(u64, 2), c2.code_version);

    // Delayed v1 lease STILL executes v1 safely!
    const d1 = hr.invokeWithLease(delayed_v1, 7, 5);
    try std.testing.expectEqual(@as(i32, 112), d1.value);
    try std.testing.expectEqual(@as(u64, 1), d1.code_version);
    delayed_v1.release();

    // Now v1 is cleanly reclaimed!
    const s2 = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 1), s2.reclaimed_descriptors);
    try std.testing.expectEqual(@as(u64, 0), s2.deferred_active);

    // Recursive v2: 6 + 4 + 2 + 10 = 22
    const r2 = try hr.invokeI32(2, 3, 0);
    try std.testing.expectEqual(@as(i32, 22), r2.value);

    // Explicit Module Reload Transaction: failed transform rolls back cleanly preserving [10, 20]
    try hr.beginModuleReload(sch2, 2);
    try std.testing.expectError(error.MigrationTransformFailed, hr.stageModuleMigration(&migrateFail));
    try std.testing.expectEqual(@as(u64, 1), hr.static_state.epoch);
    try std.testing.expectEqual(@as(usize, 2), hr.static_state.values.len);

    // Explicit Module Reload Transaction: commit migrates state [10, 20] -> [10, 20, 999]
    try hr.beginModuleReload(sch2, 2);
    try hr.stageModuleMigration(&migrateAddSlot);
    try hr.commitModuleReload();
    try std.testing.expectEqual(@as(u64, 2), hr.static_state.epoch);
    try std.testing.expectEqual(@as(usize, 3), hr.static_state.values.len);
    try std.testing.expectEqual(@as(i64, 999), hr.static_state.values[2]);
}

test "R09 ALL 4 Cross-Tier Directions (VM->VM, VM->Native, Native->VM, Native->Native) + 3-Phase Hot Reload on ONE Shared GenGc Heap" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const sch = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch, &.{5});
    defer hr.deinit();

    // Cell 10 (non-exported internal helper): starts on Native v1 (x + 10 + static[0]=5)
    try hr.registerHotNative(10, 1, .internal_helper, false, "helper_leaf", contract, &hotNativeLeafV1);
    // Cell 20 (exported VM caller): calls Cell 10 via HOT_CALL_CAP_ID and adds 1
    const vm_caller_fid = [_]u8{0x20} ** 32;
    const vm_caller_bc = try makeVmCallerBytecode(allocator, vm_caller_fid, 10);
    defer allocator.free(vm_caller_bc);
    try hr.publishBytecodeEx(20, 1, .function, true, "vm_caller", contract, vm_caller_bc, vm_caller_fid);
    // Cell 30 (exported Native caller): calls Cell 10 via callHotC and multiplies by 2
    try hr.registerHotNative(30, 1, .function, true, "native_caller", contract, &hotNativeCallerToCallee);
    // Cell 40 (f64 typed signature proving arbitrary TsfgVal signatures beyond i32!)
    try hr.registerHotNative(40, 1, .function, true, "f64_scale", contract, &hotNativeF64Double);

    // Direction 1: VM -> Native (Cell 20 Bytecode -> Cell 10 Native v1): (7 + 10 + 5) + 1 = 23
    const vm_to_nat = try hr.invokeVal(20, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, vm_to_nat.status);
    try std.testing.expectEqual(@as(i32, 23), vm_to_nat.value.asI32());
    try std.testing.expectEqual(Tier.bytecode, vm_to_nat.tier);

    // Direction 2: Native -> Native (Cell 30 Native -> Cell 10 Native v1): (7 + 10 + 5) * 2 = 44
    const nat_to_nat1 = try hr.invokeVal(30, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, nat_to_nat1.status);
    try std.testing.expectEqual(@as(i32, 44), nat_to_nat1.value.asI32());
    try std.testing.expectEqual(Tier.native, nat_to_nat1.tier);

    // Typed f64 TsfgVal invocation: 4.0 * 2.5 + 1.25 = 11.25
    const f64_res = try hr.invokeVal(40, null, &.{TsfgVal.fromF64(4.0)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, f64_res.status);
    try std.testing.expectEqual(@as(f64, 11.25), f64_res.value.asF64());

    // Phase 2: Hot-reload internal helper Cell 10 from Native v1 -> Verified R05 Bytecode v2 (x + 100)!
    const leaf_bc_fid = [_]u8{0x10} ** 32;
    const leaf_bc = try makeHelperBytecode(allocator, leaf_bc_fid, 100);
    defer allocator.free(leaf_bc);
    try hr.publishBytecodeEx(10, 2, .internal_helper, false, "helper_leaf", contract, leaf_bc, leaf_bc_fid);

    // Direction 3: VM -> VM (Cell 20 Bytecode -> Cell 10 Bytecode v2): (7 + 100) + 1 = 108
    const vm_to_vm = try hr.invokeVal(20, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, vm_to_vm.status);
    try std.testing.expectEqual(@as(i32, 108), vm_to_vm.value.asI32());

    // Direction 4: Native -> VM (Cell 30 Native -> Cell 10 Bytecode v2): (7 + 100) * 2 = 214
    const nat_to_vm = try hr.invokeVal(30, null, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, nat_to_vm.status);
    try std.testing.expectEqual(@as(i32, 214), nat_to_vm.value.asI32());

    // Phase 3: Hot-reload internal helper Cell 10 from Bytecode v2 -> New Native v3 (allocates on SAME GenGc heap!)
    const young_before = rt.gc.stats.young_count;
    try hr.publishHotNative(10, 3, contract, &hotNativeLeafV3);

    // Both VM -> New Native AND Native -> New Native share StaticStateBlock (5) & GenGc heap!
    const vm_to_nat3 = try hr.invokeVal(20, null, &.{TsfgVal.fromI32(7)}); // (7*3 + 5) + 1 = 27
    try std.testing.expectEqual(@as(i32, 27), vm_to_nat3.value.asI32());
    const nat_to_nat3 = try hr.invokeVal(30, null, &.{TsfgVal.fromI32(7)}); // (7*3 + 5) * 2 = 52
    try std.testing.expectEqual(@as(i32, 52), nat_to_nat3.value.asI32());
    try std.testing.expect(rt.gc.stats.young_count >= young_before + 2);

    const rec = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 2), rec.reclaimed_descriptors);
    try std.testing.expectEqual(@as(usize, 0), hr.retired.items.len);
}

test "R09 Class Method, Override, Getter/Setter, Static Method VTable Hot-Reload + Live Closure Across Moving Minor GC" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const cap_bad = "sha256:6666666666666666666666666666666666666666666666666666666666666666";
    const sch = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch, &.{});
    defer hr.deinit();

    // Register Class VTable FunctionCells:
    //   100 = Animal#speak, 101 = Dog#speak (override), 102 = Animal#get_hp, 103 = Animal#set_hp, 104 = Animal.make (static)
    try hr.registerHotNative(100, 1, .method, false, "Animal#speak", contract, &hotAnimalSpeakV1);
    try hr.registerHotNative(101, 1, .method, false, "Dog#speak", contract, &hotDogSpeakV1);
    try hr.registerHotNative(102, 1, .getter, false, "Animal#hp.get", contract, &hotGetHp);
    try hr.registerHotNative(103, 1, .setter, false, "Animal#hp.set", contract, &hotSetHpV1);
    try hr.registerHotNative(104, 1, .static_method, false, "Animal.make", contract, &hotStaticMakeV1);

    // Animal (type_id = 1000) vtable: [0]=speak(100), [1]=get_hp(102), [2]=set_hp(103)
    try hr.registerClassVTable(1000, &.{ 100, 102, 103 });
    // Dog extends Animal (type_id = 1001) vtable: [0]=Dog#speak(101), [1]=inherited get_hp(102), [2]=inherited set_hp(103)
    try hr.registerClassVTable(1001, &.{ 101, 102, 103 });

    // Allocate live Animal and Dog instances on GenGc heap & hold via static_typed so minor GC relocates them!
    const animal = try rt.gc.alloc(1000, .class_instance, 1, 0);
    animal.scalars[0] = 50;
    const dog = try rt.gc.alloc(1001, .class_instance, 1, 0);
    dog.scalars[0] = 50;
    try hr.setStaticVal(0, TsfgVal.fromObj(animal));
    try hr.setStaticVal(1, TsfgVal.fromObj(dog));

    // v1 dispatch: Animal#speak(5) = 55, Dog#speak(5) = 105, Animal.make() = 42
    try std.testing.expectEqual(@as(i32, 55), (try hr.invokeMethodVal(hr.getStaticVal(0).asObj().?, 0, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 105), (try hr.invokeMethodVal(hr.getStaticVal(1).asObj().?, 0, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 42), (try hr.invokeVal(104, null, &.{})).value.asI32());

    // Trigger moving minor GC -> physical addresses of live animal & dog relocate!
    const dog_addr_before = @intFromPtr(dog);
    try rt.gc.collectMinor();
    const dog_after_gc = hr.getStaticVal(1).asObj().?;
    try std.testing.expect(@intFromPtr(dog_after_gc) != dog_addr_before);

    // Hot-reload Dog#speak override (v1 -> v3), Animal#set_hp setter (v1 -> v2 clamping >= 100), and Animal.make static method (v1 -> v2)!
    try hr.publishHotNative(101, 2, contract, &hotDogSpeakV3);
    try hr.publishHotNative(103, 2, contract, &hotSetHpV2);
    try hr.publishHotNative(104, 2, contract, &hotStaticMakeV2);

    // Existing relocated `dog` immediately executes hot-reloaded setter (clamps 20 -> 100) + getter (100) + Dog#speak v3 (100*10+5 = 1005)!
    _ = try hr.invokeMethodVal(dog_after_gc, 2, &.{TsfgVal.fromI32(20)});
    try std.testing.expectEqual(@as(i32, 100), (try hr.invokeMethodVal(dog_after_gc, 1, &.{})).value.asI32());
    try std.testing.expectEqual(@as(i32, 1005), (try hr.invokeMethodVal(dog_after_gc, 0, &.{TsfgVal.fromI32(5)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 84), (try hr.invokeVal(104, null, &.{})).value.asI32());

    // Now test LIVE CLOSURE 3-phase hot-reload (Native v1 -> Bytecode v2 -> Native v3) across moving minor GC!
    // Allocate closure env with 3 scalars + 1 edge (compatible with both native scalars[0] and VM field 0 layout if we use Native->Native or field layout):
    // Here we test BOTH:
    //   (a) Native v1 -> Native v3 preserving env_obj across moving minor GC
    //   (b) Bytecode v2 closure reading/mutating field 0 on a live GC env_obj across moving minor GC!
    try hr.registerHotNative(200, 1, .closure, false, "closure_acc", contract, &hotClosureNativeV1);
    const cl_env = try rt.gc.alloc(99, .closure_env, 1, 0);
    cl_env.scalars[0] = 10;
    const cl_env_addr_v1 = @intFromPtr(cl_env);
    const cl_id = try hr.createClosure(200, cl_env, cap);

    // Call v1: 10 + 3 = 13
    const r_cl1 = try hr.invokeClosureById(cl_id, &.{TsfgVal.fromI32(3)});
    try std.testing.expectEqual(@as(i32, 13), r_cl1.value.asI32());

    // Moving minor GC relocates cl_env to a NEW physical address!
    try rt.gc.collectMinor();
    const relocated_env = (try hr.getClosureEnv(cl_id)).?;
    try std.testing.expect(@intFromPtr(relocated_env) != cl_env_addr_v1);
    try std.testing.expectEqual(@as(i64, 13), @as(i64, @bitCast(relocated_env.scalars[0])));

    // Reject capture layout mismatch cleanly!
    try std.testing.expectError(error.CaptureLayoutMismatch, hr.publishHotNative(200, 2, .{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap_bad,
        .static_schema_hash = sch,
    }, &hotClosureNativeV3));

    // Hot-reload closure body to v3 (cur += x * 10) — existing live closure routes automatically!
    try hr.publishHotNative(200, 2, contract, &hotClosureNativeV3);
    const r_cl2 = try hr.invokeClosureById(cl_id, &.{TsfgVal.fromI32(4)});
    try std.testing.expectEqual(@as(i32, 53), r_cl2.value.asI32()); // 13 + 4*10 = 53!

    // Bytecode-tier live closure preserving VM field-layout env_obj across moving minor GC!
    const bc_cl_fid1 = [_]u8{0xC1} ** 32;
    const bc_cl_fid2 = [_]u8{0xC2} ** 32;
    const bc_cl_v1 = try makeClosureBytecode(allocator, bc_cl_fid1, 2);
    defer allocator.free(bc_cl_v1);
    const bc_cl_v2 = try makeClosureBytecode(allocator, bc_cl_fid2, 10);
    defer allocator.free(bc_cl_v2);
    try hr.publishBytecodeEx(201, 1, .closure, false, "bc_closure", contract, bc_cl_v1, bc_cl_fid1);
    const vm_cl_env = try rt.gc.alloc(100, .closure_env, 3, 1);
    vm_cl_env.scalars[1] = @intFromEnum(bc.ValTag.i32);
    vm_cl_env.scalars[2] = 7;
    const vm_cl_id = try hr.createClosure(201, vm_cl_env, cap);
    // v1: 7 + 3*2 = 13
    try std.testing.expectEqual(@as(i32, 13), (try hr.invokeClosureById(vm_cl_id, &.{TsfgVal.fromI32(3)})).value.asI32());
    // Force minor GC relocating vm_cl_env, then hot-reload closure body to v2 (*10)!
    try rt.gc.collectMinor();
    try hr.publishBytecodeEx(201, 2, .closure, false, "bc_closure", contract, bc_cl_v2, bc_cl_fid2);
    // v2: 13 + 3*10 = 43 on the EXACT SAME relocated env_obj!
    try std.testing.expectEqual(@as(i32, 43), (try hr.invokeClosureById(vm_cl_id, &.{TsfgVal.fromI32(3)})).value.asI32());
}

test "R09 SlotLease Deferred AOT StackMap Unregistration, Monotonic Rollback, and Clean Stop" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const sch = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig,
        .effect_hash = eff,
        .capture_layout_hash = cap,
        .static_schema_hash = sch,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch, &.{0});
    defer hr.deinit();
    hr.setRollbackHistoryDepth(4);

    // Publish v1 Native, v2 Native WITH AOT StackMap, v3 Bytecode
    try hr.registerHotNative(1, 1, .function, true, "f", contract, &hotNativeLeafV1);
    const roots_arr = [_]proto.RootEntry{.{ .kind = "live_ref", .slotOffset = 0, .tagOffset = -1 }};
    const sm_arr = [_]proto.SafepointEntry{.{ .frameSize = 16, .pcOffset = 32, .roots = &roots_arr }};
    try hr.publishHotNativeWithStackMap(1, 2, contract, &hotNativeLeafV3, &sm_arr);
    try std.testing.expectEqual(@as(usize, 1), rt.gc.aot_stackmaps.count());

    // Pin a SlotLease on v2 BEFORE rolling back!
    var v2_lease = try hr.acquireLease(1);
    try std.testing.expectEqual(@as(u64, 2), v2_lease.codeVersion());

    // Roll back from v2 -> v1 (monotonic codeVersion becomes 3!)
    // Because v2_lease is STILL ACTIVE, v2's AOT StackMap MUST NOT be unregistered yet!
    const rb1 = try hr.rollbackFunction(1);
    try std.testing.expectEqual(@as(u64, 3), rb1.code_version);
    try std.testing.expectEqual(@as(u64, 1), rb1.reclaim.deferred_active);
    try std.testing.expectEqual(@as(usize, 1), rt.gc.aot_stackmaps.count());

    // Live calls immediately execute restored v1 (7 + 10 = 17), while pinned lease still runs v2 (7 * 3 = 21)!
    try std.testing.expectEqual(@as(i32, 17), (try hr.invokeVal(1, null, &.{TsfgVal.fromI32(7)})).value.asI32());
    try std.testing.expectEqual(@as(i32, 21), hr.invokeWithLeaseVal(v2_lease, null, &.{TsfgVal.fromI32(7)}, .{}, null).value.asI32());

    // Release v2 lease -> reclaimRetired() unregisters v2's AOT StackMap cleanly!
    v2_lease.release();
    const rec = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 1), rec.reclaimed_descriptors);
    try std.testing.expectEqual(@as(u64, 0), rec.deferred_active);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.aot_stackmaps.count());

    // Rolling back again with empty history fails cleanly
    try std.testing.expectError(error.NoRollbackHistory, hr.rollbackFunction(1));

    hr.stop();
    try std.testing.expect(hr.stopped);
}

test "R09 4-thread concurrent callers interleaved with 20 rapid hot-reload publishes and epoch reclamation" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 2 * 1024 * 1024, 65536);
    defer rt.destroy();

    const sig1 = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const eff1 = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
    const cap1 = "sha256:5555555555555555555555555555555555555555555555555555555555555555";
    const sch1 = "sha256:7777777777777777777777777777777777777777777777777777777777777777";
    const contract = FunctionContract{
        .signature_hash = sig1,
        .effect_hash = eff1,
        .capture_layout_hash = cap1,
        .static_schema_hash = sch1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, sch1, &.{1});
    defer hr.deinit();
    try hr.registerInProcessNative(1, 1, contract, &mockNativeV1);

    const WorkerCtx = struct {
        hr: *HotReloadRuntime,
        done: *std.atomic.Value(bool),
        started: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        bad: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn run(ctx: *@This()) void {
            _ = ctx.started.fetchAdd(1, .acq_rel);
            while (!ctx.done.load(.acquire)) {
                const out = ctx.hr.invokeI32(1, 4, 3) catch {
                    _ = ctx.bad.fetchAdd(1, .monotonic);
                    continue;
                };
                // Must NEVER observe torn version/result!
                // Odd versions run mockNativeV1 (4+3+100 = 107), even versions run mockNativeV2 (8+3+200 = 211)
                const expected: i32 = if ((out.code_version % 2) == 1) 107 else 211;
                if (out.status != .ok or out.value != expected) {
                    _ = ctx.bad.fetchAdd(1, .monotonic);
                }
                _ = ctx.calls.fetchAdd(1, .monotonic);
            }
        }
    };

    var done = std.atomic.Value(bool).init(false);
    var ctx = WorkerCtx{ .hr = &hr, .done = &done };
    var threads: [3]std.Thread = undefined;
    for (0..3) |i| {
        threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx});
    }
    while (ctx.started.load(.acquire) < 3) {
        std.atomic.spinLoopHint();
    }

    // 20 rapid alternating hot-reload publishes while 3 threads hammer FunctionCell 1!
    for (2..22) |ver| {
        const before_calls = ctx.calls.load(.acquire);
        const target_fn: NativeI32Fn = if ((ver % 2) == 1) &mockNativeV1 else &mockNativeV2;
        try hr.publishInProcessNative(1, @intCast(ver), contract, target_fn);
        _ = hr.reclaimRetired();
        while (ctx.calls.load(.acquire) < before_calls + 25) {
            std.atomic.spinLoopHint();
        }
    }

    done.store(true, .release);
    for (0..3) |i| threads[i].join();

    _ = hr.reclaimRetired();
    try std.testing.expectEqual(@as(u64, 0), ctx.bad.load(.acquire));
    try std.testing.expect(ctx.calls.load(.acquire) > 100);
    try std.testing.expectEqual(@as(usize, 0), hr.retired.items.len);
}

test "R09 VM-Attached Transactional ModuleReloadTx (invalid stage auto-rollback, explicit rollback, and live GC object + global preservation on commit)" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes = [_]u8{0xAA} ** 32;
    const sch1_bytes = [_]u8{0x11} ** 32;
    const sch2_bytes = [_]u8{0x22} ** 32;
    const sch1_str = r04_id.formatDigest(sch1_bytes);
    const sch2_str = r04_id.formatDigest(sch2_bytes);

    // Module v1: 1 global (g[0] = counter i32), fn0 = init (g[0] = 10), fn1 = add(x) { g[0] += x; return g[0]; }
    const fid_init1 = [_]u8{0xA1} ** 32;
    const fid_add1 = [_]u8{0xA2} ** 32;
    const bc_v1 = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{1} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch1_bytes,
        .global_count = 1,
        .functions = &.{
            .{
                .function_id = fid_init1,
                .param_count = 0,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
                    .{ .op = .global_set, .a = 0, .imm32 = 0 },
                    .{ .op = .ret, .a = 0xFFFF },
                },
            },
            .{
                .function_id = fid_add1,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .add_i32, .dst = 2, .a = 1, .b = 0 },
                    .{ .op = .global_set, .a = 2, .imm32 = 0 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(bc_v1);

    // Module v2: 2 globals (g[0] = counter preserved, g[1] = multiplier initialized to 3),
    // fn0 = init (g[0] = 10; g[1] = 3), fn1 = add(x) { g[0] += x * g[1]; return g[0]; }
    const fid_init2 = [_]u8{0xB1} ** 32;
    const fid_add2 = [_]u8{0xB2} ** 32;
    const bc_v2 = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{2} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch2_bytes,
        .global_count = 2,
        .functions = &.{
            .{
                .function_id = fid_init2,
                .param_count = 0,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 0, .imm32 = 10 },
                    .{ .op = .global_set, .a = 0, .imm32 = 0 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 3 },
                    .{ .op = .global_set, .a = 1, .imm32 = 1 },
                    .{ .op = .ret, .a = 0xFFFF },
                },
            },
            .{
                .function_id = fid_add2,
                .param_count = 1,
                .reg_count = 5,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .global_get, .dst = 1, .imm32 = 0 },
                    .{ .op = .global_get, .dst = 2, .imm32 = 1 },
                    .{ .op = .mul_i32, .dst = 3, .a = 0, .b = 2 },
                    .{ .op = .add_i32, .dst = 4, .a = 1, .b = 3 },
                    .{ .op = .global_set, .a = 4, .imm32 = 0 },
                    .{ .op = .ret, .a = 4 },
                },
            },
        },
    });
    defer allocator.free(bc_v2);

    var base_mod = try bc.verifyAndPredecode(allocator, bc_v1, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch1_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, null);
    try hr.registerVmBaseFunction(0, .module_init, false, "$moduleInit", .{
        .signature_hash = &ZERO_DIGEST,
        .effect_hash = &ZERO_DIGEST,
        .capture_layout_hash = &ZERO_DIGEST,
        .static_schema_hash = &sch1_str,
    });
    try hr.registerVmBaseFunction(1, .function, true, "add", .{
        .signature_hash = &ZERO_DIGEST,
        .effect_hash = &ZERO_DIGEST,
        .capture_layout_hash = &ZERO_DIGEST,
        .static_schema_hash = &sch1_str,
    });

    // Run init & add(5): counter goes 10 -> 15
    _ = try hr.invokeVmFunction(0, &.{}, .{}, null);
    const r1 = try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(@as(i32, 15), r1.value.asI32());

    // 1. Invalid stage (out-of-bounds preserve slot) auto-rolls back and preserves epoch=1 and counter=15!
    try hr.beginModuleReload(&sch2_str, 2);
    try std.testing.expectError(
        error.MigrationTransformFailed,
        hr.stageVmModuleMigration(bc_v2, &.{.{ .from_slot = 99, .to_slot = 0 }}, &.{}, &.{0}, false),
    );
    try std.testing.expect(hr.active_tx == null);
    try std.testing.expectEqual(@as(u64, 1), hr.static_state.epoch);
    try std.testing.expectEqual(@as(i32, 20), (try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());

    // 2. Valid stage followed by explicit rollback preserves epoch=1 and counter=20!
    try hr.beginModuleReload(&sch2_str, 2);
    const staged_cnt = try hr.stageVmModuleMigration(bc_v2, &.{.{ .from_slot = 0, .to_slot = 0 }}, &.{}, &.{0}, false);
    try std.testing.expectEqual(@as(usize, 2), staged_cnt);
    try hr.rollbackModuleReload();
    try std.testing.expectEqual(@as(u64, 1), hr.static_state.epoch);
    try std.testing.expectEqual(@as(i32, 22), (try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(2)}, .{}, null)).value.asI32());

    // 3. Valid stage + commit migrates preserving counter=22 and initializing multiplier=3!
    try hr.beginModuleReload(&sch2_str, 2);
    _ = try hr.stageVmModuleMigration(bc_v2, &.{.{ .from_slot = 0, .to_slot = 0 }}, &.{}, &.{0}, false);
    _ = try hr.commitVmModuleMigration();
    try std.testing.expectEqual(@as(u64, 2), hr.static_state.epoch);
    try std.testing.expect(std.mem.eql(u8, &hr.static_state.schema_hash, &sch2_str));
    // Now add(5) runs v2: 22 + 5 * 3 = 37!
    const r_after = try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(@as(i32, 37), r_after.value.asI32());
}

fn c1GcTriggeringClosureArgFn(
    eng: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: *TsfgVal,
) callconv(.c) i32 {
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng orelse return 1));
    if (argc < 1 or args == null) return 2;
    // Force a moving minor GC WHILE `args[0]` holds a young closure env (tag == 6)!
    hr.rt.gc.collectMinor() catch return 12;
    const relocated_env = args.?[0].asObj() orelse return 3;
    const val: i32 = @intCast(@as(i64, @bitCast(relocated_env.scalars[0])));
    out_val.* = TsfgVal.fromI32(val + 1);
    return 0;
}

test "R09 C1 Regression: GC roots & in-place relocation for closure (tag=6) and all managed TsfgVal tags (5,6,7,8,9,14,15)" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const s1 = r04_id.sha256Parts(&.{"r09-c1-schema"});
    const sig = r04_id.sha256Parts(&.{"r09-c1-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-c1-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-c1-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &s1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, &s1, &.{});
    defer hr.deinit();

    // Verify TsfgVal.isManaged() covers ALL managed tags 5,6,7,8,9,14,15 and excludes scalars
    for ([_]u16{ 5, 6, 7, 8, 9, 14, 15 }) |t| {
        try std.testing.expect((TsfgVal{ .tag = t, .payload = 0 }).isManaged());
    }
    for ([_]u16{ 0, 1, 2, 3, 4, 10, 11, 12, 13 }) |t| {
        try std.testing.expect(!(TsfgVal{ .tag = t, .payload = 0 }).isManaged());
    }

    // 1. Store managed tag=6 (closure), tag=7 (array), tag=9 (heap string) in static_typed, trigger minor GC, deref!
    const env_obj = try rt.gc.alloc(601, .closure_env, 1, 0);
    env_obj.scalars[0] = 777;
    const arr_obj = try rt.gc.alloc(602, .array_backing, 1, 0);
    arr_obj.scalars[0] = 888;
    const str_obj = try rt.gc.alloc(603, .string_obj, 1, 0);
    str_obj.scalars[0] = 999;

    try hr.setStaticVal(0, TsfgVal.fromClosure(99, env_obj));
    try hr.setStaticVal(1, .{ .tag = 7, .payload = @intFromPtr(arr_obj) });
    try hr.setStaticVal(2, .{ .tag = 9, .payload = @intFromPtr(str_obj) });

    try rt.gc.collectMinor();
    try std.testing.expectEqual(@as(u64, 777), hr.getStaticVal(0).asObj().?.scalars[0]);
    try std.testing.expectEqual(@as(u64, 888), hr.getStaticVal(1).asObj().?.scalars[0]);
    try std.testing.expectEqual(@as(u64, 999), hr.getStaticVal(2).asObj().?.scalars[0]);

    // 2. Pass young closure (tag=6) to invokeVal -> callee triggers collectMinor() -> derefs relocated args[0]!
    try hr.registerHotNative(1, 1, .function, true, "c1Fn", contract, &c1GcTriggeringClosureArgFn);
    const young_env2 = try rt.gc.alloc(604, .closure_env, 1, 0);
    young_env2.scalars[0] = 12345;
    const out = try hr.invokeVal(1, null, &.{TsfgVal.fromClosure(99, young_env2)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 12346), out.value.asI32());
}

test "R09 H1 Regression: attached_vm delayed SlotLease executes pinned descriptor & invokeClosureById prepends env_obj" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes = [_]u8{0x55} ** 32;
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes = [_]u8{0x66} ** 32;
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig_v = r04_id.sha256Parts(&.{"r09-h1-sig"});
    const eff_v = r04_id.sha256Parts(&.{"r09-h1-eff"});
    const cap_v = r04_id.sha256Parts(&.{"r09-h1-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig_v,
        .effect_hash = &eff_v,
        .capture_layout_hash = &cap_v,
        .static_schema_hash = &sch_str,
    };

    const fid0 = [_]u8{0x11} ** 32;
    const fid1 = [_]u8{0x22} ** 32;
    // Base module:
    //   fn0(x): return x + 100
    //   fn1(env_obj, x): return field_get(env_obj, 0) + x
    const base_bytes = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{1} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 100 },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 2,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 },
                    .{ .op = .add_i32, .dst = 3, .a = 2, .b = 1 },
                    .{ .op = .ret, .a = 3 },
                },
            },
        },
    });
    defer allocator.free(base_bytes);

    // Patch module v2 for fn0: return x + 200
    const patch_bytes = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{2} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 200 },
                    .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(patch_bytes);

    var base_mod = try bc.verifyAndPredecode(allocator, base_bytes, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "fn0", contract);
    try hr.registerVmBaseFunction(1, .closure, false, "cl1", contract);

    // Acquire delayed lease on v1 BEFORE publishing v2!
    var v1_lease = try hr.acquireLease(0);
    try hr.publishVmBytecodePatch(0, patch_bytes, 0, contract, &abi_str, platform.TARGET_NAME, 2);

    // Delayed v1_lease MUST execute v1 (105), NOT v2 (205), even with attached_vm != null!
    const delayed_out = hr.invokeWithLeaseVal(v1_lease, null, &.{TsfgVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, delayed_out.status);
    try std.testing.expectEqual(@as(i32, 105), delayed_out.value.asI32());
    try std.testing.expectEqual(@as(u64, 1), delayed_out.code_version);
    v1_lease.release();
    _ = hr.reclaimRetired();

    // Fresh call executes v2 (205)!
    const fresh_out = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, fresh_out.status);
    try std.testing.expectEqual(@as(i32, 205), fresh_out.value.asI32());

    // Closure with env_obj != null on attached_vm MUST prepend env_obj and survive minor GC!
    const env_obj = try rt.gc.alloc(701, .closure_env, 3, 1);
    env_obj.scalars[1] = @intFromEnum(bc.ValTag.i32);
    env_obj.scalars[2] = 40;
    const cid = try hr.createClosure(1, env_obj, &cap_v);
    try rt.gc.collectMinor();
    const cl_out = try hr.invokeClosureById(cid, &.{TsfgVal.fromI32(7)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, cl_out.status);
    try std.testing.expectEqual(@as(i32, 47), cl_out.value.asI32());
}

fn h2TrappingHotNativeFn(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const TsfgVal, _: u32, _: *TsfgVal) callconv(.c) i32 {
    return 42;
}

test "R09 H2 Regression: vmHostCallHotCallback propagates callee trap and managed_exception to VM caller" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const s1 = r04_id.sha256Parts(&.{"r09-h2-schema"});
    const sig = r04_id.sha256Parts(&.{"r09-h2-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-h2-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-h2-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &s1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, &s1, &.{});
    defer hr.deinit();

    // Cell 20: trapping native TsfgHotNativeFn returning trap_code = 42
    try hr.registerHotNative(20, 1, .function, true, "trapLeaf", contract, &h2TrappingHotNativeFn);

    // Cell 21: VM bytecode caller invoking Cell 20 via HOT_CALL_CAP_ID
    const fid_caller1 = [_]u8{0x31} ** 32;
    const bc_caller1 = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x31} ** 32,
        .abi_hash = [_]u8{0x31} ** 32,
        .static_schema_hash = [_]u8{0x31} ** 32,
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_caller1,
            .param_count = 1,
            .reg_count = 3,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 20 },
                .{ .op = .host_call, .dst = 2, .a = 1, .b = 0, .imm32 = @intCast(HOT_CALL_CAP_ID) },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer allocator.free(bc_caller1);
    try hr.publishBytecodeEx(21, 1, .function, true, "vmCallsTrap", contract, bc_caller1, fid_caller1);

    const trap_res = try hr.invokeVal(21, null, &.{TsfgVal.fromI32(9)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.trap, trap_res.status);
    try std.testing.expectEqual(@as(i32, 42), trap_res.trap_code);

    // Cell 22: VM bytecode throwing managed exception (i32 999); Cell 23 calls Cell 22 via HOT_CALL_CAP_ID
    const fid_throw = [_]u8{0x32} ** 32;
    const bc_throw = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x32} ** 32,
        .abi_hash = [_]u8{0x32} ** 32,
        .static_schema_hash = [_]u8{0x32} ** 32,
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_throw,
            .param_count = 1,
            .reg_count = 2,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 999 },
                .{ .op = .throw_exc, .a = 1 },
            },
        }},
    });
    defer allocator.free(bc_throw);
    try hr.publishBytecodeEx(22, 1, .function, true, "throwLeaf", contract, bc_throw, fid_throw);

    const fid_caller2 = [_]u8{0x33} ** 32;
    const bc_caller2 = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x33} ** 32,
        .abi_hash = [_]u8{0x33} ** 32,
        .static_schema_hash = [_]u8{0x33} ** 32,
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_caller2,
            .param_count = 1,
            .reg_count = 3,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 22 },
                .{ .op = .host_call, .dst = 2, .a = 1, .b = 0, .imm32 = @intCast(HOT_CALL_CAP_ID) },
                .{ .op = .ret, .a = 2 },
            },
        }},
    });
    defer allocator.free(bc_caller2);
    try hr.publishBytecodeEx(23, 1, .function, true, "vmCallsThrow", contract, bc_caller2, fid_caller2);

    const exc_res = try hr.invokeVal(23, null, &.{TsfgVal.fromI32(1)});
    try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, exc_res.status);
    try std.testing.expectEqual(@as(i32, 999), exc_res.value.asI32());
}

fn m1UnifiedScale10(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    out_val.* = TsfgVal.fromI32(x * 10);
    return 0;
}

test "R09 M1 Regression: unified_val cell mirrored on attached_vm with zero split-brain" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes = [_]u8{0x77} ** 32;
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes = [_]u8{0x88} ** 32;
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig_v = r04_id.sha256Parts(&.{"r09-m1-sig"});
    const eff_v = r04_id.sha256Parts(&.{"r09-m1-eff"});
    const cap_v = r04_id.sha256Parts(&.{"r09-m1-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig_v,
        .effect_hash = &eff_v,
        .capture_layout_hash = &cap_v,
        .static_schema_hash = &sch_str,
    };

    const fid0 = [_]u8{0x41} ** 32;
    const fid1 = [_]u8{0x42} ** 32;
    // fn0(x) = call_direct fn1(x) + 1; fn1(x) = x * 2
    const base_bytes = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x41} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 3, .a = 1, .b = 2 },
                    .{ .op = .ret, .a = 3 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 2 },
                    .{ .op = .mul_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(base_bytes);

    var base_mod = try bc.verifyAndPredecode(allocator, base_bytes, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "caller", contract);
    try hr.registerVmBaseFunction(1, .internal_helper, false, "callee", contract);

    // Base bytecode: fn0(5) = 5*2 + 1 = 11
    try std.testing.expectEqual(@as(i32, 11), (try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());

    // Publish .unified_val TsfgHotNativeFn into fn1: both direct call & intra-VM call_direct see 5*10 = 50 / 51!
    try hr.publishHotNative(1, 2, contract, &m1UnifiedScale10);
    try std.testing.expectEqual(@as(i32, 50), (try hr.invokeVmFunction(1, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());
    try std.testing.expectEqual(@as(i32, 51), (try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null)).value.asI32());

    // Trapping .unified_val callee invoked via intra-VM call_direct MUST propagate trap!
    try hr.publishHotNative(1, 3, contract, &h2TrappingHotNativeFn);
    const tr = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{}, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.trap, tr.status);
}

test "R09 M2 Regression: stop() enforces error.RuntimeStopped across publish, register, rollback, and migration" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const s1 = r04_id.sha256Parts(&.{"r09-m2-schema1"});
    const s2 = r04_id.sha256Parts(&.{"r09-m2-schema2"});
    const sig = r04_id.sha256Parts(&.{"r09-m2-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-m2-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-m2-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &s1,
    };

    var hr = try HotReloadRuntime.init(allocator, rt, &s1, &.{10});
    defer hr.deinit();
    hr.setRollbackHistoryDepth(4);
    try hr.registerHotNative(1, 1, .function, true, "f1", contract, &hotNativeLeafV1);
    try hr.publishHotNative(1, 2, contract, &hotNativeLeafV3);

    hr.stop();

    try std.testing.expectError(error.RuntimeStopped, hr.registerHotNative(2, 1, .function, true, "f2", contract, &hotNativeLeafV1));
    try std.testing.expectError(error.RuntimeStopped, hr.publishHotNative(1, 3, contract, &hotNativeLeafV1));
    try std.testing.expectError(error.RuntimeStopped, hr.registerInProcessNative(3, 1, contract, &mockNativeV1));
    try std.testing.expectError(error.RuntimeStopped, hr.publishInProcessNative(1, 3, contract, &mockNativeV2));
    try std.testing.expectError(error.RuntimeStopped, hr.rollbackFunction(1));
    try std.testing.expectError(error.RuntimeStopped, hr.beginModuleReload(&s2, 2));
    try std.testing.expectError(error.RuntimeStopped, hr.stageModuleMigration(&migrateAddSlot));
    try std.testing.expectError(error.RuntimeStopped, hr.commitModuleReload());
    try std.testing.expectError(error.RuntimeStopped, hr.rollbackModuleReload());
    try std.testing.expectError(error.RuntimeStopped, hr.registerClassVTable(100, &.{1}));
}

test "R09 R2 Regression: vmHostCallHotCallback halts VM immediately on callee failure (zero post-trap global_set/field_set & unconditional failure precedence)" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes = [_]u8{0x91} ** 32;
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes = [_]u8{0x92} ** 32;
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig = r04_id.sha256Parts(&.{"r09-r2-halt-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-r2-halt-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-r2-halt-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &sch_str,
    };

    // Callee cell 22: throws managed_exception(999)
    const fid_throw = [_]u8{0x93} ** 32;
    const bc_throw = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x93} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid_throw,
            .param_count = 1,
            .reg_count = 2,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 1, .imm32 = 999 },
                .{ .op = .throw_exc, .a = 1 },
            },
        }},
    });
    defer allocator.free(bc_throw);

    // Caller (r0 = target obj, r1 = arg x):
    //   r2 = host_call(HOT_CALL_CAP_ID, 22, r1)   // callee throws managed_exception(999) -> VM MUST halt immediately!
    //   r3 = 777
    //   global_set g[0] = r3                      // MUST NOT execute!
    //   field_set r0.f0 = r3                      // MUST NOT execute!
    //   r4 = 100
    //   r5 = r4 / r2                              // div-by-zero MUST NOT execute or mask managed_exception(999)!
    //   ret r5
    const fid_caller = [_]u8{0x94} ** 32;
    const bc_caller = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x94} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 1,
        .functions = &.{.{
            .function_id = fid_caller,
            .param_count = 2,
            .reg_count = 7,
            .ops = &.{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_i32, .dst = 6, .imm32 = 22 },
                .{ .op = .host_call, .dst = 2, .a = 6, .b = 1, .imm32 = @intCast(HOT_CALL_CAP_ID) },
                .{ .op = .const_i32, .dst = 3, .imm32 = 777 },
                .{ .op = .global_set, .a = 3, .imm32 = 0 },
                .{ .op = .field_set, .a = 0, .b = 0, .dst = 3, .imm32 = 0 },
                .{ .op = .const_i32, .dst = 4, .imm32 = 100 },
                .{ .op = .div_i32, .dst = 5, .a = 4, .b = 2 },
                .{ .op = .ret, .a = 5 },
            },
        }},
    });
    defer allocator.free(bc_caller);

    // Part A: Standalone (unattached) bytecode path
    {
        var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
        defer hr.deinit();
        try hr.publishBytecodeEx(22, 1, .function, true, "throw999", contract, bc_throw, fid_throw);
        try hr.publishBytecodeEx(0, 1, .function, true, "caller", contract, bc_caller, fid_caller);

        const obj = try rt.gc.alloc(801, .class_instance, 3, 1);
        obj.scalars[1] = @intFromEnum(bc.ValTag.i32);
        obj.scalars[2] = 111;

        const out = try hr.invokeVal(0, null, &.{ TsfgVal.fromObj(obj), TsfgVal.fromI32(1) });
        try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, out.status);
        try std.testing.expectEqual(@as(i32, 999), out.value.asI32());
        // Post-trap field_set MUST NOT have run!
        try std.testing.expectEqual(@as(u64, 111), obj.scalars[2]);
    }

    // Part B: Attached VmInstance path (verifies BOTH global_set and field_set did NOT execute!)
    {
        var base_mod = try bc.verifyAndPredecode(allocator, bc_caller, abi_bytes);
        defer base_mod.deinit();
        const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
        defer vm_inst.destroy();

        var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
        defer hr.deinit();
        try hr.attachVmInstance(vm_inst, &abi_str);
        try hr.registerVmBaseFunction(0, .function, true, "caller", contract);
        try hr.publishBytecodeEx(22, 1, .function, true, "throw999", contract, bc_throw, fid_throw);

        const obj = try rt.gc.alloc(802, .class_instance, 3, 1);
        obj.scalars[1] = @intFromEnum(bc.ValTag.i32);
        obj.scalars[2] = 222;

        const out = try hr.invokeVal(0, null, &.{ TsfgVal.fromObj(obj), TsfgVal.fromI32(1) });
        try std.testing.expectEqual(rt_mod.BoundaryStatus.managed_exception, out.status);
        try std.testing.expectEqual(@as(i32, 999), out.value.asI32());
        // Post-trap global_set & field_set MUST NOT have run!
        try std.testing.expectEqual(false, vm_inst.global_init[0]);
        try std.testing.expectEqual(@as(u64, 222), obj.scalars[2]);
    }
}

fn reentrantNativeMidFn(
    eng_raw: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const x: i32 = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng_raw orelse return 13));
    const inner_args = [_]TsfgVal{TsfgVal.fromI32(x + 5)};
    var inner_out = TsfgVal.undef();
    // Re-enters attached_vm bytecode cell 2 while outer VM bytecode cell 0 is active (depth=1)!
    const rc = hr.callHot(2, null, &inner_args, &inner_out);
    if (rc != 0) return rc;
    if (out_val) |o| o.* = TsfgVal.fromI32(inner_out.asI32() * 2);
    return 0;
}

test "R09 Final R1 Regression (Critical-2): Re-entrant VM -> Native unified_val -> VM bytecode preserves depth & fuel without underflow" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes = [_]u8{0xA1} ** 32;
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes = [_]u8{0xA2} ** 32;
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig = r04_id.sha256Parts(&.{"r09-reentrant-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-reentrant-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-reentrant-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &sch_str,
    };

    const fid0 = [_]u8{0xA3} ** 32;
    const fid1 = [_]u8{0xA4} ** 32;
    const fid2 = [_]u8{0xA5} ** 32;
    // fn 0 (bytecode outer): calls fn 1 (patched to unified_val native), returns res + 1
    // fn 1 (base bytecode, patched to native `reentrantNativeMidFn`): calls fn 2 (bytecode leaf)
    // fn 2 (bytecode leaf): returns x * 3
    const bc_mod = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0xA6} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 4,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
                    .{ .op = .const_i32, .dst = 2, .imm32 = 1 },
                    .{ .op = .add_i32, .dst = 3, .a = 1, .b = 2 },
                    .{ .op = .ret, .a = 3 },
                },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .ret, .a = 0 },
                },
            },
            .{
                .function_id = fid2,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .const_i32, .dst = 1, .imm32 = 3 },
                    .{ .op = .mul_i32, .dst = 2, .a = 0, .b = 1 },
                    .{ .op = .ret, .a = 2 },
                },
            },
        },
    });
    defer allocator.free(bc_mod);

    var base_mod = try bc.verifyAndPredecode(allocator, bc_mod, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "outer", contract);
    try hr.registerVmBaseFunction(1, .internal_helper, false, "mid", contract);
    try hr.registerVmBaseFunction(2, .internal_helper, false, "leaf", contract);

    // Patch cell 1 to unified_val native that re-enters VM bytecode cell 2!
    try hr.publishHotNative(1, 2, contract, &reentrantNativeMidFn);

    // outer(10) -> mid(10) [native] -> leaf(15) [re-entrant bytecode] = 45 -> *2 = 90 -> +1 = 91!
    const out = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(10)}, .{ .semantic_fuel = 100, .call_depth = 16 }, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 91), out.value.asI32());
    try std.testing.expectEqual(@as(u32, 0), vm_inst.depth);
    // Fuel from BOTH outer (1) and re-entrant leaf (1) was deducted!
    try std.testing.expect(vm_inst.fuel <= 98);
}

fn nestedTrapOuterNative(
    eng_raw: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const x: i32 = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng_raw orelse return 13));
    const inner_args = [_]TsfgVal{TsfgVal.fromI32(x)};
    var inner_out = TsfgVal.undef();
    const rc = hr.callHot(1, null, &inner_args, &inner_out);
    if (rc != 0) return rc;
    if (out_val) |o| o.* = TsfgVal.fromI32(inner_out.asI32() + 1);
    return 0;
}

fn nestedTrapInnerNative(
    _: ?*anyopaque,
    _: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32 {
    const x: i32 = if (argc >= 1 and args != null) args.?[0].asI32() else 0;
    if (x == 0) return 3; // divide-by-zero trap!
    if (out_val) |o| o.* = TsfgVal.fromI32(x * 10);
    return 0;
}

test "R09 Final R2 Regression (Critical-1): Nested Native -> VM -> Native (trap) unwinds cleanly without depth underflow" {
    const allocator = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();

    const abi_bytes = [_]u8{0xB1} ** 32;
    const abi_str = r04_id.formatDigest(abi_bytes);
    const sch_bytes = [_]u8{0xB2} ** 32;
    const sch_str = r04_id.formatDigest(sch_bytes);
    const sig = r04_id.sha256Parts(&.{"r09-r2-nested-trap-sig"});
    const eff = r04_id.sha256Parts(&.{"r09-r2-nested-trap-eff"});
    const cap = r04_id.sha256Parts(&.{"r09-r2-nested-trap-cap"});
    const contract = FunctionContract{
        .signature_hash = &sig,
        .effect_hash = &eff,
        .capture_layout_hash = &cap,
        .static_schema_hash = &sch_str,
    };

    const fid0 = [_]u8{0xB3} ** 32;
    const fid1 = [_]u8{0xB4} ** 32;
    const fid2 = [_]u8{0xB5} ** 32;
    const bc_mod = try bc.encodeModule(allocator, .{
        .module_id = [_]u8{0xB6} ** 32,
        .abi_hash = abi_bytes,
        .static_schema_hash = sch_bytes,
        .global_count = 0,
        .functions = &.{
            .{
                .function_id = fid0,
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret, .a = 0 } },
            },
            .{
                .function_id = fid1,
                .param_count = 1,
                .reg_count = 3,
                .ops = &.{
                    .{ .op = .fuel, .a = 1 },
                    .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 2 },
                    .{ .op = .ret, .a = 1 },
                },
            },
            .{
                .function_id = fid2,
                .param_count = 1,
                .reg_count = 2,
                .ops = &.{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret, .a = 0 } },
            },
        },
    });
    defer allocator.free(bc_mod);

    var base_mod = try bc.verifyAndPredecode(allocator, bc_mod, abi_bytes);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(allocator, rt, &sch_str, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, &abi_str);
    try hr.registerVmBaseFunction(0, .function, true, "outer", contract);
    try hr.registerVmBaseFunction(1, .internal_helper, false, "vmMid", contract);
    try hr.registerVmBaseFunction(2, .internal_helper, false, "inner", contract);

    try hr.publishHotNative(0, 2, contract, &nestedTrapOuterNative);
    try hr.publishHotNative(2, 2, contract, &nestedTrapInnerNative);

    // Trapping nested call MUST unwind cleanly (no panic) and leave depth == 0!
    const trapped = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(0)}, .{ .semantic_fuel = 100, .call_depth = 16 }, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.trap, trapped.status);
    try std.testing.expectEqual(@as(u32, 0), vm_inst.depth);
    try std.testing.expectEqual(@as(u32, 0), hr.unified_call_depth);

    // Subsequent normal call MUST still succeed!
    const ok = try hr.invokeVmFunction(0, &.{vm.TypedVal.fromI32(5)}, .{ .semantic_fuel = 100, .call_depth = 16 }, null);
    try std.testing.expectEqual(rt_mod.BoundaryStatus.ok, ok.status);
    try std.testing.expectEqual(@as(i32, 51), ok.value.asI32());
}
