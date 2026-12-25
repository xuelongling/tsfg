// SPDX-License-Identifier: MIT
//! Deterministic `.tprof` (`TSFGTPRF` v1) Bytecode PGO Profile Format, Fail-Closed Codec,
//! Zero-Default-Overhead VM Sampling Execution Loop, and Anti-Thrash Deopt Tripwire.
//!
//! When profiling is disabled (`VmInstance.pgo_profiler == null`), zero counters are allocated
//! and hot execution loops (`execFusedPureScalar` / `execFusedGeneralFrom`) pay zero branches.
//! When enabled, `execUnfusedProfiled` samples exact disk-PC frequencies, branch biases,
//! monomorphic closure/vtable call targets, object `type_id` shapes, dynamic operand `ValTag`
//! distributions, and ECS chunk iterations into a deterministic SHA-256-verified `.tprof` blob.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const types = @import("types.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const interp = @import("interpreter.zig");

pub const TPROF_MAGIC = "TSFGTPRF";
pub const TPROF_VERSION: u32 = 1;
pub const TPROF_HEADER_BYTES: usize = 116;
pub const MAX_TPROF_BYTES: usize = 16 * 1024 * 1024;
pub const DEFAULT_DEOPT_THRESHOLD: u8 = 8;

pub const ProfileError = error{
    SizeLimit,
    BadMagic,
    VersionMismatch,
    InvalidFlags,
    IntegrityMismatch,
    ModuleHashMismatch,
    Truncated,
    TrailingBytes,
    InvalidProfile,
    OutOfMemory,
};

pub const PcSampleKind = enum(u8) {
    hot_pc = 0,
    branch = 1,
    call_target = 2,
    field_shape = 3,
    operand_tag = 4,
    ecs_col = 5,
};

pub const PcSample = struct {
    pc: u32 = 0,
    opcode: u8 = 0,
    kind: PcSampleKind = .hot_pc,
    flags: u16 = 0,
    exec_count: u64 = 0,
    taken_count: u64 = 0,
    dominant_id: u32 = 0,
    dominant_count: u64 = 0,
    secondary_id: u32 = 0,
    secondary_count: u64 = 0,

    pub inline fn recordObservedId(self: *PcSample, id: u32) void {
        if (self.dominant_count == 0 or self.dominant_id == id) {
            self.dominant_id = id;
            self.dominant_count +|= 1;
            return;
        }
        if (self.secondary_count == 0 or self.secondary_id == id) {
            self.secondary_id = id;
            self.secondary_count +|= 1;
            if (self.secondary_count > self.dominant_count) {
                const tmp_id = self.dominant_id;
                const tmp_cnt = self.dominant_count;
                self.dominant_id = self.secondary_id;
                self.dominant_count = self.secondary_count;
                self.secondary_id = tmp_id;
                self.secondary_count = tmp_cnt;
            }
        }
    }

    pub inline fn isMonomorphic(self: PcSample, min_samples: u64, min_pct: u64) bool {
        if (self.exec_count < min_samples or self.dominant_count == 0) return false;
        return @as(u128, self.dominant_count) * 100 >= @as(u128, self.exec_count) * @as(u128, min_pct);
    }
};

