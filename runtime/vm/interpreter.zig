// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const call_frames_mod = @import("call-frames.zig");
const debug_exec = @import("debug-exec.zig");
const patch_mgr = @import("patch-manager.zig");
const super_mod = @import("superinstructions.zig");
const dispatch_numeric = @import("dispatch-numeric.zig");
const dispatch_objects = @import("dispatch-objects.zig");
const dispatch_collections = @import("dispatch-collections.zig");
const dispatch_scratch_vec = @import("dispatch-scratch-vec.zig");
const profiler_pgo = @import("profiler-pgo.zig");
const dispatch_macro = @import("dispatch-macro.zig");
pub const dispatch_simd = @import("dispatch-simd.zig");
pub const dispatch_tile_simd = @import("dispatch-tile-simd.zig");
const module_globals = @import("../cross-tier/module-globals.zig");

pub const ModuleGlobalBlock = module_globals.ModuleGlobalBlock;
pub const DEFAULT_REG_STACK_SLOTS = types.DEFAULT_REG_STACK_SLOTS;
pub const TrapCtx = dispatch_fast.TrapCtx;
pub const FrameExecCtx = dispatch_fast.FrameExecCtx;
pub const StepOutcome = dispatch_fast.StepOutcome;
pub const GcScanStats = reg_file_mod.GcScanStats;
pub const CallArgs = reg_file_mod.CallArgs;
pub const RegFrame = reg_file_mod.RegFrame;
pub const VmRegFile = reg_file_mod.VmRegFile;
pub const RefBitSet = reg_file_mod.RefBitSet;
pub const OverflowRegFrame = reg_file_mod.OverflowRegFrame;

const HotPatchError = types.HotPatchError;
const PatchContract = types.PatchContract;
const OwnedPatchMod = types.OwnedPatchMod;
const OwnedNativePatch = types.OwnedNativePatch;
const HotPatchSlot = types.HotPatchSlot;
const ValTag = types.ValTag;
const Op = types.Op;
const TypedVal = types.TypedVal;
const HotDispatchResult = types.HotDispatchResult;
const HotDispatchHook = types.HotDispatchHook;
const HostFnHook = types.HostFnHook;
const EcsChunkContext = types.EcsChunkContext;
const DebugHook = types.DebugHook;
const RequestLimits = types.RequestLimits;
const ExecutionOutcome = types.ExecutionOutcome;
const FieldInlineCache = types.FieldInlineCache;
const MethodInlineCache = types.MethodInlineCache;

