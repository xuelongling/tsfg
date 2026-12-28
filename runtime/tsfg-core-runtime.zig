// SPDX-License-Identifier: MIT
// Unified core runtime facade re-exporting shared value, numeric, string, array, and collection primitives.

const std = @import("std");
const gc_mod = @import("gen-gc.zig");
const platform = @import("tsfg-platform.zig");
const profiler = @import("tsfg-profiler.zig");
pub const values = @import("core/values.zig");
pub const numeric_ops = @import("core/numeric-ops.zig");
pub const string_ops = @import("core/string-ops.zig");
pub const array_ops = @import("core/array-ops.zig");
pub const collection_ops = @import("core/collection-ops.zig");
pub const vec_math = @import("core/vec-math.zig");
pub const binary_codec = @import("core/binary-codec.zig");
pub const det_math = @import("core/det-math.zig");
pub const fixed_point = @import("core/fixed-point.zig");
pub const prng = @import("core/prng.zig");

pub const ResourceHandle = values.ResourceHandle;
pub const GenGc = values.GenGc;
pub const GcObject = values.GcObject;
pub const ObjectKind = values.ObjectKind;
pub const RootFrame = values.RootFrame;
pub const RootSlot = values.RootSlot;
pub const RootKind = values.RootKind;
pub const CAotShadowFrame = values.CAotShadowFrame;
pub const RuntimeError = values.RuntimeError;
pub const TAG_UNDEFINED = values.TAG_UNDEFINED;
pub const TAG_NULL = values.TAG_NULL;
pub const TAG_BOOL = values.TAG_BOOL;
pub const TAG_I32 = values.TAG_I32;
pub const TAG_F64 = values.TAG_F64;
pub const TAG_REF = values.TAG_REF;
pub const TAG_CLOSURE = values.TAG_CLOSURE;
pub const TAG_ARRAY = values.TAG_ARRAY;
pub const TAG_SPAN = values.TAG_SPAN;
pub const TAG_STRING = values.TAG_STRING;
pub const TAG_I64 = values.TAG_I64;
pub const TAG_U32 = values.TAG_U32;
pub const TAG_U64 = values.TAG_U64;
pub const TAG_F32 = values.TAG_F32;
pub const TAG_MAP = values.TAG_MAP;
pub const TAG_SET = values.TAG_SET;
pub const TAG_SCRATCH_SPAN = values.TAG_SCRATCH_SPAN;
pub const TAG_VEC2F = values.TAG_VEC2F;
pub const TAG_VEC3F = values.TAG_VEC3F;
pub const TAG_VEC4F = values.TAG_VEC4F;
pub const TAG_QUATF = values.TAG_QUATF;
pub const TAG_MAT4F = values.TAG_MAT4F;
pub const TAG_BYTE_READER = values.TAG_BYTE_READER;
pub const TAG_BYTE_WRITER = values.TAG_BYTE_WRITER;
pub const CANON_NAN_F64_BITS = values.CANON_NAN_F64_BITS;
pub const CANON_NAN_F32_BITS = values.CANON_NAN_F32_BITS;
pub const TsfgVal = values.TsfgVal;
pub const hashTsfgVal = values.hashTsfgVal;
pub const sameValueZero = values.sameValueZero;
pub const ScratchSlotMeta = values.ScratchSlotMeta;
pub const ArenaMark = values.ArenaMark;
pub const ScratchSpan = values.ScratchSpan;
pub const ScratchElemLayout = values.ScratchElemLayout;
pub const scratchElemLayout = values.scratchElemLayout;
pub const ValueArena = values.ValueArena;
pub const StringView = values.StringView;
pub const HandleTable = values.HandleTable;
pub const HostCallbackFn = values.HostCallbackFn;
pub const CapabilityGrant = values.CapabilityGrant;
pub const CapabilityTable = values.CapabilityTable;
pub const StaticStateBlock = values.StaticStateBlock;
pub const ModuleRegistry = values.ModuleRegistry;
pub const TSFG_HOST_API_ABI_VERSION = values.TSFG_HOST_API_ABI_VERSION;
pub const TSFG_LOAD_AUTO_INIT = values.TSFG_LOAD_AUTO_INIT;
pub const TSFG_HOT_MODULE_DESC_MAGIC = values.TSFG_HOT_MODULE_DESC_MAGIC;
pub const TSFG_HOT_MODULE_DESC_VERSION = values.TSFG_HOT_MODULE_DESC_VERSION;
pub const TSFG_MAX_TRAP_FRAMES = values.TSFG_MAX_TRAP_FRAMES;
pub const TsfgHotNativeFn = values.TsfgHotNativeFn;
pub const TsfgUnboxedNativeFn = values.host_types.TsfgUnboxedNativeFn;
pub const TsfgAotFnMetaEntry = values.host_types.TsfgAotFnMetaEntry;
pub const TsfgHotExportEntry = values.TsfgHotExportEntry;
pub const TsfgHotModuleDesc = values.TsfgHotModuleDesc;
pub const TsfgStaticHotModuleBind = values.TsfgStaticHotModuleBind;
pub const TsfgStackFrame = values.TsfgStackFrame;
pub const TsfgTrapInfo = values.TsfgTrapInfo;
pub const TsfgLogCallback = values.TsfgLogCallback;
pub const TsfgEngineStats = values.TsfgEngineStats;
pub const TsfgHostApi = values.TsfgHostApi;
pub const BoundaryStatus = values.BoundaryStatus;
pub const BoundaryResult = values.BoundaryResult;
pub const formatF64Ecma = numeric_ops.formatF64Ecma;
pub const stringEquals = string_ops.stringEquals;
pub const stringLenU16 = string_ops.stringLenU16;
pub const stringCharCodeAt = string_ops.stringCharCodeAt;
pub const stringToStrictView = string_ops.stringToStrictView;
pub const stringViewByteLen = string_ops.stringViewByteLen;
pub const stringViewByteAt = string_ops.stringViewByteAt;
pub const stringDecodeU16Alloc = string_ops.stringDecodeU16Alloc;
pub const stringToLossyUtf8Alloc = string_ops.stringToLossyUtf8Alloc;
pub const stringCopyUtf8Lossy = string_ops.stringCopyUtf8Lossy;