pub const FnProfile = struct {
    fn_idx: u32,
    function_id: [32]u8,
    call_count: u64 = 0,
    loop_backedge_count: u64 = 0,
    ecs_chunk_iters: u64 = 0,
    pc_entries: []PcSample = &.{},

    pub fn findPc(self: *const FnProfile, pc: u32) ?*const PcSample {
        var lo: usize = 0;
        var hi: usize = self.pc_entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const cur = self.pc_entries[mid].pc;
            if (cur == pc) return &self.pc_entries[mid];
            if (cur < pc) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    pub fn maxPcExec(self: *const FnProfile) u64 {
        var m: u64 = 0;
        for (self.pc_entries) |e| {
            if (e.exec_count > m) m = e.exec_count;
        }
        return m;
    }
};

pub const PgoProfile = struct {
    allocator: std.mem.Allocator,
    module_sha256: [32]u8,
    module_id: [32]u8,
    total_samples: u64 = 0,
    functions: []FnProfile = &.{},

    pub fn deinit(self: *PgoProfile) void {
        for (self.functions) |f| {
            if (f.pc_entries.len > 0) self.allocator.free(f.pc_entries);
        }
        if (self.functions.len > 0) self.allocator.free(self.functions);
        self.* = undefined;
    }

    pub fn findFn(self: *const PgoProfile, fn_idx: u32) ?*const FnProfile {
        for (self.functions) |*f| {
            if (f.fn_idx == fn_idx) return f;
        }
        return null;
    }

    pub fn findFnById(self: *const PgoProfile, fid: [32]u8) ?*const FnProfile {
        for (self.functions) |*f| {
            if (std.mem.eql(u8, &f.function_id, &fid)) return f;
        }
        return null;
    }
};

/// Compute the canonical SHA-256 fingerprint of a `.tbc` artifact for `.tprof` binding.
pub fn computeModuleSha256(raw_tbc_bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_tbc_bytes, &digest, .{});
    return digest;
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(allocator, &buf);
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, n: usize) ProfileError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *Reader, comptime T: type) ProfileError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    fn readBytes32(self: *Reader) ProfileError![32]u8 {
        const s = try self.take(32);
        return s[0..32].*;
    }
};

/// Deterministic canonical `.tprof` (`TSFGTPRF` v1) binary serializer.
/// Expects functions sorted ascending by `fn_idx` and per-function PC entries sorted ascending by `pc`.
pub fn encodeProfileAlloc(allocator: std.mem.Allocator, profile: *const PgoProfile) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    try appendInt(allocator, &payload, u64, profile.total_samples);
    try appendInt(allocator, &payload, u32, @intCast(profile.functions.len));

    for (profile.functions) |f| {
        try appendInt(allocator, &payload, u32, f.fn_idx);
        try payload.appendSlice(allocator, &f.function_id);
        try appendInt(allocator, &payload, u64, f.call_count);
        try appendInt(allocator, &payload, u64, f.loop_backedge_count);
        try appendInt(allocator, &payload, u64, f.ecs_chunk_iters);
        try appendInt(allocator, &payload, u32, @intCast(f.pc_entries.len));
        for (f.pc_entries) |e| {
            try appendInt(allocator, &payload, u32, e.pc);
            try appendInt(allocator, &payload, u8, e.opcode);
            try appendInt(allocator, &payload, u8, @intFromEnum(e.kind));
            try appendInt(allocator, &payload, u16, e.flags);
            try appendInt(allocator, &payload, u64, e.exec_count);
            try appendInt(allocator, &payload, u64, e.taken_count);
            try appendInt(allocator, &payload, u32, e.dominant_id);
            try appendInt(allocator, &payload, u64, e.dominant_count);
            try appendInt(allocator, &payload, u32, e.secondary_id);
            try appendInt(allocator, &payload, u64, e.secondary_count);
        }
    }

    var payload_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload.items, &payload_digest, .{});

    const total_len_usize = TPROF_HEADER_BYTES + payload.items.len;
    if (total_len_usize > MAX_TPROF_BYTES or total_len_usize > std.math.maxInt(u32)) {
        return error.OutOfMemory;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, total_len_usize);

    try out.appendSlice(allocator, TPROF_MAGIC); // 8
    try appendInt(allocator, &out, u32, TPROF_VERSION); // 4
    try appendInt(allocator, &out, u32, 0); // 4 (flags)
    try appendInt(allocator, &out, u32, @intCast(total_len_usize)); // 4
    try out.appendSlice(allocator, &profile.module_sha256); // 32
    try out.appendSlice(allocator, &profile.module_id); // 32
    try out.appendSlice(allocator, &payload_digest); // 32 (total header = 116)
    try out.appendSlice(allocator, payload.items);

    return out.toOwnedSlice(allocator);
}