/// Persistent VM Instance owning 3-plane SoA register file, globals, frame-scoped borrow stack,
/// and inline caches. ALL heap objects (class instances, arrays, strings, closures, envs, maps,
/// sets, spans, boxed values) live under `GenGc` with ZERO permanent pinning!
pub const ScratchCacheEntry = struct {
    handle: u64 = 0,
    arena_epoch: u64 = 0,
    view: rt_mod.values.ValueArena.FastScratchView = .{
        .ptr = undefined,
        .len = 0,
        .elem_kind = 0,
        .is_mut = 0,
    },
};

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
    base_call_stack_len: usize = 0,
    cur_frame_pushed: bool = false,
    call_stack: [64]u32 = @splat(0),
    call_stack_pcs: [64]u32 = @splat(0),
    call_stack_mods: [64]?*const bc.VerifiedModule = @splat(null),
    alloc_counter: u32 = 0,

    // 3-plane SoA contiguous register file (scalars / refs / tags) + active frame GC metadata
    reg_file: VmRegFile,

    // Pre-allocated explicit non-recursive VM call frame stack & per-call-site vtable ICs
    call_frames: call_frames_mod.CallFrameStack = .{},

    // Frame-scoped active Span/ReadSpan borrow stack (auto-released on return, throw, and trap!)
    active_borrows: std.ArrayList(?*gc_mod.GcObject) = .empty,

    // Frame-scoped active ByteReader/ByteWriter cursor stack (auto-released on return, throw, and trap!)
    active_byte_views: std.ArrayList(rt_mod.TsfgVal) = .empty,

    // Registered ECS chunk contexts for v3 `ecs_col_get` / `ecs_col_set`
    ecs_chunks: std.ArrayList(*const EcsChunkContext) = .empty,

    // Validity-bound Field & Method Inline Caches
    scratch_cache: [32]ScratchCacheEntry = @splat(.{}),
    field_caches: [64]FieldInlineCache = @splat(.{}),
    method_caches: [64]MethodInlineCache = @splat(.{}),
    code_version_epoch: u64 = 1,

    globals: []TypedVal,
    global_init: []bool,
    /// Optional shared per-module global block owned by `CrossTierRegistry.globals` (zero-copy VM<->AOT globals).
    shared_globals: ?*ModuleGlobalBlock = null,
    /// Side-channel target for zero-alloc wide-vector returns on recursive/unfused calls.
    inline_vec_ret_depth: u32 = 0,
    inline_vec_ret_abs: usize = 0,
    inline_vec_ret_consumed: bool = false,
    /// Side-channel target for zero-marshaling `AOT -> VM` unboxed wide-vector returns (0 `vec_store` allocs).
    unboxed_ret_depth: u32 = 0,
    unboxed_ret_vreg: ?*align(16) [4]f32 = null,
    unboxed_ret_vreg_cap: u8 = 0,
    unboxed_ret_vreg_written: u8 = 0,
    /// Monotonic engine-wide function cell base allocated by `CrossTierRegistry` for this VM module.
    cell_base: u32 = 0,
    has_engine_cell_base: bool = false,
    hook_attached: bool = false,

    // Zero-circular-import R09 HotReloadRuntime dispatch hook & host native FFI hook
    hot_dispatch_hook: ?HotDispatchHook = null,
    host_fn_hook: ?HostFnHook = null,

    // Existing hot-reload table (preserved for tsfg-runtime-cli compatibility until M4 merge)
    hot_slots: []HotPatchSlot = &.{},
    owned_patch_mods: std.ArrayList(OwnedPatchMod) = .empty,
    owned_native_patches: std.ArrayList(OwnedNativePatch) = .empty,
    migrated_prev_mods: std.ArrayList(*const bc.VerifiedModule) = .empty,
    total_hot_patches: u64 = 0,
    total_hot_rejections: u64 = 0,
    total_hot_rollbacks: u64 = 0,
    total_patches_reclaimed: u64 = 0,

    // Exception vs Trap state
    exc_active: bool = false,
    exc_val: TypedVal = TypedVal.undef(),
    failed: bool = false,
    fail_outcome: ExecutionOutcome = .{ .status = .ok },
    cur_pc: u32 = 0,
    cur_fn_idx: u32 = 0xFFFF_FFFF,
    cur_mod: ?*const bc.VerifiedModule = null,
    last_call_fid: [32]u8 = @splat(0),
    last_call_fn_idx: u32 = 0xFFFF_FFFF,
    pgo_profiler: ?*profiler_pgo.PgoProfiler = null,
    pgo_deopt: profiler_pgo.PgoDeoptState = .{},
    mid_block_deopts: u64 = 0,
    stencil_cache: dispatch_fast.StencilCache = .{},
    stencil_depth: u32 = 0,
    active_stencil_fs: ?*dispatch_fast.LoopFrameState = null,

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
        var rfile = try VmRegFile.init(rt.allocator, DEFAULT_REG_STACK_SLOTS);
        errdefer rfile.deinit(rt.allocator);

        var cframes = try call_frames_mod.CallFrameStack.init(rt.allocator, mod);
        errdefer cframes.deinit(rt.allocator);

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
            .reg_file = rfile,
            .call_frames = cframes,
            .globals = g,
            .global_init = gi,
            .hot_slots = slots,
            .pgo_profiler = limits.pgo_profiler,
        };
    }

    fn attachGcRoots(self: *VmInstance) !void {
        if (self.hook_attached) return;
        try self.rt.gc.registerHandleHook(.{
            .ctx = self,
            .visit_fn = &visitVmRoots,
        });
        errdefer self.rt.gc.unregisterHandleHook(self);
        self.rt.gc.setVecMarkTarget(.{
            .ctx = &self.rt.vec_store,
            .begin_fn = &vecStoreBeginMark,
            .mark_val_fn = &vecStoreMarkVal,
            .sweep_fn = &vecStoreSweep,
        });
        try self.rt.gc.registerVecRootHook(.{
            .ctx = self,
            .trace_fn = &traceVmVecRoots,
            .trace_compact_fn = &traceVmCompactVecHandles,
            .has_compact_fn = &vmHasWideVecCompactDesc,
        });
        self.hook_attached = true;
    }

    fn modHasWideVecCompactDesc(mod: *const bc.VerifiedModule) bool {
        for (mod.compact_descs) |d| {
            for (d.fields) |fm| {
                if (fm.is_edge == 0 and reg_file_mod.isWideVecTag(fm.static_tag)) return true;
            }
        }
        return false;
    }

    fn vmHasWideVecCompactDesc(ctx: *anyopaque) bool {
        const self: *VmInstance = @ptrCast(@alignCast(ctx));
        if (modHasWideVecCompactDesc(self.mod)) return true;
        for (self.owned_patch_mods.items) |opm| {
            if (modHasWideVecCompactDesc(opm.mod_ptr)) return true;
        }
        for (self.migrated_prev_mods.items) |mm| {
            if (modHasWideVecCompactDesc(mm)) return true;
        }
        return false;
    }

    fn vecStoreBeginMark(ctx: *anyopaque) bool {
        const vs: *rt_mod.vec_math.VecStore = @ptrCast(@alignCast(ctx));
        return vs.beginGcMark();
    }

    fn vecStoreMarkVal(ctx: *anyopaque, tag: u16, payload: u64) void {
        const vs: *rt_mod.vec_math.VecStore = @ptrCast(@alignCast(ctx));
        vs.markVal(tag, payload);
    }

    fn vecStoreSweep(ctx: *anyopaque) void {
        const vs: *rt_mod.vec_math.VecStore = @ptrCast(@alignCast(ctx));
        vs.sweepUnmarkedPinned();
    }

    fn traceVmVecRoots(ctx: *anyopaque, mark: gc_mod.VecMarkHooks) void {
        const self: *VmInstance = @ptrCast(@alignCast(ctx));
        if (self.shared_globals) |sg| {
            for (sg.slots.items, 0..) |sv, i| {
                if (i < sg.init_flags.items.len and !sg.init_flags.items[i]) continue;
                mark.mark_val_fn(mark.ctx, sv.tag, sv.payload);
            }
        } else {
            for (self.globals, 0..) |gv, i| {
                if (i < self.global_init.len and !self.global_init[i]) continue;
                if (reg_file_mod.isWideVecTag(gv.tag) and !reg_file_mod.isInlineVregRaw(gv.payload)) {
                    mark.mark_val_fn(mark.ctx, @intFromEnum(gv.tag), gv.payload);
                }
            }
        }
        // Scan ALL slots (not just `may_hold_ref`) of every active frame in `reg_file`.
        for (self.reg_file.frames.items, 0..) |*frame_meta, fi| {
            const f_vals: [*]const u64 = if (frame_meta.is_overflow)
                frame_meta.overflow.?.scalars.ptr
            else
                self.reg_file.scalars.ptr + frame_meta.base;
            const f_tags: [*]const ValTag = if (frame_meta.is_overflow)
                frame_meta.overflow.?.tags.ptr
            else
                self.reg_file.tags.ptr + frame_meta.base;
            var reg_count: usize = frame_meta.reg_count;
            if (!frame_meta.is_overflow and fi + 1 < self.reg_file.frames.items.len) {
                const next_f = &self.reg_file.frames.items[fi + 1];
                if (!next_f.is_overflow and next_f.base >= frame_meta.base and next_f.base < frame_meta.base + reg_count) {
                    reg_count = next_f.base - frame_meta.base;
                }
            }
            for (0..reg_count) |r| {
                const tg = f_tags[r];
                if (reg_file_mod.isWideVecTag(tg)) {
                    const raw = f_vals[r];
                    if (!reg_file_mod.isInlineVregRaw(raw)) {
                        mark.mark_val_fn(mark.ctx, @intFromEnum(tg), raw);
                    }
                }
            }
        }
        if (self.exc_active and reg_file_mod.isWideVecTag(self.exc_val.tag) and !reg_file_mod.isInlineVregRaw(self.exc_val.payload)) {
            mark.mark_val_fn(mark.ctx, @intFromEnum(self.exc_val.tag), self.exc_val.payload);
        }
    }

    fn traceCompactDescVecFields(desc: *const predecode.VmCompactClassDesc, obj: *const gc_mod.GcObject, mark: gc_mod.VecMarkHooks) void {
        const p: [*]align(8) const u64 = @ptrCast(@alignCast(obj));
        for (desc.fields) |fm| {
            if (fm.is_edge == 0 and reg_file_mod.isWideVecTag(fm.static_tag)) {
                const raw = p[fm.word_offset];
                if (!reg_file_mod.isInlineVregRaw(raw)) {
                    mark.mark_val_fn(mark.ctx, @intFromEnum(fm.static_tag), raw);
                }
            }
        }
    }

    fn traceVmCompactVecHandles(ctx: *anyopaque, obj: *const gc_mod.GcObject, mark: gc_mod.VecMarkHooks) void {
        const self: *VmInstance = @ptrCast(@alignCast(ctx));
        if (!obj.isCompact8()) return;
        const c8 = obj.asCompact8Const();
        if (self.mod.findCompactClassDesc(c8.type_id)) |d| {
            if (d.shape == c8.shape) {
                traceCompactDescVecFields(d, obj, mark);
                return;
            }
        }
        for (self.owned_patch_mods.items) |opm| {
            if (opm.mod_ptr.findCompactClassDesc(c8.type_id)) |d| {
                if (d.shape == c8.shape) {
                    traceCompactDescVecFields(d, obj, mark);
                    return;
                }
            }
        }
        for (self.migrated_prev_mods.items) |mm| {
            if (mm.findCompactClassDesc(c8.type_id)) |d| {
                if (d.shape == c8.shape) {
                    traceCompactDescVecFields(d, obj, mark);
                    return;
                }
            }
        }
    }

    /// Visits ONLY genuinely live roots: globals, active non-scalar VM frames (pure-scalar frames
    /// skipped in O(1); ref frames scanned via `@ctz` on `may_hold_ref`), span borrows, and exception.
    fn visitVmRoots(ctx: *anyopaque, updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void, gc: *gc_mod.GenGc) gc_mod.GcError!void {
        const self: *VmInstance = @ptrCast(@alignCast(ctx));
        // 1. Live module globals (skipped when backed by GC-rooted CrossTierRegistry ModuleGlobalBlock)
        if (self.shared_globals == null) {
            for (self.globals) |*gv| {
                if (gv.tag.isManagedRef() and gv.obj_ptr != null) {
                    try updater(gc, &gv.obj_ptr);
                }
            }
        }
        // 2. Active 3-plane register frames (O(1) pure-scalar skip + @ctz sparse scan)
        try self.reg_file.visitRoots(gc, updater);
        // 3. Active frame-scoped span borrows (popped immediately on frame return/throw/trap!)
        for (self.active_borrows.items) |*sp_slot| {
            if (sp_slot.* != null) {
                try updater(gc, sp_slot);
            }
        }
        // 4. Active propagating exception object
        if (self.exc_active and self.exc_val.tag.isManagedRef() and self.exc_val.obj_ptr != null) {
            try updater(gc, &self.exc_val.obj_ptr);
        }
    }

    pub fn getGcScanStats(self: *const VmInstance) GcScanStats {
        return self.reg_file.gc_stats;
    }

    pub fn resetGcScanStats(self: *VmInstance) void {
        self.reg_file.resetGcStats();
    }

    fn deinitInternal(self: *VmInstance) void {
        self.releaseFrameByteViews(0);
        self.releaseFrameBorrows(0);
        if (self.hook_attached) {
            self.rt.gc.unregisterVecRootHook(self);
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
        self.migrated_prev_mods.deinit(self.rt.allocator);
        self.active_borrows.deinit(self.rt.allocator);
        self.active_byte_views.deinit(self.rt.allocator);
        self.ecs_chunks.deinit(self.rt.allocator);
        self.call_frames.deinit(self.rt.allocator);
        self.stencil_cache.deinit(self.rt.allocator);
        self.reg_file.deinit(self.rt.allocator);
        self.rt.allocator.free(self.globals);
        self.rt.allocator.free(self.global_init);
    }

    pub fn invalidateInlineCaches(self: *VmInstance) void {
        self.code_version_epoch +%= 1;
        if (self.code_version_epoch == 0) self.code_version_epoch = 1;
        for (&self.field_caches) |*fc| fc.invalidate();
        for (&self.method_caches) |*mc| mc.invalidate();
        self.call_frames.invalidateVtableIcs();
        self.stencil_cache.retireAll(self.rt.allocator, self.stencil_depth == 0 and self.active_stencil_fs == null and self.call_frames.sp == 0);
        var cur_fs = self.active_stencil_fs;
        while (cur_fs) |afs| : (cur_fs = afs.prev_stencil_fs) {
            afs.stencil_interrupt_armed = true;
            afs.phys_limit = 0;
        }
    }

    pub fn isKnownLiveLocalMod(self: *const VmInstance, active_mod: *const bc.VerifiedModule, addr: usize) bool {
        if (addr == @intFromPtr(self.mod) or addr == @intFromPtr(active_mod)) return true;
        for (self.owned_patch_mods.items) |opm| {
            if (@intFromPtr(opm.mod_ptr) == addr) return true;
        }
        for (self.migrated_prev_mods.items) |mm| {
            if (@intFromPtr(mm) == addr) return true;
        }
        return false;
    }

    pub fn resolveLiveCellId(self: *const VmInstance, active_mod: *const bc.VerifiedModule, local_idx: u32) ?u32 {
        if (active_mod == self.mod) {
            return local_idx;
        }
        if (local_idx >= active_mod.functions.len) return null;
        return self.mod.findFunctionIndex(active_mod.functions[local_idx].function_id);
    }

    pub fn resolveEngineCellId(self: *const VmInstance, active_mod: *const bc.VerifiedModule, local_idx: u32) ?u32 {
        const base_idx = self.resolveLiveCellId(active_mod, local_idx) orelse return null;
        return if (self.has_engine_cell_base) self.cell_base + base_idx else base_idx;
    }

    pub fn effectiveCodeVersion(self: *const VmInstance, active_mod: *const bc.VerifiedModule) u64 {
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

    pub fn releaseFrameBorrows(self: *VmInstance, mark: usize) void {
        while (self.active_borrows.items.len > mark) {
            if (self.active_borrows.pop().?) |sp| {
                rt_mod.R06Runtime.spanRelease(sp);
            }
        }
    }

    pub fn releaseFrameByteViews(self: *VmInstance, mark: usize) void {
        while (self.active_byte_views.items.len > mark) {
            const cv = self.active_byte_views.pop().?;
            rt_mod.binary_codec.byteViewRelease(self.rt, cv);
        }
    }

    pub fn registerFunctionContract(self: *VmInstance, fn_idx: u32, contract: PatchContract) HotPatchError!void { return patch_mgr.registerFunctionContract(self, fn_idx, contract); }
    pub fn registerFunctionSignature(self: *VmInstance, fn_idx: u32, sig_hash: []const u8) HotPatchError!void { return patch_mgr.registerFunctionSignature(self, fn_idx, sig_hash); }
    pub fn reclaimRetiredPatches(self: *VmInstance) u64 { return patch_mgr.reclaimRetiredPatches(self); }
    pub fn patchFunctionBytecode(self: *VmInstance, fn_idx: u32, patch_bytes: []const u8, patch_fn_idx: u32, contract: PatchContract, code_version: u64) HotPatchError!void { return patch_mgr.patchFunctionBytecode(self, fn_idx, patch_bytes, patch_fn_idx, contract, code_version); }
    pub fn patchFunctionNative(self: *VmInstance, fn_idx: u32, dll_path: []const u8, expected_sha256: []const u8, symbol_name: [:0]const u8, contract: PatchContract, code_version: u64, io: std.Io) HotPatchError!void { return patch_mgr.patchFunctionNative(self, fn_idx, dll_path, expected_sha256, symbol_name, contract, code_version, io); }
    pub fn rollbackFunction(self: *VmInstance, fn_idx: u32) HotPatchError!u64 { return patch_mgr.rollbackFunction(self, fn_idx); }
    pub fn applyHotDispatchResult(self: *VmInstance, res: HotDispatchResult, span: bc.SourceSpan) TypedVal { return patch_mgr.applyHotDispatchResult(self, res, span); }
    pub fn execFunction(self: *VmInstance, fn_idx: u32, args: []const TypedVal) TypedVal { return patch_mgr.execFunction(self, fn_idx, args); }
    pub fn execFunctionArgs(self: *VmInstance, fn_idx: u32, call_args: CallArgs) TypedVal { return patch_mgr.execFunctionArgs(self, fn_idx, call_args); }

    pub fn resetRequestBudget(self: *VmInstance, limits: RequestLimits) void {
        self.limits = limits;
        self.pgo_profiler = limits.pgo_profiler;
        self.fuel = limits.semantic_fuel;
        self.fuel_consumed = 0;
        self.phys_ops = 0;
        self.depth = 0;
        self.call_stack_len = 0;
        self.base_call_stack_len = 0;
        self.cur_frame_pushed = false;
        if (self.exc_active) {
            self.exc_active = false;
            self.exc_val = TypedVal.undef();
        }
        if (self.failed) {
            self.failed = false;
            self.fail_outcome = .{ .status = .ok };
        }
    }

    pub fn callFunction(
        self: *VmInstance,
        function_id: [32]u8,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayList(u8),
    ) ExecutionOutcome {
        return debug_exec.callFunction(self, function_id, arguments, limits, out_str_utf8);
    }

    pub fn callFunctionReentrant(
        self: *VmInstance,
        function_id: [32]u8,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayList(u8),
    ) ExecutionOutcome {
        return debug_exec.callFunctionReentrant(self, function_id, arguments, limits, out_str_utf8);
    }

    pub fn callFunctionInModuleReentrant(
        self: *VmInstance,
        target_mod: *const bc.VerifiedModule,
        target_fn_idx: u32,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayList(u8),
    ) ExecutionOutcome {
        return debug_exec.callFunctionInModuleReentrant(self, target_mod, target_fn_idx, arguments, limits, out_str_utf8);
    }

    /// Fast compact result returned by `callFunctionInModuleUnboxedFast` (avoids copying
    /// the 160-byte `ExecutionOutcome.trap_frames` array on steady-state unboxed calls).
    pub const UnboxedCallStatus = struct {
        status: types.OutcomeStatus,
        fuel_remaining: u64,
    };

    pub fn buildFailedOutcome(self: *VmInstance) ExecutionOutcome {
        return debug_exec.finishCallOutcome(self, TypedVal.undef(), null, null);
    }

    /// Zero-marshaling re-entrant `AOT -> VM` invocation returning a 16-byte status (no `trap_frames` copy on ok).
    pub fn callFunctionInModuleUnboxedFast(
        self: *VmInstance,
        target_mod: *const bc.VerifiedModule,
        target_fn_idx: u32,
        scalars_base: ?[*]const u64,
        scalar_count: usize,
        vregs_base: ?[*]const [4]f32,
        vreg_count: usize,
        param_tags: ?[*]const ValTag,
        param_ref_mask: u64,
        out_scalar: ?*u64,
        out_vreg: ?*align(16) [4]f32,
        out_vreg_cap: u8,
        limits: RequestLimits,
        out_failed: ?*ExecutionOutcome,
    ) UnboxedCallStatus {
        if (target_fn_idx >= target_mod.functions.len) {
            return .{
                .status = .invalid_request,
                .fuel_remaining = if (self.depth == 0) limits.semantic_fuel else self.fuel,
            };
        }
        const func = &target_mod.functions[target_fn_idx];
        const was_reentrant = self.depth > 0;
        const saved_failed = self.failed;
        const saved_fail_outcome: ExecutionOutcome = if (was_reentrant and saved_failed) self.fail_outcome else undefined;
        const saved_exc_active = self.exc_active;
        const saved_exc_val: TypedVal = if (was_reentrant and saved_exc_active) self.exc_val else undefined;
        const saved_base_stack = self.base_call_stack_len;
        const saved_ub_depth = self.unboxed_ret_depth;
        const saved_ub_vreg = self.unboxed_ret_vreg;
        const saved_ub_cap = self.unboxed_ret_vreg_cap;
        const saved_ub_written = self.unboxed_ret_vreg_written;
        if (!was_reentrant) {
            self.base_call_stack_len = 0;
            self.limits = limits;
            self.pgo_profiler = limits.pgo_profiler;
            self.fuel = limits.semantic_fuel;
            self.fuel_consumed = 0;
            self.phys_ops = 0;
            self.call_stack_len = 0;
            self.cur_frame_pushed = false;
            if (self.exc_active) {
                self.exc_active = false;
                self.exc_val = TypedVal.undef();
            }
            if (self.failed) {
                self.failed = false;
                self.fail_outcome = .{ .status = .ok };
            }
        } else {
            self.base_call_stack_len = self.call_stack_len;
            self.failed = false;
            self.exc_active = false;
        }
        self.unboxed_ret_depth = self.depth + 1;
        self.unboxed_ret_vreg = out_vreg;
        self.unboxed_ret_vreg_cap = out_vreg_cap;
        self.unboxed_ret_vreg_written = 0;

        const cargs = CallArgs{
            .unboxed_slice = .{
                .scalars = scalars_base,
                .scalar_count = scalar_count,
                .vregs = vregs_base,
                .vreg_count = vreg_count,
                .param_count = func.param_count,
                .vreg_map = func.predecoded.vreg_map,
                .param_tags = param_tags,
                .param_ref_mask = param_ref_mask,
                .fallback_ref_mask = func.ref_reg_mask,
            },
        };
        const rv = self.execFunctionInModuleArgs(target_mod, target_fn_idx, cargs);
        var st: types.OutcomeStatus = if (self.failed)
            self.fail_outcome.status
        else if (self.exc_active)
            .managed_exception
        else
            .ok;
        if (st == .ok and out_vreg != null and self.unboxed_ret_vreg_written == 0 and reg_file_mod.isWideVecTag(rv.tag)) {
            const slots = reg_file_mod.vregSlotCountForTag(rv.tag);
            if (slots > 0 and slots <= out_vreg_cap) {
                var unpacked: [4][4]f32 align(16) = undefined;
                if (reg_file_mod.VmRegFile.unpackVecStoreToSlots(&self.rt.vec_store, rv.tag, rv.payload, &unpacked)) {
                    const dst_many: [*]align(16) [4]f32 = @ptrCast(out_vreg.?);
                    for (0..slots) |k| dst_many[k] = unpacked[k];
                    self.unboxed_ret_vreg_written = @intCast(slots);
                } else {
                    self.setAbort("r01-t-invalid-handle", .{ .start = 0, .end = 0 });
                    st = self.fail_outcome.status;
                }
            } else {
                self.setAbort("r01-t-invalid-handle", .{ .start = 0, .end = 0 });
                st = self.fail_outcome.status;
            }
        }
        if (st == .ok) {
            if (out_scalar) |os| {
                if (rv.tag.isManagedRef()) {
                    os.* = reg_file_mod.rawFromPtr(rv.obj_ptr);
                } else if (self.unboxed_ret_vreg_written == 0) {
                    os.* = rv.payload;
                } else {
                    os.* = 0;
                }
            }
        } else if (out_failed) |fo| {
            fo.* = debug_exec.finishCallOutcome(self, rv, null, null);
        }
        const rem = self.fuel;
        self.unboxed_ret_depth = saved_ub_depth;
        self.unboxed_ret_vreg = saved_ub_vreg;
        self.unboxed_ret_vreg_cap = saved_ub_cap;
        self.unboxed_ret_vreg_written = saved_ub_written;
        if (was_reentrant) {
            self.base_call_stack_len = saved_base_stack;
            self.failed = saved_failed;
            if (saved_failed) self.fail_outcome = saved_fail_outcome;
            self.exc_active = saved_exc_active;
            if (saved_exc_active) self.exc_val = saved_exc_val;
        }
        return .{ .status = st, .fuel_remaining = rem };
    }

    /// Zero-marshaling re-entrant `AOT -> VM` invocation reading unboxed `(scalars_base, vregs_base)`
    /// directly into callee `VmRegFile` and writing scalar / 16B wide-vector return straight out
    /// (`0` `TsfgVal` boxings, `0` `rt.vec_store` allocations, moving-GC safe).
    pub fn callFunctionInModuleUnboxed(
        self: *VmInstance,
        target_mod: *const bc.VerifiedModule,
        target_fn_idx: u32,
        scalars_base: ?[*]const u64,
        scalar_count: usize,
        vregs_base: ?[*]const [4]f32,
        vreg_count: usize,
        param_tags: ?[*]const ValTag,
        param_ref_mask: u64,
        out_scalar: ?*u64,
        out_vreg: ?*align(16) [4]f32,
        out_vreg_cap: u8,
        limits: RequestLimits,
    ) ExecutionOutcome {
        var failed_out: ExecutionOutcome = undefined;
        const res = self.callFunctionInModuleUnboxedFast(
            target_mod,
            target_fn_idx,
            scalars_base,
            scalar_count,
            vregs_base,
            vreg_count,
            param_tags,
            param_ref_mask,
            out_scalar,
            out_vreg,
            out_vreg_cap,
            limits,
            &failed_out,
        );
        if (res.status == .ok) return .{ .status = .ok, .fuel_remaining = res.fuel_remaining };
        return failed_out;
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
        if (obj.isCompact() or obj.kind != .string_obj) return null;
        return obj;
    }

    pub fn asNumF64(v: TypedVal) f64 {
        return v.asF64();
    }

    pub fn setTrap(self: *VmInstance, code: []const u8, rule: []const u8, span: bc.SourceSpan) void {
        debug_exec.setTrap(self, code, rule, span);
    }

    pub fn setAbort(self: *VmInstance, code: []const u8, span: bc.SourceSpan) void {
        debug_exec.setAbort(self, code, span);
    }

    /// Cold lazy-PC trap helper: reconstructs exact `self.phys_ops`, `self.cur_pc`, and `SourceSpan`
    /// ONLY when a trap actually occurs (keeping `ColdSideTable` completely off the hot path).
    pub noinline fn trapAt(
        self: *VmInstance,
        tctx: TrapCtx,
        sub_offset: usize,
        trap_cost_override: u64,
        code: []const u8,
        rule: []const u8,
    ) void {
        const ops = if (tctx.use_fused) tctx.func.predecoded.fused_stream else tctx.func.predecoded.unfused_stream;
        const tc: u64 = if (trap_cost_override > 0) trap_cost_override else @as(u64, ops[tctx.cur_pc].phys_cost);
        self.phys_ops = tctx.blk_base_phys + predecode.prefixPhysCost(ops, tctx.blk_start, tctx.cur_pc, tc);
        self.cur_pc = tctx.func.predecoded.origPcAt(tctx.use_fused, tctx.cur_pc, sub_offset);
        const span = tctx.func.predecoded.spanAt(tctx.use_fused, tctx.cur_pc, sub_offset);
        self.setTrap(code, rule, span);
    }

    /// Cold lazy-PC trap helper anchored at an explicit original disk PC (e.g. fused loop-header fuel trap).
    pub noinline fn trapAtOrigPc(
        self: *VmInstance,
        tctx: TrapCtx,
        orig_pc: usize,
        trap_cost_override: u64,
        code: []const u8,
        rule: []const u8,
    ) void {
        const ops = if (tctx.use_fused) tctx.func.predecoded.fused_stream else tctx.func.predecoded.unfused_stream;
        const tc: u64 = if (trap_cost_override > 0) trap_cost_override else @as(u64, ops[tctx.cur_pc].phys_cost);
        self.phys_ops = tctx.blk_base_phys + predecode.prefixPhysCost(ops, tctx.blk_start, tctx.cur_pc, tc);
        self.cur_pc = @intCast(orig_pc);
        const span = tctx.func.predecoded.cold.spanAtOrig(orig_pc);
        self.setTrap(code, rule, span);
    }

    /// Cold lazy-PC abort helper.
    pub noinline fn abortAt(
        self: *VmInstance,
        tctx: TrapCtx,
        sub_offset: usize,
        trap_cost_override: u64,
        code: []const u8,
    ) void {
        const ops = if (tctx.use_fused) tctx.func.predecoded.fused_stream else tctx.func.predecoded.unfused_stream;
        const tc: u64 = if (trap_cost_override > 0) trap_cost_override else @as(u64, ops[tctx.cur_pc].phys_cost);
        self.phys_ops = tctx.blk_base_phys + predecode.prefixPhysCost(ops, tctx.blk_start, tctx.cur_pc, tc);
        self.cur_pc = tctx.func.predecoded.origPcAt(tctx.use_fused, tctx.cur_pc, sub_offset);
        const span = tctx.func.predecoded.spanAt(tctx.use_fused, tctx.cur_pc, sub_offset);
        self.setAbort(code, span);
    }

    pub fn maybeGcSafepoint(self: *VmInstance, force: bool, span: bc.SourceSpan) void {
        self.alloc_counter += 1;
        const trigger = force or (self.limits.gc_stress_interval > 0 and (self.alloc_counter % self.limits.gc_stress_interval == 0));
        if (!trigger) return;
        self.rt.gc.collectMinor() catch {
            self.setAbort("r05-execution-abort-oom", span);
            return;
        };
    }

    pub inline fn maybeGcSafepointAt(self: *VmInstance, force: bool, tctx: TrapCtx) void {
        self.alloc_counter += 1;
        const trigger = force or (self.limits.gc_stress_interval > 0 and (self.alloc_counter % self.limits.gc_stress_interval == 0));
        if (!trigger) return;
        self.rt.gc.collectMinor() catch {
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            return;
        };
    }

    pub fn recordDebugPause(self: *VmInstance, hook: *DebugHook, fn_idx: u32, pc: u32, span: bc.SourceSpan, frame: RegFrame) void {
        debug_exec.recordDebugPause(self, hook, fn_idx, pc, span, frame);
    }

    pub fn formatValToString(self: *VmInstance, v: TypedVal, span: bc.SourceSpan) TypedVal {
        if (v.tag == .string and v.obj_ptr != null) return v;
        const obj = self.rt.formatValToStringObj(v.toTsfgVal()) catch {
            self.setAbort("r05-execution-abort-oom", span);
            return TypedVal.undef();
        };
        return TypedVal.fromStringObj(obj);
    }

    pub fn formatValToStringAt(self: *VmInstance, v: TypedVal, tctx: TrapCtx) TypedVal {
        if (v.tag == .string and v.obj_ptr != null) return v;
        const obj = self.rt.formatValToStringObj(v.toTsfgVal()) catch {
            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
            return TypedVal.undef();
        };
        return TypedVal.fromStringObj(obj);
    }

    pub fn execFunctionInModule(self: *VmInstance, active_mod: *const bc.VerifiedModule, fn_idx: u32, args: []const TypedVal) TypedVal {
        return self.execFunctionInModuleArgs(active_mod, fn_idx, .{ .typed = args });
    }

    pub fn execFunctionInModuleArgs(self: *VmInstance, active_mod: *const bc.VerifiedModule, fn_idx: u32, call_args: CallArgs) TypedVal {
        const saved_fn_idx = self.cur_fn_idx;
        const saved_pc = self.cur_pc;
        const saved_mod = self.cur_mod;
        const saved_frame_pushed = self.cur_frame_pushed;
        if (self.depth > 0 and self.depth == self.call_stack_len and self.call_stack_len <= self.call_stack_pcs.len) {
            self.call_stack_pcs[self.call_stack_len - 1] = saved_pc;
        }
        self.cur_fn_idx = fn_idx;
        self.cur_pc = 0;
        self.cur_mod = active_mod;
        self.cur_frame_pushed = false;
        defer {
            self.cur_fn_idx = saved_fn_idx;
            self.cur_pc = saved_pc;
            self.cur_mod = saved_mod;
            self.cur_frame_pushed = saved_frame_pushed;
        }
        const func = &active_mod.functions[fn_idx];
        if (func.predecoded.has_tile_program and self.depth == 0 and self.limits.use_superinstructions and self.limits.enable_tile_simd and self.limits.debug_hook == null and self.limits.pgo_profiler == null and self.hot_dispatch_hook == null and self.total_hot_patches == 0) {
            if (call_args == .typed) {
                const prog0 = &func.predecoded.tile_programs[0];
                if (dispatch_tile_simd.resolveTileEntryChunk(self, prog0, call_args.typed)) |chunk| {
                    if (prog0.is_integrate_2d_f32 or chunk.rowCount() >= dispatch_tile_simd.SHORT_CHUNK_THRESHOLD) {
                        var tile_ret = TypedVal.undef();
                        if (dispatch_tile_simd.tryExecTileFunctionEntry(self, func, prog0, call_args.typed, &tile_ret)) {
                            return tile_ret;
                        }
                    }
                }
            }
        }
        const entry_span = func.cold_spans[0];
        if (self.depth >= self.limits.call_depth) {
            self.setTrap("r01-t-depth", "r01-depth", entry_span);
            return TypedVal.undef();
        }
        const pushed_call_stack = self.call_stack_len < self.call_stack.len;
        if (pushed_call_stack) {
            self.call_stack[self.call_stack_len] = fn_idx;
            self.call_stack_pcs[self.call_stack_len] = 0;
            self.call_stack_mods[self.call_stack_len] = active_mod;
            self.call_stack_len += 1;
            self.cur_frame_pushed = true;
        }
        defer if (pushed_call_stack and self.call_stack_len > 0) {
            self.call_stack_len -= 1;
        };
        self.depth += 1;
        defer self.depth -= 1;

        // Carve 16B-aligned contiguous 3-plane SoA register frame from `self.reg_file`.
        const reg_count: usize = func.reg_count;
        const aligned_count: usize = (reg_count + 1) & ~@as(usize, 1);
        const base_sp = self.reg_file.sp;
        std.debug.assert((base_sp & 1) == 0);

        var overflow_node: OverflowRegFrame = undefined;
        var using_overflow = false;
        var frame_scalars: [*]u64 = undefined;
        var frame_tags: [*]ValTag = undefined;

        if (base_sp + aligned_count <= self.reg_file.scalars.len) {
            self.reg_file.sp = base_sp + aligned_count;
            frame_scalars = self.reg_file.scalars.ptr + base_sp;
            frame_tags = self.reg_file.tags.ptr + base_sp;
        } else {
            overflow_node = OverflowRegFrame.alloc(self.rt.allocator, reg_count) catch {
                self.setAbort("r05-execution-abort-oom", entry_span);
                return TypedVal.undef();
            };
            using_overflow = true;
            frame_scalars = overflow_node.scalars.ptr;
            frame_tags = overflow_node.tags.ptr;
        }

        // Zero-copy 2-plane argument transfer; pre-seed static-scalar entry tags on Inst8 fused path.
        const use_fused_path = func.predecoded.has_inst8 and
            self.limits.debug_hook == null and
            self.pgo_profiler == null and
            self.limits.use_superinstructions and
            !self.pgo_deopt.isPinnedUnfused(active_mod, self.mod, fn_idx);

        var copy_res = VmRegFile.copyCallArgsIntoFrame(frame_scalars, frame_tags, func.param_count, call_args);
        if (use_fused_path) {
            VmRegFile.initFusedEntryTags(frame_scalars, frame_tags, copy_res.copied, reg_count, &func.predecoded, &copy_res.entry_ref_mask);
        } else if (copy_res.copied < reg_count) {
            @memset(frame_scalars[copy_res.copied..reg_count], 0);
            @memset(frame_tags[copy_res.copied..reg_count], .@"undefined");
        }

        var eff_mask: RefBitSet = RefBitSet.empty;
        var inline_mask_idx: u16 = 0xFFFF;
        var is_pure_scalar: bool = func.predecoded.is_pure_scalar_frame;

        if (copy_res.entry_ref_mask != 0 or copy_res.has_high_ref) {
            is_pure_scalar = false;
            var needs_merge = copy_res.has_high_ref;
            if (!needs_merge) {
                var m = copy_res.entry_ref_mask;
                while (m != 0) {
                    const bit: usize = @ctz(m);
                    m &= m - 1;
                    if (bit < bc.MAX_REGS and !func.predecoded.may_hold_ref.isSet(bit)) {
                        needs_merge = true;
                        break;
                    }
                }
            }
            if (needs_merge) {
                eff_mask = func.predecoded.may_hold_ref;
                var m = copy_res.entry_ref_mask;
                while (m != 0) {
                    const bit: usize = @ctz(m);
                    m &= m - 1;
                    if (bit < bc.MAX_REGS) eff_mask.set(bit);
                }
                if (copy_res.has_high_ref) {
                    for (64..copy_res.copied) |hi| {
                        if (hi < bc.MAX_REGS and frame_tags[hi].isManagedRef() and frame_scalars[hi] != 0) {
                            eff_mask.set(hi);
                        }
                    }
                }
                predecode.propagateRefClosure(func.unfused_ops, &eff_mask);
                inline_mask_idx = self.reg_file.pushInlineMask(self.rt.allocator, eff_mask) catch {
                    if (using_overflow) {
                        overflow_node.free(self.rt.allocator);
                    } else {
                        for (0..copy_res.copied) |k| frame_tags[k] = .@"undefined";
                        self.reg_file.sp = base_sp;
                    }
                    self.setAbort("r05-execution-abort-oom", entry_span);
                    return TypedVal.undef();
                };
            }
        }

        const frame_vreg_base = self.reg_file.vreg_sp;
        const frame_vreg_stride = func.predecoded.vreg_stride;
        if (frame_vreg_stride > 0) {
            const needed_v = frame_vreg_base + frame_vreg_stride;
            if (needed_v > self.reg_file.vregs.len) {
                self.reg_file.ensureVregCapacity(self.rt.allocator, needed_v) catch {
                    if (using_overflow) {
                        overflow_node.free(self.rt.allocator);
                    } else {
                        for (0..copy_res.copied) |k| frame_tags[k] = .@"undefined";
                        self.reg_file.sp = base_sp;
                    }
                    self.setAbort("r05-execution-abort-oom", entry_span);
                    return TypedVal.undef();
                };
            }
            self.reg_file.vreg_sp = needed_v;
        }
        switch (call_args) {
            .unboxed_slice => |us| if (frame_vreg_stride > 0 or us.vreg_count > 0) {
                if (!self.reg_file.copyUnboxedVectorArgsIntoFrame(
                    &self.rt.vec_store,
                    frame_scalars,
                    frame_tags,
                    copy_res.copied,
                    frame_vreg_base,
                    frame_vreg_stride,
                    func.predecoded.vreg_map,
                    us.vregs,
                    us.vreg_count,
                    us.param_tags,
                )) {
                    if (frame_vreg_stride > 0) self.reg_file.vreg_sp = frame_vreg_base;
                    if (using_overflow) {
                        overflow_node.free(self.rt.allocator);
                    } else {
                        for (0..copy_res.copied) |k| frame_tags[k] = .@"undefined";
                        self.reg_file.sp = base_sp;
                    }
                    self.setAbort("r05-execution-abort-oom", entry_span);
                    return TypedVal.undef();
                }
            },
            else => if (frame_vreg_stride > 0) {
                self.reg_file.copyOrUnboxVectorArgs(
                    &self.rt.vec_store,
                    frame_scalars,
                    frame_tags,
                    copy_res.copied,
                    frame_vreg_base,
                    func.predecoded.vreg_map,
                    func.predecoded.vreg_param_mask,
                );
            },
        }

        const frame_idx = self.reg_file.frames.items.len;
        self.reg_file.frames.append(self.rt.allocator, .{
            .base = if (using_overflow) 0 else base_sp,
            .may_hold_ref = &func.predecoded.may_hold_ref,
            .overflow = if (using_overflow) &overflow_node else null,
            .reg_count = func.reg_count,
            .inline_mask_idx = inline_mask_idx,
            .is_pure_scalar_frame = is_pure_scalar,
            .is_overflow = using_overflow,
            .vreg_base = frame_vreg_base,
            .vreg_stride = frame_vreg_stride,
        }) catch {
            self.reg_file.popInlineMask(inline_mask_idx);
            if (frame_vreg_stride > 0) self.reg_file.vreg_sp = frame_vreg_base;
            if (using_overflow) {
                overflow_node.free(self.rt.allocator);
            } else {
                for (0..copy_res.copied) |k| frame_tags[k] = .@"undefined";
                self.reg_file.sp = base_sp;
            }
            self.setAbort("r05-execution-abort-oom", entry_span);
            return TypedVal.undef();
        };

        const mask_ptr = self.reg_file.maskPtrAt(frame_idx);
        var fctx = FrameExecCtx{
            .frame = .{
                .scalars = frame_scalars,
                .tags = frame_tags,
                .len = reg_count,
                .may_hold_ref = mask_ptr,
                .is_pure_scalar = is_pure_scalar,
                .vreg_file = &self.reg_file,
                .vreg_base = frame_vreg_base,
                .vreg_map = func.predecoded.vreg_map,
                .vec_store = &self.rt.vec_store,
            },
            .frame_idx = frame_idx,
            .eff_mask = &eff_mask,
            .base_sp = if (using_overflow) call_frames_mod.OVERFLOW_SP else base_sp,
        };
        defer {
            const top_af = self.reg_file.frames.pop().?;
            VmRegFile.clearFrameRefsOnExit(.{
                .scalars = frame_scalars,
                .tags = frame_tags,
                .len = reg_count,
                .may_hold_ref = self.reg_file.maskPtrFor(&top_af),
                .is_pure_scalar = top_af.is_pure_scalar_frame,
            });
            self.reg_file.popInlineMask(top_af.inline_mask_idx);
            if (frame_vreg_stride > 0) self.reg_file.vreg_sp = frame_vreg_base;
            if (using_overflow) {
                overflow_node.free(self.rt.allocator);
            } else {
                self.reg_file.sp = base_sp;
            }
        }

        // Frame-scoped Span/ReadSpan & ByteReader/ByteWriter cleanup: ALWAYS runs on return, exception unwind, AND trap!
        const borrow_mark = self.active_borrows.items.len;
        const byte_view_mark = self.active_byte_views.items.len;
        defer self.releaseFrameBorrows(borrow_mark);
        defer self.releaseFrameByteViews(byte_view_mark);

        if (self.limits.debug_hook) |dbg| {
            return debug_exec.execUnfusedDebug(self, active_mod, func, fn_idx, &fctx, dbg);
        }
        if (self.pgo_profiler) |prof| {
            return profiler_pgo.execUnfusedProfiled(self, active_mod, func, fn_idx, &fctx, prof);
        }
        if (!use_fused_path) {
            return dispatch_fast.execUnfusedFrom(self, active_mod, func, &fctx, 0);
        }
        if (self.call_frames.sp == 0) {
            self.call_frames.ensureDepth(self.rt.allocator, self.limits.call_depth) catch {};
        }
        return dispatch_fast.execFusedThreaded(self, active_mod, func, fn_idx, &fctx, 0);
    }

    pub inline fn storeCallResult(
        self: *VmInstance,
        func: *const bc.VerifiedFunction,
        fctx: *FrameExecCtx,
        dst: u16,
        rv: TypedVal,
    ) void {
        if (rv.tag.isManagedRef() and rv.obj_ptr != null) {
            if (fctx.frame_idx == call_frames_mod.NO_ACTIVE_FRAME) {
                self.setAbort("r05-execution-abort-invalid-frame", .{ .start = 0, .end = 0 });
                return;
            }
            if (fctx.frame.is_pure_scalar or !fctx.frame.may_hold_ref.isSet(dst)) {
                self.reg_file.promoteSlotToRef(self.rt.allocator, fctx.frame_idx, &fctx.frame, fctx.eff_mask, func, dst);
            }
        }
        fctx.frame.fromTypedVal(dst, rv);
    }

    pub inline fn execBaseOp(
        self: *VmInstance,
        active_mod: *const bc.VerifiedModule,
        func: *const bc.VerifiedFunction,
        use_fused: bool,
        active_handlers: []const bc.ExceptionHandler,
        fctx: *FrameExecCtx,
        ins: predecode.PredecodedInst,
        op_e: Op,
        tctx: TrapCtx,
        blk_cost: u64,
    ) StepOutcome {
        const cur_pc = tctx.cur_pc;
        const frame = fctx.frame;
        switch (op_e) {
            .nop => return .next,
            .fuel => {
                if (self.limits.enable_fuel_metering) {
                    if (self.fuel == 0) {
                        self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                        return .{ .ret = TypedVal.undef() };
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    self.rt.total_fuel_consumed +|= 1;
                }
                return .next;
            },
            .br => return .{ .jump = @intCast(ins.imm32) },
            .cond_br => return .{ .jump = if (frame.readRaw(ins.a) != 0) @intCast(ins.imm32) else cur_pc + 1 },
            .ret => {
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                if (ins.a == 0xFFFF) return .{ .ret = TypedVal.undef() };
                const rtag = frame.readTag(ins.a);
                const rraw = frame.readRaw(ins.a);
                if (reg_file_mod.isWideVecTag(rtag) and reg_file_mod.isInlineVregRaw(rraw)) {
                    if (self.unboxed_ret_depth == self.depth and self.depth != 0) {
                        if (self.unboxed_ret_vreg) |dst_v| {
                            const src_abs = reg_file_mod.inlineVregAbsIdx(rraw);
                            const n = reg_file_mod.vregSlotCountForTag(rtag);
                            if (n > 0 and n <= self.unboxed_ret_vreg_cap and src_abs + n <= self.reg_file.vregs.len) {
                                const dst_many: [*]align(16) [4]f32 = @ptrCast(dst_v);
                                var k: usize = 0;
                                while (k < n) : (k += 1) dst_many[k] = self.reg_file.vregs[src_abs + k];
                                self.unboxed_ret_vreg_written = @intCast(n);
                                return .{ .ret = .{ .tag = rtag, .payload = 0, .obj_ptr = null } };
                            }
                        }
                    }
                    if (self.inline_vec_ret_depth == self.depth and self.depth != 0) {
                        const src_abs = reg_file_mod.inlineVregAbsIdx(rraw);
                        const dst_abs = self.inline_vec_ret_abs;
                        const n = reg_file_mod.vregSlotCountForTag(rtag);
                        if (src_abs + n <= self.reg_file.vregs.len and dst_abs + n <= self.reg_file.vregs.len) {
                            var k: usize = 0;
                            while (k < n) : (k += 1) self.reg_file.vregs[dst_abs + k] = self.reg_file.vregs[src_abs + k];
                            self.inline_vec_ret_consumed = true;
                            return .{ .ret = .{ .tag = rtag, .payload = reg_file_mod.packInlineVregRaw(dst_abs), .obj_ptr = null } };
                        }
                    }
                }
                return .{ .ret = frame.toTypedVal(ins.a) };
            },
            .call_direct, .call_method => {
                return call_frames_mod.execCallDirectOrMethodSlow(self, active_mod, func, use_fused, active_handlers, fctx, ins, tctx, blk_cost);
            },
            .call_hot => {
                return call_frames_mod.execCallHotSlow(self, active_mod, func, use_fused, active_handlers, fctx, ins, tctx, blk_cost);
            },
            .call_host => {
                return call_frames_mod.execCallHostSlow(self, active_mod, func, use_fused, active_handlers, fctx, ins, tctx, blk_cost);
            },
            .call_vtable => {
                return call_frames_mod.execCallVtableSlow(self, active_mod, func, use_fused, active_handlers, fctx, ins, tctx, blk_cost);
            },
            .call_indirect => {
                return call_frames_mod.execCallIndirectSlow(self, active_mod, func, use_fused, active_handlers, fctx, ins, tctx, blk_cost);
            },
            .throw_exc => {
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.exc_active = true;
                self.exc_val = frame.toTypedVal(ins.a);
                if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| {
                    return .{ .call_continue = hpc };
                }
                return .{ .ret = TypedVal.undef() };
            },
            .catch_take => {
                frame.fromTypedVal(ins.dst, self.exc_val);
                self.exc_active = false;
                self.exc_val = TypedVal.undef();
                return .next;
            },
            .host_call => {
                const cap_id: u32 = @bitCast(ins.imm32);
                if (self.limits.enable_fuel_metering) {
                    if (self.fuel == 0) {
                        self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                        return .{ .ret = TypedVal.undef() };
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    self.rt.total_fuel_consumed +|= 1;
                }
                const res = self.caps.invoke(cap_id, frame.readI32(ins.a), frame.readI32(ins.b)) catch {
                    self.trapAt(tctx, 0, 1, "r05-capability-denied", "r05-capabilities");
                    return .{ .ret = TypedVal.undef() };
                };
                frame.writeI32(ins.dst, @truncate(res));
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                return .{ .call_continue = cur_pc + 1 };
            },
            .gc_safepoint => {
                self.maybeGcSafepointAt(true, tctx);
                if (self.failed) return .{ .ret = TypedVal.undef() };
                return .next;
            },
            .unreachable_trap => {
                if (ins.imm32 == 4) {
                    self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-bounds");
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-control");
                }
                return .{ .ret = TypedVal.undef() };
            },
            .global_get, .global_set, .new_obj, .new_obj_dyn, .clone_obj, .field_get, .field_set, .make_closure, .array_new, .array_len, .array_get, .array_set, .array_push, .array_pop, .span_new, .span_mut_new, .span_set, .span_release, .assert_non_null, .array_resize, .get_type_id, .mark_uninit, .mark_init, .check_init, .ecs_col_get, .ecs_col_set => {
                return dispatch_objects.execObjectOp(self, active_mod, frame, ins, op_e, tctx);
            },
            .const_str, .str_len, .str_concat, .str_slice, .str_char_code_at, .str_view, .str_view_len, .str_view_byte_at, .collection_entries, .str_to_string, .str_to_case, .console_log, .typeof_op, .instanceof_op, .env_new, .env_get, .env_set, .map_new, .map_get, .map_set, .map_has, .map_delete, .map_size, .set_new, .set_add, .set_has, .set_delete, .set_size => {
                return dispatch_collections.execCollectionOp(self, active_mod, frame, ins, op_e, tctx);
            },
            .scratch_mark, .scratch_rewind, .scratch_alloc_span, .scratch_alloc_read_span, .scratch_span_len, .scratch_span_get, .scratch_span_set, .vec_op, .vec_field_get, .byte_view_new, .byte_view_release, .byte_op, .scratch_write => {
                return dispatch_scratch_vec.execScratchVecOp(self, frame, ins, op_e, tctx);
            },
            .guard_fn_id, .guard_shape, .macro_arith_i32, .macro_arith_f32, .macro_arith_f64, .macro_vec_math, .macro_branch_loop, .macro_field_ic, .macro_array_span, .macro_soa_ecs => {
                return dispatch_macro.execGuardOrMacroOp(self, active_mod, frame, ins, op_e, tctx);
            },
            .ecs_chunk_len, .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => {
                return dispatch_simd.execSimdOp(self, frame, ins, op_e, tctx);
            },
            else => {
                return dispatch_numeric.execNumericOp(self, active_mod, frame, ins, op_e, tctx);
            },
        }
    }

    pub fn findHandlerInSlice(handlers: []const bc.ExceptionHandler, pc: usize) ?usize {
        const pc32: u32 = @intCast(pc);
        for (handlers) |h| {
            if (pc32 >= h.try_start and pc32 < h.try_end) return h.handler_pc;
        }
        return null;
    }

    pub fn findExceptionHandler(self: *VmInstance, func: *const bc.VerifiedFunction, pc: usize) ?usize {
        _ = self;
        return findHandlerInSlice(func.handlers, pc);
    }
};

comptime {
    _ = debug_exec;
    _ = dispatch_fast;
    _ = call_frames_mod;
    _ = reg_file_mod;
    _ = profiler_pgo;
    _ = dispatch_macro;
    _ = dispatch_simd;
}
