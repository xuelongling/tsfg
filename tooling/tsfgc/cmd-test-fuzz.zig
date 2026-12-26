// SPDX-License-Identifier: MIT
//! Deterministic PRNG input generator and delta/binary counterexample shrinker for `tsfgc test`.
//! Supports `@property_test(runs = K)` with reproducible `--seed <u64>` reporting.
const std = @import("std");

pub const DEFAULT_SEED: u64 = 0x54534647_00000001;
pub const DEFAULT_RUNS: u32 = 200;
pub const MAX_SHRINK_STEPS: usize = 512;

/// Deterministic SplitMix64 PRNG (identical sequence across all platforms and architectures).
pub const SplitMix64 = struct {
    state: u64,

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = seed };
    }

    pub fn nextU64(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn nextBool(self: *SplitMix64) bool {
        return (self.nextU64() & 1) != 0;
    }

    pub fn nextIntRange(self: *SplitMix64, lo: i64, hi: i64) i64 {
        if (lo >= hi) return lo;
        const span: u64 = @intCast(@as(i128, hi) - @as(i128, lo) + 1);
        const r = self.nextU64() % span;
        return @intCast(@as(i128, lo) + @as(i128, r));
    }

    pub fn nextUintRange(self: *SplitMix64, lo: u64, hi: u64) u64 {
        if (lo >= hi) return lo;
        const span = hi - lo;
        if (span == std.math.maxInt(u64)) return self.nextU64();
        return lo + (self.nextU64() % (span + 1));
    }

    pub fn nextF64(self: *SplitMix64, mag: f64) f64 {
        const u = @as(f64, @floatFromInt(self.nextU64() >> 11)) / @as(f64, @floatFromInt(@as(u64, 1) << 53));
        return (u * 2.0 - 1.0) * mag;
    }
};

pub const FuzzParamKind = enum {
    i8,
    i16,
    i32,
    i64,
    u8,
    u16,
    u32,
    u64,
    f32,
    f64,
    bool,

    pub fn fromTypeName(raw: []const u8) ?FuzzParamKind {
        const s = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, s, "i8")) return .i8;
        if (std.mem.eql(u8, s, "i16")) return .i16;
        if (std.mem.eql(u8, s, "i32") or std.mem.eql(u8, s, "isize")) return .i32;
        if (std.mem.eql(u8, s, "i64")) return .i64;
        if (std.mem.eql(u8, s, "u8")) return .u8;
        if (std.mem.eql(u8, s, "u16")) return .u16;
        if (std.mem.eql(u8, s, "u32") or std.mem.eql(u8, s, "usize")) return .u32;
        if (std.mem.eql(u8, s, "u64")) return .u64;
        if (std.mem.eql(u8, s, "f32")) return .f32;
        if (std.mem.eql(u8, s, "f64") or std.mem.eql(u8, s, "number")) return .f64;
        if (std.mem.eql(u8, s, "bool") or std.mem.eql(u8, s, "boolean")) return .bool;
        return null;
    }
};

pub const FuzzVal = union(FuzzParamKind) {
    i8: i8,
    i16: i16,
    i32: i32,
    i64: i64,
    u8: u8,
    u16: u16,
    u32: u32,
    u64: u64,
    f32: f32,
    f64: f64,
    bool: bool,

    pub fn formatCliArgAlloc(self: FuzzVal, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .i8 => |v| std.fmt.allocPrint(allocator, "i8:{d}", .{v}),
            .i16 => |v| std.fmt.allocPrint(allocator, "i16:{d}", .{v}),
            .i32 => |v| std.fmt.allocPrint(allocator, "{d}", .{v}),
            .i64 => |v| std.fmt.allocPrint(allocator, "i64:{d}", .{v}),
            .u8 => |v| std.fmt.allocPrint(allocator, "u8:{d}", .{v}),
            .u16 => |v| std.fmt.allocPrint(allocator, "u16:{d}", .{v}),
            .u32 => |v| std.fmt.allocPrint(allocator, "u32:{d}", .{v}),
            .u64 => |v| std.fmt.allocPrint(allocator, "u64:{d}", .{v}),
            .f32 => |v| std.fmt.allocPrint(allocator, "f32:{d}", .{v}),
            .f64 => |v| std.fmt.allocPrint(allocator, "f64:{d}", .{v}),
            .bool => |v| allocator.dupe(u8, if (v) "true" else "false"),
        };
    }

    pub fn zeroOf(kind: FuzzParamKind) FuzzVal {
        return switch (kind) {
            .i8 => .{ .i8 = 0 },
            .i16 => .{ .i16 = 0 },
            .i32 => .{ .i32 = 0 },
            .i64 => .{ .i64 = 0 },
            .u8 => .{ .u8 = 0 },
            .u16 => .{ .u16 = 0 },
            .u32 => .{ .u32 = 0 },
            .u64 => .{ .u64 = 0 },
            .f32 => .{ .f32 = 0.0 },
            .f64 => .{ .f64 = 0.0 },
            .bool => .{ .bool = false },
        };
    }
};