/// Fail-closed `.tprof` (`TSFGTPRF` v1) binary decoder & integrity validator.
/// Rejects truncated/corrupt/tampered/trailing-garbage profiles and (when `expected_module_sha256 != null`)
/// stale or mismatched module fingerprints cleanly with zero panics or leaks.
pub fn decodeProfile(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    expected_module_sha256: ?[32]u8,
) ProfileError!PgoProfile {
    if (bytes.len < TPROF_HEADER_BYTES or bytes.len > MAX_TPROF_BYTES) return error.SizeLimit;
    var r = Reader{ .bytes = bytes };

    const magic = try r.take(8);
    if (!std.mem.eql(u8, magic, TPROF_MAGIC)) return error.BadMagic;
    const version = try r.readInt(u32);
    if (version != TPROF_VERSION) return error.VersionMismatch;
    const flags = try r.readInt(u32);
    if (flags != 0) return error.InvalidFlags;
    const total_len = try r.readInt(u32);
    if (total_len != bytes.len) return error.SizeLimit;

    const module_sha256 = try r.readBytes32();
    const module_id = try r.readBytes32();
    const expected_payload_sha256 = try r.readBytes32();

    var actual_payload_sha256: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[TPROF_HEADER_BYTES..], &actual_payload_sha256, .{});
    if (!std.mem.eql(u8, &expected_payload_sha256, &actual_payload_sha256)) {
        return error.IntegrityMismatch;
    }

    if (expected_module_sha256) |exp| {
        if (!std.mem.eql(u8, &module_sha256, &exp)) return error.ModuleHashMismatch;
    }

    const total_samples = try r.readInt(u64);
    const fn_count = try r.readInt(u32);
    if (fn_count > bc.MAX_FUNCTIONS) return error.InvalidProfile;

    const functions: []FnProfile = if (fn_count > 0)
        allocator.alloc(FnProfile, fn_count) catch return error.OutOfMemory
    else
        &.{};
    var parsed_fns: usize = 0;
    errdefer {
        for (functions[0..parsed_fns]) |f| {
            if (f.pc_entries.len > 0) allocator.free(f.pc_entries);
        }
        if (functions.len > 0) allocator.free(functions);
    }

    var prev_fn_idx: u32 = 0;
    for (0..fn_count) |fi| {
        const fn_idx = try r.readInt(u32);
        if (fn_idx >= bc.MAX_FUNCTIONS) return error.InvalidProfile;
        if (fi > 0 and fn_idx <= prev_fn_idx) return error.InvalidProfile;
        prev_fn_idx = fn_idx;

        const fid = try r.readBytes32();
        const call_count = try r.readInt(u64);
        const loop_backedge_count = try r.readInt(u64);
        const ecs_chunk_iters = try r.readInt(u64);
        const pc_count = try r.readInt(u32);
        if (pc_count > bc.MAX_OPS_PER_FN) return error.InvalidProfile;

        const entries: []PcSample = if (pc_count > 0)
            allocator.alloc(PcSample, pc_count) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (entries.len > 0) allocator.free(entries);

        var prev_pc: u32 = 0;
        for (0..pc_count) |pi| {
            const pc = try r.readInt(u32);
            if (pc >= bc.MAX_OPS_PER_FN) return error.InvalidProfile;
            if (pi > 0 and pc <= prev_pc) return error.InvalidProfile;
            prev_pc = pc;

            const opcode = try r.readInt(u8);
            const raw_kind = try r.readInt(u8);
            if (raw_kind > @intFromEnum(PcSampleKind.ecs_col)) return error.InvalidProfile;
            const e_flags = try r.readInt(u16);
            const exec_count = try r.readInt(u64);
            const taken_count = try r.readInt(u64);
            const dominant_id = try r.readInt(u32);
            const dominant_count = try r.readInt(u64);
            const secondary_id = try r.readInt(u32);
            const secondary_count = try r.readInt(u64);

            if (taken_count > exec_count) return error.InvalidProfile;
            if (dominant_count > exec_count or secondary_count > exec_count - dominant_count) {
                return error.InvalidProfile;
            }

            entries[pi] = .{
                .pc = pc,
                .opcode = opcode,
                .kind = @enumFromInt(raw_kind),
                .flags = e_flags,
                .exec_count = exec_count,
                .taken_count = taken_count,
                .dominant_id = dominant_id,
                .dominant_count = dominant_count,
                .secondary_id = secondary_id,
                .secondary_count = secondary_count,
            };
        }

        functions[fi] = .{
            .fn_idx = fn_idx,
            .function_id = fid,
            .call_count = call_count,
            .loop_backedge_count = loop_backedge_count,
            .ecs_chunk_iters = ecs_chunk_iters,
            .pc_entries = entries,
        };
        parsed_fns += 1;
    }

    if (r.pos != bytes.len) return error.TrailingBytes;

    return .{
        .allocator = allocator,
        .module_sha256 = module_sha256,
        .module_id = module_id,
        .total_samples = total_samples,
        .functions = functions,
    };
}

