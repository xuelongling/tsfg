// SPDX-License-Identifier: MIT
//! R05 Production Predecoded Register Interpreter & Sole Public `eval_bytecode` Interface.
//! Executes verified `r05-bytecode.VerifiedModule` (v1/v2/v3) on top of `r06-runtime.R06Runtime`:
//!   - Contiguous register stack slice (zero per-call heap churn) traced directly in place by `GenGc`
//!   - ALL managed heap objects (class instances, arrays, canonical WTF-8 strings, closures,
//!     closure envs, maps, sets, spans, boxed values) live under `GenGc` with true collection & OOM
//!   - Frame-scoped `Span<T>` / `ReadSpan<T>` borrow tracking auto-released on return, throw, AND trap
//!   - Working `FieldInlineCache` & `MethodInlineCache` keyed by `type_id` + `code_version`
//!   - Exact R01 numerics across i8..i64, u8..u64, f32, f64 (MIN/-1 == MIN, MIN%-1 == 0,
//!     /0 -> r01-t-divide-zero, %0 -> r01-t-remainder-zero, shift OOB -> r01-t-shift-count,
//!     strict per-step float rounding with NO FMA, canonical quiet NaN)
//!   - Full v3 opcode execution (106–153) + zero-circular-import `HotDispatchHook` for R09 hot reload
//!   - Real Cross-Tier Native <-> VM Bridge (`invokeVmFromNative` / `callNativeFromVm`)
const std = @import("std");
const bc = @import("tsfg-bytecode.zig");
const gc_mod = @import("gen-gc.zig");
const rt_mod = @import("tsfg-core-runtime.zig");
const r04_id = @import("identity.zig");
const platform = @import("tsfg-platform.zig");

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
    sig_hash: DigestBuf = [_]u8{0} ** DIGEST_LEN,
    has_sig: bool = false,
    effect_hash: DigestBuf = [_]u8{0} ** DIGEST_LEN,
    has_effect: bool = false,
    capture_layout_hash: DigestBuf = [_]u8{0} ** DIGEST_LEN,
    has_capture_layout: bool = false,
    static_schema_hash: DigestBuf = [_]u8{0} ** DIGEST_LEN,
    has_static_schema: bool = false,
    active_frames: u32 = 0,
    history: std.ArrayListUnmanaged(HotPatchEntry) = .empty,
};

pub const ValTag = bc.ValTag;
pub const Op = bc.Op;

pub const CANON_NAN_F64: u64 = rt_mod.CANON_NAN_F64_BITS;
pub const CANON_NAN_F32: u32 = rt_mod.CANON_NAN_F32_BITS;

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
        return .{ .tag = tag, .payload = obj.id, .obj_ptr = obj };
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
                .aux = if (self.obj_ptr) |p| p.aux_u32 else 0,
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
                .payload = if (p) |o| o.id else 0,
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
};

pub const EcsColSlice = struct {
    ptr: [*]u8,
    stride: usize,
    row_count: usize,
    writable: bool = false,
    field_offsets: []const u32 = &.{},
    field_kinds: []const EcsColKind = &.{},
};

pub const EcsChunkContext = struct {
    cols: []const EcsColSlice,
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
    events: std.ArrayListUnmanaged(DebugPauseEvent) = .empty,

    pub fn deinit(self: *DebugHook, allocator: std.mem.Allocator) void {
        self.events.deinit(allocator);
    }

    fn matches(self: *const DebugHook, fn_idx: u32, pc: u32, span: bc.SourceSpan) bool {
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
    gc_stress_interval: u32 = 0,
    debug_hook: ?*DebugHook = null,
};

pub const OutcomeStatus = enum(u8) {
    ok = 0,
    managed_exception = 1,
    trap = 2,
    execution_abort = 3,
    invalid_request = 4,
};

pub const ExecutionOutcome = struct {
    status: OutcomeStatus,
    value: TypedVal = TypedVal.undef(),
    code: []const u8 = "",
    rule_id: []const u8 = "",
    source_start: u32 = 0,
    source_end: u32 = 0,
    fuel_remaining: u64 = 0,
    fuel_consumed: u64 = 0,
    instructions_executed: u64 = 0,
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

const OverflowRegFrame = struct {
    regs: []TypedVal,
    prev: ?*OverflowRegFrame = null,
};

// ============================================================================
// Strict IEEE-754 Float Helpers (NO FMA contraction, canonical quiet NaN)
// ============================================================================
fn canonF64(v: f64) u64 {
    if (std.math.isNan(v)) return CANON_NAN_F64;
    return @bitCast(v);
}

fn canonF32(v: f32) u32 {
    if (std.math.isNan(v)) return CANON_NAN_F32;
    return @bitCast(v);
}

fn strictAddF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a + b);
}
fn strictSubF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a - b);
}
fn strictMulF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a * b);
}
fn strictDivF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a / b);
}
fn strictRemF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(@rem(a, b));
}
fn strictNegF64(a: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(-a);
}

fn strictAddF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a + b);
}
fn strictSubF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a - b);
}
fn strictMulF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a * b);
}
fn strictDivF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a / b);
}
fn strictRemF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(@rem(a, b));
}
fn strictNegF32(a: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(-a);
}

/// Exact ECMAScript / TypeScript `Math.round(x)` (ties toward +Infinity, preserves -0.0).
fn strictJsRoundF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isInf(x) or x == 0.0) return x;
    if (x >= -0.5 and x < 0.0) return -0.0;
    if (x >= 0.0 and x < 0.5) return 0.0;
    if (@abs(x) >= 4503599627370496.0) return x;
    const f = @floor(x);
    if (x - f >= 0.5) return f + 1.0;
    return f;
}

