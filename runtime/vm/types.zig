// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const r04_id = @import("../identity.zig");
const platform = @import("../tsfg-platform.zig");
const VmInstance = @import("interpreter.zig").VmInstance;

pub const DIGEST_LEN: usize = 71;
pub const DigestBuf = [DIGEST_LEN]u8;
pub const DEFAULT_REG_STACK_SLOTS: usize = 4096;

pub const PatchTier = enum(u8) {
    base_bytecode = 0,
    patch_bytecode = 1,
    patch_native = 2,
};

pub const NativeAotCreateFn = *const fn () callconv(.c) ?*anyopaque;
pub const NativeAotDestroyFn = *const fn (*anyopaque) callconv(.c) void;
pub const NativeAotTrapFn = *const fn (*const anyopaque) callconv(.c) u32;
pub const NativeAotHasExcFn = *const fn (*const anyopaque) callconv(.c) i32;
pub const NativeAotTakeExcTagFn = *const fn (*const anyopaque) callconv(.c) u16;
pub const NativeAotTakeExcPayFn = *const fn (*anyopaque) callconv(.c) u64;
pub const NativeAotClearCallStateFn = *const fn (*anyopaque, u64, u32) callconv(.c) void;
pub const NativeAotStrMetaFn = *const fn () callconv(.c) [*:0]const u8;
pub const NativeAotModGlobalCountFn = *const fn () callconv(.c) u32;
pub const NativeAotGlobalCountFn = *const fn (*const anyopaque) callconv(.c) u32;
pub const NativeAotGlobalIsInitFn = *const fn (*const anyopaque, u32) callconv(.c) i32;
pub const NativeAotGlobalGetTagFn = *const fn (*anyopaque, u32) callconv(.c) u16;
pub const NativeAotGlobalGetPayFn = *const fn (*anyopaque, u32) callconv(.c) u64;
pub const NativeAotGlobalSetFn = *const fn (*anyopaque, u32, u16, u64) callconv(.c) void;
pub const NativeAotStrLenFn = *const fn (*anyopaque, u64) callconv(.c) u32;
pub const NativeAotStrGetU16Fn = *const fn (*anyopaque, u64, u32) callconv(.c) u16;
pub const NativeAotStrFromU16Fn = *const fn (*anyopaque, [*]const u16, u32) callconv(.c) u64;
pub const NativeGenericTypedFn = *const fn (*anyopaque, *u16, *u64, u32, [*]const u16, [*]const u64) callconv(.c) void;

pub const HotPatchError = error{
    InvalidFunctionIndex,
    SignatureMismatch,
    ContractMismatch,
    StaticSchemaMismatch,
    AbiHashMismatch,
    TargetTripleMismatch,
    ArityMismatch,
    BytecodeVerificationFailed,
    DigestMismatch,
    LibraryLoadFailed,
    SymbolNotFound,
    NoRollbackHistory,
    StaleCodeVersion,
    CapabilityDenied,
    OutOfMemory,
};

pub const PatchContract = struct {
    sig_hash: []const u8 = "",
    effect_hash: []const u8 = "",
    capture_layout_hash: []const u8 = "",
    static_schema_hash: []const u8 = "",
    abi_hash: []const u8 = "",
    target_triple: []const u8 = "",
};

pub const HotPatchEntry = struct {
    tier: PatchTier = .base_bytecode,
    code_version: u64 = 1,
    patch_mod: ?*const bc.VerifiedModule = null,
    patch_fn_idx: u32 = 0,
    native_ctx: ?*anyopaque = null,
    native_fn: ?NativeGenericTypedFn = null,
    native_trap: ?NativeAotTrapFn = null,
    native_has_exc: ?NativeAotHasExcFn = null,
    native_take_exc_tag: ?NativeAotTakeExcTagFn = null,
    native_take_exc_pay: ?NativeAotTakeExcPayFn = null,
    native_clear_call_state: ?NativeAotClearCallStateFn = null,
    native_global_count: ?NativeAotGlobalCountFn = null,
    native_global_is_init: ?NativeAotGlobalIsInitFn = null,
    native_global_get_tag: ?NativeAotGlobalGetTagFn = null,
    native_global_get_pay: ?NativeAotGlobalGetPayFn = null,
    native_global_set: ?NativeAotGlobalSetFn = null,
    native_str_len: ?NativeAotStrLenFn = null,
    native_str_get_u16: ?NativeAotStrGetU16Fn = null,
    native_str_from_u16: ?NativeAotStrFromU16Fn = null,
};