/// Per-VmInstance anti-thrash guard deoptimization tracker (zero heap allocations).
/// Once a function exceeds `threshold` (default 8) guard misses, it is permanently pinned
/// to `unfused_stream` so polymorphic inputs never thrash between fused and unfused tiers.
pub const PgoDeoptState = struct {
    deopt_counts: [bc.MAX_FUNCTIONS]u8 = [_]u8{0} ** bc.MAX_FUNCTIONS,
    pinned_unfused: std.bit_set.StaticBitSet(bc.MAX_FUNCTIONS) = std.bit_set.StaticBitSet(bc.MAX_FUNCTIONS).empty,
    total_deopts: u64 = 0,
    tripwire_trips: u64 = 0,

    pub inline fn slotIndex(active_mod: *const bc.VerifiedModule, base_mod: *const bc.VerifiedModule, fn_idx: u32) usize {
        if (active_mod == base_mod and fn_idx < bc.MAX_FUNCTIONS) return fn_idx;
        return (@intFromPtr(active_mod) ^ (@as(usize, fn_idx) *% 2654435761)) % bc.MAX_FUNCTIONS;
    }

    pub fn recordDeopt(
        self: *PgoDeoptState,
        active_mod: *const bc.VerifiedModule,
        base_mod: *const bc.VerifiedModule,
        fn_idx: u32,
        threshold: u8,
    ) bool {
        self.total_deopts +|= 1;
        const slot = slotIndex(active_mod, base_mod, fn_idx);
        self.deopt_counts[slot] +|= 1;
        const eff_thresh: u8 = if (threshold == 0) DEFAULT_DEOPT_THRESHOLD else threshold;
        if (self.deopt_counts[slot] >= eff_thresh and !self.pinned_unfused.isSet(slot)) {
            self.pinned_unfused.set(slot);
            self.tripwire_trips +|= 1;
            return true;
        }
        return false;
    }

    pub inline fn isPinnedUnfused(
        self: *const PgoDeoptState,
        active_mod: *const bc.VerifiedModule,
        base_mod: *const bc.VerifiedModule,
        fn_idx: u32,
    ) bool {
        const slot = slotIndex(active_mod, base_mod, fn_idx);
        return self.pinned_unfused.isSet(slot);
    }

    pub fn deoptCountFor(
        self: *const PgoDeoptState,
        active_mod: *const bc.VerifiedModule,
        base_mod: *const bc.VerifiedModule,
        fn_idx: u32,
    ) u8 {
        return self.deopt_counts[slotIndex(active_mod, base_mod, fn_idx)];
    }

    pub fn reset(self: *PgoDeoptState) void {
        @memset(&self.deopt_counts, 0);
        self.pinned_unfused = std.bit_set.StaticBitSet(bc.MAX_FUNCTIONS).empty;
        self.total_deopts = 0;
        self.tripwire_trips = 0;
    }
};

const FnCaptureState = struct {
    fn_idx: u32,
    function_id: [32]u8,
    call_count: u64 = 0,
    loop_backedge_count: u64 = 0,
    ecs_chunk_iters: u64 = 0,
    pcs: []PcSample,
};

fn classifyOpSampleKind(op_e: bc.Op) PcSampleKind {
    return switch (op_e) {
        .cond_br, .macro_branch_loop => .branch,
        .call_indirect, .call_vtable, .call_direct, .call_method, .call_hot => .call_target,
        .field_get, .field_set => .field_shape,
        .add_dyn, .sub_dyn, .mul_dyn, .div_dyn, .rem_dyn, .lt_dyn, .le_dyn, .gt_dyn, .ge_dyn, .neg_dyn => .operand_tag,
        .ecs_col_get, .ecs_col_set => .ecs_col,
        else => .hot_pc,
    };
}

