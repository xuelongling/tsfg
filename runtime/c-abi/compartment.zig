// SPDX-License-Identifier: MIT
//! Multi-Tenant UGC / Mod Capability Isolation Compartment (Spec Ch.5, `tsfg.abi 1.4.0`).
//! Each `Compartment` owns a physically isolated `R06Runtime` / `GenGc` heap, per-frame
//! semantic fuel and call-depth budgets, host-function and ECS read/write allow-lists,
//! ADR-0017 instant tripwire skipping user `catch`/`finally`, pending-buffer discard and
//! optional rollback hooks (wired to `SnapshotRing` tokens), and O(1) bulk heap teardown.

const std = @import("std");
const bytecode = @import("../tsfg-bytecode.zig");
const verifier = @import("../bytecode/verifier.zig");
const vm = @import("../tsfg-vm.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const c_eng = @import("engine.zig");

const TsfgEngine = c_eng.TsfgEngine;
const TsfgVal = c_eng.TsfgVal;
const TsfgHotNativeFn = c_eng.TsfgHotNativeFn;

pub const CAP_DENIED_CODE: []const u8 = verifier.CAP_DENIED_CODE;
pub const DEFAULT_MAX_HEAP_BYTES: usize = 1 * 1024 * 1024;
pub const DEFAULT_ARENA_BYTES: usize = 65536;
pub const DEFAULT_FRAME_FUEL_LIMIT: u64 = 100_000;
pub const DEFAULT_MAX_CALL_DEPTH: u32 = 64;

pub const CompartmentState = enum(u32) {
    active = 0,
    faulted = 1,
    unloaded = 2,
};

pub const DiscardPendingFn = *const fn (user_data: ?*anyopaque) callconv(.c) void;
pub const RollbackFn = *const fn (user_data: ?*anyopaque, rollback_token: u64) callconv(.c) void;
pub const FaultCallbackFn = *const fn (
    user_data: ?*anyopaque,
    trap_code: i32,
    reason_utf8: [*]const u8,
    reason_len: usize,
    line: u32,
    column: u32,
) callconv(.c) void;

pub const CompartmentPolicyConfig = struct {
    max_heap_bytes: usize = DEFAULT_MAX_HEAP_BYTES,
    arena_bytes: usize = DEFAULT_ARENA_BYTES,
    frame_fuel_limit: u64 = DEFAULT_FRAME_FUEL_LIMIT,
    max_call_depth: u32 = DEFAULT_MAX_CALL_DEPTH,
    allowed_host_fns: []const []const u8 = &.{},
    allowed_ecs_read: []const u32 = &.{},
    allowed_ecs_write: []const u32 = &.{},
    max_consecutive_faults: u32 = 0,
    callback_user_data: ?*anyopaque = null,
    discard_pending_fn: ?DiscardPendingFn = null,
    rollback_fn: ?RollbackFn = null,
    fault_callback_fn: ?FaultCallbackFn = null,
    mod_name: []const u8 = "",
    mod_pubkey_fingerprint: []const u8 = "",
};

pub const CompartmentStatsSnapshot = struct {
    state: CompartmentState,
    is_tripped: bool,
    fault_count: u32,
    last_trap_code: i32,
    last_trap_line: u32,
    last_trap_column: u32,
    loaded_modules: u32,
    fuel_remaining: u64,
    total_fuel_used: u64,
    heap_live_bytes: usize,
    heap_peak_bytes: usize,
    max_heap_bytes: usize,
    rollback_count: u64,
    discard_count: u64,
    denied_cap_count: u64,
    last_reason: [128]u8,
};

pub const CallI32Result = struct {
    status: i32,
    value: i32,
};

pub const CompartmentModule = struct {
    comp: *Compartment,
    mod: *bytecode.VerifiedModule,
    inst: *vm.VmInstance,
};

pub const CompartmentError = error{
    InvalidArgument,
    CompartmentFaulted,
    CompartmentUnloaded,
    CapabilityDenied,
    CrossCompartmentManagedRef,
    OutOfMemory,
};

const EcsIdSet = struct {
    low_mask: u64 = 0,
    sorted_ids: []u32 = &.{},
    unique_len: usize = 0,

    fn init(allocator: std.mem.Allocator, raw_ids: []const u32) error{OutOfMemory}!EcsIdSet {
        if (raw_ids.len == 0) return .{};
        const copy = try allocator.alloc(u32, raw_ids.len);
        @memcpy(copy, raw_ids);
        std.mem.sort(u32, copy, {}, comptime std.sort.asc(u32));
        var unique_len: usize = 0;
        var mask: u64 = 0;
        for (copy) |cid| {
            if (unique_len == 0 or copy[unique_len - 1] != cid) {
                copy[unique_len] = cid;
                unique_len += 1;
            }
            if (cid < 64) mask |= (@as(u64, 1) << @intCast(cid));
        }
        return .{ .low_mask = mask, .sorted_ids = copy, .unique_len = unique_len };
    }

    fn deinit(self: *EcsIdSet, allocator: std.mem.Allocator) void {
        if (self.sorted_ids.len > 0) allocator.free(self.sorted_ids);
        self.* = .{};
    }

    pub inline fn contains(self: *const EcsIdSet, comp_id: u32) bool {
        if (comp_id < 64) return (self.low_mask & (@as(u64, 1) << @intCast(comp_id))) != 0;
        var lo: usize = 0;
        var hi: usize = self.unique_len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.sorted_ids[mid];
            if (v == comp_id) return true;
            if (v < comp_id) lo = mid + 1 else hi = mid;
        }
        return false;
    }
};

fn copyTrunc(dst: []u8, src: []const u8) usize {
    const n = @min(src.len, dst.len - 1);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
    return n;
}