pub fn deriveRunSeed(base_seed: u64, run_index: u32) u64 {
    var rng = SplitMix64.init(base_seed ^ (@as(u64, run_index) *% 0x9e3779b97f4a7c15));
    return rng.nextU64();
}

fn genSigned(comptime T: type, rng: *SplitMix64, run_index: u32) T {
    const min_v = std.math.minInt(T);
    const max_v = std.math.maxInt(T);
    return switch (run_index) {
        0 => 0,
        1 => 1,
        2 => -1,
        3 => min_v,
        4 => max_v,
        else => switch (run_index % 4) {
            0 => @intCast(rng.nextIntRange(@max(@as(i64, min_v), -64), @min(@as(i64, max_v), 64))),
            1 => @intCast(rng.nextIntRange(@max(@as(i64, min_v), -4096), @min(@as(i64, max_v), 4096))),
            2 => @intCast(rng.nextIntRange(@max(@as(i64, min_v), -1_000_000), @min(@as(i64, max_v), 1_000_000))),
            else => @bitCast(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @truncate(rng.nextU64()))),
        },
    };
}

fn genUnsigned(comptime T: type, rng: *SplitMix64, run_index: u32) T {
    const max_v = std.math.maxInt(T);
    return switch (run_index) {
        0 => 0,
        1 => 1,
        2 => max_v,
        3 => 2,
        4 => max_v / 2,
        else => switch (run_index % 4) {
            0 => @intCast(rng.nextUintRange(0, @min(@as(u64, max_v), 128))),
            1 => @intCast(rng.nextUintRange(0, @min(@as(u64, max_v), 8192))),
            2 => @intCast(rng.nextUintRange(0, @min(@as(u64, max_v), 1_000_000))),
            else => @truncate(rng.nextU64()),
        },
    };
}

/// Generate one deterministic input tuple for `run_index`. If `first_is_seed` is true and
/// `kinds[0] == .u64`, slot 0 receives `run_seed` directly.
pub fn generateInputsAlloc(
    allocator: std.mem.Allocator,
    kinds: []const FuzzParamKind,
    first_is_seed: bool,
    base_seed: u64,
    run_index: u32,
) ![]FuzzVal {
    const run_seed = deriveRunSeed(base_seed, run_index);
    var rng = SplitMix64.init(run_seed);
    const out = try allocator.alloc(FuzzVal, kinds.len);
    for (kinds, 0..) |k, i| {
        if (i == 0 and first_is_seed and k == .u64) {
            out[i] = .{ .u64 = run_seed };
            continue;
        }
        out[i] = switch (k) {
            .i8 => .{ .i8 = genSigned(i8, &rng, run_index) },
            .i16 => .{ .i16 = genSigned(i16, &rng, run_index) },
            .i32 => .{ .i32 = genSigned(i32, &rng, run_index) },
            .i64 => .{ .i64 = genSigned(i64, &rng, run_index) },
            .u8 => .{ .u8 = genUnsigned(u8, &rng, run_index) },
            .u16 => .{ .u16 = genUnsigned(u16, &rng, run_index) },
            .u32 => .{ .u32 = genUnsigned(u32, &rng, run_index) },
            .u64 => .{ .u64 = genUnsigned(u64, &rng, run_index) },
            .f32 => .{ .f32 = switch (run_index) {
                0 => 0.0,
                1 => 1.0,
                2 => -1.0,
                else => @floatCast(rng.nextF64(if (run_index % 2 == 0) 64.0 else 10_000.0)),
            } },
            .f64 => .{ .f64 = switch (run_index) {
                0 => 0.0,
                1 => 1.0,
                2 => -1.0,
                else => rng.nextF64(if (run_index % 2 == 0) 64.0 else 10_000.0),
            } },
            .bool => .{ .bool = switch (run_index) {
                0 => false,
                1 => true,
                else => rng.nextBool(),
            } },
        };
    }
    return out;
}

pub const ShrinkOutcome = struct {
    minimal: []FuzzVal,
    shrink_steps: usize,
};

fn tryCandidate(
    ctx: anytype,
    comptime failsFn: anytype,
    vals: []FuzzVal,
    idx: usize,
    cand: FuzzVal,
    steps: *usize,
) !bool {
    if (steps.* >= MAX_SHRINK_STEPS) return false;
    const saved = vals[idx];
    vals[idx] = cand;
    steps.* += 1;
    const still_fails = try failsFn(ctx, vals);
    if (still_fails) return true;
    vals[idx] = saved;
    return false;
}