/// Persistent VM Instance owning contiguous register stack, globals, frame-scoped borrow stack,
/// and inline caches. ALL heap objects (class instances, arrays, strings, closures, envs, maps,
/// sets, spans, boxed values) live under `GenGc` with ZERO permanent pinning!
pub const VmInstance = struct {
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    caps: *rt_mod.CapabilityTable,
    limits: RequestLimits,
    fuel: u64,
    fuel_consumed: u64 = 0,
    phys_ops: u64 = 0,
    depth: u32 = 0,
    call_stack_len: usize = 0,
    call_stack: [64]u32 = [_]u32{0} ** 64,
    alloc_counter: u32 = 0,

    // Contiguous register stack (zero per-call heap allocation) + rare overflow chain
    reg_stack: []TypedVal,
    sp: usize = 0,
    overflow_frame_top: ?*OverflowRegFrame = null,

    // Frame-scoped active Span/ReadSpan borrow stack (auto-released on return, throw, and trap!)
    active_borrows: std.ArrayListUnmanaged(?*gc_mod.GcObject) = .empty,

    // Registered ECS chunk contexts for v3 `ecs_col_get` / `ecs_col_set`
    ecs_chunks: std.ArrayListUnmanaged(*const EcsChunkContext) = .empty,

    // Validity-bound Field & Method Inline Caches
    field_caches: [64]FieldInlineCache = [_]FieldInlineCache{.{}} ** 64,
    method_caches: [64]MethodInlineCache = [_]MethodInlineCache{.{}} ** 64,
    code_version_epoch: u64 = 1,

    globals: []TypedVal,
    global_init: []bool,
    hook_attached: bool = false,

    // Zero-circular-import R09 HotReloadRuntime dispatch hook
    hot_dispatch_hook: ?HotDispatchHook = null,

    // Existing hot-reload table (preserved for tsfg-runtime-cli compatibility until M4 merge)
    hot_slots: []HotPatchSlot = &.{},
    owned_patch_mods: std.ArrayListUnmanaged(OwnedPatchMod) = .empty,
    owned_native_patches: std.ArrayListUnmanaged(OwnedNativePatch) = .empty,
    total_hot_patches: u64 = 0,
    total_hot_rejections: u64 = 0,
    total_hot_rollbacks: u64 = 0,
    total_patches_reclaimed: u64 = 0,

    // Exception vs Trap state
    exc_active: bool = false,
    exc_val: TypedVal = TypedVal.undef(),
    failed: bool = false,
    fail_outcome: ExecutionOutcome = .{ .status = .ok },

    pub fn create(
        rt: *rt_mod.R06Runtime,
        mod: *const bc.VerifiedModule,
        caps: *rt_mod.CapabilityTable,
        limits: RequestLimits,
    ) !*VmInstance {
        const inst = try rt.allocator.create(VmInstance);
        errdefer rt.allocator.destroy(inst);
        inst.* = try init(rt, mod, caps, limits);
        errdefer inst.deinitInternal();
        try inst.attachGcRoots();
        return inst;
    }

    pub fn destroy(self: *VmInstance) void {
        const alloc = self.rt.allocator;
        self.deinitInternal();
        alloc.destroy(self);
    }

    fn init(rt: *rt_mod.R06Runtime, mod: *const bc.VerifiedModule, caps: *rt_mod.CapabilityTable, limits: RequestLimits) !VmInstance {
        const rstack = try rt.allocator.alloc(TypedVal, DEFAULT_REG_STACK_SLOTS);
        errdefer rt.allocator.free(rstack);
        @memset(rstack, TypedVal.undef());

        const g = try rt.allocator.alloc(TypedVal, mod.global_count);
        errdefer rt.allocator.free(g);
        @memset(g, TypedVal.undef());

        const gi = try rt.allocator.alloc(bool, mod.global_count);
        errdefer rt.allocator.free(gi);
        @memset(gi, false);

        const slots = try rt.allocator.alloc(HotPatchSlot, mod.functions.len);
        errdefer rt.allocator.free(slots);
        for (slots, 0..) |*sl, idx| {
            sl.* = .{
                .current = .{
                    .tier = .base_bytecode,
                    .code_version = 1,
                    .patch_mod = mod,
                    .patch_fn_idx = @intCast(idx),
                },
            };
        }
        return .{
            .rt = rt,
            .mod = mod,
            .caps = caps,
            .limits = limits,
            .fuel = limits.semantic_fuel,
            .reg_stack = rstack,
            .globals = g,
            .global_init = gi,
            .hot_slots = slots,
        };
    }

    fn attachGcRoots(self: *VmInstance) !void {
        if (self.hook_attached) return;
        try self.rt.gc.registerHandleHook(.{
            .ctx = self,
            .visit_fn = &visitVmRoots,
        });
        self.hook_attached = true;
    }

    /// Visits ONLY genuinely live roots: globals, active contiguous/overflow register frames,
    /// active frame-scoped span borrows, and active propagating exception. Zero permanent pinning!
    fn visitVmRoots(ctx: *anyopaque, updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void, gc: *gc_mod.GenGc) gc_mod.GcError!void {
        const self: *VmInstance = @ptrCast(@alignCast(ctx));
        // 1. Live module globals
        for (self.globals) |*gv| {
            if (gv.tag.isManagedRef() and gv.obj_ptr != null) {
                try updater(gc, &gv.obj_ptr);
            }
        }
        // 2. Active contiguous register stack slice (updated IN PLACE!)
        for (self.reg_stack[0..self.sp]) |*reg| {
            if (reg.tag.isManagedRef() and reg.obj_ptr != null) {
                try updater(gc, &reg.obj_ptr);
            }
        }
        // 3. Rare overflow register frames
        var ov = self.overflow_frame_top;
        while (ov) |frame| : (ov = frame.prev) {
            for (frame.regs) |*reg| {
                if (reg.tag.isManagedRef() and reg.obj_ptr != null) {
                    try updater(gc, &reg.obj_ptr);
                }
            }
        }
        // 4. Active frame-scoped span borrows (popped immediately on frame return/throw/trap!)
        for (self.active_borrows.items) |*sp_slot| {
            if (sp_slot.* != null) {
                try updater(gc, sp_slot);
            }
        }
        // 5. Active propagating exception object
        if (self.exc_active and self.exc_val.tag.isManagedRef() and self.exc_val.obj_ptr != null) {
            try updater(gc, &self.exc_val.obj_ptr);
        }
    }

    fn deinitInternal(self: *VmInstance) void {
        self.releaseFrameBorrows(0);
        if (self.hook_attached) {
            self.rt.gc.unregisterHandleHook(self);
            self.hook_attached = false;
        }
        for (self.hot_slots) |*sl| sl.history.deinit(self.rt.allocator);
        if (self.hot_slots.len > 0) self.rt.allocator.free(self.hot_slots);
        for (self.owned_native_patches.items) |np| {
            if (np.ctx) |c| {
                if (np.destroy_fn) |df| df(c);
            }
            platform.closeLibrary(np.handle);
        }
        self.owned_native_patches.deinit(self.rt.allocator);
        for (self.owned_patch_mods.items) |pm| {
            pm.mod_ptr.deinit();
            self.rt.allocator.destroy(pm.mod_ptr);
        }
        self.owned_patch_mods.deinit(self.rt.allocator);
        self.active_borrows.deinit(self.rt.allocator);
        self.ecs_chunks.deinit(self.rt.allocator);
        self.rt.allocator.free(self.reg_stack);
        self.rt.allocator.free(self.globals);
        self.rt.allocator.free(self.global_init);
    }

    pub fn invalidateInlineCaches(self: *VmInstance) void {
        self.code_version_epoch +%= 1;
        if (self.code_version_epoch == 0) self.code_version_epoch = 1;
        for (&self.field_caches) |*fc| fc.invalidate();
        for (&self.method_caches) |*mc| mc.invalidate();
    }

    fn resolveLiveCellId(self: *const VmInstance, active_mod: *const bc.VerifiedModule, local_idx: u32) ?u32 {
        if (active_mod == self.mod) {
            return local_idx;
        }
        if (local_idx >= active_mod.functions.len) return null;
        return self.mod.findFunctionIndex(active_mod.functions[local_idx].function_id);
    }

    fn effectiveCodeVersion(self: *const VmInstance, active_mod: *const bc.VerifiedModule) u64 {
        const hook_ver: u64 = if (self.hot_dispatch_hook) |h|
            (if (h.version_fn) |vf| vf(h.ctx) else 0)
        else
            0;
        const mixed = active_mod.code_version ^ (self.code_version_epoch *% 0x9e3779b97f4a7c15) ^ (hook_ver *% 0xbf58476d1ce4e5b9);
        return if (mixed == 0) 1 else mixed;
    }

    pub fn registerEcsChunk(self: *VmInstance, ctx: *const EcsChunkContext) !u32 {
        const idx: u32 = @intCast(self.ecs_chunks.items.len);
        try self.ecs_chunks.append(self.rt.allocator, ctx);
        return idx;
    }

    pub fn clearEcsChunks(self: *VmInstance) void {
        self.ecs_chunks.clearRetainingCapacity();
    }

    fn releaseFrameBorrows(self: *VmInstance, mark: usize) void {
        while (self.active_borrows.items.len > mark) {
            if (self.active_borrows.pop().?) |sp| {
                rt_mod.R06Runtime.spanRelease(sp);
            }
        }
    }

    pub fn registerFunctionContract(self: *VmInstance, fn_idx: u32, contract: PatchContract) HotPatchError!void {
        if (fn_idx >= self.hot_slots.len) return error.InvalidFunctionIndex;
        if (contract.sig_hash.len > 0 and !r04_id.isValidDigest(contract.sig_hash)) return error.SignatureMismatch;
        if (contract.effect_hash.len > 0 and !r04_id.isValidDigest(contract.effect_hash)) return error.ContractMismatch;
        if (contract.capture_layout_hash.len > 0 and !r04_id.isValidDigest(contract.capture_layout_hash)) return error.ContractMismatch;
        if (contract.static_schema_hash.len > 0 and !r04_id.isValidDigest(contract.static_schema_hash)) return error.StaticSchemaMismatch;
        const slot = &self.hot_slots[fn_idx];
        if (contract.sig_hash.len > 0) {
            @memcpy(&slot.sig_hash, contract.sig_hash);
            slot.has_sig = true;
        }
        if (contract.effect_hash.len > 0) {
            @memcpy(&slot.effect_hash, contract.effect_hash);
            slot.has_effect = true;
        }
        if (contract.capture_layout_hash.len > 0) {
            @memcpy(&slot.capture_layout_hash, contract.capture_layout_hash);
            slot.has_capture_layout = true;
        }
        if (contract.static_schema_hash.len > 0) {
            @memcpy(&slot.static_schema_hash, contract.static_schema_hash);
            slot.has_static_schema = true;
        }
    }

    pub fn registerFunctionSignature(self: *VmInstance, fn_idx: u32, sig_hash: []const u8) HotPatchError!void {
        return self.registerFunctionContract(fn_idx, .{ .sig_hash = sig_hash });
    }

    fn validatePatchContract(self: *VmInstance, fn_idx: u32, contract: PatchContract, code_version: u64) HotPatchError!*HotPatchSlot {
        if (fn_idx >= self.hot_slots.len) {
            self.total_hot_rejections += 1;
            return error.InvalidFunctionIndex;
        }
        const slot = &self.hot_slots[fn_idx];
        if (contract.target_triple.len == 0 or !std.mem.eql(u8, contract.target_triple, platform.TARGET_NAME)) {
            self.total_hot_rejections += 1;
            return error.TargetTripleMismatch;
        }
        const expected_abi = r04_id.formatDigest(self.mod.abi_hash);
        if (!r04_id.isValidDigest(contract.abi_hash) or !std.mem.eql(u8, &expected_abi, contract.abi_hash)) {
            self.total_hot_rejections += 1;
            return error.AbiHashMismatch;
        }
        const expected_schema = r04_id.formatDigest(self.mod.static_schema_hash);
        if (!r04_id.isValidDigest(contract.static_schema_hash) or !std.mem.eql(u8, &expected_schema, contract.static_schema_hash)) {
            self.total_hot_rejections += 1;
            return error.StaticSchemaMismatch;
        }
        if (slot.has_static_schema and !std.mem.eql(u8, &slot.static_schema_hash, contract.static_schema_hash)) {
            self.total_hot_rejections += 1;
            return error.StaticSchemaMismatch;
        }
        if (!r04_id.isValidDigest(contract.sig_hash)) {
            self.total_hot_rejections += 1;
            return error.SignatureMismatch;
        }
        if (slot.has_sig and !std.mem.eql(u8, &slot.sig_hash, contract.sig_hash)) {
            self.total_hot_rejections += 1;
            return error.SignatureMismatch;
        }
        if (!r04_id.isValidDigest(contract.effect_hash)) {
            self.total_hot_rejections += 1;
            return error.ContractMismatch;
        }
        if (slot.has_effect and !std.mem.eql(u8, &slot.effect_hash, contract.effect_hash)) {
            self.total_hot_rejections += 1;
            return error.ContractMismatch;
        }
        if (!r04_id.isValidDigest(contract.capture_layout_hash)) {
            self.total_hot_rejections += 1;
            return error.ContractMismatch;
        }
        if (slot.has_capture_layout and !std.mem.eql(u8, &slot.capture_layout_hash, contract.capture_layout_hash)) {
            self.total_hot_rejections += 1;
            return error.ContractMismatch;
        }
        if (code_version <= slot.current.code_version) {
            self.total_hot_rejections += 1;
            return error.StaleCodeVersion;
        }
        return slot;
    }

    fn bindSlotContractAndPublish(self: *VmInstance, slot: *HotPatchSlot, contract: PatchContract, next_entry: HotPatchEntry) HotPatchError!void {
        slot.history.append(self.rt.allocator, slot.current) catch return error.OutOfMemory;
        slot.current = next_entry;
        if (!slot.has_sig and contract.sig_hash.len == DIGEST_LEN) {
            @memcpy(&slot.sig_hash, contract.sig_hash);
            slot.has_sig = true;
        }
        if (!slot.has_effect and contract.effect_hash.len == DIGEST_LEN) {
            @memcpy(&slot.effect_hash, contract.effect_hash);
            slot.has_effect = true;
        }
        if (!slot.has_capture_layout and contract.capture_layout_hash.len == DIGEST_LEN) {
            @memcpy(&slot.capture_layout_hash, contract.capture_layout_hash);
            slot.has_capture_layout = true;
        }
        if (!slot.has_static_schema and contract.static_schema_hash.len == DIGEST_LEN) {
            @memcpy(&slot.static_schema_hash, contract.static_schema_hash);
            slot.has_static_schema = true;
        }
        self.total_hot_patches += 1;
        self.invalidateInlineCaches();
    }

    fn isPatchModReferenced(self: *const VmInstance, mod_ptr: *const bc.VerifiedModule) bool {
        for (self.hot_slots) |sl| {
            if (sl.current.patch_mod == mod_ptr) return true;
            for (sl.history.items) |h| {
                if (h.patch_mod == mod_ptr) return true;
            }
        }
        const raw_ptr = @intFromPtr(mod_ptr);
        for (self.rt.gc.young.items) |o| {
            if (o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
        }
        for (self.rt.gc.old.items) |o| {
            if (o.kind == .closure_obj and o.scalars.len >= 2 and o.scalars[1] == raw_ptr) return true;
        }
        return false;
    }

    fn isNativeCtxReferenced(self: *const VmInstance, ctx: ?*anyopaque) bool {
        if (ctx == null) return false;
        for (self.hot_slots) |sl| {
            if (sl.current.native_ctx == ctx) return true;
            for (sl.history.items) |h| {
                if (h.native_ctx == ctx) return true;
            }
        }
        return false;
    }

    fn anyActiveHotFrames(self: *const VmInstance) bool {
        for (self.hot_slots) |sl| {
            if (sl.active_frames > 0) return true;
        }
        return false;
    }

    pub fn reclaimRetiredPatches(self: *VmInstance) u64 {
        if (self.anyActiveHotFrames()) return 0;
        var reclaimed: u64 = 0;

        var ni: usize = 0;
        while (ni < self.owned_native_patches.items.len) {
            const np = self.owned_native_patches.items[ni];
            if (np.retired and !self.isNativeCtxReferenced(np.ctx)) {
                if (np.ctx) |c| {
                    if (np.destroy_fn) |df| df(c);
                }
                platform.closeLibrary(np.handle);
                _ = self.owned_native_patches.swapRemove(ni);
                reclaimed += 1;
            } else {
                ni += 1;
            }
        }

        var mi: usize = 0;
        while (mi < self.owned_patch_mods.items.len) {
            const pm = self.owned_patch_mods.items[mi];
            if (pm.retired and !self.isPatchModReferenced(pm.mod_ptr)) {
                pm.mod_ptr.deinit();
                self.rt.allocator.destroy(pm.mod_ptr);
                _ = self.owned_patch_mods.swapRemove(mi);
                reclaimed += 1;
            } else {
                mi += 1;
            }
        }

        self.total_patches_reclaimed += reclaimed;
        return reclaimed;
    }

    fn markEntryRetired(self: *VmInstance, entry: HotPatchEntry) void {
        if (entry.tier == .patch_bytecode) {
            if (entry.patch_mod) |pm| {
                for (self.owned_patch_mods.items) |*owned| {
                    if (owned.mod_ptr == pm) owned.retired = true;
                }
            }
        } else if (entry.tier == .patch_native) {
            if (entry.native_ctx) |ctx| {
                for (self.owned_native_patches.items) |*owned| {
                    if (owned.ctx == ctx) owned.retired = true;
                }
            }
        }
    }

    pub fn patchFunctionBytecode(
        self: *VmInstance,
        fn_idx: u32,
        bc_bytes: []const u8,
        patch_fn_idx: u32,
        contract: PatchContract,
        code_version: u64,
    ) HotPatchError!void {
        const slot = try self.validatePatchContract(fn_idx, contract, code_version);
        const mod_ptr = self.rt.allocator.create(bc.VerifiedModule) catch return error.OutOfMemory;
        mod_ptr.* = bc.verifyAndPredecode(self.rt.allocator, bc_bytes, self.mod.abi_hash) catch {
            self.rt.allocator.destroy(mod_ptr);
            self.total_hot_rejections += 1;
            return error.BytecodeVerificationFailed;
        };
        if (patch_fn_idx >= mod_ptr.functions.len or mod_ptr.functions[patch_fn_idx].param_count != self.mod.functions[fn_idx].param_count) {
            mod_ptr.deinit();
            self.rt.allocator.destroy(mod_ptr);
            self.total_hot_rejections += 1;
            return error.ArityMismatch;
        }
        if (mod_ptr.global_count != self.mod.global_count or !std.mem.eql(u8, &mod_ptr.static_schema_hash, &self.mod.static_schema_hash)) {
            mod_ptr.deinit();
            self.rt.allocator.destroy(mod_ptr);
            self.total_hot_rejections += 1;
            return error.StaticSchemaMismatch;
        }
        self.owned_patch_mods.append(self.rt.allocator, .{ .mod_ptr = mod_ptr }) catch {
            mod_ptr.deinit();
            self.rt.allocator.destroy(mod_ptr);
            return error.OutOfMemory;
        };
        try self.bindSlotContractAndPublish(slot, contract, .{
            .tier = .patch_bytecode,
            .code_version = code_version,
            .patch_mod = mod_ptr,
            .patch_fn_idx = patch_fn_idx,
        });
    }

    pub fn patchFunctionNative(
        self: *VmInstance,
        fn_idx: u32,
        dll_path: []const u8,
        expected_sha256: []const u8,
        symbol_name: [:0]const u8,
        contract: PatchContract,
        code_version: u64,
        io: std.Io,
    ) HotPatchError!void {
        const slot = try self.validatePatchContract(fn_idx, contract, code_version);
        if (expected_sha256.len != DIGEST_LEN) {
            self.total_hot_rejections += 1;
            return error.DigestMismatch;
        }
        const dll_bytes = std.Io.Dir.cwd().readFileAlloc(io, dll_path, self.rt.allocator, .limited(64 * 1024 * 1024)) catch {
            self.total_hot_rejections += 1;
            return error.LibraryLoadFailed;
        };
        defer self.rt.allocator.free(dll_bytes);
        const actual_sha = r04_id.sha256Parts(&.{dll_bytes});
        if (!std.mem.eql(u8, &actual_sha, expected_sha256)) {
            self.total_hot_rejections += 1;
            return error.DigestMismatch;
        }

        const handle = platform.openLibrary(self.rt.allocator, dll_path) orelse {
            self.total_hot_rejections += 1;
            return error.LibraryLoadFailed;
        };
        var keep = false;
        defer if (!keep) platform.closeLibrary(handle);

        const create_raw = platform.lookupSymbol(handle, "tsfg_aot_create") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const destroy_raw = platform.lookupSymbol(handle, "tsfg_aot_destroy") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const fn_raw = platform.lookupSymbol(handle, symbol_name.ptr) orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const create_fn: NativeAotCreateFn = @ptrCast(@alignCast(create_raw));
        const destroy_fn: NativeAotDestroyFn = @ptrCast(@alignCast(destroy_raw));
        const entry_fn: NativeGenericTypedFn = @ptrCast(@alignCast(fn_raw));

        const dll_abi_raw = platform.lookupSymbol(handle, "tsfg_aot_abi_hash") orelse {
            self.total_hot_rejections += 1;
            return error.AbiHashMismatch;
        };
        const dll_schema_raw = platform.lookupSymbol(handle, "tsfg_aot_static_schema_hash") orelse {
            self.total_hot_rejections += 1;
            return error.StaticSchemaMismatch;
        };
        const dll_gcnt_raw = platform.lookupSymbol(handle, "tsfg_aot_module_global_count") orelse {
            self.total_hot_rejections += 1;
            return error.StaticSchemaMismatch;
        };
        const dll_abi_fn: NativeAotStrMetaFn = @ptrCast(@alignCast(dll_abi_raw));
        const dll_schema_fn: NativeAotStrMetaFn = @ptrCast(@alignCast(dll_schema_raw));
        const dll_mod_gcnt_fn: NativeAotModGlobalCountFn = @ptrCast(@alignCast(dll_gcnt_raw));
        const expected_abi = r04_id.formatDigest(self.mod.abi_hash);
        const expected_schema = r04_id.formatDigest(self.mod.static_schema_hash);
        const actual_dll_abi = std.mem.span(dll_abi_fn());
        const actual_dll_schema = std.mem.span(dll_schema_fn());
        if (!std.mem.eql(u8, actual_dll_abi, &expected_abi)) {
            self.total_hot_rejections += 1;
            return error.AbiHashMismatch;
        }
        if (self.mod.global_count > 64 or dll_mod_gcnt_fn() != self.mod.global_count or !std.mem.eql(u8, actual_dll_schema, &expected_schema)) {
            self.total_hot_rejections += 1;
            return error.StaticSchemaMismatch;
        }

        const trap_raw = platform.lookupSymbol(handle, "tsfg_aot_trap") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const has_exc_raw = platform.lookupSymbol(handle, "tsfg_aot_has_exc") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const take_exc_tag_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_tag") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const take_exc_pay_raw = platform.lookupSymbol(handle, "tsfg_aot_take_exc_payload") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const clear_call_raw = platform.lookupSymbol(handle, "tsfg_aot_clear_call_state") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const trap_fn: NativeAotTrapFn = @ptrCast(@alignCast(trap_raw));
        const has_exc_fn: NativeAotHasExcFn = @ptrCast(@alignCast(has_exc_raw));
        const take_exc_tag_fn: NativeAotTakeExcTagFn = @ptrCast(@alignCast(take_exc_tag_raw));
        const take_exc_pay_fn: NativeAotTakeExcPayFn = @ptrCast(@alignCast(take_exc_pay_raw));
        const clear_call_fn: NativeAotClearCallStateFn = @ptrCast(@alignCast(clear_call_raw));
        const g_cnt_fn: ?NativeAotGlobalCountFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_count")) |p| @ptrCast(@alignCast(p)) else null;
        const g_init_fn: ?NativeAotGlobalIsInitFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_is_init")) |p| @ptrCast(@alignCast(p)) else null;
        const g_tag_fn: ?NativeAotGlobalGetTagFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_tag")) |p| @ptrCast(@alignCast(p)) else null;
        const g_pay_fn: ?NativeAotGlobalGetPayFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_get_payload")) |p| @ptrCast(@alignCast(p)) else null;
        const g_set_fn: ?NativeAotGlobalSetFn = if (platform.lookupSymbol(handle, "tsfg_aot_global_set")) |p| @ptrCast(@alignCast(p)) else null;
        if (self.mod.global_count > 0 and (g_cnt_fn == null or g_init_fn == null or g_tag_fn == null or g_pay_fn == null or g_set_fn == null)) {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        }
        const str_len_raw = platform.lookupSymbol(handle, "tsfg_aot_str_len") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const str_get_raw = platform.lookupSymbol(handle, "tsfg_aot_str_get_u16") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const str_from_raw = platform.lookupSymbol(handle, "tsfg_aot_str_from_u16") orelse {
            self.total_hot_rejections += 1;
            return error.SymbolNotFound;
        };
        const str_len_fn: NativeAotStrLenFn = @ptrCast(@alignCast(str_len_raw));
        const str_get_fn: NativeAotStrGetU16Fn = @ptrCast(@alignCast(str_get_raw));
        const str_from_fn: NativeAotStrFromU16Fn = @ptrCast(@alignCast(str_from_raw));

        const ctx = create_fn() orelse {
            self.total_hot_rejections += 1;
            return error.LibraryLoadFailed;
        };
        self.owned_native_patches.append(self.rt.allocator, .{
            .handle = handle,
            .ctx = ctx,
            .destroy_fn = destroy_fn,
        }) catch {
            destroy_fn(ctx);
            return error.OutOfMemory;
        };
        keep = true;

        try self.bindSlotContractAndPublish(slot, contract, .{
            .tier = .patch_native,
            .code_version = code_version,
            .native_ctx = ctx,
            .native_fn = entry_fn,
            .native_trap = trap_fn,
            .native_has_exc = has_exc_fn,
            .native_take_exc_tag = take_exc_tag_fn,
            .native_take_exc_pay = take_exc_pay_fn,
            .native_clear_call_state = clear_call_fn,
            .native_global_count = g_cnt_fn,
            .native_global_is_init = g_init_fn,
            .native_global_get_tag = g_tag_fn,
            .native_global_get_pay = g_pay_fn,
            .native_global_set = g_set_fn,
            .native_str_len = str_len_fn,
            .native_str_get_u16 = str_get_fn,
            .native_str_from_u16 = str_from_fn,
        });
    }

    pub fn rollbackFunction(self: *VmInstance, fn_idx: u32) HotPatchError!u64 {
        if (fn_idx >= self.hot_slots.len) return error.InvalidFunctionIndex;
        const slot = &self.hot_slots[fn_idx];
        if (slot.history.items.len == 0) return error.NoRollbackHistory;
        const discarded = slot.current;
        var restored = slot.history.pop().?;
        restored.code_version = discarded.code_version + 1;
        slot.current = restored;
        self.markEntryRetired(discarded);
        _ = self.reclaimRetiredPatches();
        self.total_hot_rollbacks += 1;
        self.invalidateInlineCaches();
        return restored.code_version;
    }

    pub fn resetRequestBudget(self: *VmInstance, limits: RequestLimits) void {
        self.limits = limits;
        self.fuel = limits.semantic_fuel;
        self.fuel_consumed = 0;
        self.phys_ops = 0;
        self.depth = 0;
        self.call_stack_len = 0;
        self.exc_active = false;
        self.exc_val = TypedVal.undef();
        self.failed = false;
        self.fail_outcome = .{ .status = .ok };
    }

    pub fn callFunction(
        self: *VmInstance,
        function_id: [32]u8,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ExecutionOutcome {
        const fn_idx = self.mod.findFunctionIndex(function_id) orelse {
            return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = limits.semantic_fuel };
        };
        if (arguments.len != self.mod.functions[fn_idx].param_count) {
            return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = limits.semantic_fuel };
        }
        self.resetRequestBudget(limits);
        const t0 = self.rt.trace.beginScope();
        defer self.rt.trace.endScope(t0, "vm", "vm_call", @intCast(fn_idx));

        const rv = self.execFunction(fn_idx, arguments);
        if (self.failed) return self.fail_outcome;
        if (self.exc_active) {
            return .{
                .status = .managed_exception,
                .value = self.exc_val,
                .code = "r01-e-uncaught",
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
        }
        if (rv.tag == .string) {
            if (out_str_utf8) |dst_buf| {
                if (getStringObj(rv)) |sobj| {
                    const utf8 = rt_mod.stringToLossyUtf8Alloc(self.rt.allocator, sobj) catch null;
                    if (utf8) |u8s| {
                        defer self.rt.allocator.free(u8s);
                        dst_buf.appendSlice(self.rt.allocator, u8s) catch {};
                    }
                }
            }
        }
        return .{
            .status = .ok,
            .value = rv,
            .fuel_remaining = self.fuel,
            .fuel_consumed = self.fuel_consumed,
            .instructions_executed = self.phys_ops,
        };
    }

    /// Re-entrant VM invocation preserving active `depth`, `call_stack`, `fuel`, `fuel_consumed`,
    /// `phys_ops`, and `limits` when already inside an outer VM frame (`VM -> Native Hot Cell -> VM`).
    pub fn callFunctionReentrant(
        self: *VmInstance,
        function_id: [32]u8,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ExecutionOutcome {
        if (self.depth == 0) {
            return self.callFunction(function_id, arguments, limits, out_str_utf8);
        }
        const fn_idx = self.mod.findFunctionIndex(function_id) orelse {
            return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = self.fuel };
        };
        if (arguments.len != self.mod.functions[fn_idx].param_count) {
            return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = self.fuel };
        }
        const saved_failed = self.failed;
        const saved_fail_outcome = self.fail_outcome;
        const saved_exc_active = self.exc_active;
        const saved_exc_val = self.exc_val;
        self.failed = false;
        self.fail_outcome = .{ .status = .ok };
        self.exc_active = false;
        self.exc_val = TypedVal.undef();
        defer {
            self.failed = saved_failed;
            self.fail_outcome = saved_fail_outcome;
            self.exc_active = saved_exc_active;
            self.exc_val = saved_exc_val;
        }

        const t0 = self.rt.trace.beginScope();
        defer self.rt.trace.endScope(t0, "vm", "vm_call_reentrant", @intCast(fn_idx));

        const rv = self.execFunction(fn_idx, arguments);
        if (self.failed) return self.fail_outcome;
        if (self.exc_active) {
            return .{
                .status = .managed_exception,
                .value = self.exc_val,
                .code = "r01-e-uncaught",
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
        }
        if (rv.tag == .string) {
            if (out_str_utf8) |dst_buf| {
                if (getStringObj(rv)) |sobj| {
                    const utf8 = rt_mod.stringToLossyUtf8Alloc(self.rt.allocator, sobj) catch null;
                    if (utf8) |u8s| {
                        defer self.rt.allocator.free(u8s);
                        dst_buf.appendSlice(self.rt.allocator, u8s) catch {};
                    }
                }
            }
        }
        return .{
            .status = .ok,
            .value = rv,
            .fuel_remaining = self.fuel,
            .fuel_consumed = self.fuel_consumed,
            .instructions_executed = self.phys_ops,
        };
    }

    /// Re-entrant invocation of a function inside a specific `VerifiedModule` (e.g. a dynamic
    /// `patch_bytecode` closure cell invoked from `patch_native` via `tsfg_rt_call_hot`), sharing
    /// `self.globals`, `self.rt.gc`, `self.hot_dispatch_hook`, and `self.hot_slots` on ONE VM.
    pub fn callFunctionInModuleReentrant(
        self: *VmInstance,
        target_mod: *const bc.VerifiedModule,
        target_fn_idx: u32,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ExecutionOutcome {
        if (target_fn_idx >= target_mod.functions.len) {
            return .{
                .status = .invalid_request,
                .code = "r05-request-function",
                .fuel_remaining = if (self.depth == 0) limits.semantic_fuel else self.fuel,
            };
        }
        if (arguments.len != target_mod.functions[target_fn_idx].param_count) {
            return .{
                .status = .invalid_request,
                .code = "r05-request-arity",
                .fuel_remaining = if (self.depth == 0) limits.semantic_fuel else self.fuel,
            };
        }
        const was_reentrant = self.depth > 0;
        const saved_failed = self.failed;
        const saved_fail_outcome = self.fail_outcome;
        const saved_exc_active = self.exc_active;
        const saved_exc_val = self.exc_val;
        if (!was_reentrant) {
            self.resetRequestBudget(limits);
        } else {
            self.failed = false;
            self.fail_outcome = .{ .status = .ok };
            self.exc_active = false;
            self.exc_val = TypedVal.undef();
        }
        defer if (was_reentrant) {
            self.failed = saved_failed;
            self.fail_outcome = saved_fail_outcome;
            self.exc_active = saved_exc_active;
            self.exc_val = saved_exc_val;
        };

        const t0 = self.rt.trace.beginScope();
        defer self.rt.trace.endScope(t0, "vm", "vm_call_mod_reentrant", @intCast(target_fn_idx));

        const rv = self.execFunctionInModule(target_mod, target_fn_idx, arguments);
        if (self.failed) return self.fail_outcome;
        if (self.exc_active) {
            return .{
                .status = .managed_exception,
                .value = self.exc_val,
                .code = "r01-e-uncaught",
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
        }
        if (rv.tag == .string) {
            if (out_str_utf8) |dst_buf| {
                if (getStringObj(rv)) |sobj| {
                    const utf8 = rt_mod.stringToLossyUtf8Alloc(self.rt.allocator, sobj) catch null;
                    if (utf8) |u8s| {
                        defer self.rt.allocator.free(u8s);
                        dst_buf.appendSlice(self.rt.allocator, u8s) catch {};
                    }
                }
            }
        }
        return .{
            .status = .ok,
            .value = rv,
            .fuel_remaining = self.fuel,
            .fuel_consumed = self.fuel_consumed,
            .instructions_executed = self.phys_ops,
        };
    }

    pub fn allocString(self: *VmInstance, units: []const u16) !TypedVal {
        const obj = try self.rt.allocStringU16(units);
        return TypedVal.fromStringObj(obj);
    }

    pub fn allocStringUtf8(self: *VmInstance, utf8: []const u8) !TypedVal {
        const obj = try self.rt.allocStringUtf8(utf8);
        return TypedVal.fromStringObj(obj);
    }

    pub fn getStringObj(v: TypedVal) ?*gc_mod.GcObject {
        if (v.tag != .string) return null;
        const obj = v.obj_ptr orelse return null;
        if (obj.kind != .string_obj) return null;
        return obj;
    }

    fn asNumF64(v: TypedVal) f64 {
        return v.asF64();
    }

    fn setTrap(self: *VmInstance, code: []const u8, rule: []const u8, span: bc.SourceSpan) void {
        if (!self.failed) {
            self.failed = true;
            self.fail_outcome = .{
                .status = .trap,
                .code = code,
                .rule_id = rule,
                .source_start = span.start,
                .source_end = span.end,
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
        }
    }

    fn setAbort(self: *VmInstance, code: []const u8, span: bc.SourceSpan) void {
        if (!self.failed) {
            self.failed = true;
            self.fail_outcome = .{
                .status = .execution_abort,
                .code = code,
                .source_start = span.start,
                .source_end = span.end,
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
        }
    }

    fn maybeGcSafepoint(self: *VmInstance, force: bool, span: bc.SourceSpan) void {
        self.alloc_counter += 1;
        const trigger = force or (self.limits.gc_stress_interval > 0 and (self.alloc_counter % self.limits.gc_stress_interval == 0));
        if (!trigger) return;
        self.rt.gc.collectMinor() catch {
            self.setAbort("r05-execution-abort-oom", span);
            return;
        };
    }

    fn recordDebugPause(self: *VmInstance, hook: *DebugHook, fn_idx: u32, pc: u32, span: bc.SourceSpan, regs: []const TypedVal) void {
        if (hook.events.items.len >= hook.max_events) return;
        var ev = DebugPauseEvent{
            .fn_idx = fn_idx,
            .pc = pc,
            .source_start = span.start,
            .source_end = span.end,
            .call_depth = self.depth,
            .call_stack_len = @intCast(@min(self.call_stack_len, 16)),
            .call_stack = [_]u32{0} ** 16,
            .local_count = 0,
            .locals = undefined,
        };
        for (0..ev.call_stack_len) |ci| {
            ev.call_stack[ci] = self.call_stack[ci];
        }
        var lcnt: u8 = 0;
        for (regs, 0..) |r, ri| {
            if (lcnt >= 16) break;
            if (r.tag != .@"undefined") {
                ev.locals[lcnt] = .{
                    .reg = @intCast(ri),
                    .tag = r.tag,
                    .i32_val = r.asI32(),
                    .payload = r.payload,
                };
                lcnt += 1;
            }
        }
        ev.local_count = lcnt;
        hook.events.append(self.rt.allocator, ev) catch {};
    }

    fn mapNativeTrapCode(code: u32) []const u8 {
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

    fn marshalNativeStringToVm(self: *VmInstance, entry: HotPatchEntry, ctx: *anyopaque, handle: u64) !TypedVal {
        const get_len = entry.native_str_len orelse return TypedVal.undef();
        const get_u16 = entry.native_str_get_u16 orelse return TypedVal.undef();
        const slen = get_len(ctx, handle);
        const buf = try self.rt.allocator.alloc(u16, slen);
        defer self.rt.allocator.free(buf);
        for (0..slen) |si| buf[si] = get_u16(ctx, handle, @intCast(si));
        return try self.allocString(buf);
    }

    fn syncGlobalsFromNative(self: *VmInstance, entry: HotPatchEntry, ctx: *anyopaque) bool {
        const gcnt_fn = entry.native_global_count orelse return true;
        const ginit_fn = entry.native_global_is_init orelse return true;
        const gtag_fn = entry.native_global_get_tag orelse return true;
        const gpay_fn = entry.native_global_get_pay orelse return true;
        const ng = @min(@as(usize, gcnt_fn(ctx)), self.globals.len);
        for (0..ng) |gi| {
            if (ginit_fn(ctx, @intCast(gi)) == 0) continue;
            const nt = gtag_fn(ctx, @intCast(gi));
            const np = gpay_fn(ctx, @intCast(gi));
            if (nt == @intFromEnum(ValTag.string)) {
                const sv = self.marshalNativeStringToVm(entry, ctx, np) catch {
                    self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                    return false;
                };
                self.globals[gi] = sv;
                self.global_init[gi] = true;
            } else if (std.enums.fromInt(ValTag, nt)) |vt| {
                if (!vt.isManagedRef()) {
                    self.globals[gi] = .{ .tag = vt, .payload = np };
                    self.global_init[gi] = true;
                }
            }
        }
        return true;
    }

    fn applyHotDispatchResult(self: *VmInstance, res: HotDispatchResult, span: bc.SourceSpan) TypedVal {
        if (res.trapped) {
            self.setTrap(if (res.trap_code.len > 0) res.trap_code else "r09-hot-trap", "r09-hot-dispatch", span);
            return TypedVal.undef();
        }
        if (res.threw) {
            self.exc_active = true;
            self.exc_val = res.exc_val;
            return TypedVal.undef();
        }
        return res.value;
    }

    fn execFunction(self: *VmInstance, fn_idx: u32, args: []const TypedVal) TypedVal {
        if (fn_idx < self.hot_slots.len) {
            const slot = &self.hot_slots[fn_idx];
            slot.active_frames += 1;
            defer {
                slot.active_frames -= 1;
                if (slot.active_frames == 0) _ = self.reclaimRetiredPatches();
            }
            const entry = slot.current;
            switch (entry.tier) {
                .base_bytecode => return self.execFunctionInModule(self.mod, fn_idx, args),
                .patch_bytecode => return self.execFunctionInModule(entry.patch_mod.?, entry.patch_fn_idx, args),
                .patch_native => {
                    if (self.depth >= self.limits.call_depth) {
                        self.setTrap("r01-t-depth", "r01-depth", self.mod.functions[fn_idx].cold_spans[0]);
                        return TypedVal.undef();
                    }
                    const remaining_depth = self.limits.call_depth -| self.depth;
                    self.depth += 1;
                    defer self.depth -= 1;
                    const ctx = entry.native_ctx.?;
                    if (entry.native_clear_call_state) |clr| {
                        clr(ctx, self.fuel, remaining_depth);
                    }
                    if (entry.native_global_count) |gcnt_fn| {
                        if (entry.native_global_set) |gset_fn| {
                            const ng = @min(@as(usize, gcnt_fn(ctx)), self.globals.len);
                            for (0..ng) |gi| {
                                if (!self.global_init[gi]) continue;
                                const gv = self.globals[gi];
                                if (gv.tag == .string) {
                                    if (entry.native_str_from_u16) |mk_str| {
                                        if (getStringObj(gv)) |sobj| {
                                            const units = rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch null;
                                            if (units) |u16s| {
                                                defer self.rt.allocator.free(u16s);
                                                const nh = mk_str(ctx, u16s.ptr, @intCast(u16s.len));
                                                gset_fn(ctx, @intCast(gi), @intFromEnum(ValTag.string), nh);
                                            }
                                        }
                                    }
                                } else if (!gv.tag.isManagedRef()) {
                                    gset_fn(ctx, @intCast(gi), @intFromEnum(gv.tag), gv.payload);
                                }
                            }
                        }
                    }

                    if (args.len > 32) {
                        self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                        return TypedVal.undef();
                    }
                    var arg_tags: [32]u16 = [_]u16{0} ** 32;
                    var arg_pays: [32]u64 = [_]u64{0} ** 32;
                    const argc: usize = args.len;
                    for (0..argc) |i| {
                        if (args[i].tag.isManagedRef() and args[i].tag != .string) {
                            self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                            return TypedVal.undef();
                        }
                        arg_tags[i] = @intFromEnum(args[i].tag);
                        if (args[i].tag == .string) {
                            if (entry.native_str_from_u16) |mk_str| {
                                if (getStringObj(args[i])) |sobj| {
                                    const units = rt_mod.stringDecodeU16Alloc(self.rt.allocator, sobj) catch {
                                        self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                                        return TypedVal.undef();
                                    };
                                    defer self.rt.allocator.free(units);
                                    arg_pays[i] = mk_str(ctx, units.ptr, @intCast(units.len));
                                } else {
                                    arg_pays[i] = 0;
                                }
                            } else {
                                arg_pays[i] = args[i].payload;
                            }
                        } else {
                            arg_pays[i] = args[i].payload;
                        }
                    }
                    var out_tag: u16 = 0;
                    var out_pay: u64 = 0;
                    entry.native_fn.?(ctx, &out_tag, &out_pay, @intCast(argc), &arg_tags, &arg_pays);

                    const native_tc: u32 = if (entry.native_trap) |trap_fn| trap_fn(ctx) else 0;
                    const native_has_exc: bool = if (entry.native_has_exc) |exc_fn| (exc_fn(ctx) != 0) else false;
                    var exc_val: TypedVal = TypedVal.undef();
                    var exc_oom = false;
                    var exc_unsupported = false;
                    if (native_tc == 0 and native_has_exc) {
                        const etag: u16 = if (entry.native_take_exc_tag) |f| f(ctx) else 0;
                        const epay: u64 = if (entry.native_take_exc_pay) |f| f(ctx) else 0;
                        if (etag == @intFromEnum(ValTag.string)) {
                            if (self.marshalNativeStringToVm(entry, ctx, epay)) |sv| {
                                exc_val = sv;
                            } else |_| {
                                exc_oom = true;
                            }
                        } else {
                            const parsed_etag = std.enums.fromInt(ValTag, etag) orelse .@"undefined";
                            if (parsed_etag.isManagedRef()) {
                                exc_unsupported = true;
                            } else {
                                exc_val = .{ .tag = parsed_etag, .payload = epay };
                            }
                        }
                    }

                    if (native_tc != 0 or native_has_exc) {
                        if (entry.native_clear_call_state) |clr| clr(ctx, self.fuel, self.limits.call_depth);
                    }
                    if (!self.syncGlobalsFromNative(entry, ctx)) return TypedVal.undef();
                    if (exc_oom) {
                        self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                        return TypedVal.undef();
                    }
                    if (exc_unsupported) {
                        self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                        return TypedVal.undef();
                    }
                    if (native_tc == 12) {
                        self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                        return TypedVal.undef();
                    }
                    if (native_tc != 0) {
                        self.setTrap(mapNativeTrapCode(native_tc), "r07-native-patch", .{ .start = 0, .end = 0 });
                        return TypedVal.undef();
                    }
                    if (native_has_exc) {
                        self.exc_active = true;
                        self.exc_val = exc_val;
                        return TypedVal.undef();
                    }

                    if (out_tag == @intFromEnum(ValTag.string)) {
                        return self.marshalNativeStringToVm(entry, ctx, out_pay) catch {
                            self.setAbort("r05-execution-abort-oom", .{ .start = 0, .end = 0 });
                            return TypedVal.undef();
                        };
                    }
                    const parsed_out_tag = std.enums.fromInt(ValTag, out_tag) orelse .@"undefined";
                    if (parsed_out_tag.isManagedRef()) {
                        self.setTrap("r09-native-abi-unsupported", "r09-native-boundary", self.mod.functions[fn_idx].cold_spans[0]);
                        return TypedVal.undef();
                    }
                    return .{ .tag = parsed_out_tag, .payload = out_pay };
                },
            }
        }
        return self.execFunctionInModule(self.mod, fn_idx, args);
    }

    fn evalConvScalar(self: *VmInstance, val: TypedVal, conv: bc.ConvCode, span: bc.SourceSpan) TypedVal {
        @setFloatMode(.strict);
        switch (conv) {
            .checked_to_i8, .checked_to_i16, .checked_to_i32, .checked_to_i64, .checked_to_u8, .checked_to_u16, .checked_to_u32, .checked_to_u64 => {
                if (val.tag == .f64 or val.tag == .f32) {
                    const f = val.asF64();
                    if (std.math.isNan(f) or std.math.isInf(f)) {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        return TypedVal.undef();
                    }
                    const t = @trunc(f);
                    return switch (conv) {
                        .checked_to_i8 => if (t < -128.0 or t > 127.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI32(@intFromFloat(t)),
                        .checked_to_i16 => if (t < -32768.0 or t > 32767.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI32(@intFromFloat(t)),
                        .checked_to_i32 => if (t < -2147483648.0 or t > 2147483647.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI32(@intFromFloat(t)),
                        .checked_to_i64 => if (t < -9223372036854775808.0 or t >= 9223372036854775808.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI64(@intFromFloat(t)),
                        .checked_to_u8 => if (t < 0.0 or t > 255.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU32(@intFromFloat(t)),
                        .checked_to_u16 => if (t < 0.0 or t > 65535.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU32(@intFromFloat(t)),
                        .checked_to_u32 => if (t < 0.0 or t > 4294967295.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU32(@intFromFloat(t)),
                        .checked_to_u64 => if (t < 0.0 or t >= 18446744073709551616.0) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU64(@intFromFloat(t)),
                        else => unreachable,
                    };
                }
                if (val.tag == .u64) {
                    const u = val.payload;
                    return switch (conv) {
                        .checked_to_i8 => if (u > 127) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI32(@intCast(u)),
                        .checked_to_i16 => if (u > 32767) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI32(@intCast(u)),
                        .checked_to_i32 => if (u > 2147483647) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI32(@intCast(u)),
                        .checked_to_i64 => if (u > @as(u64, std.math.maxInt(i64))) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromI64(@intCast(u)),
                        .checked_to_u8 => if (u > 255) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU32(@intCast(u)),
                        .checked_to_u16 => if (u > 65535) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU32(@intCast(u)),
                        .checked_to_u32 => if (u > 4294967295) blk: {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            break :blk TypedVal.undef();
                        } else TypedVal.fromU32(@intCast(u)),
                        .checked_to_u64 => TypedVal.fromU64(u),
                        else => unreachable,
                    };
                }
                const iv = val.asI64();
                return switch (conv) {
                    .checked_to_i8 => if (iv < -128 or iv > 127) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(iv)),
                    .checked_to_i16 => if (iv < -32768 or iv > 32767) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(iv)),
                    .checked_to_i32 => if (iv < std.math.minInt(i32) or iv > std.math.maxInt(i32)) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromI32(@intCast(iv)),
                    .checked_to_i64 => TypedVal.fromI64(iv),
                    .checked_to_u8 => if (iv < 0 or iv > 255) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(iv)),
                    .checked_to_u16 => if (iv < 0 or iv > 65535) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(iv)),
                    .checked_to_u32 => if (iv < 0 or iv > 4294967295) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU32(@intCast(iv)),
                    .checked_to_u64 => if (iv < 0) blk: {
                        self.setTrap("r01-t-narrow", "r01-conversions", span);
                        break :blk TypedVal.undef();
                    } else TypedVal.fromU64(@intCast(iv)),
                    else => unreachable,
                };
            },
            .checked_to_f32 => {
                const f = val.asF64();
                const r: f32 = @floatCast(f);
                // R01 §4.3: finite input rounding to +/-Inf traps!
                if (!std.math.isNan(f) and !std.math.isInf(f) and std.math.isInf(r)) {
                    self.setTrap("r01-t-narrow", "r01-conversions", span);
                    return TypedVal.undef();
                }
                return TypedVal.fromF32Bits(canonF32(r));
            },
            .checked_to_f64 => return TypedVal.fromF64Bits(canonF64(val.asF64())),

            .wrap_to_i8 => return TypedVal.fromI32(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(val.payload)))))),
            .wrap_to_i16 => return TypedVal.fromI32(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(val.payload)))))),
            .wrap_to_i32 => return TypedVal.fromI32(@bitCast(@as(u32, @truncate(val.payload)))),
            .wrap_to_i64 => return TypedVal.fromI64(val.asI64()),
            .wrap_to_u8 => return TypedVal.fromU32(@as(u32, @as(u8, @truncate(val.payload)))),
            .wrap_to_u16 => return TypedVal.fromU32(@as(u32, @as(u16, @truncate(val.payload)))),
            .wrap_to_u32 => return TypedVal.fromU32(@truncate(val.payload)),
            .wrap_to_u64 => return TypedVal.fromU64(val.asU64()),

            // Bit reinterpretations preserve exact raw bits (including non-canonical NaNs per R01 §4.3!)
            .bits_f32_to_u32 => return TypedVal.fromU32(@truncate(val.payload)),
            .bits_u32_to_f32 => return TypedVal.fromF32Bits(@truncate(val.payload)),
            .bits_f64_to_u64 => return TypedVal.fromU64(val.payload),
            .bits_u64_to_f64 => return TypedVal.fromF64Bits(val.payload),
            .bits_f32_to_i32 => return TypedVal.fromI32(@bitCast(@as(u32, @truncate(val.payload)))),
            .bits_i32_to_f32 => return TypedVal.fromF32Bits(@truncate(val.payload)),
            .bits_f64_to_i64 => return TypedVal.fromI64(@bitCast(val.payload)),
            .bits_i64_to_f64 => return TypedVal.fromF64Bits(val.payload),
        }
    }

    fn formatValToString(self: *VmInstance, v: TypedVal, span: bc.SourceSpan) TypedVal {
        if (v.tag == .string and v.obj_ptr != null) return v;
        const obj = self.rt.formatValToStringObj(v.toTsfgVal()) catch {
            self.setAbort("r05-execution-abort-oom", span);
            return TypedVal.undef();
        };
        return TypedVal.fromStringObj(obj);
    }

    fn execFunctionInModule(self: *VmInstance, active_mod: *const bc.VerifiedModule, fn_idx: u32, args: []const TypedVal) TypedVal {
        const func = &active_mod.functions[fn_idx];
        const entry_span = func.cold_spans[0];
        if (self.depth >= self.limits.call_depth) {
            self.setTrap("r01-t-depth", "r01-depth", entry_span);
            return TypedVal.undef();
        }
        if (self.call_stack_len < self.call_stack.len) {
            self.call_stack[self.call_stack_len] = fn_idx;
            self.call_stack_len += 1;
        }
        defer if (self.call_stack_len > 0) {
            self.call_stack_len -= 1;
        };
        self.depth += 1;
        defer self.depth -= 1;

        // Carve contiguous register frame from `self.reg_stack` (zero heap churn!);
        // fall back to linked overflow frame ONLY on extreme recursion depth.
        const base_sp = self.sp;
        var overflow_node: OverflowRegFrame = undefined;
        var using_overflow = false;
        const regs: []TypedVal = if (base_sp + func.reg_count <= self.reg_stack.len) blk: {
            self.sp = base_sp + func.reg_count;
            const slice = self.reg_stack[base_sp..self.sp];
            @memset(slice, TypedVal.undef());
            break :blk slice;
        } else blk: {
            const heap_regs = self.rt.allocator.alloc(TypedVal, func.reg_count) catch {
                self.setAbort("r05-execution-abort-oom", entry_span);
                return TypedVal.undef();
            };
            @memset(heap_regs, TypedVal.undef());
            overflow_node = .{ .regs = heap_regs, .prev = self.overflow_frame_top };
            self.overflow_frame_top = &overflow_node;
            using_overflow = true;
            break :blk heap_regs;
        };
        defer {
            if (using_overflow) {
                self.overflow_frame_top = overflow_node.prev;
                self.rt.allocator.free(overflow_node.regs);
            } else {
                @memset(self.reg_stack[base_sp..self.sp], TypedVal.undef());
                self.sp = base_sp;
            }
        }

        // Frame-scoped Span/ReadSpan borrow cleanup: ALWAYS runs on return, exception unwind, AND trap! (ADR-0017/0020)
        const borrow_mark = self.active_borrows.items.len;
        defer self.releaseFrameBorrows(borrow_mark);

        for (0..@min(args.len, func.param_count)) |i| regs[i] = args[i];

        const ops = if (self.limits.use_superinstructions) func.fused_ops else func.unfused_ops;
        var pc: usize = 0;

        while (pc < ops.len) {
            if (self.failed) return TypedVal.undef();
            const ins = ops[pc];
            const span = func.cold_spans[ins.aux];
            if (self.limits.debug_hook) |dbg| {
                if (dbg.matches(fn_idx, @intCast(pc), span)) {
                    self.recordDebugPause(dbg, fn_idx, @intCast(pc), span, regs);
                }
            }
            const phys_cost: u64 = if (ins.flags == 1) 2 else 1;
            if (self.phys_ops + phys_cost > self.limits.physical_instructions) {
                self.setAbort("r05-execution-abort-budget", span);
                return TypedVal.undef();
            }
            self.phys_ops += phys_cost;

            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .nop => {
                    pc += 1;
                },
                .fuel => {
                    if (self.fuel == 0) {
                        self.setTrap("r01-t-fuel", "r01-fuel", span);
                        return TypedVal.undef();
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    pc += 1;
                },
                .const_i32 => {
                    regs[ins.dst] = TypedVal.fromI32(ins.imm32);
                    pc += 1;
                },
                .const_bool => {
                    regs[ins.dst] = TypedVal.fromBool(ins.imm32 != 0);
                    pc += 1;
                },
                .const_undef => {
                    regs[ins.dst] = TypedVal.undef();
                    pc += 1;
                },
                .const_null => {
                    regs[ins.dst] = TypedVal.nullVal();
                    pc += 1;
                },
                .const_f64 => {
                    regs[ins.dst] = TypedVal.fromF64Bits(active_mod.const_pool_f64[@intCast(ins.imm32)]);
                    pc += 1;
                },
                .mov => {
                    regs[ins.dst] = regs[ins.a];
                    pc += 1;
                },
                .add_i32 => {
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% regs[ins.b].asI32());
                    pc += 1;
                },
                .sub_i32 => {
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() -% regs[ins.b].asI32());
                    pc += 1;
                },
                .mul_i32 => {
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() *% regs[ins.b].asI32());
                    pc += 1;
                },
                .div_i32 => {
                    const a = regs[ins.a].asI32();
                    const b = regs[ins.b].asI32();
                    if (b == 0) {
                        self.setTrap("r01-t-divide-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    const res: i32 = if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b);
                    regs[ins.dst] = TypedVal.fromI32(res);
                    pc += 1;
                },
                .rem_i32 => {
                    const a = regs[ins.a].asI32();
                    const b = regs[ins.b].asI32();
                    if (b == 0) {
                        self.setTrap("r01-t-remainder-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    const res: i32 = if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b);
                    regs[ins.dst] = TypedVal.fromI32(res);
                    pc += 1;
                },
                .neg_i32 => {
                    regs[ins.dst] = TypedVal.fromI32(0 -% regs[ins.a].asI32());
                    pc += 1;
                },
                .bit_and => {
                    const a = regs[ins.a];
                    const b = regs[ins.b];
                    if (a.tag == .u64 or b.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(a.asU64() & b.asU64());
                    } else if (a.tag == .i64 or b.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(a.asI64() & b.asI64());
                    } else if (a.tag == .u32 or b.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(a.asU32() & b.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(a.asI32() & b.asI32());
                    }
                    pc += 1;
                },
                .bit_or => {
                    const a = regs[ins.a];
                    const b = regs[ins.b];
                    if (a.tag == .u64 or b.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(a.asU64() | b.asU64());
                    } else if (a.tag == .i64 or b.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(a.asI64() | b.asI64());
                    } else if (a.tag == .u32 or b.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(a.asU32() | b.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(a.asI32() | b.asI32());
                    }
                    pc += 1;
                },
                .bit_xor => {
                    const a = regs[ins.a];
                    const b = regs[ins.b];
                    if (a.tag == .u64 or b.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(a.asU64() ^ b.asU64());
                    } else if (a.tag == .i64 or b.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(a.asI64() ^ b.asI64());
                    } else if (a.tag == .u32 or b.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(a.asU32() ^ b.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(a.asI32() ^ b.asI32());
                    }
                    pc += 1;
                },
                .shl_i32 => {
                    const cnt = regs[ins.b].asI32();
                    const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                    if (cnt < 0 or cnt >= limit) {
                        self.setTrap("r01-t-shift-count", "r01-shifts", span);
                        return TypedVal.undef();
                    }
                    const s: u5 = @intCast(cnt);
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() << s);
                    pc += 1;
                },
                .shr_i32 => {
                    const cnt = regs[ins.b].asI32();
                    const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                    if (cnt < 0 or cnt >= limit) {
                        self.setTrap("r01-t-shift-count", "r01-shifts", span);
                        return TypedVal.undef();
                    }
                    const s: u5 = @intCast(cnt);
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() >> s);
                    pc += 1;
                },
                .ushr_i32 => {
                    const cnt = regs[ins.b].asI32();
                    const limit: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                    if (cnt < 0 or cnt >= limit) {
                        self.setTrap("r01-t-shift-count", "r01-shifts", span);
                        return TypedVal.undef();
                    }
                    const s: u5 = @intCast(cnt);
                    const u: u32 = @bitCast(regs[ins.a].asI32());
                    regs[ins.dst] = TypedVal.fromI32(@bitCast(u >> s));
                    pc += 1;
                },
                .lt_i32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() < regs[ins.b].asI32());
                    pc += 1;
                },
                .le_i32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() <= regs[ins.b].asI32());
                    pc += 1;
                },
                .gt_i32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() > regs[ins.b].asI32());
                    pc += 1;
                },
                .ge_i32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI32() >= regs[ins.b].asI32());
                    pc += 1;
                },
                .add_f64 => {
                    regs[ins.dst] = TypedVal.fromF64Bits(strictAddF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
                    pc += 1;
                },
                .sub_f64 => {
                    regs[ins.dst] = TypedVal.fromF64Bits(strictSubF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
                    pc += 1;
                },
                .mul_f64 => {
                    regs[ins.dst] = TypedVal.fromF64Bits(strictMulF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
                    pc += 1;
                },
                .div_f64 => {
                    regs[ins.dst] = TypedVal.fromF64Bits(strictDivF64(regs[ins.a].asF64(), regs[ins.b].asF64()));
                    pc += 1;
                },
                .lt_f64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() < regs[ins.b].asF64());
                    pc += 1;
                },
                .strict_eq => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    const eq = if (l.tag != r.tag) false else switch (l.tag) {
                        .@"undefined", .@"null" => true,
                        .f32 => l.asF32() == r.asF32(),
                        .f64 => l.asF64() == r.asF64(),
                        .string => blk: {
                            const sl = getStringObj(l) orelse break :blk false;
                            const sr = getStringObj(r) orelse break :blk false;
                            break :blk rt_mod.stringEquals(sl, sr);
                        },
                        .ref, .closure, .array, .span, .map, .set => if (l.obj_ptr != null and r.obj_ptr != null)
                            l.obj_ptr.?.id == r.obj_ptr.?.id
                        else
                            l.obj_ptr == r.obj_ptr,
                        else => l.payload == r.payload,
                    };
                    regs[ins.dst] = TypedVal.fromBool(if (ins.imm32 != 0) !eq else eq);
                    pc += 1;
                },
                .bool_not => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].payload == 0);
                    pc += 1;
                },
                .narrow_i32 => {
                    const v = regs[ins.a];
                    if (v.tag == .@"undefined") {
                        self.setTrap("r01-t-undefined-numeric", "r01-unions", span);
                        return TypedVal.undef();
                    }
                    if (v.tag != .i32) {
                        self.setTrap("r01-t-narrow", "r01-unions", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = v;
                    pc += 1;
                },
                .br => {
                    pc = @intCast(ins.imm32);
                },
                .cond_br => {
                    if (regs[ins.a].payload != 0) {
                        pc = @intCast(ins.imm32);
                    } else {
                        pc += 1;
                    }
                },
                .ret => {
                    return if (ins.a == 0xFFFF) TypedVal.undef() else regs[ins.a];
                },
                .super_add_i32_imm => {
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% ins.imm32);
                    pc += 2;
                },
                .super_br_if_lt_i32 => {
                    const cond = regs[ins.a].asI32() < regs[ins.b].asI32();
                    regs[ins.dst] = TypedVal.fromBool(cond);
                    if (cond) {
                        pc = @intCast(ins.imm32);
                    } else {
                        pc += 2;
                    }
                },
                .super_inc_local_i32 => {
                    regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() +% ins.imm32);
                    pc += 2;
                },
                .global_get => {
                    const slot: usize = @intCast(ins.imm32);
                    if (!self.global_init[slot]) {
                        self.setTrap("r01-t-tdz", "r01-modules", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = self.globals[slot];
                    pc += 1;
                },
                .global_set => {
                    const slot: usize = @intCast(ins.imm32);
                    self.globals[slot] = regs[ins.a];
                    self.global_init[slot] = true;
                    pc += 1;
                },
                .new_obj => {
                    const tid: u32 = @bitCast(ins.imm32);
                    const obj_kind: gc_mod.ObjectKind = if (active_mod.findTypeEntry(tid)) |te|
                        (if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple) .value_box else .class_instance)
                    else
                        .class_instance;
                    const field_count: usize = @max(@as(usize, ins.a) + @as(usize, ins.b), 1);
                    const obj = self.rt.gc.alloc(tid, obj_kind, 1 + 2 * field_count, field_count) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromObj(obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .new_obj_dyn => {
                    const tid: u64 = @intCast(@as(u32, @bitCast(regs[@intCast(ins.imm32)].asI32())));
                    const field_count: usize = @max(@as(usize, ins.a), 1);
                    const obj = self.rt.gc.alloc(tid, .class_instance, 1 + 2 * field_count, field_count) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromObj(obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .clone_obj => {
                    const src0 = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-values", span);
                        return TypedVal.undef();
                    };
                    const dst_obj = self.rt.gc.allocFull(src0.type_id, src0.kind, src0.scalars.len, src0.edges.len, src0.bytes.len) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    // Re-read src after allocation in case minor GC relocated it!
                    const fresh_src = regs[ins.a].obj_ptr.?;
                    if (fresh_src.scalars.len > 0) @memcpy(dst_obj.scalars, fresh_src.scalars);
                    if (fresh_src.bytes.len > 0) @memcpy(dst_obj.bytes, fresh_src.bytes);
                    dst_obj.aux_u32 = fresh_src.aux_u32;
                    dst_obj.aux_u32_2 = fresh_src.aux_u32_2;
                    dst_obj.aux_u64 = fresh_src.aux_u64;
                    for (fresh_src.edges, 0..) |e, ei| {
                        self.rt.gc.writeEdge(dst_obj, ei, e) catch {
                            self.setAbort("r05-execution-abort-oom", span);
                            return TypedVal.undef();
                        };
                    }
                    regs[ins.dst] = TypedVal.fromManaged(regs[ins.a].tag, dst_obj);
                    pc += 1;
                },
                .field_get => {
                    const obj = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-references", span);
                        return TypedVal.undef();
                    };
                    const cslot: usize = @intCast(@as(u32, @bitCast(ins.imm32)) % 64);
                    _ = self.field_caches[cslot].lookup(self.effectiveCodeVersion(active_mod), obj.type_id, ins.b);
                    const fidx: usize = ins.b;
                    if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                        regs[ins.dst] = TypedVal.undef();
                        pc += 1;
                        continue;
                    }
                    const raw_tag: u8 = @truncate(obj.scalars[1 + 2 * fidx]);
                    const tag: ValTag = std.enums.fromInt(ValTag, raw_tag) orelse .@"undefined";
                    const payload = obj.scalars[1 + 2 * fidx + 1];
                    if (tag.isManagedRef()) {
                        regs[ins.dst] = if (obj.edges[fidx]) |child| TypedVal.fromManaged(tag, child) else TypedVal.nullVal();
                    } else {
                        regs[ins.dst] = .{ .tag = tag, .payload = payload };
                    }
                    pc += 1;
                },
                .field_set => {
                    const obj = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-references", span);
                        return TypedVal.undef();
                    };
                    const cslot: usize = @intCast(@as(u32, @bitCast(ins.imm32)) % 64);
                    _ = self.field_caches[cslot].lookup(self.effectiveCodeVersion(active_mod), obj.type_id, ins.b);
                    const fidx: usize = ins.b;
                    if (fidx >= obj.edges.len or 1 + 2 * fidx + 1 >= obj.scalars.len) {
                        self.setTrap("r01-t-bounds", "r01-references", span);
                        return TypedVal.undef();
                    }
                    const val = regs[ins.dst];
                    obj.scalars[1 + 2 * fidx] = @intFromEnum(val.tag);
                    obj.scalars[1 + 2 * fidx + 1] = val.payload;
                    self.rt.gc.writeEdge(obj, fidx, if (val.tag.isManagedRef()) val.obj_ptr else null) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    pc += 1;
                },
                .make_closure => {
                    const local_fn_idx: u32 = @intCast(ins.imm32);
                    const live_cl_id: u32 = if (self.resolveLiveCellId(active_mod, local_fn_idx)) |lid|
                        lid
                    else if (self.hot_dispatch_hook) |hook|
                        (if (hook.register_bc_closure_fn) |reg_fn|
                            (reg_fn(hook.ctx, active_mod, local_fn_idx) orelse 0x7FFF_FFFF)
                        else
                            0x7FFF_FFFF)
                    else
                        0x7FFF_FFFF;
                    var env_slot: ?*gc_mod.GcObject = if (ins.a == 0xFFFF) null else regs[ins.a].obj_ptr;
                    const cl_obj = self.rt.allocClosure(local_fn_idx, @intFromPtr(active_mod), &env_slot) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    cl_obj.scalars[0] = @as(u64, live_cl_id) | 0x80000000;
                    if (ins.a != 0xFFFF and env_slot != null) {
                        regs[ins.a].obj_ptr = env_slot;
                    }
                    regs[ins.dst] = TypedVal.fromClosureObj(cl_obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .call_direct, .call_method => {
                    const callee_idx: u32 = @intCast(ins.imm32);
                    const slice = regs[ins.a .. ins.a + ins.b];
                    if (op_e == .call_method and ins.b > 0) {
                        if (regs[ins.a].obj_ptr) |recv| {
                            const mslot: usize = (pc *% 31 +% callee_idx) % self.method_caches.len;
                            const eff_ver = self.effectiveCodeVersion(active_mod);
                            if (self.method_caches[mslot].lookup(eff_ver, recv.type_id, callee_idx) == null) {
                                self.method_caches[mslot].update(eff_ver, recv.type_id, callee_idx, callee_idx);
                            }
                        }
                    }
                    var rv: TypedVal = TypedVal.undef();
                    var hook_handled = false;
                    const live_cell_opt = self.resolveLiveCellId(active_mod, callee_idx);
                    if (live_cell_opt) |live_cell| {
                        if (self.hot_dispatch_hook) |hook| {
                            const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, slice, false);
                            if (hr.handled) {
                                rv = self.applyHotDispatchResult(hr, span);
                                hook_handled = true;
                            }
                        }
                    }
                    if (!hook_handled) {
                        rv = if (active_mod == self.mod)
                            self.execFunction(callee_idx, slice)
                        else if (live_cell_opt) |base_idx| blk: {
                            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                                break :blk self.execFunction(base_idx, slice);
                            }
                            break :blk self.execFunctionInModule(active_mod, callee_idx, slice);
                        } else self.execFunctionInModule(active_mod, callee_idx, slice);
                    }
                    if (self.failed) return TypedVal.undef();
                    if (self.exc_active) {
                        if (self.findExceptionHandler(func, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .call_hot => {
                    const cell_id: u32 = @intCast(ins.imm32);
                    const slice = regs[ins.a .. ins.a + ins.b];
                    var rv: TypedVal = TypedVal.undef();
                    var hook_handled = false;
                    const live_cell_opt = self.resolveLiveCellId(active_mod, cell_id);
                    if (live_cell_opt) |live_cell| {
                        if (self.hot_dispatch_hook) |hook| {
                            const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, slice, true);
                            if (hr.handled) {
                                rv = self.applyHotDispatchResult(hr, span);
                                hook_handled = true;
                            }
                        }
                        if (!hook_handled) {
                            if (live_cell >= self.mod.functions.len) {
                                self.setTrap("r01-t-invalid-handle", "r09-hot-dispatch", span);
                                return TypedVal.undef();
                            }
                            rv = self.execFunction(live_cell, slice);
                        }
                    } else if (active_mod != self.mod and cell_id < active_mod.functions.len) {
                        rv = self.execFunctionInModule(active_mod, cell_id, slice);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r09-hot-dispatch", span);
                        return TypedVal.undef();
                    }
                    if (self.failed) return TypedVal.undef();
                    if (self.exc_active) {
                        if (self.findExceptionHandler(func, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .call_vtable => {
                    const vslot: u32 = @intCast(ins.imm32);
                    const recv = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-references", span);
                        return TypedVal.undef();
                    };
                    const eff_ver = self.effectiveCodeVersion(active_mod);
                    const cache_idx: usize = (pc *% 31 +% vslot) % self.method_caches.len;
                    const target_fn_idx: u32 = if (self.method_caches[cache_idx].lookup(eff_ver, recv.type_id, vslot)) |cached|
                        cached
                    else blk: {
                        const te = active_mod.findTypeEntry(@intCast(recv.type_id)) orelse
                            self.mod.findTypeEntry(@intCast(recv.type_id)) orelse {
                            self.setTrap("r01-t-invalid-handle", "r01-references", span);
                            return TypedVal.undef();
                        };
                        if (vslot >= te.vtable_fn_indices.len) {
                            self.setTrap("r01-t-bounds", "r01-references", span);
                            return TypedVal.undef();
                        }
                        const resolved = te.vtable_fn_indices[vslot];
                        if (resolved == 0xFFFFFFFF or resolved >= active_mod.functions.len) {
                            self.setTrap("r01-t-invalid-handle", "r01-references", span);
                            return TypedVal.undef();
                        }
                        self.method_caches[cache_idx].update(eff_ver, recv.type_id, vslot, resolved);
                        break :blk resolved;
                    };
                    const slice = regs[ins.a .. ins.a + ins.b];
                    var rv: TypedVal = TypedVal.undef();
                    var hook_handled = false;
                    const live_vtable_cell = self.resolveLiveCellId(active_mod, target_fn_idx);
                    if (live_vtable_cell) |live_cell| {
                        if (self.hot_dispatch_hook) |hook| {
                            const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, slice, false);
                            if (hr.handled) {
                                rv = self.applyHotDispatchResult(hr, span);
                                hook_handled = true;
                            }
                        }
                    }
                    if (!hook_handled) {
                        rv = if (active_mod == self.mod)
                            self.execFunction(target_fn_idx, slice)
                        else if (live_vtable_cell) |base_idx| blk: {
                            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                                break :blk self.execFunction(base_idx, slice);
                            }
                            break :blk self.execFunctionInModule(active_mod, target_fn_idx, slice);
                        } else self.execFunctionInModule(active_mod, target_fn_idx, slice);
                    }
                    if (self.failed) return TypedVal.undef();
                    if (self.exc_active) {
                        if (self.findExceptionHandler(func, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .call_indirect => {
                    const cl_val = regs[ins.a];
                    const cl_obj = cl_val.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                        return TypedVal.undef();
                    };
                    if (cl_val.tag != .closure or cl_obj.kind != .closure_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                        return TypedVal.undef();
                    }
                    const cl_fn_idx: u32 = cl_obj.aux_u32;
                    const cl_owner_mod: *const bc.VerifiedModule = if (cl_obj.scalars.len >= 2 and cl_obj.scalars[1] != 0)
                        @ptrFromInt(@as(usize, @intCast(cl_obj.scalars[1])))
                    else
                        self.mod;
                    const cl_env_obj: ?*gc_mod.GcObject = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;

                    if (cl_fn_idx >= cl_owner_mod.functions.len) {
                        if (cl_owner_mod == self.mod) {
                            if (self.hot_dispatch_hook) |hook| {
                                const user_args = regs[ins.a + 1 .. ins.a + 1 + ins.b];
                                const hr = hook.dispatch_fn(hook.ctx, self, cl_fn_idx, cl_env_obj, user_args, false);
                                if (hr.handled) {
                                    regs[ins.dst] = self.applyHotDispatchResult(hr, span);
                                    if (self.failed) return TypedVal.undef();
                                    if (self.exc_active) {
                                        if (self.findExceptionHandler(func, pc)) |hpc| {
                                            pc = hpc;
                                            continue;
                                        }
                                        return TypedVal.undef();
                                    }
                                    pc += 1;
                                    continue;
                                }
                            }
                        }
                        self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                        return TypedVal.undef();
                    }
                    const expects_env = cl_owner_mod.functions[cl_fn_idx].param_count == ins.b + 1;
                    const total_args: usize = @as(usize, ins.b) + (if (expects_env) @as(usize, 1) else 0);
                    var stack_args: [64]TypedVal = undefined;
                    var heap_args: ?[]TypedVal = null;
                    defer if (heap_args) |ha| self.rt.allocator.free(ha);
                    const call_args: []TypedVal = if (total_args <= stack_args.len)
                        stack_args[0..total_args]
                    else blk: {
                        const ha = self.rt.allocator.alloc(TypedVal, total_args) catch {
                            self.setAbort("r05-execution-abort-oom", span);
                            return TypedVal.undef();
                        };
                        heap_args = ha;
                        break :blk ha;
                    };
                    var n: usize = 0;
                    if (expects_env) {
                        if (cl_env_obj) |env| {
                            call_args[n] = TypedVal.fromObj(env);
                        } else {
                            call_args[n] = TypedVal.nullVal();
                        }
                        n += 1;
                    }
                    for (0..ins.b) |k| {
                        call_args[n] = regs[ins.a + 1 + k];
                        n += 1;
                    }
                    var rv: TypedVal = TypedVal.undef();
                    var hook_handled = false;
                    const live_cl_cell = self.resolveLiveCellId(cl_owner_mod, cl_fn_idx);
                    if (live_cl_cell) |live_cell| {
                        if (self.hot_dispatch_hook) |hook| {
                            const user_args = regs[ins.a + 1 .. ins.a + 1 + ins.b];
                            const hr = hook.dispatch_fn(hook.ctx, self, live_cell, cl_env_obj, user_args, false);
                            if (hr.handled) {
                                rv = self.applyHotDispatchResult(hr, span);
                                hook_handled = true;
                            }
                        }
                    }
                    if (!hook_handled) {
                        rv = if (cl_owner_mod == self.mod)
                            self.execFunction(cl_fn_idx, call_args[0..n])
                        else if (live_cl_cell) |base_idx| blk: {
                            if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1 and
                                self.hot_slots[base_idx].current.patch_mod != cl_owner_mod)
                            {
                                break :blk self.execFunction(base_idx, call_args[0..n]);
                            }
                            break :blk self.execFunctionInModule(cl_owner_mod, cl_fn_idx, call_args[0..n]);
                        } else self.execFunctionInModule(cl_owner_mod, cl_fn_idx, call_args[0..n]);
                    }
                    if (self.failed) return TypedVal.undef();
                    if (self.exc_active) {
                        if (self.findExceptionHandler(func, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .array_new => {
                    const elem_count: u32 = ins.b;
                    const arr_obj = self.rt.allocArray(elem_count, elem_count) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    // Store arr_obj in dst immediately so GC keeps it rooted if writeEdge allocates
                    regs[ins.dst] = TypedVal.fromArrayObj(arr_obj);
                    for (0..elem_count) |k| {
                        var arr_slot: ?*gc_mod.GcObject = regs[ins.dst].obj_ptr;
                        self.rt.arraySet(&arr_slot, @intCast(k), regs[ins.a + k].toTsfgVal()) catch {
                            self.setAbort("r05-execution-abort-oom", span);
                            return TypedVal.undef();
                        };
                        regs[ins.dst].obj_ptr = arr_slot;
                    }
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .array_len => {
                    const recv = regs[ins.a];
                    const obj = recv.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    };
                    if (recv.tag == .array and obj.kind == .array_backing) {
                        regs[ins.dst] = TypedVal.fromU32(rt_mod.R06Runtime.arrayLen(obj));
                    } else if (recv.tag == .span and obj.kind == .span_obj) {
                        const slen = rt_mod.R06Runtime.spanLen(obj) catch |err| {
                            if (err == error.SpanExpired) {
                                self.setTrap("r01-t-span-expired", "r01-span", span);
                            } else {
                                self.setTrap("r01-t-invalid-handle", "r01-span", span);
                            }
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.fromU32(slen);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    pc += 1;
                },
                .array_get => {
                    const recv = regs[ins.a];
                    const obj = recv.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    };
                    const idx_i = regs[ins.b].asI32();
                    if (idx_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    const idx: u32 = @intCast(idx_i);
                    if (recv.tag == .array and obj.kind == .array_backing) {
                        const elem = rt_mod.R06Runtime.arrayGet(obj, idx) catch {
                            self.setTrap("r01-t-bounds", "r01-vector", span);
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.fromTsfgVal(elem);
                    } else if (recv.tag == .span and obj.kind == .span_obj) {
                        const elem = rt_mod.R06Runtime.spanGet(obj, idx) catch |err| {
                            if (err == error.SpanExpired) {
                                self.setTrap("r01-t-span-expired", "r01-span", span);
                            } else {
                                self.setTrap("r01-t-bounds", "r01-span", span);
                            }
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.fromTsfgVal(elem);
                    } else {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    pc += 1;
                },
                .array_set => {
                    const recv = regs[ins.a];
                    const obj = recv.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    };
                    const idx_i = regs[ins.b].asI32();
                    if (recv.tag == .span and obj.kind == .span_obj) {
                        if (!rt_mod.R06Runtime.spanIsLive(obj)) {
                            self.setTrap("r01-t-span-expired", "r01-span", span);
                            return TypedVal.undef();
                        }
                        if (!rt_mod.R06Runtime.spanIsMutable(obj)) {
                            self.setTrap("r01-t-span-readonly", "r01-span", span);
                            return TypedVal.undef();
                        }
                        if (idx_i < 0) {
                            self.setTrap("r01-t-bounds", "r01-span", span);
                            return TypedVal.undef();
                        }
                        self.rt.spanSet(obj, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                            switch (err) {
                                error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-span", span),
                                error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                                else => self.setTrap("r01-t-invalid-handle", "r01-span", span),
                            }
                            return TypedVal.undef();
                        };
                        pc += 1;
                        continue;
                    }
                    if (recv.tag != .array or obj.kind != .array_backing) {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    if (idx_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    var arr_slot: ?*gc_mod.GcObject = obj;
                    self.rt.arraySet(&arr_slot, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                        switch (err) {
                            error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                            error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-vector", span),
                            error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                            else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.a].obj_ptr = arr_slot;
                    pc += 1;
                },
                .array_push => {
                    const recv = regs[ins.a];
                    const obj = recv.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    };
                    if (recv.tag != .array or obj.kind != .array_backing) {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    var arr_slot: ?*gc_mod.GcObject = obj;
                    const new_len = self.rt.arrayPush(&arr_slot, regs[ins.b].toTsfgVal()) catch |err| {
                        switch (err) {
                            error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                            error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                            else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.a].obj_ptr = arr_slot;
                    regs[ins.dst] = TypedVal.fromU32(new_len);
                    pc += 1;
                },
                .array_pop => {
                    const recv = regs[ins.a];
                    const obj = recv.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    };
                    if (recv.tag != .array or obj.kind != .array_backing) {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    const popped = self.rt.arrayPop(obj) catch |err| {
                        switch (err) {
                            error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                            error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                            else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromTsfgVal(popped);
                    pc += 1;
                },
                .span_new, .span_mut_new => {
                    const arr_v = regs[ins.a];
                    const arr_obj = arr_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-span", span);
                        return TypedVal.undef();
                    };
                    if (arr_v.tag != .array or arr_obj.kind != .array_backing) {
                        self.setTrap("r01-t-invalid-handle", "r01-span", span);
                        return TypedVal.undef();
                    }
                    const st_i = regs[ins.b].asI32();
                    const ln_i = regs[@intCast(ins.imm32)].asI32();
                    if (st_i < 0 or ln_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-span", span);
                        return TypedVal.undef();
                    }
                    var arr_slot: ?*gc_mod.GcObject = arr_obj;
                    const sp_obj = self.rt.allocSpan(&arr_slot, @intCast(st_i), @intCast(ln_i), op_e == .span_mut_new) catch |err| {
                        switch (err) {
                            error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-span", span),
                            error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                            else => self.setTrap("r01-t-invalid-handle", "r01-span", span),
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.a].obj_ptr = arr_slot;
                    self.active_borrows.append(self.rt.allocator, sp_obj) catch {
                        rt_mod.R06Runtime.spanRelease(sp_obj);
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromSpanObj(sp_obj);
                    pc += 1;
                },
                .span_set => {
                    const sp_v = regs[ins.a];
                    const sp_obj = sp_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-span", span);
                        return TypedVal.undef();
                    };
                    if (sp_v.tag != .span or sp_obj.kind != .span_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-span", span);
                        return TypedVal.undef();
                    }
                    const idx_i = regs[ins.b].asI32();
                    if (idx_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-span", span);
                        return TypedVal.undef();
                    }
                    self.rt.spanSet(sp_obj, @intCast(idx_i), regs[ins.dst].toTsfgVal()) catch |err| {
                        switch (err) {
                            error.SpanExpired => self.setTrap("r01-t-span-expired", "r01-span", span),
                            error.SpanReadOnly => self.setTrap("r01-t-span-readonly", "r01-span", span),
                            error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-span", span),
                            error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                            else => self.setTrap("r01-t-invalid-handle", "r01-span", span),
                        }
                        return TypedVal.undef();
                    };
                    pc += 1;
                },
                .span_release => {
                    const sp_v = regs[ins.a];
                    if (sp_v.tag == .span) {
                        if (sp_v.obj_ptr) |sp_obj| {
                            rt_mod.R06Runtime.spanRelease(sp_obj);
                        }
                    }
                    pc += 1;
                },
                .throw_exc => {
                    self.exc_active = true;
                    self.exc_val = regs[ins.a];
                    if (self.findExceptionHandler(func, pc)) |hpc| {
                        pc = hpc;
                    } else {
                        return TypedVal.undef();
                    }
                },
                .catch_take => {
                    regs[ins.dst] = self.exc_val;
                    self.exc_active = false;
                    self.exc_val = TypedVal.undef();
                    pc += 1;
                },
                .host_call => {
                    const cap_id: u32 = @bitCast(ins.imm32);
                    if (self.fuel == 0) {
                        self.setTrap("r01-t-fuel", "r01-fuel", span);
                        return TypedVal.undef();
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    const res = self.caps.invoke(cap_id, regs[ins.a].asI32(), regs[ins.b].asI32()) catch {
                        self.setTrap("r05-capability-denied", "r05-capabilities", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromI32(@truncate(res));
                    pc += 1;
                },
                .gc_safepoint => {
                    self.maybeGcSafepoint(true, span);
                    pc += 1;
                },
                .bit_not => {
                    const a = regs[ins.a];
                    if (a.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(~a.asU64());
                    } else if (a.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(~a.asI64());
                    } else if (a.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(~a.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(~a.asI32());
                    }
                    pc += 1;
                },
                .neg_f64 => {
                    regs[ins.dst] = TypedVal.fromF64Bits(strictNegF64(regs[ins.a].asF64()));
                    pc += 1;
                },
                .le_f64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() <= regs[ins.b].asF64());
                    pc += 1;
                },
                .gt_f64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() > regs[ins.b].asF64());
                    pc += 1;
                },
                .ge_f64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF64() >= regs[ins.b].asF64());
                    pc += 1;
                },
                .assert_non_null => {
                    const v = regs[ins.a];
                    if (v.tag == .@"undefined" or v.tag == .@"null") {
                        self.setTrap("r01-t-narrow", "r01-unions", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = v;
                    pc += 1;
                },
                .array_resize => {
                    const recv = regs[ins.a];
                    const obj = recv.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    };
                    if (recv.tag != .array or obj.kind != .array_backing) {
                        self.setTrap("r01-t-invalid-handle", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    const new_len_i = regs[ins.b].asI32();
                    if (new_len_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-vector", span);
                        return TypedVal.undef();
                    }
                    const fill_opt: ?rt_mod.TsfgVal = if (ins.dst == 0xFFFF) null else regs[ins.dst].toTsfgVal();
                    var arr_slot: ?*gc_mod.GcObject = obj;
                    self.rt.arrayResize(&arr_slot, @intCast(new_len_i), fill_opt) catch |err| {
                        switch (err) {
                            error.BorrowConflict => self.setTrap("r01-t-borrow-conflict", "r01-span", span),
                            error.IndexOutOfBounds => self.setTrap("r01-t-bounds", "r01-vector", span),
                            error.OutOfMemory => self.setAbort("r05-execution-abort-oom", span),
                            else => self.setTrap("r01-t-invalid-handle", "r01-vector", span),
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.a].obj_ptr = arr_slot;
                    pc += 1;
                },
                .get_type_id => {
                    const obj = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-references", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromI32(@intCast(@as(u32, @truncate(obj.type_id))));
                    pc += 1;
                },
                .mark_uninit => {
                    if (regs[ins.a].obj_ptr) |obj| {
                        if (obj.scalars.len > 0) obj.scalars[0] |= 1;
                    }
                    pc += 1;
                },
                .mark_init => {
                    if (regs[ins.a].obj_ptr) |obj| {
                        if (obj.scalars.len > 0) obj.scalars[0] &= ~@as(u64, 1);
                    }
                    pc += 1;
                },
                .check_init => {
                    const obj = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-tdz", "r01-references", span);
                        return TypedVal.undef();
                    };
                    if (obj.scalars.len > 0 and (obj.scalars[0] & 1) != 0) {
                        self.setTrap("r01-t-tdz", "r01-references", span);
                        return TypedVal.undef();
                    }
                    pc += 1;
                },
                .unreachable_trap => {
                    self.setTrap("r01-t-invalid-handle", "r01-control", span);
                    return TypedVal.undef();
                },
                .const_str => {
                    const units = active_mod.const_pool_str[@intCast(ins.imm32)];
                    regs[ins.dst] = self.allocString(units) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .str_len => {
                    const sobj = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromI32(@intCast(rt_mod.stringLenU16(sobj)));
                    pc += 1;
                },
                .str_concat => {
                    var a_slot: ?*gc_mod.GcObject = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    var b_slot: ?*gc_mod.GcObject = getStringObj(regs[ins.b]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    const merged = self.rt.stringConcat(&a_slot, &b_slot) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromStringObj(merged);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .str_slice => {
                    var s_slot: ?*gc_mod.GcObject = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    const st = regs[ins.b].asI32();
                    const en = regs[@intCast(ins.imm32)].asI32();
                    const sliced = self.rt.stringSlice(&s_slot, st, en) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromStringObj(sliced);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .str_char_code_at => {
                    const sobj = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    const idx_i = regs[ins.b].asI32();
                    if (idx_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-strings", span);
                        return TypedVal.undef();
                    }
                    const cu = rt_mod.stringCharCodeAt(sobj, @intCast(idx_i)) catch {
                        self.setTrap("r01-t-bounds", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromI32(@intCast(cu));
                    pc += 1;
                },
                .str_view => {
                    var s_slot: ?*gc_mod.GcObject = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    if (ins.imm32 != 0) {
                        const lossy = self.rt.stringToLossyUtf8(&s_slot) catch {
                            self.setAbort("r05-execution-abort-oom", span);
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.fromStringObj(lossy);
                    } else {
                        _ = rt_mod.stringToStrictView(s_slot.?) catch {
                            self.setTrap("r01-t-invalid-utf8", "r01-strings", span);
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = regs[ins.a];
                    }
                    pc += 1;
                },
                .str_view_len => {
                    const sobj = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    const blen = rt_mod.stringViewByteLen(sobj) catch {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromU32(blen);
                    pc += 1;
                },
                .str_view_byte_at => {
                    const sobj = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    const idx_i = regs[ins.b].asI32();
                    if (idx_i < 0) {
                        self.setTrap("r01-t-bounds", "r01-strings", span);
                        return TypedVal.undef();
                    }
                    const bval = rt_mod.stringViewByteAt(sobj, @intCast(idx_i)) catch |err| {
                        if (err == error.IndexOutOfBounds) {
                            self.setTrap("r01-t-bounds", "r01-strings", span);
                        } else {
                            self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromU32(bval);
                    pc += 1;
                },
                .collection_entries => {
                    const c_v = regs[ins.a];
                    var c_slot: ?*gc_mod.GcObject = c_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    const arr_obj = if (ins.imm32 == 1) blk: {
                        if (c_v.tag != .set or c_slot.?.kind != .set_obj) {
                            self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                            return TypedVal.undef();
                        }
                        break :blk self.rt.setValuesArray(&c_slot) catch |err| {
                            if (err == error.OutOfMemory) {
                                self.setAbort("r05-execution-abort-oom", span);
                            } else {
                                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                            }
                            return TypedVal.undef();
                        };
                    } else blk: {
                        if (c_v.tag != .map or c_slot.?.kind != .map_obj) {
                            self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                            return TypedVal.undef();
                        }
                        break :blk self.rt.mapEntriesArray(&c_slot) catch |err| {
                            if (err == error.OutOfMemory) {
                                self.setAbort("r05-execution-abort-oom", span);
                            } else {
                                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                            }
                            return TypedVal.undef();
                        };
                    };
                    regs[ins.a].obj_ptr = c_slot;
                    regs[ins.dst] = TypedVal.fromArrayObj(arr_obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .f16_round => {
                    @setFloatMode(.strict);
                    if (ins.imm32 == 1) {
                        const h: f16 = @floatCast(asNumF64(regs[ins.a]));
                        const bits: u16 = @bitCast(h);
                        regs[ins.dst] = TypedVal.fromU32(@as(u32, bits));
                    } else if (ins.imm32 == 2) {
                        const bits: u16 = @truncate(regs[ins.a].asU32());
                        const h: f16 = @bitCast(bits);
                        const f: f32 = @floatCast(h);
                        regs[ins.dst] = TypedVal.fromF32Bits(canonF32(f));
                    } else if (ins.imm32 == 3) {
                        const d = asNumF64(regs[ins.a]);
                        const h: f16 = @floatCast(d);
                        const f: f32 = @floatCast(h);
                        if (!std.math.isNan(d) and !std.math.isInf(d) and std.math.isInf(f)) {
                            self.setTrap("r01-t-narrow", "r01-conversions", span);
                            return TypedVal.undef();
                        }
                        regs[ins.dst] = TypedVal.fromF32Bits(canonF32(f));
                    } else {
                        const h: f16 = @floatCast(asNumF64(regs[ins.a]));
                        const f: f32 = @floatCast(h);
                        regs[ins.dst] = TypedVal.fromF32Bits(canonF32(f));
                    }
                    pc += 1;
                },
                .str_to_string => {
                    regs[ins.dst] = self.formatValToString(regs[ins.a], span);
                    if (self.failed) return TypedVal.undef();
                    pc += 1;
                },
                .str_to_case => {
                    var s_slot: ?*gc_mod.GcObject = getStringObj(regs[ins.a]) orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                        return TypedVal.undef();
                    };
                    const converted = self.rt.stringCaseConvert(&s_slot, ins.imm32 != 0) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromStringObj(converted);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .console_log => {
                    if (getStringObj(regs[ins.a])) |sobj| {
                        platform.writeConsole(ins.imm32, sobj.bytes);
                        platform.writeConsole(ins.imm32, "\n");
                    } else {
                        const tmp = self.formatValToString(regs[ins.a], span);
                        if (self.failed) return TypedVal.undef();
                        if (getStringObj(tmp)) |ts| {
                            platform.writeConsole(ins.imm32, ts.bytes);
                            platform.writeConsole(ins.imm32, "\n");
                        }
                    }
                    pc += 1;
                },
                .typeof_op => {
                    const v = regs[ins.a];
                    const tname: []const u8 = switch (v.tag) {
                        .@"undefined" => "undefined",
                        .@"null", .ref, .array, .span, .map, .set => "object",
                        .bool => "boolean",
                        .i32, .u32, .i64, .u64, .f32, .f64 => "number",
                        .string => "string",
                        .closure => "function",
                    };
                    const sobj = self.rt.allocStringUtf8(tname) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromStringObj(sobj);
                    pc += 1;
                },
                .instanceof_op => {
                    const v = regs[ins.a];
                    const is_inst = if (ins.imm32 == -1)
                        (v.tag == .map and v.obj_ptr != null)
                    else if (ins.imm32 == -2)
                        (v.tag == .set and v.obj_ptr != null)
                    else
                        (v.tag == .ref and v.obj_ptr != null and v.obj_ptr.?.type_id == @as(u32, @bitCast(ins.imm32)));
                    regs[ins.dst] = TypedVal.fromBool(is_inst);
                    pc += 1;
                },
                .add_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    if (l.tag == .string and r.tag == .string) {
                        var a_slot: ?*gc_mod.GcObject = getStringObj(l) orelse {
                            self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                            return TypedVal.undef();
                        };
                        var b_slot: ?*gc_mod.GcObject = getStringObj(r) orelse {
                            self.setTrap("r01-t-invalid-handle", "r01-strings", span);
                            return TypedVal.undef();
                        };
                        const merged = self.rt.stringConcat(&a_slot, &b_slot) catch {
                            self.setAbort("r05-execution-abort-oom", span);
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.fromStringObj(merged);
                    } else if (l.tag == .f64 or r.tag == .f64) {
                        regs[ins.dst] = TypedVal.fromF64Bits(strictAddF64(asNumF64(l), asNumF64(r)));
                    } else if (l.tag == .f32 or r.tag == .f32) {
                        const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                        const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                        regs[ins.dst] = TypedVal.fromF32Bits(strictAddF32(fa, fb));
                    } else if (l.tag == .u64 or r.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(l.asU64() +% r.asU64());
                    } else if (l.tag == .i64 or r.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(l.asI64() +% r.asI64());
                    } else if (l.tag == .u32 or r.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(l.asU32() +% r.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(l.asI32() +% r.asI32());
                    }
                    pc += 1;
                },
                .sub_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    if (l.tag == .f64 or r.tag == .f64) {
                        regs[ins.dst] = TypedVal.fromF64Bits(strictSubF64(asNumF64(l), asNumF64(r)));
                    } else if (l.tag == .f32 or r.tag == .f32) {
                        const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                        const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                        regs[ins.dst] = TypedVal.fromF32Bits(strictSubF32(fa, fb));
                    } else if (l.tag == .u64 or r.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(l.asU64() -% r.asU64());
                    } else if (l.tag == .i64 or r.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(l.asI64() -% r.asI64());
                    } else if (l.tag == .u32 or r.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(l.asU32() -% r.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(l.asI32() -% r.asI32());
                    }
                    pc += 1;
                },
                .mul_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    if (l.tag == .f64 or r.tag == .f64) {
                        regs[ins.dst] = TypedVal.fromF64Bits(strictMulF64(asNumF64(l), asNumF64(r)));
                    } else if (l.tag == .f32 or r.tag == .f32) {
                        const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                        const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                        regs[ins.dst] = TypedVal.fromF32Bits(strictMulF32(fa, fb));
                    } else if (l.tag == .u64 or r.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(l.asU64() *% r.asU64());
                    } else if (l.tag == .i64 or r.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(l.asI64() *% r.asI64());
                    } else if (l.tag == .u32 or r.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(l.asU32() *% r.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(l.asI32() *% r.asI32());
                    }
                    pc += 1;
                },
                .div_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    if (l.tag == .f64 or r.tag == .f64) {
                        regs[ins.dst] = TypedVal.fromF64Bits(strictDivF64(asNumF64(l), asNumF64(r)));
                    } else if (l.tag == .f32 or r.tag == .f32) {
                        const fa: f32 = if (l.tag == .f32) l.asF32() else @floatFromInt(l.asI32());
                        const fb: f32 = if (r.tag == .f32) r.asF32() else @floatFromInt(r.asI32());
                        regs[ins.dst] = TypedVal.fromF32Bits(strictDivF32(fa, fb));
                    } else if (l.tag == .u64 or r.tag == .u64) {
                        const b = r.asU64();
                        if (b == 0) {
                            self.setTrap("r01-t-divide-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        regs[ins.dst] = TypedVal.fromU64(l.asU64() / b);
                    } else if (l.tag == .i64 or r.tag == .i64) {
                        const a = l.asI64();
                        const b = r.asI64();
                        if (b == 0) {
                            self.setTrap("r01-t-divide-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        const res: i64 = if (a == std.math.minInt(i64) and b == -1) std.math.minInt(i64) else @divTrunc(a, b);
                        regs[ins.dst] = TypedVal.fromI64(res);
                    } else if (l.tag == .u32 or r.tag == .u32) {
                        const b = r.asU32();
                        if (b == 0) {
                            self.setTrap("r01-t-divide-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        regs[ins.dst] = TypedVal.fromU32(l.asU32() / b);
                    } else {
                        const a = l.asI32();
                        const b = r.asI32();
                        if (b == 0) {
                            self.setTrap("r01-t-divide-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        const res: i32 = if (a == std.math.minInt(i32) and b == -1) std.math.minInt(i32) else @divTrunc(a, b);
                        regs[ins.dst] = TypedVal.fromI32(res);
                    }
                    pc += 1;
                },
                .rem_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    if (l.tag == .f64 or r.tag == .f64) {
                        regs[ins.dst] = TypedVal.fromF64Bits(strictRemF64(asNumF64(l), asNumF64(r)));
                    } else if (l.tag == .f32 or r.tag == .f32) {
                        const a32: f32 = if (l.tag == .f32) l.asF32() else @floatCast(asNumF64(l));
                        const b32: f32 = if (r.tag == .f32) r.asF32() else @floatCast(asNumF64(r));
                        regs[ins.dst] = TypedVal.fromF32Bits(strictRemF32(a32, b32));
                    } else if (l.tag == .u64 or r.tag == .u64) {
                        const b = r.asU64();
                        if (b == 0) {
                            self.setTrap("r01-t-remainder-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        regs[ins.dst] = TypedVal.fromU64(l.asU64() % b);
                    } else if (l.tag == .u32 or r.tag == .u32) {
                        const b = r.asU32();
                        if (b == 0) {
                            self.setTrap("r01-t-remainder-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        regs[ins.dst] = TypedVal.fromU32(l.asU32() % b);
                    } else if (l.tag == .i64 or r.tag == .i64) {
                        const a = l.asI64();
                        const b = r.asI64();
                        if (b == 0) {
                            self.setTrap("r01-t-remainder-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        const res: i64 = if (a == std.math.minInt(i64) and b == -1) 0 else @rem(a, b);
                        regs[ins.dst] = TypedVal.fromI64(res);
                    } else {
                        const a = l.asI32();
                        const b = r.asI32();
                        if (b == 0) {
                            self.setTrap("r01-t-remainder-zero", "r01-division", span);
                            return TypedVal.undef();
                        }
                        const res: i32 = if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b);
                        regs[ins.dst] = TypedVal.fromI32(res);
                    }
                    pc += 1;
                },
                .lt_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    const res = if (l.tag == .f64 or r.tag == .f64) asNumF64(l) < asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) < (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() < r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() < r.asI64() else l.asI32() < r.asI32();
                    regs[ins.dst] = TypedVal.fromBool(res);
                    pc += 1;
                },
                .le_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    const res = if (l.tag == .f64 or r.tag == .f64) asNumF64(l) <= asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) <= (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() <= r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() <= r.asI64() else l.asI32() <= r.asI32();
                    regs[ins.dst] = TypedVal.fromBool(res);
                    pc += 1;
                },
                .gt_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    const res = if (l.tag == .f64 or r.tag == .f64) asNumF64(l) > asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) > (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() > r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() > r.asI64() else l.asI32() > r.asI32();
                    regs[ins.dst] = TypedVal.fromBool(res);
                    pc += 1;
                },
                .ge_dyn => {
                    const l = regs[ins.a];
                    const r = regs[ins.b];
                    const res = if (l.tag == .f64 or r.tag == .f64) asNumF64(l) >= asNumF64(r) else if (l.tag == .f32 or r.tag == .f32) (if (l.tag == .f32) l.asF32() else @as(f32, @floatFromInt(l.asI32()))) >= (if (r.tag == .f32) r.asF32() else @as(f32, @floatFromInt(r.asI32()))) else if (l.tag == .u64 or r.tag == .u64) l.asU64() >= r.asU64() else if (l.tag == .i64 or r.tag == .i64) l.asI64() >= r.asI64() else l.asI32() >= r.asI32();
                    regs[ins.dst] = TypedVal.fromBool(res);
                    pc += 1;
                },
                .neg_dyn => {
                    const v = regs[ins.a];
                    if (v.tag == .f64) {
                        regs[ins.dst] = TypedVal.fromF64Bits(strictNegF64(v.asF64()));
                    } else if (v.tag == .f32) {
                        regs[ins.dst] = TypedVal.fromF32Bits(strictNegF32(v.asF32()));
                    } else if (v.tag == .u64) {
                        regs[ins.dst] = TypedVal.fromU64(0 -% v.asU64());
                    } else if (v.tag == .i64) {
                        regs[ins.dst] = TypedVal.fromI64(0 -% v.asI64());
                    } else if (v.tag == .u32) {
                        regs[ins.dst] = TypedVal.fromU32(0 -% v.asU32());
                    } else {
                        regs[ins.dst] = TypedVal.fromI32(0 -% v.asI32());
                    }
                    pc += 1;
                },
                .const_i64 => {
                    regs[ins.dst] = TypedVal.fromI64(@bitCast(active_mod.const_pool_f64[@intCast(ins.imm32)]));
                    pc += 1;
                },
                .const_u32 => {
                    regs[ins.dst] = TypedVal.fromU32(@bitCast(ins.imm32));
                    pc += 1;
                },
                .const_u64 => {
                    regs[ins.dst] = TypedVal.fromU64(active_mod.const_pool_f64[@intCast(ins.imm32)]);
                    pc += 1;
                },
                .const_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(@bitCast(ins.imm32));
                    pc += 1;
                },
                .add_i64 => {
                    regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() +% regs[ins.b].asI64());
                    pc += 1;
                },
                .sub_i64 => {
                    regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() -% regs[ins.b].asI64());
                    pc += 1;
                },
                .mul_i64 => {
                    regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() *% regs[ins.b].asI64());
                    pc += 1;
                },
                .div_i64 => {
                    const a = regs[ins.a].asI64();
                    const b = regs[ins.b].asI64();
                    if (b == 0) {
                        self.setTrap("r01-t-divide-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    const res: i64 = if (a == std.math.minInt(i64) and b == -1) std.math.minInt(i64) else @divTrunc(a, b);
                    regs[ins.dst] = TypedVal.fromI64(res);
                    pc += 1;
                },
                .rem_i64 => {
                    const a = regs[ins.a].asI64();
                    const b = regs[ins.b].asI64();
                    if (b == 0) {
                        self.setTrap("r01-t-remainder-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    const res: i64 = if (a == std.math.minInt(i64) and b == -1) 0 else @rem(a, b);
                    regs[ins.dst] = TypedVal.fromI64(res);
                    pc += 1;
                },
                .shl_i64 => {
                    const cnt = regs[ins.b].asI64();
                    if (cnt < 0 or cnt >= 64) {
                        self.setTrap("r01-t-shift-count", "r01-shifts", span);
                        return TypedVal.undef();
                    }
                    const s: u6 = @intCast(cnt);
                    regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() << s);
                    pc += 1;
                },
                .shr_i64 => {
                    const cnt = regs[ins.b].asI64();
                    if (cnt < 0 or cnt >= 64) {
                        self.setTrap("r01-t-shift-count", "r01-shifts", span);
                        return TypedVal.undef();
                    }
                    const s: u6 = @intCast(cnt);
                    regs[ins.dst] = TypedVal.fromI64(regs[ins.a].asI64() >> s);
                    pc += 1;
                },
                .ushr_i64 => {
                    const cnt = regs[ins.b].asI64();
                    if (cnt < 0 or cnt >= 64) {
                        self.setTrap("r01-t-shift-count", "r01-shifts", span);
                        return TypedVal.undef();
                    }
                    const s: u6 = @intCast(cnt);
                    const u: u64 = @bitCast(regs[ins.a].asI64());
                    regs[ins.dst] = TypedVal.fromI64(@bitCast(u >> s));
                    pc += 1;
                },
                .lt_i64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() < regs[ins.b].asI64());
                    pc += 1;
                },
                .le_i64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() <= regs[ins.b].asI64());
                    pc += 1;
                },
                .gt_i64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() > regs[ins.b].asI64());
                    pc += 1;
                },
                .ge_i64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asI64() >= regs[ins.b].asI64());
                    pc += 1;
                },
                .div_u32 => {
                    const b = regs[ins.b].asU32();
                    if (b == 0) {
                        self.setTrap("r01-t-divide-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = TypedVal.fromU32(regs[ins.a].asU32() / b);
                    pc += 1;
                },
                .rem_u32 => {
                    const b = regs[ins.b].asU32();
                    if (b == 0) {
                        self.setTrap("r01-t-remainder-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = TypedVal.fromU32(regs[ins.a].asU32() % b);
                    pc += 1;
                },
                .lt_u32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() < regs[ins.b].asU32());
                    pc += 1;
                },
                .le_u32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() <= regs[ins.b].asU32());
                    pc += 1;
                },
                .gt_u32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() > regs[ins.b].asU32());
                    pc += 1;
                },
                .ge_u32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU32() >= regs[ins.b].asU32());
                    pc += 1;
                },
                .div_u64 => {
                    const b = regs[ins.b].asU64();
                    if (b == 0) {
                        self.setTrap("r01-t-divide-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = TypedVal.fromU64(regs[ins.a].asU64() / b);
                    pc += 1;
                },
                .rem_u64 => {
                    const b = regs[ins.b].asU64();
                    if (b == 0) {
                        self.setTrap("r01-t-remainder-zero", "r01-division", span);
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = TypedVal.fromU64(regs[ins.a].asU64() % b);
                    pc += 1;
                },
                .lt_u64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() < regs[ins.b].asU64());
                    pc += 1;
                },
                .le_u64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() <= regs[ins.b].asU64());
                    pc += 1;
                },
                .gt_u64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() > regs[ins.b].asU64());
                    pc += 1;
                },
                .ge_u64 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asU64() >= regs[ins.b].asU64());
                    pc += 1;
                },
                .add_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(strictAddF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
                    pc += 1;
                },
                .sub_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(strictSubF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
                    pc += 1;
                },
                .mul_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(strictMulF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
                    pc += 1;
                },
                .div_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(strictDivF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
                    pc += 1;
                },
                .rem_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(strictRemF32(regs[ins.a].asF32(), regs[ins.b].asF32()));
                    pc += 1;
                },
                .neg_f32 => {
                    regs[ins.dst] = TypedVal.fromF32Bits(strictNegF32(regs[ins.a].asF32()));
                    pc += 1;
                },
                .lt_f32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() < regs[ins.b].asF32());
                    pc += 1;
                },
                .le_f32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() <= regs[ins.b].asF32());
                    pc += 1;
                },
                .gt_f32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() > regs[ins.b].asF32());
                    pc += 1;
                },
                .ge_f32 => {
                    regs[ins.dst] = TypedVal.fromBool(regs[ins.a].asF32() >= regs[ins.b].asF32());
                    pc += 1;
                },
                .f32_round => {
                    @setFloatMode(.strict);
                    const f: f32 = @floatCast(regs[ins.a].asF64());
                    regs[ins.dst] = TypedVal.fromF32Bits(canonF32(f));
                    pc += 1;
                },
                .int_wrap => {
                    const raw: u64 = regs[ins.a].payload;
                    regs[ins.dst] = switch (ins.imm32) {
                        8 => TypedVal.fromI32(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
                        -8 => TypedVal.fromU32(@as(u32, @as(u8, @truncate(raw)))),
                        16 => TypedVal.fromI32(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
                        -16 => TypedVal.fromU32(@as(u32, @as(u16, @truncate(raw)))),
                        -32 => TypedVal.fromU32(@as(u32, @truncate(raw))),
                        -64 => TypedVal.fromU64(raw),
                        64 => TypedVal.fromI64(@bitCast(raw)),
                        else => TypedVal.fromI32(@bitCast(@as(u32, @truncate(raw)))),
                    };
                    pc += 1;
                },
                .math_unary => {
                    @setFloatMode(.strict);
                    const mop: bc.MathUnaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
                    if (mop == .clz32) {
                        const u: u32 = regs[ins.a].asU32();
                        regs[ins.dst] = TypedVal.fromI32(@intCast(@clz(u)));
                    } else if (mop == .is_nan) {
                        const v = regs[ins.a];
                        const r = switch (v.tag) {
                            .f64 => std.math.isNan(v.asF64()),
                            .f32 => std.math.isNan(v.asF32()),
                            else => false,
                        };
                        regs[ins.dst] = TypedVal.fromBool(r);
                    } else if (mop == .is_finite) {
                        const v = regs[ins.a];
                        const r = switch (v.tag) {
                            .i32, .i64, .u32, .u64 => true,
                            .f64 => std.math.isFinite(v.asF64()),
                            .f32 => std.math.isFinite(v.asF32()),
                            else => false,
                        };
                        regs[ins.dst] = TypedVal.fromBool(r);
                    } else if (mop == .is_integer) {
                        const v = regs[ins.a];
                        const r = switch (v.tag) {
                            .i32, .i64, .u32, .u64 => true,
                            .f64 => blk: {
                                const x = v.asF64();
                                break :blk std.math.isFinite(x) and @trunc(x) == x;
                            },
                            .f32 => blk: {
                                const x = v.asF32();
                                break :blk std.math.isFinite(x) and @trunc(x) == x;
                            },
                            else => false,
                        };
                        regs[ins.dst] = TypedVal.fromBool(r);
                    } else {
                        const x = regs[ins.a].asF64();
                        const res: f64 = switch (mop) {
                            .abs => @abs(x),
                            .floor => @floor(x),
                            .ceil => @ceil(x),
                            .round => strictJsRoundF64(x),
                            .trunc => @trunc(x),
                            .sqrt => @sqrt(x),
                            .sin => @sin(x),
                            .cos => @cos(x),
                            .tan => @tan(x),
                            .exp => @exp(x),
                            .log => @log(x),
                            .clz32, .is_nan, .is_finite, .is_integer => unreachable,
                        };
                        regs[ins.dst] = TypedVal.fromF64Bits(canonF64(res));
                    }
                    pc += 1;
                },
                .math_binary => {
                    @setFloatMode(.strict);
                    const mop: bc.MathBinaryOp = @enumFromInt(@as(u32, @intCast(ins.imm32)));
                    if (mop == .imul) {
                        regs[ins.dst] = TypedVal.fromI32(regs[ins.a].asI32() *% regs[ins.b].asI32());
                    } else {
                        const x = regs[ins.a].asF64();
                        const y = regs[ins.b].asF64();
                        const res: f64 = switch (mop) {
                            .min => blk: {
                                if (std.math.isNan(x) or std.math.isNan(y)) break :blk std.math.nan(f64);
                                if (x == 0.0 and y == 0.0) {
                                    const xb: u64 = @bitCast(x);
                                    const yb: u64 = @bitCast(y);
                                    break :blk if ((xb | yb) == (@as(u64, 1) << 63)) -0.0 else 0.0;
                                }
                                break :blk @min(x, y);
                            },
                            .max => blk: {
                                if (std.math.isNan(x) or std.math.isNan(y)) break :blk std.math.nan(f64);
                                if (x == 0.0 and y == 0.0) {
                                    const xb: u64 = @bitCast(x);
                                    const yb: u64 = @bitCast(y);
                                    break :blk if ((xb & yb) == (@as(u64, 1) << 63)) -0.0 else 0.0;
                                }
                                break :blk @max(x, y);
                            },
                            .pow => blk: {
                                if (std.math.isNan(y)) break :blk std.math.nan(f64);
                                if (y == 0.0) break :blk 1.0;
                                if (@abs(x) == 1.0 and std.math.isInf(y)) break :blk std.math.nan(f64);
                                break :blk std.math.pow(f64, x, y);
                            },
                            .atan2 => std.math.atan2(x, y),
                            .imul => unreachable,
                        };
                        regs[ins.dst] = TypedVal.fromF64Bits(canonF64(res));
                    }
                    pc += 1;
                },
                .conv_scalar => {
                    const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(ins.imm32)));
                    regs[ins.dst] = self.evalConvScalar(regs[ins.a], conv, span);
                    if (self.failed) return TypedVal.undef();
                    pc += 1;
                },
                // --- v3 Lexical Closure Environments (108-110) ---
                .env_new => {
                    var parent_slot: ?*gc_mod.GcObject = if (ins.b == 0xFFFF) null else regs[ins.b].obj_ptr;
                    const env_obj = self.rt.allocEnv(ins.a, &parent_slot) catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    if (ins.b != 0xFFFF and parent_slot != null) {
                        regs[ins.b].obj_ptr = parent_slot;
                    }
                    regs[ins.dst] = TypedVal.fromObj(env_obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .env_get => {
                    const env_obj = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                        return TypedVal.undef();
                    };
                    if (ins.imm32 == -1) {
                        var cur = env_obj;
                        var d: u16 = 0;
                        while (d < ins.b) : (d += 1) {
                            if (cur.kind != .closure_env or cur.edges.len == 0) {
                                self.setTrap("r01-t-bounds", "r01-closures", span);
                                return TypedVal.undef();
                            }
                            cur = cur.edges[0] orelse {
                                self.setTrap("r01-t-bounds", "r01-closures", span);
                                return TypedVal.undef();
                            };
                        }
                        if (cur.kind != .closure_env) {
                            self.setTrap("r01-t-bounds", "r01-closures", span);
                            return TypedVal.undef();
                        }
                        regs[ins.dst] = TypedVal.fromObj(cur);
                        pc += 1;
                        continue;
                    }
                    const val = rt_mod.R06Runtime.envGet(env_obj, ins.b, @intCast(ins.imm32)) catch {
                        self.setTrap("r01-t-bounds", "r01-closures", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromTsfgVal(val);
                    pc += 1;
                },
                .env_set => {
                    const env_obj = regs[ins.a].obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-closures", span);
                        return TypedVal.undef();
                    };
                    self.rt.envSet(env_obj, ins.b, @intCast(ins.imm32), regs[ins.dst].toTsfgVal()) catch |err| {
                        if (err == error.OutOfMemory) {
                            self.setAbort("r05-execution-abort-oom", span);
                        } else {
                            self.setTrap("r01-t-bounds", "r01-closures", span);
                        }
                        return TypedVal.undef();
                    };
                    pc += 1;
                },
                // --- v3 Managed Map<K,V> (111-116) ---
                .map_new => {
                    const m_obj = self.rt.allocMap() catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromMapObj(m_obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .map_get => {
                    const m_v = regs[ins.a];
                    const m_obj = m_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (m_v.tag != .map or m_obj.kind != .map_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    const got = rt_mod.R06Runtime.mapGet(m_obj, regs[ins.b].toTsfgVal()) catch {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromTsfgVal(got);
                    pc += 1;
                },
                .map_set => {
                    const m_v = regs[ins.a];
                    const m_obj = m_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (m_v.tag != .map or m_obj.kind != .map_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    var m_slot: ?*gc_mod.GcObject = m_obj;
                    self.rt.mapSet(&m_slot, regs[ins.b].toTsfgVal(), regs[ins.dst].toTsfgVal()) catch |err| {
                        if (err == error.OutOfMemory) {
                            self.setAbort("r05-execution-abort-oom", span);
                        } else {
                            self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.a].obj_ptr = m_slot;
                    pc += 1;
                },
                .map_has => {
                    const m_v = regs[ins.a];
                    const m_obj = m_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (m_v.tag != .map or m_obj.kind != .map_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    const found = rt_mod.R06Runtime.mapHas(m_obj, regs[ins.b].toTsfgVal()) catch false;
                    regs[ins.dst] = TypedVal.fromBool(found);
                    pc += 1;
                },
                .map_delete => {
                    const m_v = regs[ins.a];
                    const m_obj = m_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (m_v.tag != .map or m_obj.kind != .map_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    const removed = self.rt.mapDelete(m_obj, regs[ins.b].toTsfgVal()) catch |err| {
                        if (err == error.OutOfMemory) {
                            self.setAbort("r05-execution-abort-oom", span);
                        } else {
                            self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromBool(removed);
                    pc += 1;
                },
                .map_size => {
                    const m_v = regs[ins.a];
                    const m_obj = m_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (m_v.tag != .map or m_obj.kind != .map_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    if (ins.imm32 == 1) {
                        self.rt.mapClear(m_obj) catch |err| {
                            if (err == error.OutOfMemory) {
                                self.setAbort("r05-execution-abort-oom", span);
                            } else {
                                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                            }
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.undef();
                    } else {
                        regs[ins.dst] = TypedVal.fromU32(rt_mod.R06Runtime.mapSize(m_obj));
                    }
                    pc += 1;
                },
                // --- v3 Managed Set<T> (117-121) ---
                .set_new => {
                    const s_obj = self.rt.allocSet() catch {
                        self.setAbort("r05-execution-abort-oom", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromSetObj(s_obj);
                    self.maybeGcSafepoint(false, span);
                    pc += 1;
                },
                .set_add => {
                    const s_v = regs[ins.a];
                    const s_obj = s_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (s_v.tag != .set or s_obj.kind != .set_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    var s_slot: ?*gc_mod.GcObject = s_obj;
                    self.rt.setAdd(&s_slot, regs[ins.b].toTsfgVal()) catch |err| {
                        if (err == error.OutOfMemory) {
                            self.setAbort("r05-execution-abort-oom", span);
                        } else {
                            self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.a].obj_ptr = s_slot;
                    pc += 1;
                },
                .set_has => {
                    const s_v = regs[ins.a];
                    const s_obj = s_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (s_v.tag != .set or s_obj.kind != .set_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    const found = rt_mod.R06Runtime.setHas(s_obj, regs[ins.b].toTsfgVal()) catch false;
                    regs[ins.dst] = TypedVal.fromBool(found);
                    pc += 1;
                },
                .set_delete => {
                    const s_v = regs[ins.a];
                    const s_obj = s_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (s_v.tag != .set or s_obj.kind != .set_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    const removed = self.rt.setDelete(s_obj, regs[ins.b].toTsfgVal()) catch |err| {
                        if (err == error.OutOfMemory) {
                            self.setAbort("r05-execution-abort-oom", span);
                        } else {
                            self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        }
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromBool(removed);
                    pc += 1;
                },
                .set_size => {
                    const s_v = regs[ins.a];
                    const s_obj = s_v.obj_ptr orelse {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    };
                    if (s_v.tag != .set or s_obj.kind != .set_obj) {
                        self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                        return TypedVal.undef();
                    }
                    if (ins.imm32 == 1) {
                        self.rt.setClear(s_obj) catch |err| {
                            if (err == error.OutOfMemory) {
                                self.setAbort("r05-execution-abort-oom", span);
                            } else {
                                self.setTrap("r01-t-invalid-handle", "r01-collections", span);
                            }
                            return TypedVal.undef();
                        };
                        regs[ins.dst] = TypedVal.undef();
                    } else {
                        regs[ins.dst] = TypedVal.fromU32(rt_mod.R06Runtime.setSize(s_obj));
                    }
                    pc += 1;
                },
                // --- v3 ECS Chunk Column Access (152-153) ---
                .ecs_col_get => {
                    const chunk_idx_i = regs[ins.a].asI32();
                    const row_i = regs[ins.b].asI32();
                    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                        self.setTrap("r01-t-invalid-handle", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
                    const packed_u: u32 = @bitCast(ins.imm32);
                    const col_idx: usize = (packed_u >> 16) & 0xFFFF;
                    const field_idx: usize = packed_u & 0xFFFF;
                    if (col_idx >= chunk.cols.len) {
                        self.setTrap("r01-t-bounds", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const col = chunk.cols[col_idx];
                    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                        self.setTrap("r01-t-bounds", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
                    const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
                    const elem_size: usize = switch (kind) {
                        .f32, .i32, .u32 => 4,
                        .f64, .i64, .u64 => 8,
                    };
                    if (field_off + elem_size > col.stride) {
                        self.setTrap("r01-t-bounds", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const byte_pos = @as(usize, @intCast(row_i)) * col.stride + field_off;
                    regs[ins.dst] = switch (kind) {
                        .f32 => TypedVal.fromF32Bits(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little)),
                        .i32 => TypedVal.fromI32(std.mem.readInt(i32, col.ptr[byte_pos..][0..4], .little)),
                        .u32 => TypedVal.fromU32(std.mem.readInt(u32, col.ptr[byte_pos..][0..4], .little)),
                        .f64 => TypedVal.fromF64Bits(std.mem.readInt(u64, col.ptr[byte_pos..][0..8], .little)),
                        .i64 => TypedVal.fromI64(std.mem.readInt(i64, col.ptr[byte_pos..][0..8], .little)),
                        .u64 => TypedVal.fromU64(std.mem.readInt(u64, col.ptr[byte_pos..][0..8], .little)),
                    };
                    pc += 1;
                },
                .ecs_col_set => {
                    const chunk_idx_i = regs[ins.a].asI32();
                    const row_i = regs[ins.b].asI32();
                    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
                        self.setTrap("r01-t-invalid-handle", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
                    const packed_u: u32 = @bitCast(ins.imm32);
                    const col_idx: usize = (packed_u >> 16) & 0xFFFF;
                    const field_idx: usize = packed_u & 0xFFFF;
                    if (col_idx >= chunk.cols.len) {
                        self.setTrap("r01-t-bounds", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const col = chunk.cols[col_idx];
                    if (!col.writable) {
                        self.setTrap("r01-t-borrow-conflict", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    if (row_i < 0 or @as(usize, @intCast(row_i)) >= col.row_count) {
                        self.setTrap("r01-t-bounds", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * 4;
                    const kind: EcsColKind = if (field_idx < col.field_kinds.len) col.field_kinds[field_idx] else .f32;
                    const elem_size: usize = switch (kind) {
                        .f32, .i32, .u32 => 4,
                        .f64, .i64, .u64 => 8,
                    };
                    if (field_off + elem_size > col.stride) {
                        self.setTrap("r01-t-bounds", "r10-ecs", span);
                        return TypedVal.undef();
                    }
                    const byte_pos = @as(usize, @intCast(row_i)) * col.stride + field_off;
                    const v = regs[ins.dst];
                    switch (kind) {
                        .f32 => std.mem.writeInt(u32, col.ptr[byte_pos..][0..4], @truncate(v.payload), .little),
                        .i32 => std.mem.writeInt(i32, col.ptr[byte_pos..][0..4], v.asI32(), .little),
                        .u32 => std.mem.writeInt(u32, col.ptr[byte_pos..][0..4], v.asU32(), .little),
                        .f64 => std.mem.writeInt(u64, col.ptr[byte_pos..][0..8], v.payload, .little),
                        .i64 => std.mem.writeInt(i64, col.ptr[byte_pos..][0..8], v.asI64(), .little),
                        .u64 => std.mem.writeInt(u64, col.ptr[byte_pos..][0..8], v.asU64(), .little),
                    }
                    pc += 1;
                },
            }
        }

        return TypedVal.undef();
    }

    fn findExceptionHandler(self: *VmInstance, func: *const bc.VerifiedFunction, pc: usize) ?usize {
        _ = self;
        const pc32: u32 = @intCast(pc);
        for (func.handlers) |h| {
            if (pc32 >= h.try_start and pc32 < h.try_end) return h.handler_pc;
        }
        return null;
    }
};

// ============================================================================
// Sole Public `eval_bytecode` Execution Interface (Verified Modules Only!)
// ============================================================================
pub fn eval_bytecode_with_inits(
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    init_function_ids: []const [32]u8,
    function_id: [32]u8,
    arguments: []const TypedVal,
    capabilities: *rt_mod.CapabilityTable,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayListUnmanaged(u8),
) ExecutionOutcome {
    const fn_idx = mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = limits.semantic_fuel };
    };
    if (arguments.len != mod.functions[fn_idx].param_count) {
        return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = limits.semantic_fuel };
    }

    const inst = VmInstance.create(rt, mod, capabilities, limits) catch {
        return .{ .status = .execution_abort, .code = "r05-execution-abort-oom", .fuel_remaining = limits.semantic_fuel };
    };
    defer inst.destroy();

    for (init_function_ids) |init_id| {
        if (mod.findFunctionIndex(init_id)) |init_idx| {
            _ = inst.execFunction(init_idx, &.{});
            if (inst.failed) return inst.fail_outcome;
            if (inst.exc_active) {
                return .{
                    .status = .managed_exception,
                    .value = inst.exc_val,
                    .code = "r01-e-uncaught",
                    .fuel_remaining = inst.fuel,
                    .fuel_consumed = inst.fuel_consumed,
                    .instructions_executed = inst.phys_ops,
                };
            }
        }
    }

    const t0 = rt.trace.beginScope();
    defer rt.trace.endScope(t0, "vm", "eval_bytecode", @intCast(fn_idx));

    const rv = inst.execFunction(fn_idx, arguments);
    if (inst.failed) return inst.fail_outcome;
    if (inst.exc_active) {
        return .{
            .status = .managed_exception,
            .value = inst.exc_val,
            .code = "r01-e-uncaught",
            .fuel_remaining = inst.fuel,
            .fuel_consumed = inst.fuel_consumed,
            .instructions_executed = inst.phys_ops,
        };
    }
    if (rv.tag == .string) {
        if (out_str_utf8) |dst_buf| {
            if (VmInstance.getStringObj(rv)) |sobj| {
                const utf8 = rt_mod.stringToLossyUtf8Alloc(rt.allocator, sobj) catch null;
                if (utf8) |u8s| {
                    defer rt.allocator.free(u8s);
                    dst_buf.appendSlice(rt.allocator, u8s) catch {};
                }
            }
        }
    }
    return .{
        .status = .ok,
        .value = rv,
        .fuel_remaining = inst.fuel,
        .fuel_consumed = inst.fuel_consumed,
        .instructions_executed = inst.phys_ops,
    };
}

pub fn eval_bytecode_with_init(
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    init_function_id: ?[32]u8,
    function_id: [32]u8,
    arguments: []const TypedVal,
    capabilities: *rt_mod.CapabilityTable,
    limits: RequestLimits,
    out_str_utf8: ?*std.ArrayListUnmanaged(u8),
) ExecutionOutcome {
    if (init_function_id) |id| {
        const ids = [_][32]u8{id};
        return eval_bytecode_with_inits(rt, mod, &ids, function_id, arguments, capabilities, limits, out_str_utf8);
    }
    return eval_bytecode_with_inits(rt, mod, &.{}, function_id, arguments, capabilities, limits, out_str_utf8);
}

pub fn eval_bytecode(
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    function_id: [32]u8,
    arguments: []const TypedVal,
    capabilities: *rt_mod.CapabilityTable,
    limits: RequestLimits,
) ExecutionOutcome {
    return eval_bytecode_with_inits(rt, mod, &.{}, function_id, arguments, capabilities, limits, null);
}

// ============================================================================
// Bidirectional Cross-Tier Bridge (Native <-> VM with ABI Exception Isolation)
// ============================================================================
pub const TierBridgeContext = struct {
    rt: *rt_mod.R06Runtime,
    mod: *const bc.VerifiedModule,
    caps: *rt_mod.CapabilityTable,
    limits: RequestLimits,
};

pub const NativeCallBridge = struct {
    ctx: *anyopaque,
    invoke_fn: *const fn (ctx: *anyopaque, args: []const TypedVal) rt_mod.BoundaryResult,
};

pub fn callNativeFromVm(bridge: *const NativeCallBridge, args: []const TypedVal) rt_mod.BoundaryResult {
    return bridge.invoke_fn(bridge.ctx, args);
}

pub fn invokeVmFromNativeArgs(
    ctx: *const TierBridgeContext,
    function_id: [32]u8,
    args: []const TypedVal,
) rt_mod.BoundaryResult {
    const fn_idx = ctx.mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .trap, .code = "r05-request-function" };
    };
    const expected = ctx.mod.functions[fn_idx].param_count;
    if (args.len < expected) {
        return .{ .status = .trap, .code = "r05-request-arity" };
    }
    const out = eval_bytecode(ctx.rt, ctx.mod, function_id, args[0..expected], ctx.caps, ctx.limits);
    return switch (out.status) {
        .ok => .{
            .status = .ok,
            .value_tag = @intFromEnum(out.value.tag),
            .value_payload = out.value.payload,
            .fuel_remaining = out.fuel_remaining,
        },
        .managed_exception => .{
            .status = .managed_exception,
            .value_tag = @intFromEnum(out.value.tag),
            .value_payload = out.value.payload,
            .code = out.code,
            .fuel_remaining = out.fuel_remaining,
        },
        .trap => .{
            .status = .trap,
            .code = out.code,
            .source_start = out.source_start,
            .source_end = out.source_end,
            .fuel_remaining = out.fuel_remaining,
        },
        .execution_abort, .invalid_request => .{
            .status = .execution_abort,
            .code = out.code,
            .source_start = out.source_start,
            .source_end = out.source_end,
            .fuel_remaining = out.fuel_remaining,
        },
    };
}

pub fn invokeVmFromNative(
    ctx: *const TierBridgeContext,
    function_id: [32]u8,
    arg0: i32,
    arg1: i32,
) rt_mod.BoundaryResult {
    const args = [_]TypedVal{ TypedVal.fromI32(arg0), TypedVal.fromI32(arg1) };
    const fn_idx = ctx.mod.findFunctionIndex(function_id) orelse {
        return .{ .status = .trap, .code = "r05-request-function" };
    };
    const count = @min(ctx.mod.functions[fn_idx].param_count, 2);
    return invokeVmFromNativeArgs(ctx, function_id, args[0..count]);
}