pub const Compartment = struct {
    allocator: std.mem.Allocator,
    parent_engine: *TsfgEngine,
    state: CompartmentState = .active,
    tripped: bool = false,
    pending_unload: bool = false,
    pending_destroy: bool = false,
    ecs_allow_all: bool = false,
    active_call_depth: u32 = 0,
    fault_count: u32 = 0,
    max_consecutive_faults: u32 = 0,

    max_heap_bytes: usize,
    arena_bytes: usize,
    frame_fuel_limit: u64,
    max_call_depth: u32,
    fuel_remaining: u64,
    total_fuel_used: u64 = 0,
    heap_peak_bytes: usize = 0,
    rollback_count: u64 = 0,
    discard_count: u64 = 0,
    denied_cap_count: u64 = 0,
    rollback_token: u64 = 0,

    callback_user_data: ?*anyopaque = null,
    discard_pending_fn: ?DiscardPendingFn = null,
    rollback_fn: ?RollbackFn = null,
    fault_callback_fn: ?FaultCallbackFn = null,

    allowed_host_fns: [][]u8 = &.{},
    allowed_host_views: [][]const u8 = &.{},
    ecs_read: EcsIdSet = .{},
    ecs_write: EcsIdSet = .{},
    mod_name: []u8 = &.{},
    mod_pubkey_fingerprint: []u8 = &.{},

    /// Isolated per-compartment `R06Runtime` / `GenGc` (set to `null` in O(1) on unload/destroy).
    rt: ?*core_rt.R06Runtime = null,
    modules: std.ArrayListUnmanaged(*CompartmentModule) = .empty,
    local_host_fns: std.StringHashMapUnmanaged(TsfgHotNativeFn) = .empty,
    cap_trampolines: std.ArrayListUnmanaged(*CapTrampolineCtx) = .empty,

    last_trap_code: i32 = c_eng.TRAP_NONE,
    last_trap_line: u32 = 0,
    last_trap_column: u32 = 0,
    last_reason_buf: [128]u8 = [_]u8{0} ** 128,
    last_reason_len: usize = 0,
    last_error_buf: [256]u8 = [_]u8{0} ** 256,
    last_error_len: usize = 0,

    pub fn create(eng: *TsfgEngine, cfg: CompartmentPolicyConfig) !*Compartment {
        const alloc = eng.allocator;
        const eff_heap = if (cfg.max_heap_bytes == 0) DEFAULT_MAX_HEAP_BYTES else cfg.max_heap_bytes;
        const eff_arena = if (cfg.arena_bytes == 0) DEFAULT_ARENA_BYTES else cfg.arena_bytes;
        const eff_fuel = if (cfg.frame_fuel_limit == 0) DEFAULT_FRAME_FUEL_LIMIT else cfg.frame_fuel_limit;
        const eff_depth = if (cfg.max_call_depth == 0) DEFAULT_MAX_CALL_DEPTH else cfg.max_call_depth;

        const comp = try alloc.create(Compartment);
        errdefer alloc.destroy(comp);

        comp.* = .{
            .allocator = alloc,
            .parent_engine = eng,
            .max_heap_bytes = eff_heap,
            .arena_bytes = eff_arena,
            .frame_fuel_limit = eff_fuel,
            .max_call_depth = eff_depth,
            .fuel_remaining = eff_fuel,
            .max_consecutive_faults = cfg.max_consecutive_faults,
            .callback_user_data = cfg.callback_user_data,
            .discard_pending_fn = cfg.discard_pending_fn,
            .rollback_fn = cfg.rollback_fn,
            .fault_callback_fn = cfg.fault_callback_fn,
        };
        errdefer comp.freePolicyAndState();

        // Duplicate host function allow-list (zero aliasing to caller buffers).
        if (cfg.allowed_host_fns.len > 0) {
            const owned_names = try alloc.alloc([]u8, cfg.allowed_host_fns.len);
            var copied: usize = 0;
            errdefer {
                for (owned_names[0..copied]) |s| alloc.free(s);
                alloc.free(owned_names);
            }
            const views = try alloc.alloc([]const u8, cfg.allowed_host_fns.len);
            errdefer alloc.free(views);
            for (cfg.allowed_host_fns, 0..) |fn_name, i| {
                owned_names[i] = try alloc.dupe(u8, fn_name);
                views[i] = owned_names[i];
                copied += 1;
            }
            comp.allowed_host_fns = owned_names;
            comp.allowed_host_views = views;
        }

        comp.ecs_read = try EcsIdSet.init(alloc, cfg.allowed_ecs_read);
        comp.ecs_write = try EcsIdSet.init(alloc, cfg.allowed_ecs_write);
        if (cfg.mod_name.len > 0) comp.mod_name = try alloc.dupe(u8, cfg.mod_name);
        if (cfg.mod_pubkey_fingerprint.len > 0) comp.mod_pubkey_fingerprint = try alloc.dupe(u8, cfg.mod_pubkey_fingerprint);

        // Physically isolated `R06Runtime` + `GenGc` with ZERO shared nursery/old heap with `eng.rt`.
        const comp_rt = try core_rt.R06Runtime.create(alloc, eff_heap, eff_arena);
        errdefer comp_rt.destroy();
        comp_rt.log_callback = eng.rt.log_callback;
        comp_rt.log_user_data = eng.rt.log_user_data;
        comp_rt.log_engine_handle = eng;

        // Populate isolated `CapabilityTable` strictly with parent grants permitted by `allowed_host_fns`,
        // wrapped in a trip-checking trampoline so `Op.host_call` fails closed on compartment trip.
        for (eng.rt.capabilities.grants.items) |g| {
            if (comp.isHostFnAllowed(g.name)) {
                const tramp = try alloc.create(CapTrampolineCtx);
                errdefer alloc.destroy(tramp);
                tramp.* = .{ .comp = comp, .orig_ctx = g.ctx, .orig_cb = g.callback };
                try comp.cap_trampolines.append(alloc, tramp);
                try comp_rt.capabilities.grantWithTripCheck(
                    g.id,
                    g.name,
                    tramp,
                    &capTrampolineCb,
                    tramp,
                    &capTrampolineCheck,
                );
            }
        }
        comp.rt = comp_rt;

        try eng.compartments.append(alloc, comp);
        eng.compartment_destroy_fn = &destroyOpaque;
        return comp;
    }

    const CapTrampolineCtx = struct {
        comp: *Compartment,
        orig_ctx: *anyopaque,
        orig_cb: core_rt.HostCallbackFn,
    };

    fn capTrampolineCheck(ctx: *anyopaque) bool {
        const t: *const CapTrampolineCtx = @ptrCast(@alignCast(ctx));
        return t.comp.tripped or t.comp.state != .active;
    }

    fn capTrampolineCb(ctx: *anyopaque, arg0: i64, arg1: i64) i64 {
        const t: *const CapTrampolineCtx = @ptrCast(@alignCast(ctx));
        if (t.comp.tripped or t.comp.state != .active) return 0;
        const ret = t.orig_cb(t.orig_ctx, arg0, arg1);
        if (t.comp.tripped or t.comp.state != .active) return 0;
        return ret;
    }

    fn destroyOpaque(ptr: *anyopaque) void {
        const comp: *Compartment = @ptrCast(@alignCast(ptr));
        comp.destroyUnregistered();
    }

    fn freePolicyAndState(self: *Compartment) void {
        const alloc = self.allocator;
        for (self.allowed_host_fns) |s| alloc.free(s);
        if (self.allowed_host_fns.len > 0) alloc.free(self.allowed_host_fns);
        if (self.allowed_host_views.len > 0) alloc.free(self.allowed_host_views);
        self.allowed_host_fns = &.{};
        self.allowed_host_views = &.{};
        self.ecs_read.deinit(alloc);
        self.ecs_write.deinit(alloc);
        if (self.mod_name.len > 0) alloc.free(self.mod_name);
        if (self.mod_pubkey_fingerprint.len > 0) alloc.free(self.mod_pubkey_fingerprint);
        self.mod_name = &.{};
        self.mod_pubkey_fingerprint = &.{};
        var hfn_it = self.local_host_fns.keyIterator();
        while (hfn_it.next()) |kp| alloc.free(kp.*);
        self.local_host_fns.deinit(alloc);
        self.local_host_fns = .empty;
        for (self.cap_trampolines.items) |t| alloc.destroy(t);
        self.cap_trampolines.deinit(alloc);
        self.cap_trampolines = .empty;
    }

    /// O(1) bulk heap teardown: destroys every VM instance, verified module, and the entire
    /// isolated `R06Runtime` / `GenGc` chunk pool in one pass with zero full-heap scanning.
    /// If invoked re-entrantly from inside an active compartment call, teardown is deferred
    /// until the outermost call unwinds so no active VM frame experiences use-after-free.
    pub fn unload(self: *Compartment) void {
        if (self.state == .unloaded) return;
        if (self.active_call_depth > 0) {
            self.pending_unload = true;
            return;
        }
        self.pending_unload = false;
        const alloc = self.allocator;
        if (self.rt) |comp_rt| {
            self.heap_peak_bytes = @max(self.heap_peak_bytes, comp_rt.gc.stats.live_bytes);
        }
        for (self.modules.items) |cm| {
            cm.inst.destroy();
            cm.mod.deinit();
            alloc.destroy(cm.mod);
            alloc.destroy(cm);
        }
        self.modules.deinit(alloc);
        self.modules = .empty;
        if (self.rt) |comp_rt| {
            comp_rt.destroy();
            self.rt = null;
        }
        self.state = .unloaded;
    }

    fn finalizeDestroy(self: *Compartment) void {
        const alloc = self.allocator;
        self.unload();
        self.freePolicyAndState();
        alloc.destroy(self);
    }

    fn destroyUnregistered(self: *Compartment) void {
        self.tripped = true;
        self.pending_destroy = true;
        if (self.active_call_depth > 0) {
            self.pending_unload = true;
            return;
        }
        self.pending_destroy = false;
        self.finalizeDestroy();
    }

    pub fn destroy(self: *Compartment) void {
        const eng = self.parent_engine;
        var i: usize = 0;
        while (i < eng.compartments.items.len) {
            if (eng.compartments.items[i] == @as(*anyopaque, self)) {
                _ = eng.compartments.swapRemove(i);
            } else {
                i += 1;
            }
        }
        self.destroyUnregistered();
    }

    pub fn isHostFnAllowed(self: *const Compartment, name: []const u8) bool {
        for (self.allowed_host_views) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }

    pub inline fn checkEcsAccess(self: *const Compartment, comp_id: u32, is_write: bool) bool {
        if (self.state != .active) return false;
        return if (is_write) self.ecs_write.contains(comp_id) else self.ecs_read.contains(comp_id);
    }

    pub fn enforceEcsAccess(self: *Compartment, comp_id: u32, is_write: bool) bool {
        if (self.checkEcsAccess(comp_id, is_write)) return true;
        self.denied_cap_count += 1;
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s}: ecs {s} denied for component {d}", .{
            CAP_DENIED_CODE,
            if (is_write) "write" else "read",
            comp_id,
        }) catch CAP_DENIED_CODE;
        self.setLastError(msg);
        self.trip(c_eng.TRAP_CAPABILITY_DENIED, msg, 0, 0);
        return false;
    }

    pub fn setLastError(self: *Compartment, msg: []const u8) void {
        self.last_error_len = copyTrunc(&self.last_error_buf, msg);
    }

    pub fn lastError(self: *const Compartment) []const u8 {
        return self.last_error_buf[0..self.last_error_len];
    }

    pub fn lastReason(self: *const Compartment) []const u8 {
        return self.last_reason_buf[0..self.last_reason_len];
    }

    pub fn setRollbackToken(self: *Compartment, token: u64) void {
        self.rollback_token = token;
    }

    /// Resets per-frame fuel budget and scratch arena cursor for an active compartment.
    /// Faulted/unloaded compartments stay fail-closed.
    pub fn resetFrame(self: *Compartment) bool {
        if (self.state != .active or self.tripped) return false;
        const comp_rt = self.rt orelse return false;
        self.fuel_remaining = self.frame_fuel_limit;
        comp_rt.arena.reset();
        self.heap_peak_bytes = @max(self.heap_peak_bytes, comp_rt.gc.stats.live_bytes);
        return true;
    }

    /// ADR-0017 instant tripwire:
    /// - Marks compartment tripped and transitions `.active -> .faulted` (or `.unloaded` if threshold hit)
    /// - Atomically discards pending `CommandBuffer`/`EventWriter` outputs via host hook
    /// - Invokes optional rollback hook with the active `SnapshotRing` token
    /// - Invokes optional fault telemetry callback
    /// Idempotent when already tripped within the same fault transition.
    pub fn trip(self: *Compartment, trap_code: i32, reason: []const u8, line: u32, column: u32) void {
        if (self.tripped) return;
        const eff_code = if (trap_code == c_eng.TRAP_NONE) c_eng.TRAP_INVALID_HANDLE else trap_code;
        const eff_reason = if (reason.len > 0) reason else c_eng.trapCodeToName(eff_code);
        self.tripped = true;
        self.fault_count +|= 1;
        self.last_trap_code = eff_code;
        self.last_trap_line = line;
        self.last_trap_column = column;
        self.last_reason_len = copyTrunc(&self.last_reason_buf, eff_reason);
        self.setLastError(eff_reason);

        if (self.state == .active) self.state = .faulted;

        // Release any active scratch arena state once quiescent (or record peak live bytes).
        if (self.rt) |comp_rt| {
            self.heap_peak_bytes = @max(self.heap_peak_bytes, comp_rt.gc.stats.live_bytes);
            if (self.active_call_depth == 0) comp_rt.arena.reset();
        }

        // Guard callbacks so re-entrant unload()/destroy() defers teardown until callbacks unwind.
        self.enterCall();
        defer self.leaveCall();

        // Discard pending uncommitted side effects (CommandBuffer / EventWriter).
        if (self.discard_pending_fn) |discard_fn| {
            self.discard_count += 1;
            discard_fn(self.callback_user_data);
        }

        // Invoke optional rollback callback wired to Wave 3 `SnapshotRing` token.
        if (self.rollback_fn) |rb_fn| {
            self.rollback_count += 1;
            rb_fn(self.callback_user_data, self.rollback_token);
        }

        if (self.fault_callback_fn) |fcb| {
            fcb(
                self.callback_user_data,
                eff_code,
                &self.last_reason_buf,
                self.last_reason_len,
                line,
                column,
            );
        }

        if (self.max_consecutive_faults > 0 and self.fault_count >= self.max_consecutive_faults) {
            self.unload();
        }
    }

    inline fn enterCall(self: *Compartment) void {
        self.active_call_depth += 1;
    }

    inline fn leaveCall(self: *Compartment) void {
        self.active_call_depth -= 1;
        if (self.active_call_depth == 0) {
            if (self.tripped) {
                if (self.rt) |comp_rt| comp_rt.arena.reset();
            }
            if (self.pending_destroy) {
                self.pending_destroy = false;
                self.finalizeDestroy();
                return;
            }
            if (self.pending_unload) self.unload();
        }
    }

    pub fn registerLocalHostFn(self: *Compartment, name: []const u8, fn_ptr: ?TsfgHotNativeFn) i32 {
        if (self.state != .active) return -1;
        if (name.len == 0) return -1;
        if (!self.isHostFnAllowed(name)) {
            self.denied_cap_count += 1;
            self.setLastError(CAP_DENIED_CODE);
            return c_eng.TRAP_CAPABILITY_DENIED;
        }
        const fp = fn_ptr orelse {
            if (self.local_host_fns.fetchRemove(name)) |kv| self.allocator.free(kv.key);
            return 0;
        };
        if (self.local_host_fns.getPtr(name)) |slot| {
            slot.* = fp;
            return 0;
        }
        const owned = self.allocator.dupe(u8, name) catch return -2;
        self.local_host_fns.put(self.allocator, owned, fp) catch {
            self.allocator.free(owned);
            return -2;
        };
        return 0;
    }

    fn resolveParentCapName(ctx: ?*anyopaque, cap_id: u32) ?[]const u8 {
        const self: *const Compartment = @ptrCast(@alignCast(ctx orelse return null));
        for (self.parent_engine.rt.capabilities.grants.items) |g| {
            if (g.id == cap_id) return g.name;
        }
        return null;
    }

    pub fn loadModule(self: *Compartment, bytes: []const u8) !*CompartmentModule {
        if (self.state == .unloaded) return error.CompartmentUnloaded;
        if (self.state == .faulted or self.tripped) return error.CompartmentFaulted;
        const comp_rt = self.rt orelse return error.CompartmentUnloaded;
        if (bytes.len == 0) return error.InvalidArgument;

        const mod_ptr = try self.allocator.create(bytecode.VerifiedModule);
        errdefer self.allocator.destroy(mod_ptr);
        mod_ptr.* = bytecode.verifyAndPredecode(self.allocator, bytes, null) catch |err| {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "r05-verify-failed: {s}", .{@errorName(err)}) catch "r05-verify-failed";
            self.setLastError(msg);
            return error.InvalidArgument;
        };
        errdefer mod_ptr.deinit();

        // Load-time capability allow-list verification (both required_capabilities/host_call and call_host).
        const cap_res = verifier.verifyRequiredCapabilityNames(
            mod_ptr,
            self.allowed_host_views,
            self,
            &resolveParentCapName,
        );
        if (!cap_res.ok) {
            self.denied_cap_count += 1;
            self.setLastError(cap_res.message());
            return error.CapabilityDenied;
        }
        const host_res = verifier.verifyHostFnAllowList(mod_ptr, self.allowed_host_views);
        if (!host_res.ok) {
            self.denied_cap_count += 1;
            self.setLastError(host_res.message());
            return error.CapabilityDenied;
        }
        try self.verifyBytecodeEcsPolicy(mod_ptr);

        const inst = try vm.VmInstance.create(comp_rt, mod_ptr, &comp_rt.capabilities, .{
            .semantic_fuel = self.fuel_remaining,
            .call_depth = self.max_call_depth,
        });
        errdefer inst.destroy();
        inst.host_fn_hook = .{ .ctx = self, .call_fn = &compartmentHostFnHook };

        const cm = try self.allocator.create(CompartmentModule);
        errdefer self.allocator.destroy(cm);
        cm.* = .{ .comp = self, .mod = mod_ptr, .inst = inst };

        try self.modules.append(self.allocator, cm);
        self.heap_peak_bytes = @max(self.heap_peak_bytes, comp_rt.gc.stats.live_bytes);
        return cm;
    }

    pub fn loadModuleWithTmeta(self: *Compartment, bc_bytes: []const u8, tmeta_json: []const u8) !*CompartmentModule {
        if (self.state == .unloaded) return error.CompartmentUnloaded;
        if (self.state == .faulted or self.tripped) return error.CompartmentFaulted;
        try self.verifyTmetaEcsPolicy(tmeta_json);
        return self.loadModule(bc_bytes);
    }

    fn denyCap(self: *Compartment, comptime fmt: []const u8, args: anytype) CompartmentError {
        self.denied_cap_count += 1;
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, CAP_DENIED_CODE ++ ": " ++ fmt, args) catch CAP_DENIED_CODE;
        self.setLastError(msg);
        return error.CapabilityDenied;
    }

    /// Static load-time guard checking every ECS instruction in a verified `.tbc` module against
    /// the compartment's `ecs_read` / `ecs_write` allow-lists.
    pub fn verifyBytecodeEcsPolicy(self: *Compartment, mod: *const bytecode.VerifiedModule) CompartmentError!void {
        const allow_any_write = self.ecs_write.unique_len > 0;
        const allow_any_ecs = self.ecs_read.unique_len > 0 or allow_any_write;
        for (mod.functions) |f| {
            for (f.unfused_ops) |ins| {
                const op_e: bytecode.Op = @enumFromInt(ins.op);
                if (op_e == .ecs_col_set) {
                    if (!allow_any_write) return self.denyCap("bytecode op 'ecs_col_set' denied without ECS write permission", .{});
                } else if (bytecode.isVcolOp(op_e)) {
                    if (!allow_any_write) return self.denyCap("bytecode op '{s}' denied without ECS write permission", .{@tagName(op_e)});
                } else if (op_e == .macro_soa_ecs) {
                    const sub: bytecode.MacroSoaEcs = @enumFromInt(bytecode.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .soa_load2_add_i32, .soa_load2_madd_f32 => {
                            if (!allow_any_ecs) return self.denyCap("bytecode op 'macro_soa_ecs.{s}' denied without ECS access permission", .{@tagName(sub)});
                        },
                        else => {
                            if (!allow_any_write) return self.denyCap("bytecode op 'macro_soa_ecs.{s}' denied without ECS write permission", .{@tagName(sub)});
                        },
                    }
                } else if (op_e == .ecs_col_get or op_e == .ecs_chunk_len) {
                    if (!allow_any_ecs) return self.denyCap("bytecode op '{s}' denied without ECS access permission", .{@tagName(op_e)});
                }
            }
        }
    }

    fn resolveEcsComponentId(self: *const Compartment, comp_name: []const u8, comp_id_val: ?std.json.Value) ?u32 {
        if (comp_id_val) |val| {
            switch (val) {
                .integer => |n| {
                    if (n >= 0 and n <= std.math.maxInt(u32)) return @intCast(n);
                },
                .string => |s| {
                    if (std.fmt.parseInt(u32, s, 10)) |parsed| {
                        return parsed;
                    } else |_| {}
                },
                else => {},
            }
        }
        if (comp_name.len > 0) {
            for (self.parent_engine.dynamic_world.schemas.items) |schema| {
                if (std.mem.eql(u8, schema.name, comp_name)) return schema.id;
            }
        }
        return null;
    }

    fn resolveEcsComponentIdFromMeta(
        self: *const Compartment,
        meta_obj: std.json.ObjectMap,
        comp_name: []const u8,
        comp_id_val: ?std.json.Value,
    ) ?u32 {
        if (self.resolveEcsComponentId(comp_name, comp_id_val)) |cid| return cid;
        const tables = [_][]const u8{ "types", "components" };
        for (tables) |key| {
            const arr_val = meta_obj.get(key) orelse continue;
            if (arr_val != .array) continue;
            for (arr_val.array.items) |entry| {
                if (entry != .object) continue;
                const eo = entry.object;
                const ename: []const u8 = if (eo.get("name")) |nv| (if (nv == .string) nv.string else "") else "";
                const name_match = comp_name.len > 0 and std.mem.eql(u8, ename, comp_name);
                var id_match = false;
                if (comp_id_val) |cv| {
                    if (cv == .string and cv.string.len > 0) {
                        if (eo.get("id")) |iv| if (iv == .string and std.mem.eql(u8, iv.string, cv.string)) {
                            id_match = true;
                        };
                        if (eo.get("componentId")) |iv| if (iv == .string and std.mem.eql(u8, iv.string, cv.string)) {
                            id_match = true;
                        };
                    }
                }
                if (!name_match and !id_match) continue;
                if (self.resolveEcsComponentId(ename, eo.get("componentId"))) |cid| return cid;
                if (self.resolveEcsComponentId("", eo.get("id"))) |cid| return cid;
                if (self.resolveEcsComponentId("", eo.get("typeId"))) |cid| return cid;
            }
        }
        return null;
    }

    fn verifyCommandBufferField(self: *Compartment, sys_name: []const u8, obj: std.json.ObjectMap) CompartmentError!void {
        if (obj.get("commandParam")) |cpv| {
            if (cpv == .string and cpv.string.len > 0 and self.ecs_write.unique_len == 0) {
                return self.denyCap("system '{s}' uses CommandBuffer '{s}' without ECS write permission", .{ sys_name, cpv.string });
            }
        }
        if (obj.get("commandBuffer")) |cbv| {
            switch (cbv) {
                .null => {},
                .bool => |b| if (b and self.ecs_write.unique_len == 0) {
                    return self.denyCap("system '{s}' uses CommandBuffer without ECS write permission", .{sys_name});
                },
                .string => |s| if (s.len > 0 and self.ecs_write.unique_len == 0) {
                    return self.denyCap("system '{s}' uses CommandBuffer '{s}' without ECS write permission", .{ sys_name, s });
                },
                else => return self.denyCap("system '{s}' has invalid commandBuffer field", .{sys_name}),
            }
        }
    }

    fn verifySystemEntryEcsPolicy(self: *Compartment, meta_obj: std.json.ObjectMap, sys_val: std.json.Value) CompartmentError!void {
        if (sys_val != .object) {
            return self.denyCap(".tmeta system entry must be a JSON object", .{});
        }
        const sys_obj = sys_val.object;
        const sys_name: []const u8 = if (sys_obj.get("name")) |nv| (if (nv == .string) nv.string else "<unnamed>") else "<unnamed>";
        try self.verifyCommandBufferField(sys_name, sys_obj);

        if (sys_obj.get("accesses")) |acc_arr_val| {
            if (acc_arr_val != .array) {
                return self.denyCap("system '{s}' accesses must be an array", .{sys_name});
            }
            for (acc_arr_val.array.items) |acc_val| {
                if (acc_val != .object) {
                    return self.denyCap("system '{s}' access entry must be a JSON object", .{sys_name});
                }
                const acc_obj = acc_val.object;
                const acc_str: []const u8 = if (acc_obj.get("access")) |av| (if (av == .string) av.string else "") else "";
                const is_write: bool = if (std.mem.eql(u8, acc_str, "write") or std.mem.eql(u8, acc_str, "lookup_write"))
                    true
                else if (std.mem.eql(u8, acc_str, "read") or std.mem.eql(u8, acc_str, "lookup_read"))
                    false
                else
                    return self.denyCap("system '{s}' has unknown ECS access mode '{s}'", .{ sys_name, acc_str });

                const comp_name: []const u8 = if (acc_obj.get("component")) |cv| (if (cv == .string) cv.string else "") else "";
                if (comp_name.len == 0) {
                    return self.denyCap("system '{s}' access entry missing component name", .{sys_name});
                }
                const cid = self.resolveEcsComponentIdFromMeta(meta_obj, comp_name, acc_obj.get("componentId")) orelse {
                    return self.denyCap("system '{s}' references unresolved ECS component '{s}'", .{ sys_name, comp_name });
                };
                const ok = if (is_write) self.ecs_write.contains(cid) else self.ecs_read.contains(cid);
                if (!ok) {
                    return self.denyCap("system '{s}' denied ECS {s} for component '{s}' (id={d})", .{
                        sys_name,
                        if (is_write) "write" else "read",
                        comp_name,
                        cid,
                    });
                }
            }
        }
    }

    fn verifyQueryCompList(
        self: *Compartment,
        meta_obj: std.json.ObjectMap,
        q_name: []const u8,
        arr_val: std.json.Value,
        is_write: bool,
    ) CompartmentError!void {
        if (arr_val != .array) {
            return self.denyCap("query '{s}' {s} must be an array", .{ q_name, if (is_write) "writes" else "reads" });
        }
        for (arr_val.array.items) |item| {
            var comp_name: []const u8 = "";
            var comp_id_val: ?std.json.Value = null;
            switch (item) {
                .string => |s| comp_name = s,
                .object => |obj| {
                    comp_name = if (obj.get("component")) |cv|
                        (if (cv == .string) cv.string else "")
                    else if (obj.get("name")) |nv|
                        (if (nv == .string) nv.string else "")
                    else
                        "";
                    comp_id_val = obj.get("componentId") orelse obj.get("id");
                },
                else => return self.denyCap("query '{s}' {s} entry must be a string or object", .{ q_name, if (is_write) "writes" else "reads" }),
            }
            if (comp_name.len == 0) {
                return self.denyCap("query '{s}' {s} entry missing component name", .{ q_name, if (is_write) "writes" else "reads" });
            }
            const cid = self.resolveEcsComponentIdFromMeta(meta_obj, comp_name, comp_id_val) orelse {
                return self.denyCap("query '{s}' references unresolved ECS component '{s}'", .{ q_name, comp_name });
            };
            const ok = if (is_write) self.ecs_write.contains(cid) else self.ecs_read.contains(cid);
            if (!ok) {
                return self.denyCap("query '{s}' denied ECS {s} for component '{s}' (id={d})", .{
                    q_name,
                    if (is_write) "write" else "read",
                    comp_name,
                    cid,
                });
            }
        }
    }

    /// Static load-time `.tmeta` guard validating direct `ecsSystems[]`, canonical `tsfg.tmeta`
    /// envelope `queries[]` (`reads[]`, `writes[]`, `commandBuffer`), and `ecsV3` (`systems[]`,
    /// `observers[]`) against the compartment ECS policy (fail-closed).
    pub fn verifyTmetaEcsPolicy(self: *Compartment, tmeta_json: []const u8) CompartmentError!void {
        if (self.state == .unloaded) return error.CompartmentUnloaded;
        if (self.state == .faulted or self.tripped) return error.CompartmentFaulted;
        if (tmeta_json.len == 0) {
            if (!self.ecs_allow_all) {
                return self.denyCap("missing .tmeta for compartment with restricted ECS policy", .{});
            }
            return;
        }

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, tmeta_json, .{}) catch {
            return self.denyCap("invalid .tmeta JSON during ECS policy verification", .{});
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            return self.denyCap(".tmeta root must be a JSON object", .{});
        }

        var inner_parsed: ?std.json.Parsed(std.json.Value) = null;
        defer if (inner_parsed) |*ip| ip.deinit();
        var meta_obj = parsed.value.object;
        if (meta_obj.get("family")) |fam| {
            if (fam == .string and std.mem.eql(u8, fam.string, "tsfg.tmeta")) {
                const pay_val = meta_obj.get("payload") orelse {
                    return self.denyCap(".tmeta envelope missing 'payload'", .{});
                };
                if (pay_val != .string) {
                    return self.denyCap(".tmeta envelope 'payload' must be a JSON string", .{});
                }
                inner_parsed = std.json.parseFromSlice(std.json.Value, self.allocator, pay_val.string, .{}) catch {
                    return self.denyCap("invalid inner payload JSON in tsfg.tmeta envelope", .{});
                };
                if (inner_parsed.?.value != .object) {
                    return self.denyCap("tsfg.tmeta envelope payload root must be a JSON object", .{});
                }
                meta_obj = inner_parsed.?.value.object;
            }
        }

        if (meta_obj.get("ecsSystems")) |systems_val| {
            if (systems_val != .array) {
                return self.denyCap(".tmeta 'ecsSystems' must be an array", .{});
            }
            for (systems_val.array.items) |sys_val| {
                try self.verifySystemEntryEcsPolicy(meta_obj, sys_val);
            }
        }

        if (meta_obj.get("queries")) |queries_val| {
            if (queries_val != .array) {
                return self.denyCap(".tmeta 'queries' must be an array", .{});
            }
            for (queries_val.array.items) |q_val| {
                if (q_val != .object) {
                    return self.denyCap(".tmeta query entry must be a JSON object", .{});
                }
                const qo = q_val.object;
                const q_name: []const u8 = if (qo.get("name")) |nv| (if (nv == .string) nv.string else "<unnamed>") else "<unnamed>";
                try self.verifyCommandBufferField(q_name, qo);
                if (qo.get("reads")) |rv| try self.verifyQueryCompList(meta_obj, q_name, rv, false);
                if (qo.get("writes")) |wv| try self.verifyQueryCompList(meta_obj, q_name, wv, true);
            }
        }

        if (meta_obj.get("ecsV3")) |v3_val| {
            if (v3_val != .object) {
                return self.denyCap(".tmeta 'ecsV3' must be a JSON object", .{});
            }
            const v3_obj = v3_val.object;
            if (v3_obj.get("systems")) |v3_sys| {
                if (v3_sys != .array) {
                    return self.denyCap(".tmeta 'ecsV3.systems' must be an array", .{});
                }
                for (v3_sys.array.items) |sys_val| {
                    try self.verifySystemEntryEcsPolicy(meta_obj, sys_val);
                }
            }
            if (v3_obj.get("observers")) |v3_obs| {
                if (v3_obs != .array) {
                    return self.denyCap(".tmeta 'ecsV3.observers' must be an array", .{});
                }
                for (v3_obs.array.items) |obs_val| {
                    if (obs_val != .object) {
                        return self.denyCap(".tmeta 'ecsV3.observers' entry must be a JSON object", .{});
                    }
                    const oo = obs_val.object;
                    const comp_name: []const u8 = if (oo.get("component")) |cv| (if (cv == .string) cv.string else "") else "";
                    if (comp_name.len == 0) {
                        return self.denyCap(".tmeta observer entry missing component name", .{});
                    }
                    const cid = self.resolveEcsComponentIdFromMeta(meta_obj, comp_name, oo.get("componentId")) orelse {
                        return self.denyCap("observer references unresolved ECS component '{s}'", .{comp_name});
                    };
                    var is_write = false;
                    if (oo.get("access")) |av| {
                        const acc_str: []const u8 = if (av == .string) av.string else "";
                        if (std.mem.eql(u8, acc_str, "write") or std.mem.eql(u8, acc_str, "lookup_write")) {
                            is_write = true;
                        } else if (std.mem.eql(u8, acc_str, "read") or std.mem.eql(u8, acc_str, "lookup_read")) {
                            is_write = false;
                        } else {
                            return self.denyCap("observer for '{s}' has unknown ECS access mode '{s}'", .{ comp_name, acc_str });
                        }
                    }
                    const ok = if (is_write) self.ecs_write.contains(cid) else self.ecs_read.contains(cid);
                    if (!ok) {
                        return self.denyCap("observer denied ECS {s} for component '{s}' (id={d})", .{
                            if (is_write) "write" else "read",
                            comp_name,
                            cid,
                        });
                    }
                }
            }
        }
    }

    fn ownsModule(self: *const Compartment, cm: *const anyopaque) bool {
        const needle = @intFromPtr(cm);
        for (self.modules.items) |entry| {
            if (@intFromPtr(entry) == needle) return true;
        }
        return false;
    }

    pub fn callI32(self: *Compartment, cm: *CompartmentModule, fn_idx: u32, arg0: i32, arg1: i32) CallI32Result {
        if (self.state != .active or self.tripped) return .{ .status = c_eng.TRAP_INVALID_HANDLE, .value = 0 };
        if (!self.ownsModule(cm) or fn_idx >= cm.mod.functions.len) return .{ .status = -1, .value = 0 };
        const comp_rt = self.rt orelse return .{ .status = -1, .value = 0 };

        const pc = cm.mod.functions[fn_idx].param_count;
        const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(arg0), vm.TypedVal.fromI32(arg1) };
        const limits = vm.RequestLimits{
            .semantic_fuel = self.fuel_remaining,
            .physical_instructions = @max(@as(u64, 10_000_000), self.fuel_remaining *| 64),
            .call_depth = self.max_call_depth,
        };
        self.enterCall();
        const out = cm.inst.callFunction(cm.mod.functions[fn_idx].function_id, args[0..@min(pc, 2)], limits, null);
        self.total_fuel_used +|= out.fuel_consumed;
        self.fuel_remaining = out.fuel_remaining;
        self.heap_peak_bytes = @max(self.heap_peak_bytes, comp_rt.gc.stats.live_bytes);
        const res = self.finishVmCall(cm.mod, fn_idx, &out, null);
        self.leaveCall();
        return res;
    }

    pub fn callExport(
        self: *Compartment,
        cm: *CompartmentModule,
        export_name: []const u8,
        args_ptr: ?[*]const TsfgVal,
        argc: u32,
        out_val: ?*TsfgVal,
    ) i32 {
        if (out_val) |dst| dst.* = TsfgVal.undef();
        if (self.state != .active or self.tripped) return c_eng.TRAP_INVALID_HANDLE;
        if (!self.ownsModule(cm)) return -1;
        const comp_rt = self.rt orelse return -1;

        const fn_idx = cm.mod.findExportByName(export_name) orelse
            cm.mod.findFunctionByName(export_name) orelse return -2;

        // Forbid cross-compartment managed GC references entering from the host boundary.
        if (argc > 0 and args_ptr == null) return -1;
        const alloc = self.allocator;
        var stack_args: [16]vm.TypedVal = undefined;
        var heap_args: ?[]vm.TypedVal = null;
        defer if (heap_args) |ha| alloc.free(ha);
        const typed_args: []vm.TypedVal = if (argc <= stack_args.len)
            stack_args[0..argc]
        else blk: {
            const ha = alloc.alloc(vm.TypedVal, argc) catch return c_eng.TRAP_OOM;
            heap_args = ha;
            break :blk ha;
        };
        if (args_ptr) |ap| {
            for (0..argc) |i| {
                if (ap[i].isManaged()) {
                    self.setLastError("r05-verify-cap-denied: cross-compartment managed reference rejected");
                    self.trip(c_eng.TRAP_INVALID_HANDLE, "cross-compartment managed reference rejected", 0, 0);
                    return c_eng.TRAP_INVALID_HANDLE;
                }
                typed_args[i] = vm.TypedVal.fromTsfgVal(ap[i]);
            }
        }

        const limits = vm.RequestLimits{
            .semantic_fuel = self.fuel_remaining,
            .physical_instructions = @max(@as(u64, 10_000_000), self.fuel_remaining *| 64),
            .call_depth = self.max_call_depth,
        };
        self.enterCall();
        const out = cm.inst.callFunction(cm.mod.functions[fn_idx].function_id, typed_args, limits, null);
        self.total_fuel_used +|= out.fuel_consumed;
        self.fuel_remaining = out.fuel_remaining;
        self.heap_peak_bytes = @max(self.heap_peak_bytes, comp_rt.gc.stats.live_bytes);
        const rc = self.finishVmCall(cm.mod, fn_idx, &out, out_val).status;
        self.leaveCall();
        return rc;
    }

    fn finishVmCall(
        self: *Compartment,
        mod: *const bytecode.VerifiedModule,
        entry_fn_idx: u32,
        out: *const vm.ExecutionOutcome,
        out_val: ?*TsfgVal,
    ) CallI32Result {
        switch (out.status) {
            .ok => {
                if (self.tripped) {
                    return .{ .status = if (self.last_trap_code != c_eng.TRAP_NONE) self.last_trap_code else c_eng.TRAP_INVALID_HANDLE, .value = 0 };
                }
                if (out.value.tag.isManagedRef()) {
                    if (out_val != null) {
                        self.setLastError("cross-compartment managed reference return rejected");
                        self.trip(c_eng.TRAP_INVALID_HANDLE, "cross-compartment managed reference return rejected", 0, 0);
                        return .{ .status = c_eng.TRAP_INVALID_HANDLE, .value = 0 };
                    }
                    return .{ .status = 0, .value = 0 };
                }
                if (out_val) |dst| dst.* = out.value.toTsfgVal();
                return .{ .status = 0, .value = out.value.asI32() };
            },
            .managed_exception => {
                if (self.tripped) {
                    return .{ .status = if (self.last_trap_code != c_eng.TRAP_NONE) self.last_trap_code else c_eng.TRAP_INVALID_HANDLE, .value = 0 };
                }
                return .{ .status = @intFromEnum(vm.OutcomeStatus.managed_exception), .value = 0 };
            },
            .trap, .execution_abort => {
                if (self.tripped and self.last_trap_code != c_eng.TRAP_NONE) {
                    return .{ .status = self.last_trap_code, .value = 0 };
                }
                const tc = c_eng.mapTrapNameToCode(out.code, c_eng.TRAP_INVALID_HANDLE);
                const loc_fn_idx = if (out.fail_fn_idx < mod.functions.len) out.fail_fn_idx else entry_fn_idx;
                var line: u32 = 0;
                var col: u32 = 0;
                if (mod.lookupDebugLoc(loc_fn_idx, out.fail_pc)) |loc| {
                    line = loc.line;
                    col = loc.column;
                }
                const reason: []const u8 = if (out.code.len > 0) out.code else c_eng.trapCodeToName(tc);
                self.trip(tc, reason, line, col);
                return .{ .status = tc, .value = 0 };
            },
            .invalid_request => return .{ .status = @intFromEnum(out.status), .value = 0 },
        }
    }

    pub fn stats(self: *const Compartment) CompartmentStatsSnapshot {
        const live_bytes: usize = if (self.rt) |r| r.gc.stats.live_bytes else 0;
        return .{
            .state = self.state,
            .is_tripped = self.tripped,
            .fault_count = self.fault_count,
            .last_trap_code = self.last_trap_code,
            .last_trap_line = self.last_trap_line,
            .last_trap_column = self.last_trap_column,
            .loaded_modules = @intCast(self.modules.items.len),
            .fuel_remaining = self.fuel_remaining,
            .total_fuel_used = self.total_fuel_used,
            .heap_live_bytes = live_bytes,
            .heap_peak_bytes = @max(self.heap_peak_bytes, live_bytes),
            .max_heap_bytes = self.max_heap_bytes,
            .rollback_count = self.rollback_count,
            .discard_count = self.discard_count,
            .denied_cap_count = self.denied_cap_count,
            .last_reason = self.last_reason_buf,
        };
    }
};