const EMPTY_LOG_STR: [1]u8 = .{0};

pub const R06Runtime = struct {
    allocator: std.mem.Allocator,
    gc: GenGc,
    handles: HandleTable,
    arena: ValueArena,
    vec_store: vec_math.VecStore,
    byte_cursors: binary_codec.ByteCursorStore,
    capabilities: CapabilityTable,
    modules: ModuleRegistry,
    trace: profiler.TraceRecorder,
    log_callback: ?TsfgLogCallback = null,
    log_user_data: ?*anyopaque = null,
    log_engine_handle: ?*anyopaque = null,
    ecs_p4_state: ?*anyopaque = null,
    ecs_p4_world: ?*anyopaque = null,
    ecs_p4_destroy_fn: ?*const fn (?*anyopaque) void = null,
    total_fuel_consumed: u64 = 0,

    pub fn create(allocator: std.mem.Allocator, max_heap_bytes: usize, arena_bytes: usize) RuntimeError!*R06Runtime {
        const rt = allocator.create(R06Runtime) catch return error.OutOfMemory;
        errdefer allocator.destroy(rt);
        rt.* = .{
            .allocator = allocator,
            .gc = GenGc.init(allocator, max_heap_bytes),
            .handles = HandleTable.init(allocator),
            .arena = try ValueArena.init(allocator, arena_bytes),
            .vec_store = vec_math.VecStore.init(allocator),
            .byte_cursors = try binary_codec.ByteCursorStore.init(allocator),
            .capabilities = CapabilityTable.init(allocator),
            .modules = ModuleRegistry.init(allocator),
            .trace = profiler.TraceRecorder.init(allocator, false),
        };
        errdefer rt.gc.deinit();
        errdefer rt.handles.deinit();
        errdefer rt.arena.deinit();
        errdefer rt.vec_store.deinit();
        errdefer rt.byte_cursors.deinit();
        errdefer rt.capabilities.deinit();
        errdefer rt.modules.deinit();
        errdefer rt.trace.deinit();
        rt.gc.trace_recorder = &rt.trace;
        try rt.handles.attachToGc(&rt.gc);
        try rt.byte_cursors.attachToGc(&rt.gc);
        return rt;
    }

    pub fn destroy(self: *R06Runtime) void {
        self.ecs_p4_world = null;
        if (self.ecs_p4_state) |p| {
            if (self.ecs_p4_destroy_fn) |df| df(p);
            self.ecs_p4_state = null;
        }
        self.gc.trace_recorder = null;
        self.modules.deinit();
        self.capabilities.deinit();
        self.byte_cursors.deinit();
        self.vec_store.deinit();
        self.arena.deinit();
        self.handles.deinit();
        self.gc.deinit();
        self.trace.deinit();
        self.allocator.destroy(self);
    }

    pub fn writeLog(self: *const R06Runtime, level: i32, bytes: []const u8) void {
        if (self.log_callback) |cb| {
            const len_u32: u32 = @intCast(@min(bytes.len, @as(usize, std.math.maxInt(u32))));
            if (len_u32 == 0) {
                cb(self.log_engine_handle, level, &EMPTY_LOG_STR, 0, self.log_user_data);
                return;
            }
            var stack_buf: [1025]u8 = undefined;
            if (len_u32 <= 1024) {
                @memcpy(stack_buf[0..len_u32], bytes[0..len_u32]);
                stack_buf[len_u32] = 0;
                cb(self.log_engine_handle, level, &stack_buf, len_u32, self.log_user_data);
                return;
            }
            if (self.allocator.alloc(u8, @as(usize, len_u32) + 1)) |heap_buf| {
                defer self.allocator.free(heap_buf);
                @memcpy(heap_buf[0..len_u32], bytes[0..len_u32]);
                heap_buf[len_u32] = 0;
                cb(self.log_engine_handle, level, heap_buf.ptr, len_u32, self.log_user_data);
                return;
            } else |_| {
                // OOM fallback: pass bounded prefix in stack_buf so GC relocation still cannot UAF.
                @memcpy(stack_buf[0..1024], bytes[0..1024]);
                stack_buf[1024] = 0;
                cb(self.log_engine_handle, level, &stack_buf, 1024, self.log_user_data);
                return;
            }
        }
        if (bytes.len > 0) platform.writeConsole(level, bytes);
        platform.writeConsole(level, "\n");
    }

    pub inline fn activeArena(self: *R06Runtime) *ValueArena {
        return values.activeArena(&self.arena);
    }

    pub fn allocManagedHandle(self: *R06Runtime, type_id: u64, kind: gc_mod.ObjectKind, scalars: usize, edges: usize) RuntimeError!ResourceHandle {
        const obj = try self.gc.alloc(type_id, kind, scalars, edges);
        return self.handles.create(obj);
    }

    // Shared string primitives
    pub fn allocStringU16(self: *R06Runtime, units: []const u16) RuntimeError!*GcObject { return string_ops.allocStringU16(self, units); }
    pub fn allocStringUtf8(self: *R06Runtime, utf8: []const u8) RuntimeError!*GcObject { return string_ops.allocStringUtf8(self, utf8); }
    pub fn formatValToStringObj(self: *R06Runtime, val: TsfgVal) RuntimeError!*GcObject { return string_ops.formatValToStringObj(self, val); }
    pub fn stringConcat(self: *R06Runtime, a_slot: *?*GcObject, b_slot: *?*GcObject) RuntimeError!*GcObject { return string_ops.stringConcat(self, a_slot, b_slot); }
    pub fn stringSlice(self: *R06Runtime, s_slot: *?*GcObject, start_i32: i32, end_i32: i32) RuntimeError!*GcObject { return string_ops.stringSlice(self, s_slot, start_i32, end_i32); }
    pub fn stringCaseConvert(self: *R06Runtime, s_slot: *?*GcObject, to_upper: bool) RuntimeError!*GcObject { return string_ops.stringCaseConvert(self, s_slot, to_upper); }
    pub fn stringToLossyUtf8(self: *R06Runtime, s_slot: *?*GcObject) RuntimeError!*GcObject { return string_ops.stringToLossyUtf8(self, s_slot); }

    // Shared array / span / env / closure primitives
    pub fn allocArray(self: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject { return array_ops.allocArray(self, initial_len, initial_cap); }
    pub fn allocPackedArray(self: *R06Runtime, elem_kind: u32, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject { return array_ops.allocPackedArray(self, elem_kind, initial_len, initial_cap); }
    pub fn allocByteArray(self: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject { return array_ops.allocByteArray(self, initial_len, initial_cap); }
    pub const PackedArrayKind = array_ops.PackedArrayKind;
    pub const isPackedByteArray = array_ops.isPackedByteArray;
    pub const isPackedScalarArray = array_ops.isPackedScalarArray;
    pub const arrayLen = array_ops.arrayLen;
    pub const arrayHasBorrows = array_ops.arrayHasBorrows;
    pub const arrayGet = array_ops.arrayGet;
    pub fn arraySet(self: *R06Runtime, arr_slot: *?*GcObject, idx: u32, val_in: TsfgVal) RuntimeError!void { return array_ops.arraySet(self, arr_slot, idx, val_in); }
    pub fn arrayPush(self: *R06Runtime, arr_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!u32 { return array_ops.arrayPush(self, arr_slot, val_in); }
    pub fn arrayPop(self: *R06Runtime, arr: *GcObject) RuntimeError!TsfgVal { return array_ops.arrayPop(self, arr); }
    pub fn arrayResize(self: *R06Runtime, arr_slot: *?*GcObject, new_len: u32, fill_opt: ?TsfgVal) RuntimeError!void { return array_ops.arrayResize(self, arr_slot, new_len, fill_opt); }
    pub fn allocSpan(self: *R06Runtime, arr_slot: *?*GcObject, start: u32, len: u32, is_mutable: bool) RuntimeError!*GcObject { return array_ops.allocSpan(self, arr_slot, start, len, is_mutable); }
    pub const spanIsLive = array_ops.spanIsLive;
    pub const spanIsMutable = array_ops.spanIsMutable;
    pub const spanLen = array_ops.spanLen;
    pub const spanGet = array_ops.spanGet;
    pub fn spanSet(self: *R06Runtime, sp: *GcObject, idx: u32, val: TsfgVal) RuntimeError!void { return array_ops.spanSet(self, sp, idx, val); }
    pub const spanGetUnchecked = array_ops.spanGetUnchecked;
    pub fn spanSetUnchecked(self: *R06Runtime, sp: *GcObject, idx: u32, val: TsfgVal) RuntimeError!void { return array_ops.spanSetUnchecked(self, sp, idx, val); }
    pub const spanRelease = array_ops.spanRelease;
    pub fn allocEnv(self: *R06Runtime, slot_count: u32, parent_slot: *?*GcObject) RuntimeError!*GcObject { return array_ops.allocEnv(self, slot_count, parent_slot); }
    pub const envGet = array_ops.envGet;
    pub const envSet = array_ops.envSet;
    pub fn allocClosure(self: *R06Runtime, fn_id: u32, owner_mod_ptr: u64, env_slot: *?*GcObject) RuntimeError!*GcObject { return array_ops.allocClosure(self, fn_id, owner_mod_ptr, env_slot); }

    // Shared Map / Set primitives
    pub fn allocMap(self: *R06Runtime) RuntimeError!*GcObject { return collection_ops.allocMap(self); }
    pub const mapSize = collection_ops.mapSize;
    pub const mapGet = collection_ops.mapGet;
    pub const mapGetI32 = collection_ops.mapGetI32;
    pub const mapGetRef = collection_ops.mapGetRef;
    pub const mapHas = collection_ops.mapHas;
    pub const mapHasI32 = collection_ops.mapHasI32;
    pub const mapHasRef = collection_ops.mapHasRef;
    pub fn mapDelete(self: *R06Runtime, map_obj: *GcObject, key: TsfgVal) RuntimeError!bool { return collection_ops.mapDelete(self, map_obj, key); }
    pub fn mapClear(self: *R06Runtime, map_obj: *GcObject) RuntimeError!void { return collection_ops.mapClear(self, map_obj); }
    pub fn mapSet(self: *R06Runtime, map_slot: *?*GcObject, key_in: TsfgVal, val_in: TsfgVal) RuntimeError!void { return collection_ops.mapSet(self, map_slot, key_in, val_in); }
    pub fn mapSetI32(self: *R06Runtime, map_slot: *?*GcObject, key_i32: i32, val_in: TsfgVal) RuntimeError!void { return collection_ops.mapSetI32(self, map_slot, key_i32, val_in); }
    pub fn mapSetRef(self: *R06Runtime, map_slot: *?*GcObject, key_tag: u16, key_obj: ?*GcObject, val_in: TsfgVal) RuntimeError!void { return collection_ops.mapSetRef(self, map_slot, key_tag, key_obj, val_in); }
    pub fn mapEntriesArray(self: *R06Runtime, map_slot: *?*GcObject) RuntimeError!*GcObject { return collection_ops.mapEntriesArray(self, map_slot); }
    pub fn allocSet(self: *R06Runtime) RuntimeError!*GcObject { return collection_ops.allocSet(self); }
    pub const setSize = collection_ops.setSize;
    pub const setHas = collection_ops.setHas;
    pub const setHasI32 = collection_ops.setHasI32;
    pub const setHasRef = collection_ops.setHasRef;
    pub fn setAddRef(self: *R06Runtime, set_slot: *?*GcObject, val_tag: u16, val_obj: ?*GcObject) RuntimeError!void { return collection_ops.setAddRef(self, set_slot, val_tag, val_obj); }
    pub fn setDelete(self: *R06Runtime, set_obj: *GcObject, val: TsfgVal) RuntimeError!bool { return collection_ops.setDelete(self, set_obj, val); }
    pub fn setClear(self: *R06Runtime, set_obj: *GcObject) RuntimeError!void { return collection_ops.setClear(self, set_obj); }
    pub fn setAdd(self: *R06Runtime, set_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!void { return collection_ops.setAdd(self, set_slot, val_in); }
    pub fn setAddI32(self: *R06Runtime, set_slot: *?*GcObject, val_i32: i32) RuntimeError!void { return collection_ops.setAddI32(self, set_slot, val_i32); }
    pub fn setValuesArray(self: *R06Runtime, set_slot: *?*GcObject) RuntimeError!*GcObject { return collection_ops.setValuesArray(self, set_slot); }

    pub fn allocValueBox(self: *R06Runtime, type_id: u64, scalar_fields: usize, ref_fields: usize) RuntimeError!*GcObject {
        return self.gc.allocFull(type_id, .value_box, scalar_fields, ref_fields, 0);
    }
};

test {
    _ = det_math;
    _ = fixed_point;
    _ = prng;
}