fn shrinkSigned(
    comptime T: type,
    comptime field: FuzzParamKind,
    ctx: anytype,
    comptime failsFn: anytype,
    vals: []FuzzVal,
    idx: usize,
    steps: *usize,
) !bool {
    var cur: T = @field(vals[idx], @tagName(field));
    if (cur == 0) return false;
    var improved = false;

    if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), 0), steps)) {
        return true;
    }
    if (cur < 0 and cur != std.math.minInt(T)) {
        const pos: T = -cur;
        if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), pos), steps)) {
            cur = pos;
            improved = true;
        }
    }

    if (cur > 0) {
        var lo: i128 = 0;
        var hi: i128 = cur;
        while (hi - lo > 1 and steps.* < MAX_SHRINK_STEPS) {
            const mid = lo + @divTrunc(hi - lo, 2);
            const cand_v: T = @intCast(mid);
            if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), cand_v), steps)) {
                hi = mid;
                improved = true;
            } else {
                lo = mid;
            }
        }
    } else {
        var lo: i128 = cur;
        var hi: i128 = 0;
        while (hi - lo > 1 and steps.* < MAX_SHRINK_STEPS) {
            const mid = hi - @divTrunc(hi - lo, 2);
            const cand_v: T = @intCast(mid);
            if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), cand_v), steps)) {
                lo = mid;
                improved = true;
            } else {
                hi = mid;
            }
        }
    }
    return improved;
}

fn shrinkUnsigned(
    comptime T: type,
    comptime field: FuzzParamKind,
    ctx: anytype,
    comptime failsFn: anytype,
    vals: []FuzzVal,
    idx: usize,
    steps: *usize,
) !bool {
    const cur: T = @field(vals[idx], @tagName(field));
    if (cur == 0) return false;
    var improved = false;

    if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), 0), steps)) {
        return true;
    }

    var lo: u128 = 0;
    var hi: u128 = cur;
    while (hi - lo > 1 and steps.* < MAX_SHRINK_STEPS) {
        const mid = lo + (hi - lo) / 2;
        const cand_v: T = @intCast(mid);
        if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), cand_v), steps)) {
            hi = mid;
            improved = true;
        } else {
            lo = mid;
        }
    }
    return improved;
}

fn shrinkFloat(
    comptime T: type,
    comptime field: FuzzParamKind,
    ctx: anytype,
    comptime failsFn: anytype,
    vals: []FuzzVal,
    idx: usize,
    steps: *usize,
) !bool {
    var cur: T = @field(vals[idx], @tagName(field));
    if (!std.math.isFinite(cur) or cur == 0.0) return false;
    var improved = false;
    if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), 0.0), steps)) {
        return true;
    }
    if (cur < 0.0) {
        if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), -cur), steps)) {
            cur = -cur;
            improved = true;
        }
    }
    const trunc_v: T = @trunc(cur);
    if (trunc_v != cur) {
        if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), trunc_v), steps)) {
            cur = trunc_v;
            improved = true;
        }
    }
    var lo: f64 = 0.0;
    var hi: f64 = @abs(@as(f64, cur));
    const sign: f64 = if (cur < 0.0) -1.0 else 1.0;
    var iter: usize = 0;
    while (iter < 24 and hi - lo > 1e-4 and steps.* < MAX_SHRINK_STEPS) : (iter += 1) {
        const mid = lo + (hi - lo) * 0.5;
        const cand_v: T = @floatCast(sign * mid);
        if (try tryCandidate(ctx, failsFn, vals, idx, @unionInit(FuzzVal, @tagName(field), cand_v), steps)) {
            hi = mid;
            improved = true;
        } else {
            lo = mid;
        }
    }
    return improved;
}