pub const OwnedPatchMod = struct {
    mod_ptr: *bc.VerifiedModule,
    retired: bool = false,
};

pub const OwnedNativePatch = struct {
    handle: platform.DynLibHandle,
    ctx: ?*anyopaque,
    destroy_fn: ?NativeAotDestroyFn,
    retired: bool = false,
};

pub const HotPatchSlot = struct {
    current: HotPatchEntry = .{},
    sig_hash: DigestBuf = @splat(0),
    has_sig: bool = false,
    effect_hash: DigestBuf = @splat(0),
    has_effect: bool = false,
    capture_layout_hash: DigestBuf = @splat(0),
    has_capture_layout: bool = false,
    static_schema_hash: DigestBuf = @splat(0),
    has_static_schema: bool = false,
    active_frames: u32 = 0,
    history: std.ArrayList(HotPatchEntry) = .empty,
};

pub const ValTag = bc.ValTag;
pub const Op = bc.Op;

pub const CANON_NAN_F64: u64 = rt_mod.CANON_NAN_F64_BITS;
pub const CANON_NAN_F32: u32 = rt_mod.CANON_NAN_F32_BITS;

pub const IntWrapRes = struct {
    tag: ValTag,
    bits: u64,
};

inline fn wrapBitsForWidth(raw_in: u64, width: i32) IntWrapRes {
    return switch (width) {
        8 => .{ .tag = .i32, .bits = @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw_in))))))) },
        -8 => .{ .tag = .u32, .bits = @as(u8, @truncate(raw_in)) },
        16 => .{ .tag = .i32, .bits = @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw_in))))))) },
        -16 => .{ .tag = .u32, .bits = @as(u16, @truncate(raw_in)) },
        -32 => .{ .tag = .u32, .bits = @as(u32, @truncate(raw_in)) },
        -64 => .{ .tag = .u64, .bits = raw_in },
        64 => .{ .tag = .i64, .bits = raw_in },
        else => .{ .tag = .i32, .bits = @as(u32, @truncate(raw_in)) },
    };
}

inline fn floatToWrapBits(f: f64, width: i32) u64 {
    @setFloatMode(.strict);
    if (!std.math.isFinite(f)) return 0;
    const t = @trunc(f);
    if (width == 64 or width == -64) {
        if (width == 64 and t >= -9223372036854775808.0 and t < 9223372036854775808.0) {
            return @bitCast(@as(i64, @intFromFloat(t)));
        }
        var rem = @rem(t, 18446744073709551616.0);
        if (rem < 0.0) rem += 18446744073709551616.0;
        if (rem >= 18446744073709551616.0 or rem < 0.0) return 0;
        return @intFromFloat(rem);
    }
    const rem = @rem(t, 4294967296.0);
    const iw: i64 = @intFromFloat(rem);
    return @as(u32, @truncate(@as(u64, @bitCast(iw))));
}

/// Tag-safe `Op.int_wrap`: truncates integer/bool payloads directly, converts floats via
/// JS-style trunc-mod-2^W (non-finite -> 0), and yields 0 for `undefined`/`null`/refs/handles.
pub inline fn evalIntWrapVal(tag: ValTag, raw: u64, width: i32) IntWrapRes {
    if (tag == .i32 or tag == .u32) {
        @branchHint(.likely);
        return wrapBitsForWidth(@as(u32, @truncate(raw)), width);
    }
    const bits: u64 = switch (tag) {
        .i64, .u64 => raw,
        .bool => if (raw != 0) 1 else 0,
        .f64 => floatToWrapBits(@bitCast(raw), width),
        .f32 => floatToWrapBits(@floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))), width),
        else => 0,
    };
    return wrapBitsForWidth(bits, width);
}