fn compartmentHostFnHook(
    ctx: *anyopaque,
    _: *vm.VmInstance,
    name_u16: []const u16,
    args: []const vm.TypedVal,
) vm.HotDispatchResult {
    const comp: *Compartment = @ptrCast(@alignCast(ctx));
    if (comp.tripped or comp.state != .active) {
        return .{ .handled = true, .trapped = true, .trap_code = if (comp.last_reason_len > 0) comp.lastReason() else c_eng.trapCodeToName(comp.last_trap_code) };
    }

    var stack_buf: [256]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |hb| comp.allocator.free(hb);
    const name_utf8: []const u8 = blk: {
        var all_ascii = name_u16.len <= stack_buf.len;
        if (all_ascii) {
            for (name_u16, 0..) |cu, i| {
                if (cu >= 0x80) {
                    all_ascii = false;
                    break;
                }
                stack_buf[i] = @intCast(cu);
            }
            if (all_ascii) break :blk stack_buf[0..name_u16.len];
        }
        const owned = std.unicode.utf16LeToUtf8Alloc(comp.allocator, name_u16) catch {
            comp.trip(c_eng.TRAP_INVALID_HANDLE, "r01-t-invalid-handle", 0, 0);
            return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
        };
        heap_buf = owned;
        break :blk owned;
    };

    // Dynamic `call_host` capability gate: emits exact `r05-verify-cap-denied` and trips immediately.
    if (!comp.isHostFnAllowed(name_utf8)) {
        comp.denied_cap_count += 1;
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s}: host function '{s}' is not permitted by compartment policy", .{
            CAP_DENIED_CODE,
            name_utf8,
        }) catch CAP_DENIED_CODE;
        comp.trip(c_eng.TRAP_CAPABILITY_DENIED, msg, 0, 0);
        return .{ .handled = true, .trapped = true, .trap_code = CAP_DENIED_CODE };
    }

    const fn_ptr = comp.local_host_fns.get(name_utf8) orelse
        comp.parent_engine.host_native_fns.get(name_utf8) orelse {
        comp.trip(c_eng.TRAP_INVALID_HANDLE, "r01-t-invalid-handle", 0, 0);
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    };

    // Block cross-compartment managed GC references across the host boundary.
    var stack_vals: [16]TsfgVal = undefined;
    var heap_vals: ?[]TsfgVal = null;
    defer if (heap_vals) |hv| comp.allocator.free(hv);
    const c_args: []TsfgVal = if (args.len <= stack_vals.len)
        stack_vals[0..args.len]
    else blk: {
        const hv = comp.allocator.alloc(TsfgVal, args.len) catch {
            comp.trip(c_eng.TRAP_OOM, "r05-execution-abort-oom", 0, 0);
            return .{ .handled = true, .trapped = true, .trap_code = "r05-execution-abort-oom" };
        };
        heap_vals = hv;
        break :blk hv;
    };
    for (args, 0..) |a, i| {
        if (a.tag.isManagedRef()) {
            comp.trip(c_eng.TRAP_INVALID_HANDLE, "cross-compartment managed reference argument rejected", 0, 0);
            return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
        }
        c_args[i] = a.toTsfgVal();
    }

    var out_val = TsfgVal.undef();
    const aot = &comp.parent_engine.aot;
    const saved_trap_code = aot.trap_code;
    const saved_has_exc = aot.has_exc;
    const saved_exc_val = aot.exc_val;
    const saved_has_last_trap = aot.has_last_trap;
    const saved_last_trap_code = aot.last_trap_code;
    const saved_last_trap_pc = aot.last_trap_pc;
    const saved_last_trap_line = aot.last_trap_line;
    const saved_last_trap_column = aot.last_trap_column;
    const saved_last_trap_fn_buf = aot.last_trap_fn_buf;
    const saved_last_trap_file_buf = aot.last_trap_file_buf;
    const saved_last_trap_msg_buf = aot.last_trap_msg_buf;
    const saved_last_trap_frame_count = aot.last_trap_frame_count;
    const saved_last_trap_frames = aot.last_trap_frames;
    defer {
        aot.trap_code = saved_trap_code;
        aot.has_exc = saved_has_exc;
        aot.exc_val = saved_exc_val;
        aot.has_last_trap = saved_has_last_trap;
        aot.last_trap_code = saved_last_trap_code;
        aot.last_trap_pc = saved_last_trap_pc;
        aot.last_trap_line = saved_last_trap_line;
        aot.last_trap_column = saved_last_trap_column;
        aot.last_trap_fn_buf = saved_last_trap_fn_buf;
        aot.last_trap_file_buf = saved_last_trap_file_buf;
        aot.last_trap_msg_buf = saved_last_trap_msg_buf;
        aot.last_trap_frame_count = saved_last_trap_frame_count;
        aot.last_trap_frames = saved_last_trap_frames;
    }
    const rc = fn_ptr(comp.parent_engine, null, if (c_args.len > 0) c_args.ptr else null, @intCast(c_args.len), &out_val);
    if (comp.tripped) {
        return .{ .handled = true, .trapped = true, .trap_code = if (comp.last_reason_len > 0) comp.lastReason() else c_eng.trapCodeToName(comp.last_trap_code) };
    }
    if (rc != 0) {
        const reason = c_eng.trapCodeToName(rc);
        comp.trip(rc, reason, 0, 0);
        return .{ .handled = true, .trapped = true, .trap_code = reason };
    }
    if (out_val.isManaged()) {
        comp.trip(c_eng.TRAP_INVALID_HANDLE, "cross-compartment managed reference return rejected", 0, 0);
        return .{ .handled = true, .trapped = true, .trap_code = "r01-t-invalid-handle" };
    }
    return .{ .handled = true, .value = vm.TypedVal.fromTsfgVal(out_val) };
}