/// Live VM PGO sampling accumulator (zero-allocation during execution; allocated only when enabled).
pub const PgoProfiler = struct {
    allocator: std.mem.Allocator,
    target_mod: *const bc.VerifiedModule,
    module_sha256: [32]u8,
    total_samples: u64 = 0,
    fn_states: []FnCaptureState,

    pub fn init(allocator: std.mem.Allocator, mod: *const bc.VerifiedModule) !PgoProfiler {
        const states = try allocator.alloc(FnCaptureState, mod.functions.len);
        var built: usize = 0;
        errdefer {
            for (states[0..built]) |s| allocator.free(s.pcs);
            allocator.free(states);
        }

        for (mod.functions, 0..) |f, fi| {
            const pcs = try allocator.alloc(PcSample, f.unfused_ops.len);
            for (f.unfused_ops, 0..) |op, pi| {
                const op_e: bc.Op = @enumFromInt(op.op);
                pcs[pi] = .{
                    .pc = @intCast(pi),
                    .opcode = op.op,
                    .kind = classifyOpSampleKind(op_e),
                };
            }
            states[fi] = .{
                .fn_idx = @intCast(fi),
                .function_id = f.function_id,
                .pcs = pcs,
            };
            built += 1;
        }

        return .{
            .allocator = allocator,
            .target_mod = mod,
            .module_sha256 = computeModuleSha256(mod.raw_bytes),
            .total_samples = 0,
            .fn_states = states,
        };
    }

    pub fn deinit(self: *PgoProfiler) void {
        for (self.fn_states) |s| self.allocator.free(s.pcs);
        self.allocator.free(self.fn_states);
        self.* = undefined;
    }

    /// Snapshot accumulated profile data into a canonical `TSFGTPRF` v1 byte buffer.
    pub fn encodeAlloc(self: *const PgoProfiler, allocator: std.mem.Allocator) ![]u8 {
        var fns: std.ArrayListUnmanaged(FnProfile) = .empty;
        defer {
            for (fns.items) |f| {
                if (f.pc_entries.len > 0) allocator.free(f.pc_entries);
            }
            fns.deinit(allocator);
        }

        for (self.fn_states) |st| {
            var active_pcs: usize = 0;
            for (st.pcs) |e| {
                if (e.exec_count > 0) active_pcs += 1;
            }
            if (st.call_count == 0 and active_pcs == 0) continue;

            const entries: []PcSample = if (active_pcs > 0) try allocator.alloc(PcSample, active_pcs) else &.{};
            errdefer if (entries.len > 0) allocator.free(entries);
            var out_i: usize = 0;
            for (st.pcs) |e| {
                if (e.exec_count > 0) {
                    entries[out_i] = e;
                    out_i += 1;
                }
            }
            try fns.append(allocator, .{
                .fn_idx = st.fn_idx,
                .function_id = st.function_id,
                .call_count = st.call_count,
                .loop_backedge_count = st.loop_backedge_count,
                .ecs_chunk_iters = st.ecs_chunk_iters,
                .pc_entries = entries,
            });
        }

        const profile = PgoProfile{
            .allocator = allocator,
            .module_sha256 = self.module_sha256,
            .module_id = self.target_mod.module_id,
            .total_samples = self.total_samples,
            .functions = fns.items,
        };
        return encodeProfileAlloc(allocator, &profile);
    }
};