pub const TypedVal = struct {
    tag: ValTag = .@"undefined",
    payload: u64 = 0,
    obj_ptr: ?*gc_mod.GcObject = null,

    pub fn undef() TypedVal {
        return .{ .tag = .@"undefined" };
    }
    pub fn nullVal() TypedVal {
        return .{ .tag = .@"null" };
    }
    pub fn fromI32(v: i32) TypedVal {
        return .{ .tag = .i32, .payload = @as(u32, @bitCast(v)) };
    }
    pub fn fromU32(v: u32) TypedVal {
        return .{ .tag = .u32, .payload = v };
    }
    pub fn fromI64(v: i64) TypedVal {
        return .{ .tag = .i64, .payload = @bitCast(v) };
    }
    pub fn fromU64(v: u64) TypedVal {
        return .{ .tag = .u64, .payload = v };
    }
    pub fn fromBool(v: bool) TypedVal {
        return .{ .tag = .bool, .payload = if (v) 1 else 0 };
    }
    pub fn fromF32Bits(bits: u32) TypedVal {
        return .{ .tag = .f32, .payload = bits };
    }
    pub fn fromF64Bits(bits: u64) TypedVal {
        return .{ .tag = .f64, .payload = bits };
    }
    pub fn fromManaged(tag: ValTag, obj: *gc_mod.GcObject) TypedVal {
        return .{ .tag = tag, .payload = obj.getExistingStableId(), .obj_ptr = obj };
    }
    pub fn fromObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.ref, obj);
    }
    pub fn fromStringObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.string, obj);
    }
    pub fn fromArrayObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.array, obj);
    }
    pub fn fromSpanObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.span, obj);
    }
    pub fn fromClosureObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.closure, obj);
    }
    pub fn fromMapObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.map, obj);
    }
    pub fn fromSetObj(obj: *gc_mod.GcObject) TypedVal {
        return fromManaged(.set, obj);
    }
    pub fn toTsfgVal(self: TypedVal) rt_mod.TsfgVal {
        if (self.tag.isManagedRef()) {
            return .{
                .tag = @intFromEnum(self.tag),
                .flags = 0,
                .aux = if (self.obj_ptr) |p| (if (p.isCompact()) 0 else p.aux_u32) else 0,
                .payload = if (self.obj_ptr) |p| @intFromPtr(p) else 0,
            };
        }
        return .{
            .tag = @intFromEnum(self.tag),
            .flags = 0,
            .aux = 0,
            .payload = self.payload,
        };
    }
    pub fn fromTsfgVal(v: rt_mod.TsfgVal) TypedVal {
        const t = std.enums.fromInt(ValTag, v.tag) orelse .@"undefined";
        if (t.isManagedRef()) {
            const p = v.asGcPtr();
            return .{
                .tag = t,
                .payload = if (p) |o| o.getExistingStableId() else 0,
                .obj_ptr = p,
            };
        }
        return .{ .tag = t, .payload = v.payload, .obj_ptr = null };
    }
    pub fn asI32(self: TypedVal) i32 {
        return @bitCast(@as(u32, @truncate(self.payload)));
    }
    pub fn asU32(self: TypedVal) u32 {
        return @truncate(self.payload);
    }
    pub fn asI64(self: TypedVal) i64 {
        return switch (self.tag) {
            .i64, .u64 => @bitCast(self.payload),
            .u32 => @intCast(self.asU32()),
            else => @intCast(self.asI32()),
        };
    }
    pub fn asU64(self: TypedVal) u64 {
        return switch (self.tag) {
            .u64, .i64 => self.payload,
            .u32 => self.asU32(),
            else => @bitCast(@as(i64, self.asI32())),
        };
    }
    pub fn asF32(self: TypedVal) f32 {
        return @bitCast(@as(u32, @truncate(self.payload)));
    }
    pub fn asF64(self: TypedVal) f64 {
        return switch (self.tag) {
            .f64 => @bitCast(self.payload),
            .f32 => @floatCast(self.asF32()),
            .i64 => @floatFromInt(self.asI64()),
            .u64 => @floatFromInt(self.payload),
            .u32 => @floatFromInt(self.asU32()),
            else => @floatFromInt(self.asI32()),
        };
    }
};

// ============================================================================
// Zero-Circular-Import Hot-Reload Dispatch Hook (consumed by R09 HotReloadRuntime)
// ============================================================================
pub const HotDispatchResult = struct {
    handled: bool = false,
    value: TypedVal = TypedVal.undef(),
    trapped: bool = false,
    trap_code: []const u8 = "",
    threw: bool = false,
    exc_val: TypedVal = TypedVal.undef(),
};

pub const UnboxedDispatchStatus = enum(u8) {
    not_handled = 0,
    handled_wrote_frame = 1,
    handled_value = 2,
    trapped = 3,
    threw = 4,
};

pub const UnboxedDispatchResult = struct {
    status: UnboxedDispatchStatus = .not_handled,
    value: TypedVal = TypedVal.undef(),
    trap_code: []const u8 = "",
    exc_val: TypedVal = TypedVal.undef(),
};