/// Delta/binary shrink a failing input tuple towards zero/false until a local minimum is reached.
/// `failsFn(ctx, candidate)` must return `true` when `candidate` reproduces the failure.
pub fn shrinkCounterexample(
    allocator: std.mem.Allocator,
    initial: []const FuzzVal,
    first_is_seed: bool,
    ctx: anytype,
    comptime failsFn: anytype,
) !ShrinkOutcome {
    const vals = try allocator.dupe(FuzzVal, initial);
    errdefer allocator.free(vals);
    var steps: usize = 0;

    var progress = true;
    while (progress and steps < MAX_SHRINK_STEPS) {
        progress = false;
        for (vals, 0..) |v, idx| {
            if (idx == 0 and first_is_seed) continue;
            const changed = switch (v) {
                .bool => |b| if (b) try tryCandidate(ctx, failsFn, vals, idx, .{ .bool = false }, &steps) else false,
                .i8 => try shrinkSigned(i8, .i8, ctx, failsFn, vals, idx, &steps),
                .i16 => try shrinkSigned(i16, .i16, ctx, failsFn, vals, idx, &steps),
                .i32 => try shrinkSigned(i32, .i32, ctx, failsFn, vals, idx, &steps),
                .i64 => try shrinkSigned(i64, .i64, ctx, failsFn, vals, idx, &steps),
                .u8 => try shrinkUnsigned(u8, .u8, ctx, failsFn, vals, idx, &steps),
                .u16 => try shrinkUnsigned(u16, .u16, ctx, failsFn, vals, idx, &steps),
                .u32 => try shrinkUnsigned(u32, .u32, ctx, failsFn, vals, idx, &steps),
                .u64 => try shrinkUnsigned(u64, .u64, ctx, failsFn, vals, idx, &steps),
                .f32 => try shrinkFloat(f32, .f32, ctx, failsFn, vals, idx, &steps),
                .f64 => try shrinkFloat(f64, .f64, ctx, failsFn, vals, idx, &steps),
            };
            if (changed) progress = true;
        }
    }
    return .{ .minimal = vals, .shrink_steps = steps };
}

pub fn formatArgsListAlloc(allocator: std.mem.Allocator, vals: []const FuzzVal) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (vals, 0..) |v, i| {
        if (i > 0) try out.append(allocator, ',');
        const tok = try v.formatCliArgAlloc(allocator);
        defer allocator.free(tok);
        try out.appendSlice(allocator, tok);
    }
    return out.toOwnedSlice(allocator);
}

test "SplitMix64 PRNG is strictly deterministic for identical seeds" {
    var a = SplitMix64.init(DEFAULT_SEED);
    var b = SplitMix64.init(DEFAULT_SEED);
    for (0..32) |_| {
        try std.testing.expectEqual(a.nextU64(), b.nextU64());
    }
    const inp1 = try generateInputsAlloc(std.testing.allocator, &.{ .i32, .u16, .bool }, false, 12345, 42);
    defer std.testing.allocator.free(inp1);
    const inp2 = try generateInputsAlloc(std.testing.allocator, &.{ .i32, .u16, .bool }, false, 12345, 42);
    defer std.testing.allocator.free(inp2);
    try std.testing.expectEqualDeep(inp1, inp2);
}

test "binary shrinking minimizes arbitrary failing x >= 17 down to exact 17" {
    const Predicate = struct {
        fn fails(_: void, vals: []const FuzzVal) !bool {
            return vals[0].i32 >= 17;
        }
    };
    const start = [_]FuzzVal{.{ .i32 = 987654321 }};
    const res = try shrinkCounterexample(std.testing.allocator, &start, false, {}, Predicate.fails);
    defer std.testing.allocator.free(res.minimal);
    try std.testing.expectEqual(@as(i32, 17), res.minimal[0].i32);
    try std.testing.expect(res.shrink_steps <= 64);

    // Multi-parameter shrink: (a, b) fails when a >= 10 and b == true
    const MultiPred = struct {
        fn fails(_: void, vals: []const FuzzVal) !bool {
            return vals[0].u32 >= 10 and vals[1].i32 <= -5 and vals[2].bool;
        }
    };
    const mstart = [_]FuzzVal{ .{ .u32 = 99999 }, .{ .i32 = -7777 }, .{ .bool = true } };
    const mres = try shrinkCounterexample(std.testing.allocator, &mstart, false, {}, MultiPred.fails);
    defer std.testing.allocator.free(mres.minimal);
    try std.testing.expectEqual(@as(u32, 10), mres.minimal[0].u32);
    try std.testing.expectEqual(@as(i32, -5), mres.minimal[1].i32);
    try std.testing.expect(mres.minimal[2].bool);
}

test "formatCliArgAlloc preserves sub-micro float values without truncating to zero" {
    const alloc = std.testing.allocator;
    const f64_arg = try (FuzzVal{ .f64 = 1e-9 }).formatCliArgAlloc(alloc);
    defer alloc.free(f64_arg);
    try std.testing.expect(!std.mem.eql(u8, f64_arg, "f64:0.000000"));
    try std.testing.expectEqual(@as(f64, 1e-9), try std.fmt.parseFloat(f64, f64_arg["f64:".len..]));

    const f32_arg = try (FuzzVal{ .f32 = 1e-9 }).formatCliArgAlloc(alloc);
    defer alloc.free(f32_arg);
    try std.testing.expect(!std.mem.eql(u8, f32_arg, "f32:0.000000"));
    try std.testing.expectEqual(@as(f32, 1e-9), try std.fmt.parseFloat(f32, f32_arg["f32:".len..]));
}