/// Dedicated unfused profiling execution loop (runs ONLY when `VmInstance.pgo_profiler != null`).
/// Preserves 100% exact R01/R05 semantics while collecting deterministic per-PC branch, call-target,
/// object-shape, operand-tag, and ECS column counters for `tsfgc optimize-tbc`.
pub fn execUnfusedProfiled(
    self: *interp.VmInstance,
    active_mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    fn_idx: u32,
    fctx: *dispatch_fast.FrameExecCtx,
    prof: *PgoProfiler,
) types.TypedVal {
    const ops = func.predecoded.unfused_stream;
    const active_handlers = func.handlers;
    const phys_limit: u64 = self.limits.physical_instructions;
    const fn_state: ?*FnCaptureState = if (active_mod == prof.target_mod and fn_idx < prof.fn_states.len)
        &prof.fn_states[fn_idx]
    else
        null;

    if (fn_state) |fs| {
        fs.call_count +|= 1;
    }

    var pc: usize = 0;
    while (pc < ops.len) {
        if (self.failed) return types.TypedVal.undef();
        if (self.phys_ops + 1 > phys_limit) {
            self.cur_pc = @intCast(pc);
            self.setAbort("r05-execution-abort-budget", func.predecoded.spanAt(false, pc, 0));
            return types.TypedVal.undef();
        }

        const ins = ops[pc];
        const op_e: bc.Op = @enumFromInt(ins.op);
        if (fn_state) |fs| {
            if (pc < fs.pcs.len) {
                const entry = &fs.pcs[pc];
                entry.exec_count +|= 1;
                prof.total_samples +|= 1;
                const frame = fctx.frame;
                switch (op_e) {
                    .cond_br => {
                        if (frame.readRaw(ins.a) != 0) entry.taken_count +|= 1;
                    },
                    .macro_branch_loop => {
                        const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                        const taken = switch (sub) {
                            .br_if_lt_i32 => frame.readI32(ins.a) < frame.readI32(ins.b),
                            .br_if_le_i32 => frame.readI32(ins.a) <= frame.readI32(ins.b),
                            .br_if_ge_i32 => frame.readI32(ins.a) >= frame.readI32(ins.b),
                            .br_if_gt_i32 => frame.readI32(ins.a) > frame.readI32(ins.b),
                            .br_if_eq_i32 => frame.readI32(ins.a) == frame.readI32(ins.b),
                            .br_if_ne_i32 => frame.readI32(ins.a) != frame.readI32(ins.b),
                            .br_if_lt_imm_i32 => frame.readI32(ins.a) < bc.unpackMacroImm29(ins.imm32),
                            .fuel_inc_lt_br_i32 => (self.fuel > 0) and ((frame.readI32(ins.a) +% bc.unpackMacroImm29(ins.imm32)) < frame.readI32(ins.b)),
                        };
                        if (taken) {
                            entry.taken_count +|= 1;
                            if (ins.dst <= pc) {
                                fs.loop_backedge_count +|= 1;
                            }
                        }
                    },
                    .br => {
                        if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) <= pc) {
                            fs.loop_backedge_count +|= 1;
                        }
                    },
                    .call_indirect => {
                        if (frame.getManagedObjWithTag(ins.a, .closure)) |cl| {
                            if (!cl.isCompact() and cl.kind == .closure_obj) {
                                entry.recordObservedId(cl.aux_u32);
                            }
                        }
                    },
                    .call_vtable => {
                        if (frame.getManagedObj(ins.a)) |recv| {
                            entry.recordObservedId(@truncate(recv.getTypeId()));
                        }
                    },
                    .call_direct, .call_method, .call_hot => {
                        if (ins.imm32 >= 0) {
                            entry.recordObservedId(@intCast(ins.imm32));
                        }
                    },
                    .field_get, .field_set => {
                        if (frame.getManagedObj(ins.a)) |obj| {
                            entry.recordObservedId(@truncate(obj.getTypeId()));
                        }
                    },
                    .add_dyn, .sub_dyn, .mul_dyn, .div_dyn, .rem_dyn, .lt_dyn, .le_dyn, .gt_dyn, .ge_dyn => {
                        const ta: u32 = @intFromEnum(frame.readTag(ins.a));
                        const tb: u32 = @intFromEnum(frame.readTag(ins.b));
                        entry.recordObservedId((ta << 8) | tb);
                    },
                    .neg_dyn => {
                        entry.recordObservedId(@intFromEnum(frame.readTag(ins.a)));
                    },
                    .ecs_col_get, .ecs_col_set => {
                        fs.ecs_chunk_iters +|= 1;
                        entry.recordObservedId(@bitCast(ins.imm32));
                    },
                    else => {},
                }
            }
        }

        const tctx = dispatch_fast.TrapCtx{
            .func = func,
            .use_fused = false,
            .blk_start = pc,
            .blk_base_phys = self.phys_ops,
            .cur_pc = pc,
        };
        switch (self.execBaseOp(active_mod, func, false, active_handlers, fctx, ins, op_e, tctx, 1)) {
            .next => {
                self.phys_ops += 1;
                pc += 1;
            },
            .jump => |tgt| {
                self.phys_ops += 1;
                pc = tgt;
            },
            .deopt_unfused => |tgt| {
                self.phys_ops += 1;
                pc = tgt;
            },
            .call_continue => |next_pc| {
                pc = next_pc;
            },
            .ret => |rv| return rv,
        }
    }

    return types.TypedVal.undef();
}