pub const HotDispatchHook = struct {
    ctx: *anyopaque,
    dispatch_fn: *const fn (
        ctx: *anyopaque,
        vm_inst: *VmInstance,
        cell_id: u32,
        env_obj: ?*gc_mod.GcObject,
        args: []const TypedVal,
        is_explicit_hot: bool,
    ) HotDispatchResult,
    version_fn: ?*const fn (ctx: *anyopaque) u64 = null,
    register_bc_closure_fn: ?*const fn (
        ctx: *anyopaque,
        mod: *const bc.VerifiedModule,
        local_fn_idx: u32,
    ) ?u32 = null,
    /// Optional O(1) check returning false when `cell_id` is pure intra-VM bytecode so callers
    /// skip materializing `[16]TypedVal` arguments on every VM-to-VM call.
    is_native_cell_fn: ?*const fn (ctx: *anyopaque, cell_id: u32, is_explicit_hot: bool) bool = null,
    /// Optional zero-marshaling unboxed dispatch attempted before `materializeTypedArgs` so
    /// `VM -> AOT` calls on wide vectors pass `scalars`/`vregs` directly with `0` `vec_store` allocs.
    dispatch_unboxed_fn: ?*const fn (
        ctx: *anyopaque,
        vm_inst: *VmInstance,
        cell_id: u32,
        frame: @import("reg-file.zig").RegFrame,
        arg_base: u16,
        arg_count: u16,
        dst: u16,
        is_explicit_hot: bool,
    ) UnboxedDispatchResult = null,
};

pub const HostFnHook = struct {
    ctx: *anyopaque,
    call_fn: *const fn (
        ctx: *anyopaque,
        vm_inst: *VmInstance,
        name_u16: []const u16,
        args: []const TypedVal,
    ) HotDispatchResult,
};

// ============================================================================
// ECS Chunk Column Binding (for v3 `ecs_col_get` / `ecs_col_set` opcodes 152-153)
// ============================================================================
pub const EcsColKind = enum(u8) {
    f32 = 0,
    i32 = 1,
    f64 = 2,
    i64 = 3,
    u32 = 4,
    u64 = 5,
    bool = 6,
    i8 = 7,
    u8 = 8,
    i16 = 9,
    u16 = 10,
};

pub const EcsColSlice = struct {
    ptr: [*]u8,
    stride: usize,
    row_count: usize,
    writable: bool = false,
    field_offsets: []const u32 = &.{},
    field_kinds: []const EcsColKind = &.{},
    /// Optional direct binding to `DynamicColumn.field_buffers` (16B-aligned contiguous SoA per field).
    soa_field_buffers: []const []align(16) u8 = &.{},
    /// When true and `soa_field_buffers` is bound, writes mirror back into packed AoS `ptr`.
    sync_aos_on_write: bool = false,
};

pub const EcsChunkContext = struct {
    cols: []const EcsColSlice,
    /// Optional explicit chunk row count (`0..64` from `DynamicChunk.len`); defaults to `cols[0].row_count`.
    row_count: ?usize = null,

    pub inline fn rowCount(self: *const EcsChunkContext) usize {
        if (self.row_count) |rc| return rc;
        return if (self.cols.len > 0) self.cols[0].row_count else 0;
    }
};

// ============================================================================
// Debugger, Limits, Outcomes, and Validity-Bound Field/Method Inline Caches
// ============================================================================
pub const DebugBreakpoint = struct {
    fn_idx: ?u32 = null,
    pc: ?u32 = null,
    source_offset: ?u32 = null,
};

pub const DebugLocalSnapshot = struct {
    reg: u16,
    tag: ValTag,
    i32_val: i32,
    payload: u64,
    has_vec_data: bool = false,
    vec_data: [4][4]f32 = @splat(@splat(0.0)),
};

pub const DebugPauseEvent = struct {
    fn_idx: u32,
    pc: u32,
    source_start: u32,
    source_end: u32,
    call_depth: u32,
    call_stack_len: u8,
    call_stack: [16]u32,
    local_count: u8,
    locals: [16]DebugLocalSnapshot,
};

pub const DebugHook = struct {
    breakpoints: []const DebugBreakpoint = &.{},
    step_all: bool = false,
    max_events: usize = 64,
    events: std.ArrayList(DebugPauseEvent) = .empty,

    pub fn deinit(self: *DebugHook, allocator: std.mem.Allocator) void {
        self.events.deinit(allocator);
    }

    pub fn matches(self: *const DebugHook, fn_idx: u32, pc: u32, span: bc.SourceSpan) bool {
        if (self.step_all) return true;
        for (self.breakpoints) |bp| {
            if (bp.fn_idx) |bf| {
                if (bf != fn_idx) continue;
            }
            if (bp.pc) |bpc| {
                if (bpc == pc) return true;
                continue;
            }
            if (bp.source_offset) |off| {
                if (off >= span.start and off < @max(span.end, span.start + 1)) return true;
                continue;
            }
            if (bp.fn_idx != null) return true;
        }
        return false;
    }
};

