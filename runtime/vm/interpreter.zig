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
    call_stack: [64]u32 = [_]u32{0} ** 64,
    call_stack_pcs: [64]u32 = [_]u32{0} ** 64,
    call_stack_mods: [64]?*const bc.VerifiedModule = [_]?*const bc.VerifiedModule{null} ** 64,
    alloc_counter: u32 = 0,

    // 3-plane SoA contiguous register file (scalars / refs / tags) + active frame GC metadata
    reg_file: VmRegFile,

    // Frame-scoped active Span/ReadSpan borrow stack (auto-released on return, throw, and trap!)
    active_borrows: std.ArrayListUnmanaged(?*gc_mod.GcObject) = .empty,

    // Frame-scoped active ByteReader/ByteWriter cursor stack (auto-released on return, throw, and trap!)
    active_byte_views: std.ArrayListUnmanaged(rt_mod.TsfgVal) = .empty,

    // Registered ECS chunk contexts for v3 `ecs_col_get` / `ecs_col_set`
    ecs_chunks: std.ArrayListUnmanaged(*const EcsChunkContext) = .empty,

    // Validity-bound Field & Method Inline Caches
    field_caches: [64]FieldInlineCache = [_]FieldInlineCache{.{}} ** 64,
    method_caches: [64]MethodInlineCache = [_]MethodInlineCache{.{}} ** 64,
    code_version_epoch: u64 = 1,

    globals: []TypedVal,
    global_init: []bool,
    /// Optional shared per-module global block owned by `CrossTierRegistry.globals` (zero-copy VM<->AOT globals).
    shared_globals: ?*ModuleGlobalBlock = null,
    /// Monotonic engine-wide function cell base allocated by `CrossTierRegistry` for this VM module.
    cell_base: u32 = 0,
    has_engine_cell_base: bool = false,
    hook_attached: bool = false,

    // Zero-circular-import R09 HotReloadRuntime dispatch hook & host native FFI hook
    hot_dispatch_hook: ?HotDispatchHook = null,
    host_fn_hook: ?HostFnHook = null,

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
    cur_pc: u32 = 0,
    cur_fn_idx: u32 = 0xFFFF_FFFF,
    cur_mod: ?*const bc.VerifiedModule = null,
    pgo_profiler: ?*profiler_pgo.PgoProfiler = null,
    pgo_deopt: profiler_pgo.PgoDeoptState = .{},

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
        self.hook_attached = true;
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
        self.active_byte_views.deinit(self.rt.allocator);
        self.ecs_chunks.deinit(self.rt.allocator);
        self.reg_file.deinit(self.rt.allocator);
        self.rt.allocator.free(self.globals);
        self.rt.allocator.free(self.global_init);
    }

    pub fn invalidateInlineCaches(self: *VmInstance) void {
        self.code_version_epoch +%= 1;
        if (self.code_version_epoch == 0) self.code_version_epoch = 1;
        for (&self.field_caches) |*fc| fc.invalidate();
        for (&self.method_caches) |*mc| mc.invalidate();
    }

    pub fn isKnownLiveLocalMod(self: *const VmInstance, active_mod: *const bc.VerifiedModule, addr: usize) bool {
        if (addr == @intFromPtr(self.mod) or addr == @intFromPtr(active_mod)) return true;
        for (self.owned_patch_mods.items) |opm| {
            if (@intFromPtr(opm.mod_ptr) == addr) return true;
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

    fn releaseFrameBorrows(self: *VmInstance, mark: usize) void {
        while (self.active_borrows.items.len > mark) {
            if (self.active_borrows.pop().?) |sp| {
                rt_mod.R06Runtime.spanRelease(sp);
            }
        }
    }

    fn releaseFrameByteViews(self: *VmInstance, mark: usize) void {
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
        return debug_exec.callFunction(self, function_id, arguments, limits, out_str_utf8);
    }

    pub fn callFunctionReentrant(
        self: *VmInstance,
        function_id: [32]u8,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ExecutionOutcome {
        return debug_exec.callFunctionReentrant(self, function_id, arguments, limits, out_str_utf8);
    }

    pub fn callFunctionInModuleReentrant(
        self: *VmInstance,
        target_mod: *const bc.VerifiedModule,
        target_fn_idx: u32,
        arguments: []const TypedVal,
        limits: RequestLimits,
        out_str_utf8: ?*std.ArrayListUnmanaged(u8),
    ) ExecutionOutcome {
        return debug_exec.callFunctionInModuleReentrant(self, target_mod, target_fn_idx, arguments, limits, out_str_utf8);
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
        var frame_scalars: [*]align(16) u64 = undefined;
        var frame_refs: [*]?*gc_mod.GcObject = undefined;
        var frame_tags: [*]ValTag = undefined;

        if (base_sp + aligned_count <= self.reg_file.scalars.len) {
            self.reg_file.sp = base_sp + aligned_count;
            frame_scalars = @alignCast(self.reg_file.scalars.ptr + base_sp);
            frame_refs = self.reg_file.refs.ptr + base_sp;
            frame_tags = self.reg_file.tags.ptr + base_sp;
        } else {
            overflow_node = OverflowRegFrame.alloc(self.rt.allocator, reg_count) catch {
                self.setAbort("r05-execution-abort-oom", entry_span);
                return TypedVal.undef();
            };
            using_overflow = true;
            frame_scalars = overflow_node.scalars.ptr;
            frame_refs = overflow_node.refs.ptr;
            frame_tags = overflow_node.tags.ptr;
        }

        // Zero-copy 3-plane argument transfer; only initialize non-param slots (zero exit memset!).
        const copy_res = VmRegFile.copyCallArgsIntoFrame(frame_scalars, frame_refs, frame_tags, func.param_count, call_args);
        if (copy_res.copied < reg_count) {
            @memset(frame_scalars[copy_res.copied..reg_count], 0);
            @memset(frame_tags[copy_res.copied..reg_count], .@"undefined");
        }

        var eff_mask: RefBitSet = undefined;
        var mask_ptr: *const RefBitSet = &func.predecoded.may_hold_ref;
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
                        if (hi < bc.MAX_REGS and frame_tags[hi].isManagedRef() and frame_refs[hi] != null) {
                            eff_mask.set(hi);
                        }
                    }
                }
                predecode.propagateRefClosure(func.unfused_ops, &eff_mask);
                mask_ptr = &eff_mask;
            }
        }

        const frame_idx = self.reg_file.frames.items.len;
        self.reg_file.frames.append(self.rt.allocator, .{
            .base = if (using_overflow) 0 else base_sp,
            .may_hold_ref = mask_ptr,
            .overflow = if (using_overflow) &overflow_node else null,
            .reg_count = func.reg_count,
            .is_pure_scalar_frame = is_pure_scalar,
            .is_overflow = using_overflow,
        }) catch {
            if (using_overflow) {
                overflow_node.free(self.rt.allocator);
            } else {
                // Clean any copied ref slots before releasing stack region
                for (0..copy_res.copied) |k| frame_refs[k] = null;
                self.reg_file.sp = base_sp;
            }
            self.setAbort("r05-execution-abort-oom", entry_span);
            return TypedVal.undef();
        };

        var fctx = FrameExecCtx{
            .frame = .{
                .scalars = frame_scalars,
                .refs = frame_refs,
                .tags = frame_tags,
                .len = reg_count,
                .may_hold_ref = mask_ptr,
                .is_pure_scalar = is_pure_scalar,
            },
            .frame_idx = frame_idx,
            .eff_mask = &eff_mask,
        };
        defer {
            _ = self.reg_file.frames.pop();
            VmRegFile.clearFrameRefsOnExit(fctx.frame);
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

        // Seamless DebugHook unfused fallback: attaching DebugHook ALWAYS runs the unfused 1:1 stream!
        if (self.limits.debug_hook) |dbg| {
            return debug_exec.execUnfusedDebug(self, active_mod, func, fn_idx, &fctx, dbg);
        }
        // Zero-default-overhead PGO sampler: active ONLY when explicitly attached!
        if (self.pgo_profiler) |prof| {
            return profiler_pgo.execUnfusedProfiled(self, active_mod, func, fn_idx, &fctx, prof);
        }
        if (!self.limits.use_superinstructions or self.pgo_deopt.isPinnedUnfused(active_mod, self.mod, fn_idx)) {
            return dispatch_fast.execUnfusedFrom(self, active_mod, func, &fctx, 0);
        }
        if (fctx.frame.is_pure_scalar) {
            return dispatch_fast.execFusedPureScalar(self, active_mod, func, &fctx);
        }
        return dispatch_fast.execFusedGeneralFrom(self, active_mod, func, &fctx, 0);
    }

    inline fn storeCallResult(
        self: *VmInstance,
        func: *const bc.VerifiedFunction,
        fctx: *FrameExecCtx,
        dst: u16,
        rv: TypedVal,
    ) void {
        if (rv.tag.isManagedRef() and rv.obj_ptr != null) {
            if (fctx.frame.is_pure_scalar or !fctx.frame.may_hold_ref.isSet(dst)) {
                self.reg_file.promoteSlotToRef(fctx.frame_idx, &fctx.frame, fctx.eff_mask, func, dst);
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
                if (self.fuel == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                    return .{ .ret = TypedVal.undef() };
                }
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
                return .next;
            },
            .br => return .{ .jump = @intCast(ins.imm32) },
            .cond_br => return .{ .jump = if (frame.readRaw(ins.a) != 0) @intCast(ins.imm32) else cur_pc + 1 },
            .ret => {
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                return .{ .ret = if (ins.a == 0xFFFF) TypedVal.undef() else frame.toTypedVal(ins.a) };
            },
            .call_direct, .call_method => {
                const callee_idx: u32 = @intCast(ins.imm32);
                if (op_e == .call_method and ins.b > 0) {
                    if (frame.getManagedObj(ins.a)) |recv| {
                        const mslot: usize = (cur_pc *% 31 +% callee_idx) % self.method_caches.len;
                        const eff_ver = self.effectiveCodeVersion(active_mod);
                        if (self.method_caches[mslot].lookup(eff_ver, recv.type_id, callee_idx) == null) {
                            self.method_caches[mslot].update(eff_ver, recv.type_id, callee_idx, callee_idx);
                        }
                    }
                }
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                var rv: TypedVal = TypedVal.undef();
                var hook_handled = false;
                const live_cell_opt = self.resolveLiveCellId(active_mod, callee_idx);
                const engine_cell_opt = self.resolveEngineCellId(active_mod, callee_idx);
                if (engine_cell_opt) |live_cell| {
                    if (self.hot_dispatch_hook) |hook| {
                        var stack_buf: [16]TypedVal = undefined;
                        var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                            return .{ .ret = TypedVal.undef() };
                        };
                        defer mat.deinit(self.rt.allocator);
                        const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, mat.slice, false);
                        if (hr.handled) {
                            rv = self.applyHotDispatchResult(hr, tctx.span(0));
                            hook_handled = true;
                        }
                    }
                }
                if (!hook_handled) {
                    const cargs = frame.asCallArgs(ins.a, ins.b);
                    rv = if (active_mod == self.mod)
                        self.execFunctionArgs(callee_idx, cargs)
                    else if (live_cell_opt) |base_idx| blk: {
                        if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                            break :blk self.execFunctionArgs(base_idx, cargs);
                        }
                        break :blk self.execFunctionInModuleArgs(active_mod, callee_idx, cargs);
                    } else self.execFunctionInModuleArgs(active_mod, callee_idx, cargs);
                }
                if (self.failed) return .{ .ret = TypedVal.undef() };
                if (self.exc_active) {
                    if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                    return .{ .ret = TypedVal.undef() };
                }
                self.storeCallResult(func, fctx, ins.dst, rv);
                return .{ .call_continue = cur_pc + 1 };
            },
            .call_hot => {
                const cell_id: u32 = @intCast(ins.imm32);
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                var rv: TypedVal = TypedVal.undef();
                var hook_handled = false;
                const live_cell_opt = self.resolveLiveCellId(active_mod, cell_id);
                const engine_cell_opt = self.resolveEngineCellId(active_mod, cell_id);
                if (engine_cell_opt) |live_cell| {
                    if (self.hot_dispatch_hook) |hook| {
                        var stack_buf: [16]TypedVal = undefined;
                        var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                            return .{ .ret = TypedVal.undef() };
                        };
                        defer mat.deinit(self.rt.allocator);
                        const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, mat.slice, true);
                        if (hr.handled) {
                            rv = self.applyHotDispatchResult(hr, tctx.span(0));
                            hook_handled = true;
                        }
                    }
                    if (!hook_handled) {
                        const base_idx = live_cell_opt.?;
                        if (base_idx >= self.mod.functions.len) {
                            self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r09-hot-dispatch");
                            return .{ .ret = TypedVal.undef() };
                        }
                        rv = self.execFunctionArgs(base_idx, frame.asCallArgs(ins.a, ins.b));
                    }
                } else if (active_mod != self.mod and cell_id < active_mod.functions.len) {
                    rv = self.execFunctionInModuleArgs(active_mod, cell_id, frame.asCallArgs(ins.a, ins.b));
                } else {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r09-hot-dispatch");
                    return .{ .ret = TypedVal.undef() };
                }
                if (self.failed) return .{ .ret = TypedVal.undef() };
                if (self.exc_active) {
                    if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                    return .{ .ret = TypedVal.undef() };
                }
                self.storeCallResult(func, fctx, ins.dst, rv);
                return .{ .call_continue = cur_pc + 1 };
            },
            .call_host => {
                const str_idx: usize = @intCast(ins.imm32);
                const name_u16 = active_mod.const_pool_str[str_idx];
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                if (self.host_fn_hook) |hook| {
                    var stack_buf: [16]TypedVal = undefined;
                    var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                        self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                        return .{ .ret = TypedVal.undef() };
                    };
                    defer mat.deinit(self.rt.allocator);
                    const hr = hook.call_fn(hook.ctx, self, name_u16, mat.slice);
                    if (hr.handled) {
                        const rv = self.applyHotDispatchResult(hr, tctx.span(0));
                        if (self.failed) return .{ .ret = TypedVal.undef() };
                        if (self.exc_active) {
                            if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                            return .{ .ret = TypedVal.undef() };
                        }
                        self.storeCallResult(func, fctx, ins.dst, rv);
                        return .{ .call_continue = cur_pc + 1 };
                    }
                }
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r05-host-call");
                return .{ .ret = TypedVal.undef() };
            },
            .call_vtable => {
                const vslot: u32 = @intCast(ins.imm32);
                const recv = frame.getManagedObj(ins.a) orelse {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                    return .{ .ret = TypedVal.undef() };
                };
                const eff_ver = self.effectiveCodeVersion(active_mod);
                const cache_idx: usize = (cur_pc *% 31 +% vslot) % self.method_caches.len;
                const target_fn_idx: u32 = if (self.method_caches[cache_idx].lookup(eff_ver, recv.type_id, vslot)) |cached|
                    cached
                else blk: {
                    const te = active_mod.findTypeEntry(@intCast(recv.type_id)) orelse
                        self.mod.findTypeEntry(@intCast(recv.type_id)) orelse {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                        return .{ .ret = TypedVal.undef() };
                    };
                    if (vslot >= te.vtable_fn_indices.len) {
                        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-references");
                        return .{ .ret = TypedVal.undef() };
                    }
                    const resolved = te.vtable_fn_indices[vslot];
                    if (resolved == 0xFFFFFFFF or resolved >= active_mod.functions.len) {
                        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-references");
                        return .{ .ret = TypedVal.undef() };
                    }
                    self.method_caches[cache_idx].update(eff_ver, recv.type_id, vslot, resolved);
                    break :blk resolved;
                };
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                var rv: TypedVal = TypedVal.undef();
                var hook_handled = false;
                const live_vtable_cell = self.resolveLiveCellId(active_mod, target_fn_idx);
                const engine_vtable_cell = self.resolveEngineCellId(active_mod, target_fn_idx);
                if (engine_vtable_cell) |live_cell| {
                    if (self.hot_dispatch_hook) |hook| {
                        var stack_buf: [16]TypedVal = undefined;
                        var mat = frame.materializeTypedArgs(ins.a, ins.b, &stack_buf, self.rt.allocator) catch {
                            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                            return .{ .ret = TypedVal.undef() };
                        };
                        defer mat.deinit(self.rt.allocator);
                        const hr = hook.dispatch_fn(hook.ctx, self, live_cell, null, mat.slice, false);
                        if (hr.handled) {
                            rv = self.applyHotDispatchResult(hr, tctx.span(0));
                            hook_handled = true;
                        }
                    }
                }
                if (!hook_handled) {
                    const cargs = frame.asCallArgs(ins.a, ins.b);
                    rv = if (active_mod == self.mod)
                        self.execFunctionArgs(target_fn_idx, cargs)
                    else if (live_vtable_cell) |base_idx| blk: {
                        if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1) {
                            break :blk self.execFunctionArgs(base_idx, cargs);
                        }
                        break :blk self.execFunctionInModuleArgs(active_mod, target_fn_idx, cargs);
                    } else self.execFunctionInModuleArgs(active_mod, target_fn_idx, cargs);
                }
                if (self.failed) return .{ .ret = TypedVal.undef() };
                if (self.exc_active) {
                    if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                    return .{ .ret = TypedVal.undef() };
                }
                self.storeCallResult(func, fctx, ins.dst, rv);
                return .{ .call_continue = cur_pc + 1 };
            },
            .call_indirect => {
                const cl_obj = frame.getManagedObjWithTag(ins.a, .closure) orelse {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
                    return .{ .ret = TypedVal.undef() };
                };
                if (cl_obj.kind != .closure_obj) {
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
                    return .{ .ret = TypedVal.undef() };
                }
                const cl_fn_idx: u32 = cl_obj.aux_u32;
                const has_owner_mod = cl_obj.scalars.len >= 2 and cl_obj.scalars[1] != 0;
                const cl_owner_addr: usize = if (has_owner_mod) @intCast(cl_obj.scalars[1]) else 0;
                const cl_env_obj: ?*gc_mod.GcObject = if (cl_obj.edges.len > 0) cl_obj.edges[0] else null;
                const cl_global_cid: ?u32 = if (cl_obj.scalars.len > 0 and (cl_obj.scalars[0] & 0x8000_0000) != 0) blk: {
                    const cid = @as(u32, @truncate(cl_obj.scalars[0])) & 0x7FFF_FFFF;
                    break :blk if (cid != 0x7FFF_FFFF) cid else null;
                } else null;
                const owner_is_local = has_owner_mod and self.isKnownLiveLocalMod(active_mod, cl_owner_addr);
                const local_owner_mod: ?*const bc.VerifiedModule = if (owner_is_local)
                    @ptrFromInt(cl_owner_addr)
                else
                    null;

                // Foreign / AOT closures (`scalars[1] == 0`), cross-module closures whose owner
                // module is not owned by this VmInstance (may already be unloaded!), or out-of-range
                // local indices MUST dispatch solely via CrossTierRegistry without dereferencing `cl_owner_addr`.
                if (local_owner_mod == null or cl_fn_idx >= local_owner_mod.?.functions.len) {
                    const dispatch_cid_opt: ?u32 = if (!has_owner_mod) (cl_global_cid orelse cl_fn_idx) else cl_global_cid;
                    if (dispatch_cid_opt) |dispatch_cid| {
                        if (self.hot_dispatch_hook) |hook| {
                            self.phys_ops = tctx.blk_base_phys + blk_cost;
                            self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                            var stack_buf: [16]TypedVal = undefined;
                            var mat = frame.materializeTypedArgs(ins.a + 1, ins.b, &stack_buf, self.rt.allocator) catch {
                                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                                return .{ .ret = TypedVal.undef() };
                            };
                            defer mat.deinit(self.rt.allocator);
                            const hr = hook.dispatch_fn(hook.ctx, self, dispatch_cid, cl_env_obj, mat.slice, false);
                            if (hr.handled) {
                                const rv = self.applyHotDispatchResult(hr, tctx.span(0));
                                if (self.failed) return .{ .ret = TypedVal.undef() };
                                if (self.exc_active) {
                                    if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                                    return .{ .ret = TypedVal.undef() };
                                }
                                self.storeCallResult(func, fctx, ins.dst, rv);
                                return .{ .call_continue = cur_pc + 1 };
                            }
                        }
                    }
                    self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-closures");
                    return .{ .ret = TypedVal.undef() };
                }
                const cl_owner_mod = local_owner_mod.?;
                self.phys_ops = tctx.blk_base_phys + blk_cost;
                self.cur_pc = func.predecoded.origPcAt(use_fused, cur_pc, 0);
                const expects_env = cl_owner_mod.functions[cl_fn_idx].param_count == ins.b + 1;
                var rv: TypedVal = TypedVal.undef();
                var hook_handled = false;
                const live_cl_cell = self.resolveLiveCellId(cl_owner_mod, cl_fn_idx);
                const dispatch_cl_cid: ?u32 = if (cl_owner_mod != self.mod and cl_global_cid != null)
                    cl_global_cid
                else
                    self.resolveEngineCellId(cl_owner_mod, cl_fn_idx);
                if (dispatch_cl_cid) |live_cell| {
                    if (self.hot_dispatch_hook) |hook| {
                        var stack_buf: [16]TypedVal = undefined;
                        var mat = frame.materializeTypedArgs(ins.a + 1, ins.b, &stack_buf, self.rt.allocator) catch {
                            self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                            return .{ .ret = TypedVal.undef() };
                        };
                        defer mat.deinit(self.rt.allocator);
                        const hr = hook.dispatch_fn(hook.ctx, self, live_cell, cl_env_obj, mat.slice, false);
                        if (hr.handled) {
                            rv = self.applyHotDispatchResult(hr, tctx.span(0));
                            hook_handled = true;
                        }
                    }
                }
                if (!hook_handled) {
                    const cargs = frame.asClosureCallArgs(ins.a + 1, ins.b, expects_env, cl_env_obj);
                    rv = if (cl_owner_mod == self.mod)
                        self.execFunctionArgs(cl_fn_idx, cargs)
                    else if (live_cl_cell) |base_idx| blk: {
                        if (base_idx < self.hot_slots.len and self.hot_slots[base_idx].current.code_version > 1 and
                            self.hot_slots[base_idx].current.patch_mod != cl_owner_mod)
                        {
                            break :blk self.execFunctionArgs(base_idx, cargs);
                        }
                        break :blk self.execFunctionInModuleArgs(cl_owner_mod, cl_fn_idx, cargs);
                    } else self.execFunctionInModuleArgs(cl_owner_mod, cl_fn_idx, cargs);
                }
                if (self.failed) return .{ .ret = TypedVal.undef() };
                if (self.exc_active) {
                    if (findHandlerInSlice(active_handlers, cur_pc)) |hpc| return .{ .call_continue = hpc };
                    return .{ .ret = TypedVal.undef() };
                }
                self.storeCallResult(func, fctx, ins.dst, rv);
                return .{ .call_continue = cur_pc + 1 };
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
                if (self.fuel == 0) {
                    self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
                    return .{ .ret = TypedVal.undef() };
                }
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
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
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-control");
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

    fn findHandlerInSlice(handlers: []const bc.ExceptionHandler, pc: usize) ?usize {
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
    _ = reg_file_mod;
    _ = profiler_pgo;
    _ = dispatch_macro;
    _ = dispatch_simd;
}
