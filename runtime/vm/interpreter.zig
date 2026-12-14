// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const types = @import("types.zig");
const patch_mgr = @import("patch-manager.zig");
const super_mod = @import("superinstructions.zig");
const dispatch_numeric = @import("dispatch-numeric.zig");
const dispatch_objects = @import("dispatch-objects.zig");
const dispatch_collections = @import("dispatch-collections.zig");
const dispatch_scratch_vec = @import("dispatch-scratch-vec.zig");

pub const DEFAULT_REG_STACK_SLOTS = types.DEFAULT_REG_STACK_SLOTS;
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
const DebugPauseEvent = types.DebugPauseEvent;
const RequestLimits = types.RequestLimits;
const ExecutionOutcome = types.ExecutionOutcome;
const FieldInlineCache = types.FieldInlineCache;
const MethodInlineCache = types.MethodInlineCache;
const OverflowRegFrame = types.OverflowRegFrame;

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
    base_call_stack_len: usize = 0,
    cur_frame_pushed: bool = false,
    call_stack: [64]u32 = [_]u32{0} ** 64,
    call_stack_pcs: [64]u32 = [_]u32{0} ** 64,
    call_stack_mods: [64]?*const bc.VerifiedModule = [_]?*const bc.VerifiedModule{null} ** 64,
    alloc_counter: u32 = 0,

    // Contiguous register stack (zero per-call heap allocation) + rare overflow chain
    reg_stack: []TypedVal,
    sp: usize = 0,
    overflow_frame_top: ?*OverflowRegFrame = null,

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

    pub fn resolveLiveCellId(self: *const VmInstance, active_mod: *const bc.VerifiedModule, local_idx: u32) ?u32 {
        if (active_mod == self.mod) {
            return local_idx;
        }
        if (local_idx >= active_mod.functions.len) return null;
        return self.mod.findFunctionIndex(active_mod.functions[local_idx].function_id);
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


    pub fn registerFunctionContract(self: *VmInstance, fn_idx: u32, contract: PatchContract) HotPatchError!void {
        return patch_mgr.registerFunctionContract(self, fn_idx, contract);
    }
    pub fn registerFunctionSignature(self: *VmInstance, fn_idx: u32, sig_hash: []const u8) HotPatchError!void {
        return patch_mgr.registerFunctionSignature(self, fn_idx, sig_hash);
    }
    pub fn reclaimRetiredPatches(self: *VmInstance) u64 {
        return patch_mgr.reclaimRetiredPatches(self);
    }
    pub fn patchFunctionBytecode(
        self: *VmInstance,
        fn_idx: u32,
        patch_bytes: []const u8,
        patch_fn_idx: u32,
        contract: PatchContract,
    ) HotPatchError!u64 {
        return patch_mgr.patchFunctionBytecode(self, fn_idx, patch_bytes, patch_fn_idx, contract);
    }
    pub fn patchFunctionNative(
        self: *VmInstance,
        fn_idx: u32,
        dll_path: []const u8,
        export_symbol: []const u8,
        contract: PatchContract,
        expected_dll_sha256: ?[]const u8,
    ) HotPatchError!u64 {
        return patch_mgr.patchFunctionNative(self, fn_idx, dll_path, export_symbol, contract, expected_dll_sha256);
    }
    pub fn rollbackFunction(self: *VmInstance, fn_idx: u32) HotPatchError!u64 {
        return patch_mgr.rollbackFunction(self, fn_idx);
    }
    pub fn applyHotDispatchResult(self: *VmInstance, res: HotDispatchResult, span: bc.SourceSpan) TypedVal {
        return patch_mgr.applyHotDispatchResult(self, res, span);
    }
    pub fn execFunction(self: *VmInstance, fn_idx: u32, args: []const TypedVal) TypedVal {
        return patch_mgr.execFunction(self, fn_idx, args);
    }

    pub fn resetRequestBudget(self: *VmInstance, limits: RequestLimits) void {
        self.limits = limits;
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
        const fn_idx = self.mod.findFunctionIndex(function_id) orelse {
            return .{ .status = .invalid_request, .code = "r05-request-function", .fuel_remaining = limits.semantic_fuel };
        };
        if (arguments.len != self.mod.functions[fn_idx].param_count) {
            return .{ .status = .invalid_request, .code = "r05-request-arity", .fuel_remaining = limits.semantic_fuel };
        }
        self.resetRequestBudget(limits);
        const t0 = self.rt.trace.beginScope();
        defer self.rt.trace.endScope(t0, "vm", "vm_call", @intCast(fn_idx));

        const gc_before = self.rt.gc.next_id;
        const rv = self.execFunction(fn_idx, arguments);
        const gc_delta = self.rt.gc.next_id -| gc_before;
        if (self.failed) {
            var out = self.fail_outcome;
            out.gc_alloc_delta = gc_delta;
            return out;
        }
        if (self.exc_active) {
            return .{
                .status = .managed_exception,
                .value = self.exc_val,
                .code = "r01-e-uncaught",
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
                .gc_alloc_delta = gc_delta,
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
            .gc_alloc_delta = gc_delta,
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
        const saved_base_stack = self.base_call_stack_len;
        self.base_call_stack_len = self.call_stack_len;
        self.failed = false;
        self.fail_outcome = .{ .status = .ok };
        self.exc_active = false;
        self.exc_val = TypedVal.undef();
        defer {
            self.base_call_stack_len = saved_base_stack;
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
        const saved_base_stack = self.base_call_stack_len;
        if (!was_reentrant) {
            self.base_call_stack_len = 0;
            self.resetRequestBudget(limits);
        } else {
            self.base_call_stack_len = self.call_stack_len;
            self.failed = false;
            self.fail_outcome = .{ .status = .ok };
            self.exc_active = false;
            self.exc_val = TypedVal.undef();
        }
        defer if (was_reentrant) {
            self.base_call_stack_len = saved_base_stack;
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

    pub fn asNumF64(v: TypedVal) f64 {
        return v.asF64();
    }

    fn captureTrapFrames(self: *const VmInstance, outcome: *ExecutionOutcome) void {
        var count: usize = 0;
        const max_f = outcome.trap_frames.len;
        const base = @min(self.base_call_stack_len, self.call_stack_len);
        const top_pushed = self.cur_frame_pushed and self.call_stack_len > base;
        if (self.cur_fn_idx != 0xFFFF_FFFF and count < max_f) {
            const top_mod = if (top_pushed and self.call_stack_mods[self.call_stack_len - 1] != null)
                self.call_stack_mods[self.call_stack_len - 1]
            else
                (self.cur_mod orelse self.mod);
            outcome.trap_frames[count] = .{
                .fn_idx = self.cur_fn_idx,
                .pc = self.cur_pc,
                .mod = top_mod,
            };
            count += 1;
        }
        var idx: usize = if (top_pushed) self.call_stack_len - 1 else self.call_stack_len;
        while (idx > base and count < max_f) {
            idx -= 1;
            outcome.trap_frames[count] = .{
                .fn_idx = self.call_stack[idx],
                .pc = self.call_stack_pcs[idx],
                .mod = self.call_stack_mods[idx] orelse self.mod,
            };
            count += 1;
        }
        outcome.trap_frame_count = @intCast(count);
    }

    pub fn setTrap(self: *VmInstance, code: []const u8, rule: []const u8, span: bc.SourceSpan) void {
        if (!self.failed) {
            self.failed = true;
            self.fail_outcome = .{
                .status = .trap,
                .code = code,
                .rule_id = rule,
                .source_start = span.start,
                .source_end = span.end,
                .fail_pc = self.cur_pc,
                .fail_fn_idx = self.cur_fn_idx,
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
            self.captureTrapFrames(&self.fail_outcome);
        }
    }

    pub fn setAbort(self: *VmInstance, code: []const u8, span: bc.SourceSpan) void {
        if (!self.failed) {
            self.failed = true;
            self.fail_outcome = .{
                .status = .execution_abort,
                .code = code,
                .source_start = span.start,
                .source_end = span.end,
                .fail_pc = self.cur_pc,
                .fail_fn_idx = self.cur_fn_idx,
                .fuel_remaining = self.fuel,
                .fuel_consumed = self.fuel_consumed,
                .instructions_executed = self.phys_ops,
            };
            self.captureTrapFrames(&self.fail_outcome);
        }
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

    pub fn recordDebugPause(self: *VmInstance, hook: *DebugHook, fn_idx: u32, pc: u32, span: bc.SourceSpan, regs: []const TypedVal) void {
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


    pub fn formatValToString(self: *VmInstance, v: TypedVal, span: bc.SourceSpan) TypedVal {
        if (v.tag == .string and v.obj_ptr != null) return v;
        const obj = self.rt.formatValToStringObj(v.toTsfgVal()) catch {
            self.setAbort("r05-execution-abort-oom", span);
            return TypedVal.undef();
        };
        return TypedVal.fromStringObj(obj);
    }


    pub fn execFunctionInModule(self: *VmInstance, active_mod: *const bc.VerifiedModule, fn_idx: u32, args: []const TypedVal) TypedVal {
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

        // Frame-scoped Span/ReadSpan & ByteReader/ByteWriter cleanup: ALWAYS runs on return, exception unwind, AND trap!
        const borrow_mark = self.active_borrows.items.len;
        const byte_view_mark = self.active_byte_views.items.len;
        defer self.releaseFrameBorrows(borrow_mark);
        defer self.releaseFrameByteViews(byte_view_mark);

        for (0..@min(args.len, func.param_count)) |i| regs[i] = args[i];

        // Seamless DebugHook unfused fallback: attaching DebugHook ALWAYS runs the unfused 1:1 stream!
        var use_fused = self.limits.use_superinstructions and self.limits.debug_hook == null;
        var ops = if (use_fused) func.predecoded.fused_stream else func.predecoded.unfused_stream;
        var active_handlers = if (use_fused) func.predecoded.fused_handlers else func.handlers;
        var pc: usize = 0;

        while (pc < ops.len) {
            if (self.failed) return TypedVal.undef();
            self.cur_pc = if (use_fused) func.predecoded.cold.origPcAt(pc) else @intCast(pc);
            const ins = ops[pc];
            if (self.limits.debug_hook) |dbg| {
                const dbg_span = func.cold_spans[pc];
                if (dbg.matches(fn_idx, @intCast(pc), dbg_span)) {
                    self.recordDebugPause(dbg, fn_idx, @intCast(pc), dbg_span, regs);
                }
            }
            const phys_cost: u64 = ins.phys_cost;
            if (self.phys_ops + phys_cost > self.limits.physical_instructions) {
                if (use_fused and phys_cost > 1) {
                    const orig_pc: usize = func.predecoded.cold.origPcAt(pc);
                    use_fused = false;
                    ops = func.predecoded.unfused_stream;
                    active_handlers = func.handlers;
                    pc = orig_pc;
                    continue;
                }
                self.setAbort("r05-execution-abort-budget", func.predecoded.spanAt(use_fused, pc, 0));
                return TypedVal.undef();
            }

            const op_e: Op = @enumFromInt(ins.op);
            if (ins.op >= 200) {
                if (super_mod.execSuperOp(self, active_mod, func, regs, ins, op_e, &pc)) |ret| return ret;
                continue;
            }
            self.phys_ops += 1;

            switch (op_e) {
                .nop => {
                    pc += 1;
                },
                .fuel => {
                    if (self.fuel == 0) {
                        self.setTrap("r01-t-fuel", "r01-fuel", func.predecoded.spanAt(use_fused, pc, 0));
                        return TypedVal.undef();
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    self.rt.total_fuel_consumed +|= 1;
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
                .call_direct, .call_method => {
                    const span = func.predecoded.spanAt(use_fused, pc, 0);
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
                        if (findHandlerInSlice(active_handlers, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .call_hot => {
                    const span = func.predecoded.spanAt(use_fused, pc, 0);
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
                        if (findHandlerInSlice(active_handlers, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .call_host => {
                    const span = func.predecoded.spanAt(use_fused, pc, 0);
                    const str_idx: usize = @intCast(ins.imm32);
                    const name_u16 = active_mod.const_pool_str[str_idx];
                    const slice = regs[ins.a .. ins.a + ins.b];
                    if (self.host_fn_hook) |hook| {
                        const hr = hook.call_fn(hook.ctx, self, name_u16, slice);
                        if (hr.handled) {
                            const rv = self.applyHotDispatchResult(hr, span);
                            if (self.failed) return TypedVal.undef();
                            if (self.exc_active) {
                                if (findHandlerInSlice(active_handlers, pc)) |hpc| {
                                    pc = hpc;
                                    continue;
                                }
                                return TypedVal.undef();
                            }
                            regs[ins.dst] = rv;
                            pc += 1;
                            continue;
                        }
                    }
                    self.setTrap("r01-t-invalid-handle", "r05-host-call", span);
                    return TypedVal.undef();
                },
                .call_vtable => {
                    const span = func.predecoded.spanAt(use_fused, pc, 0);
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
                        if (findHandlerInSlice(active_handlers, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .call_indirect => {
                    const span = func.predecoded.spanAt(use_fused, pc, 0);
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
                                        if (findHandlerInSlice(active_handlers, pc)) |hpc| {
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
                        if (findHandlerInSlice(active_handlers, pc)) |hpc| {
                            pc = hpc;
                            continue;
                        }
                        return TypedVal.undef();
                    }
                    regs[ins.dst] = rv;
                    pc += 1;
                },
                .throw_exc => {
                    self.exc_active = true;
                    self.exc_val = regs[ins.a];
                    if (findHandlerInSlice(active_handlers, pc)) |hpc| {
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
                    const span = func.predecoded.spanAt(use_fused, pc, 0);
                    const cap_id: u32 = @bitCast(ins.imm32);
                    if (self.fuel == 0) {
                        self.setTrap("r01-t-fuel", "r01-fuel", span);
                        return TypedVal.undef();
                    }
                    self.fuel -= 1;
                    self.fuel_consumed += 1;
                    self.rt.total_fuel_consumed +|= 1;
                    const res = self.caps.invoke(cap_id, regs[ins.a].asI32(), regs[ins.b].asI32()) catch {
                        self.setTrap("r05-capability-denied", "r05-capabilities", span);
                        return TypedVal.undef();
                    };
                    regs[ins.dst] = TypedVal.fromI32(@truncate(res));
                    pc += 1;
                },
                .gc_safepoint => {
                    self.maybeGcSafepoint(true, func.predecoded.spanAt(use_fused, pc, 0));
                    pc += 1;
                },
                .unreachable_trap => {
                    self.setTrap("r01-t-invalid-handle", "r01-control", func.predecoded.spanAt(use_fused, pc, 0));
                    return TypedVal.undef();
                },
                .global_get, .global_set, .new_obj, .new_obj_dyn, .clone_obj, .field_get, .field_set, .make_closure, .array_new, .array_len, .array_get, .array_set, .array_push, .array_pop, .span_new, .span_mut_new, .span_set, .span_release, .assert_non_null, .array_resize, .get_type_id, .mark_uninit, .mark_init, .check_init, .ecs_col_get, .ecs_col_set => {
                    if (dispatch_objects.execObjectOp(self, active_mod, regs, ins, op_e, func.predecoded.spanAt(use_fused, pc, 0), &pc)) |ret| return ret;
                },
                .const_str, .str_len, .str_concat, .str_slice, .str_char_code_at, .str_view, .str_view_len, .str_view_byte_at, .collection_entries, .str_to_string, .str_to_case, .console_log, .typeof_op, .instanceof_op, .env_new, .env_get, .env_set, .map_new, .map_get, .map_set, .map_has, .map_delete, .map_size, .set_new, .set_add, .set_has, .set_delete, .set_size => {
                    if (dispatch_collections.execCollectionOp(self, active_mod, regs, ins, op_e, func.predecoded.spanAt(use_fused, pc, 0), &pc)) |ret| return ret;
                },
                .scratch_mark, .scratch_rewind, .scratch_alloc_span, .scratch_alloc_read_span, .scratch_span_len, .scratch_span_get, .scratch_span_set, .vec_op, .vec_field_get, .byte_view_new, .byte_view_release, .byte_op, .scratch_write => {
                    if (dispatch_scratch_vec.execScratchVecOp(self, regs, ins, op_e, func.predecoded.spanAt(use_fused, pc, 0), &pc)) |ret| return ret;
                },
                else => {
                    if (dispatch_numeric.execNumericOp(self, active_mod, regs, ins, op_e, func.predecoded.spanAt(use_fused, pc, 0), &pc)) |ret| return ret;
                },
            }
        }

        return TypedVal.undef();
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