pub const RequestLimits = struct {
    semantic_fuel: u64 = 4097,
    call_depth: u32 = 64,
    physical_instructions: u64 = 10_000_000,
    use_superinstructions: bool = true,
    enable_fuel_metering: bool = true,
    enable_stencil: bool = false,
    enable_tile_simd: bool = true,
    gc_stress_interval: u32 = 0,
    debug_hook: ?*DebugHook = null,
    pgo_profiler: ?*@import("profiler-pgo.zig").PgoProfiler = null,
    pgo_deopt_threshold: u8 = 8,
};

pub const OutcomeStatus = enum(u8) {
    ok = 0,
    managed_exception = 1,
    trap = 2,
    execution_abort = 3,
    invalid_request = 4,
};

pub const VmTrapFrame = struct {
    fn_idx: u32 = 0xFFFF_FFFF,
    pc: u32 = 0,
    mod: ?*const bc.VerifiedModule = null,
};

pub const ExecutionOutcome = struct {
    status: OutcomeStatus,
    value: TypedVal = TypedVal.undef(),
    code: []const u8 = "",
    rule_id: []const u8 = "",
    source_start: u32 = 0,
    source_end: u32 = 0,
    fail_pc: u32 = 0,
    fail_fn_idx: u32 = 0xFFFF_FFFF,
    trap_frame_count: u8 = 0,
    trap_frames: [rt_mod.TSFG_MAX_TRAP_FRAMES]VmTrapFrame = undefined,
    fuel_remaining: u64 = 0,
    fuel_consumed: u64 = 0,
    instructions_executed: u64 = 0,
    gc_alloc_delta: u64 = 0,
};

/// Validity-bound inline field cache (keyed by `type_id` + `code_version`, invalidated cleanly on version change).
pub const FieldInlineCache = struct {
    code_version: u64 = 0,
    type_id: u64 = 0,
    field_idx: u16 = 0,
    resolved_slot: u16 = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    invalidations: u64 = 0,

    pub fn lookup(self: *FieldInlineCache, ver: u64, tid: u64, fidx: u16) bool {
        if (self.code_version == ver and self.type_id == tid and self.field_idx == fidx) {
            self.hits += 1;
            return true;
        }
        if (self.code_version != 0 and self.code_version != ver) {
            self.invalidations += 1;
        }
        self.code_version = ver;
        self.type_id = tid;
        self.field_idx = fidx;
        self.resolved_slot = fidx;
        self.misses += 1;
        return false;
    }

    pub fn invalidate(self: *FieldInlineCache) void {
        if (self.code_version != 0) self.invalidations += 1;
        self.code_version = 0;
    }
};

/// Validity-bound inline method/vtable dispatch cache (keyed by `type_id` + `code_version`).
pub const MethodInlineCache = struct {
    code_version: u64 = 0,
    type_id: u64 = 0,
    vtable_slot: u32 = 0,
    resolved_fn_idx: u32 = 0xFFFFFFFF,
    hits: u64 = 0,
    misses: u64 = 0,
    invalidations: u64 = 0,

    pub fn lookup(self: *MethodInlineCache, ver: u64, tid: u64, vslot: u32) ?u32 {
        if (self.code_version == ver and self.type_id == tid and self.vtable_slot == vslot and self.resolved_fn_idx != 0xFFFFFFFF) {
            self.hits += 1;
            return self.resolved_fn_idx;
        }
        if (self.code_version != 0 and self.code_version != ver) {
            self.invalidations += 1;
        }
        self.misses += 1;
        return null;
    }

    pub fn update(self: *MethodInlineCache, ver: u64, tid: u64, vslot: u32, fn_idx: u32) void {
        self.code_version = ver;
        self.type_id = tid;
        self.vtable_slot = vslot;
        self.resolved_fn_idx = fn_idx;
    }

    pub fn invalidate(self: *MethodInlineCache) void {
        if (self.code_version != 0) self.invalidations += 1;
        self.code_version = 0;
        self.resolved_fn_idx = 0xFFFFFFFF;
    }
};

pub const OverflowRegFrame = @import("reg-file.zig").OverflowRegFrame;


