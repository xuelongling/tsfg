// SPDX-License-Identifier: MIT
//! Native `tsfgc replay-diff <traceA> <traceB> [--json]` Hierarchical Desync Auto-Bisector.
//! Accepts both binary `.treplay` (`"TSFGREP1"`, Track A wire contract) and structured JSON traces,
//! running `O(log F)` binary search over sorted frame hashes to pinpoint the first divergent frame,
//! `@stage`, `@system`, Archetype/component column, `EntityHandle`, field, values, and bit delta.
const std = @import("std");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");

pub const TREPLAY_MAGIC: *const [8]u8 = "TSFGREP1";
pub const TREPLAY_VERSION: u32 = 1;
pub const TREPLAY_HEADER_LEN: usize = 48;
pub const TREPLAY_FLAG_BASE_SNAP: u32 = 0x01;
pub const TREPLAY_FLAG_EVENTS: u32 = 0x02;
pub const TREPLAY_FLAG_DIGESTS: u32 = 0x04;
pub const TREPLAY_FLAG_FULL_HIERARCHY: u32 = 0x08;
pub const DIGEST_MODE_NONE: u8 = 0;
pub const DIGEST_MODE_FRAME_HASH: u8 = 1;
pub const DIGEST_MODE_FULL_HIERARCHY: u8 = 2;
pub const MAX_TRACE_BYTES: usize = 128 * 1024 * 1024;
const MAX_ITEMS_PER_LEVEL: u32 = 16 * 1024 * 1024;

pub const ReplayError = error{
    CorruptHeader, UnsupportedVersion, TruncatedPayload,
    InvalidJsonTrace, UnsupportedDigestEncoding, OutOfMemory,
};

pub const FieldDigest = struct {
    name: []u8, value: []u8, field_offset: ?u32 = null, is_binary: bool = false, raw_bytes: []u8 = &.{},
    fn deinit(self: *FieldDigest, a: std.mem.Allocator) void { a.free(self.name); a.free(self.value); if (self.raw_bytes.len > 0) a.free(self.raw_bytes); }
};
pub const EntityDigest = struct {
    entity_id: u32, generation: u32, fields: []FieldDigest,
    fn deinit(self: *EntityDigest, a: std.mem.Allocator) void { for (self.fields) |*f| f.deinit(a); a.free(self.fields); }
};
pub const ColumnDigest = struct {
    archetype_id: u32, comp_id: u32, comp_name: []u8, hash: []u8, entities: []EntityDigest,
    fn deinit(self: *ColumnDigest, a: std.mem.Allocator) void { a.free(self.comp_name); a.free(self.hash); for (self.entities) |*e| e.deinit(a); a.free(self.entities); }
};
pub const SystemDigest = struct {
    name: []u8, hash: []u8, columns: []ColumnDigest,
    fn deinit(self: *SystemDigest, a: std.mem.Allocator) void { a.free(self.name); a.free(self.hash); for (self.columns) |*c| c.deinit(a); a.free(self.columns); }
};
pub const StageDigest = struct {
    name: []u8, hash: []u8, systems: []SystemDigest,
    fn deinit(self: *StageDigest, a: std.mem.Allocator) void { a.free(self.name); a.free(self.hash); for (self.systems) |*s| s.deinit(a); a.free(self.systems); }
};
pub const FrameDigest = struct {
    frame: u32, hash: []u8, stages: []StageDigest,
    fn deinit(self: *FrameDigest, a: std.mem.Allocator) void { a.free(self.hash); for (self.stages) |*st| st.deinit(a); a.free(self.stages); }
};

pub const TraceDoc = struct {
    allocator: std.mem.Allocator,
    format: []const u8,
    is_treplay: bool = false,
    flags: u32 = 0,
    start_frame: u32 = 0,
    frame_count: u32 = 0,
    world_seed: u64 = 0,
    base_snapshot_hash: [64]u8 = @splat('0'),
    base_snapshot_len: u32 = 0,
    events_hash: [64]u8 = @splat('0'),
    events_len: u32 = 0,
    has_digests: bool = false,
    frames: []FrameDigest = &.{},
    pub fn deinit(self: *TraceDoc) void {
        for (self.frames) |*fr| fr.deinit(self.allocator);
        if (self.frames.len > 0) self.allocator.free(self.frames);
        self.* = undefined;
    }
};

pub const BitDelta = struct {
    xor_hex: []u8,
    first_differing_bit: ?u32,
    pub fn deinit(self: *BitDelta, a: std.mem.Allocator) void { a.free(self.xor_hex); }
};

pub const DiffReport = struct {
    allocator: std.mem.Allocator,
    status: enum { identical, diverged },
    kind: []const u8,
    format_a: []const u8,
    format_b: []const u8,
    total_frames_a: usize,
    total_frames_b: usize,
    binary_search_probes: u32 = 0,
    detail: ?[]u8 = null,
    frame: ?u32 = null,
    frame_hash_a: ?[]u8 = null,
    frame_hash_b: ?[]u8 = null,
    stage_name: ?[]u8 = null,
    stage_hash_a: ?[]u8 = null,
    stage_hash_b: ?[]u8 = null,
    system_name: ?[]u8 = null,
    system_hash_a: ?[]u8 = null,
    system_hash_b: ?[]u8 = null,
    archetype_id: ?u32 = null,
    comp_id: ?u32 = null,
    comp_name: ?[]u8 = null,
    column_hash_a: ?[]u8 = null,
    column_hash_b: ?[]u8 = null,
    entity_id: ?u32 = null,
    generation: ?u32 = null,
    field_name: ?[]u8 = null,
    field_offset: ?u32 = null,
    value_a: ?[]u8 = null,
    value_b: ?[]u8 = null,
    xor_bit_delta: ?[]u8 = null,
    first_differing_bit: ?u32 = null,

    pub fn deinit(self: *DiffReport) void {
        const a = self.allocator;
        inline for (.{
            "detail", "frame_hash_a", "frame_hash_b", "stage_name", "stage_hash_a", "stage_hash_b",
            "system_name", "system_hash_a", "system_hash_b", "comp_name", "column_hash_a",
            "column_hash_b", "field_name", "value_a", "value_b", "xor_bit_delta",
        }) |fld| {
            if (@field(self, fld)) |s| a.free(s);
        }
        self.* = undefined;
    }
    pub fn exitCode(self: *const DiffReport) u8 { return if (self.status == .identical) 0 else 1; }
};

fn sha256HexFixed(data: []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(data);
    var raw: [32]u8 = undefined;
    h.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn formatHashU64Alloc(a: std.mem.Allocator, h: u64) ReplayError![]u8 {
    return std.fmt.allocPrint(a, "0x{x:0>16}", .{h}) catch return error.OutOfMemory;
}

fn formatBytesScalarOrHexAlloc(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len == 0) return a.dupe(u8, "0x");
    if (bytes.len <= 8) {
        var val: u64 = 0;
        for (bytes, 0..) |b, i| val |= @as(u64, b) << @intCast(i * 8);
        return switch (bytes.len) {
            1 => std.fmt.allocPrint(a, "0x{x:0>2}", .{val}),
            2 => std.fmt.allocPrint(a, "0x{x:0>4}", .{val}),
            4 => std.fmt.allocPrint(a, "0x{x:0>8}", .{val}),
            8 => std.fmt.allocPrint(a, "0x{x:0>16}", .{val}),
            else => std.fmt.allocPrint(a, "0x{x}", .{val}),
        };
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "0x");
    const hex = "0123456789abcdef";
    for (bytes) |b| {
        try out.append(a, hex[b >> 4]);
        try out.append(a, hex[b & 0x0f]);
    }
    return out.toOwnedSlice(a);
}

fn parseHexPrefixedU64(s: []const u8) ?u64 {
    if (s.len < 3 or s.len > 18) return null;
    if (!(std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X"))) return null;
    return std.fmt.parseInt(u64, s[2..], 16) catch null;
}

fn parseHexBytesAlloc(a: std.mem.Allocator, s: []const u8) !?[]u8 {
    if (s.len < 4 or (s.len % 2) != 0) return null;
    if (!(std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X"))) return null;
    const body = s[2..];
    const out = try a.alloc(u8, body.len / 2);
    errdefer a.free(out);
    for (0..out.len) |i| {
        out[i] = std.fmt.parseInt(u8, body[i * 2 .. i * 2 + 2], 16) catch {
            a.free(out);
            return null;
        };
    }
    return out;
}

fn computeByteSliceBitDeltaAlloc(a: std.mem.Allocator, x: []const u8, y: []const u8) !BitDelta {
    const n = @max(x.len, y.len);
    if (n == 0) return .{ .xor_hex = try a.dupe(u8, "0x0"), .first_differing_bit = null };
    const xb = try a.alloc(u8, n);
    defer a.free(xb);
    var fbit: ?u32 = null;
    for (0..n) |i| {
        const d = (if (i < x.len) x[i] else 0) ^ (if (i < y.len) y[i] else 0);
        xb[i] = d;
        if (fbit == null and d != 0) fbit = @intCast(i * 8 + @ctz(d));
    }
    if (fbit == null) return .{ .xor_hex = try a.dupe(u8, "0x0"), .first_differing_bit = null };
    return .{ .xor_hex = try formatBytesScalarOrHexAlloc(a, xb), .first_differing_bit = fbit };
}

fn u64DeltaAlloc(a: std.mem.Allocator, ua: u64, ub: u64) !BitDelta {
    const diff = ua ^ ub;
    return .{
        .xor_hex = try std.fmt.allocPrint(a, "0x{x}", .{diff}),
        .first_differing_bit = if (diff == 0) null else @intCast(@ctz(diff)),
    };
}

pub fn computeFieldBitDeltaAlloc(a: std.mem.Allocator, fa: *const FieldDigest, fb: *const FieldDigest) !BitDelta {
    if (fa.is_binary and fb.is_binary) return computeByteSliceBitDeltaAlloc(a, fa.raw_bytes, fb.raw_bytes);
    if (parseHexPrefixedU64(fa.value)) |ua| if (parseHexPrefixedU64(fb.value)) |ub| return u64DeltaAlloc(a, ua, ub);
    if (try parseHexBytesAlloc(a, fa.value)) |ba| {
        defer a.free(ba);
        if (try parseHexBytesAlloc(a, fb.value)) |bb| {
            defer a.free(bb);
            return computeByteSliceBitDeltaAlloc(a, ba, bb);
        }
    }
    const ia = std.fmt.parseInt(u64, fa.value, 10) catch blk: {
        break :blk @as(?u64, @bitCast(std.fmt.parseInt(i64, fa.value, 10) catch break :blk null));
    };
    const ib = std.fmt.parseInt(u64, fb.value, 10) catch blk: {
        break :blk @as(?u64, @bitCast(std.fmt.parseInt(i64, fb.value, 10) catch break :blk null));
    };
    if (ia) |ua| if (ib) |ub| return u64DeltaAlloc(a, ua, ub);
    if (std.mem.indexOfAny(u8, fa.value, ".eE") != null or std.mem.indexOfAny(u8, fb.value, ".eE") != null) {
        const va = std.fmt.parseFloat(f64, fa.value) catch null;
        const vb = std.fmt.parseFloat(f64, fb.value) catch null;
        if (va) |xa| if (vb) |xb| return u64DeltaAlloc(a, @bitCast(xa), @bitCast(xb));
    }
    return computeByteSliceBitDeltaAlloc(a, fa.value, fb.value);
}

// ============================================================================
// Binary `.treplay` ("TSFGREP1") Codec — aligned to Track A (`#916`)
// ============================================================================

const BinReader = struct {
    buf: []const u8,
    pos: usize = 0,
    fn readBytes(self: *BinReader, n: usize) ReplayError![]const u8 {
        if (n > self.buf.len - self.pos) return error.TruncatedPayload;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn readU8(self: *BinReader) ReplayError!u8 { return (try self.readBytes(1))[0]; }
    fn readU16(self: *BinReader) ReplayError!u16 { return std.mem.readInt(u16, (try self.readBytes(2))[0..2], .little); }
    fn readU32(self: *BinReader) ReplayError!u32 { return std.mem.readInt(u32, (try self.readBytes(4))[0..4], .little); }
    fn readU64(self: *BinReader) ReplayError!u64 { return std.mem.readInt(u64, (try self.readBytes(8))[0..8], .little); }
    fn readStrAlloc(self: *BinReader, a: std.mem.Allocator) ReplayError![]u8 {
        const s = try self.readBytes(try self.readU32());
        return a.dupe(u8, s) catch return error.OutOfMemory;
    }
};

fn flushEntityGroup(a: std.mem.Allocator, ents: *std.ArrayList(EntityDigest), cur: *std.ArrayList(FieldDigest), eid: u32, gen: u32) ReplayError!void {
    const flds = cur.toOwnedSlice(a) catch return error.OutOfMemory;
    ents.append(a, .{ .entity_id = eid, .generation = gen, .fields = flds }) catch {
        for (flds) |*fl| fl.deinit(a);
        a.free(flds);
        return error.OutOfMemory;
    };
}

fn decodeBinaryDigestsAlloc(a: std.mem.Allocator, data: []const u8) ReplayError!?[]FrameDigest {
    var r = BinReader{ .buf = data };
    const mode = try r.readU8();
    _ = try r.readBytes(3);
    if (mode > DIGEST_MODE_FULL_HIERARCHY) return error.UnsupportedDigestEncoding;
    const frame_count = try r.readU32();
    if (frame_count > MAX_ITEMS_PER_LEVEL) return error.CorruptHeader;
    if (mode == DIGEST_MODE_NONE) return null;

    var frames = a.alloc(FrameDigest, frame_count) catch return error.OutOfMemory;
    var fi: usize = 0;
    errdefer {
        for (frames[0..fi]) |*x| x.deinit(a);
        a.free(frames);
    }
    while (fi < frame_count) : (fi += 1) {
        const frame_num = try r.readU32();
        const stage_count = try r.readU32();
        const frame_hash_u64 = try r.readU64();
        if (stage_count > MAX_ITEMS_PER_LEVEL) return error.CorruptHeader;
        var stages = a.alloc(StageDigest, stage_count) catch return error.OutOfMemory;
        var sti: usize = 0;
        errdefer {
            for (stages[0..sti]) |*x| x.deinit(a);
            a.free(stages);
        }
        while (sti < stage_count) : (sti += 1) {
            const st_name = try r.readStrAlloc(a);
            errdefer a.free(st_name);
            const sys_count = try r.readU32();
            const st_hash_u64 = try r.readU64();
            if (sys_count > MAX_ITEMS_PER_LEVEL) return error.CorruptHeader;
            var systems = a.alloc(SystemDigest, sys_count) catch return error.OutOfMemory;
            var syi: usize = 0;
            errdefer {
                for (systems[0..syi]) |*x| x.deinit(a);
                a.free(systems);
            }
            while (syi < sys_count) : (syi += 1) {
                const sy_name = try r.readStrAlloc(a);
                errdefer a.free(sy_name);
                const col_count = try r.readU32();
                const sy_hash_u64 = try r.readU64();
                if (col_count > MAX_ITEMS_PER_LEVEL) return error.CorruptHeader;
                var cols = a.alloc(ColumnDigest, col_count) catch return error.OutOfMemory;
                var ci: usize = 0;
                errdefer {
                    for (cols[0..ci]) |*x| x.deinit(a);
                    a.free(cols);
                }
                while (ci < col_count) : (ci += 1) {
                    const arch_id = try r.readU32();
                    const comp_id = try r.readU32();
                    const comp_name = try r.readStrAlloc(a);
                    errdefer a.free(comp_name);
                    const col_hash_u64 = try r.readU64();
                    const ef_count = try r.readU32();
                    if (ef_count > MAX_ITEMS_PER_LEVEL) return error.CorruptHeader;

                    var ents: std.ArrayList(EntityDigest) = .empty;
                    errdefer {
                        for (ents.items) |*e| e.deinit(a);
                        ents.deinit(a);
                    }
                    var cur: std.ArrayList(FieldDigest) = .empty;
                    errdefer {
                        for (cur.items) |*fl| fl.deinit(a);
                        cur.deinit(a);
                    }
                    var cur_eid: u32 = 0;
                    var cur_gen: u32 = 0;
                    var has_cur = false;
                    for (0..ef_count) |_| {
                        const eid = try r.readU32();
                        const gen = try r.readU32();
                        const fl_name = try r.readStrAlloc(a);
                        errdefer a.free(fl_name);
                        const foff = try r.readU32();
                        const vraw = try r.readBytes(try r.readU32());
                        const raw_dup = a.dupe(u8, vraw) catch return error.OutOfMemory;
                        errdefer a.free(raw_dup);
                        const val_hex = formatBytesScalarOrHexAlloc(a, raw_dup) catch return error.OutOfMemory;
                        errdefer a.free(val_hex);
                        if (has_cur and (eid != cur_eid or gen != cur_gen)) try flushEntityGroup(a, &ents, &cur, cur_eid, cur_gen);
                        cur_eid = eid;
                        cur_gen = gen;
                        has_cur = true;
                        cur.append(a, .{ .name = fl_name, .value = val_hex, .field_offset = foff, .is_binary = true, .raw_bytes = raw_dup }) catch return error.OutOfMemory;
                    }
                    if (has_cur) try flushEntityGroup(a, &ents, &cur, cur_eid, cur_gen);
                    cur.deinit(a);
                    const ents_owned = ents.toOwnedSlice(a) catch return error.OutOfMemory;
                    const col_hash = try formatHashU64Alloc(a, col_hash_u64);
                    cols[ci] = .{ .archetype_id = arch_id, .comp_id = comp_id, .comp_name = comp_name, .hash = col_hash, .entities = ents_owned };
                }
                systems[syi] = .{ .name = sy_name, .hash = try formatHashU64Alloc(a, sy_hash_u64), .columns = cols };
            }
            stages[sti] = .{ .name = st_name, .hash = try formatHashU64Alloc(a, st_hash_u64), .systems = systems };
        }
        frames[fi] = .{ .frame = frame_num, .hash = try formatHashU64Alloc(a, frame_hash_u64), .stages = stages };
    }
    return frames;
}

fn findFirstDivergentEventFrame(ev_a: []const u8, ev_b: []const u8) ?struct { frame: u32, kind: u16 } {
    var ra = BinReader{ .buf = ev_a };
    var rb = BinReader{ .buf = ev_b };
    const n = @min(ra.readU32() catch return null, rb.readU32() catch return null);
    for (0..n) |_| {
        const fa = ra.readU32() catch return null;
        const ka = ra.readU16() catch return null;
        _ = ra.readU16() catch return null;
        const ida = ra.readU64() catch return null;
        const pa = ra.readBytes(ra.readU32() catch return null) catch return null;
        const fb = rb.readU32() catch return null;
        const kb = rb.readU16() catch return null;
        _ = rb.readU16() catch return null;
        const idb = rb.readU64() catch return null;
        const pb = rb.readBytes(rb.readU32() catch return null) catch return null;
        if (fa != fb or ka != kb or ida != idb or !std.mem.eql(u8, pa, pb)) return .{ .frame = @min(fa, fb), .kind = ka };
    }
    return null;
}

fn appendU32(out: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(a, &b);
}
fn appendU64(out: *std.ArrayList(u8), a: std.mem.Allocator, v: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try out.appendSlice(a, &b);
}
fn appendLenStr(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    try appendU32(out, a, @intCast(s.len));
    try out.appendSlice(a, s);
}

pub fn encodeTReplayAlloc(
    a: std.mem.Allocator, flags: u32, start_frame: u32, frame_count: u32,
    world_seed: u64, base_snapshot: []const u8, events: []const u8, digests: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, TREPLAY_HEADER_LEN + base_snapshot.len + events.len + digests.len);
    try out.appendSlice(a, TREPLAY_MAGIC);
    try appendU32(&out, a, TREPLAY_VERSION);
    try appendU32(&out, a, flags);
    try appendU32(&out, a, start_frame);
    try appendU32(&out, a, frame_count);
    try appendU64(&out, a, world_seed);
    try appendU32(&out, a, @intCast(base_snapshot.len));
    try appendU32(&out, a, @intCast(events.len));
    try appendU32(&out, a, @intCast(digests.len));
    try appendU32(&out, a, 0);
    try out.appendSlice(a, base_snapshot);
    try out.appendSlice(a, events);
    try out.appendSlice(a, digests);
    return out.toOwnedSlice(a);
}

// ============================================================================
// Structured JSON Trace Parser
// ============================================================================

fn jsonStrOrEmpty(a: std.mem.Allocator, obj: std.json.ObjectMap, k1: []const u8, k2: ?[]const u8) ReplayError![]u8 {
    const node = obj.get(k1) orelse (if (k2) |kk| obj.get(kk) else null);
    const s = if (node) |nv| (if (nv == .string) nv.string else "") else "";
    return a.dupe(u8, s) catch return error.OutOfMemory;
}

fn jsonOptArray(obj: std.json.ObjectMap, key: []const u8) ReplayError![]const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    if (v != .array) return error.InvalidJsonTrace;
    return v.array.items;
}

fn jsonValueToStringAlloc(a: std.mem.Allocator, val: std.json.Value) ReplayError![]u8 {
    return switch (val) {
        .string => |s| a.dupe(u8, s) catch return error.OutOfMemory,
        .integer => |i| std.fmt.allocPrint(a, "{d}", .{i}) catch return error.OutOfMemory,
        .float => |f| std.fmt.allocPrint(a, "{d}", .{f}) catch return error.OutOfMemory,
        .number_string => |s| a.dupe(u8, s) catch return error.OutOfMemory,
        .bool => |b| a.dupe(u8, if (b) "true" else "false") catch return error.OutOfMemory,
        .null => a.dupe(u8, "null") catch return error.OutOfMemory,
        else => return error.InvalidJsonTrace,
    };
}

fn jsonGetU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0 and i <= std.math.maxInt(u32)) @intCast(i) else null,
        .number_string, .string => |s| std.fmt.parseInt(u32, s, 0) catch null,
        else => null,
    };
}

fn jsonGetHashAlloc(a: std.mem.Allocator, obj: std.json.ObjectMap, k1: []const u8, k2: []const u8) ReplayError![]u8 {
    const v = obj.get(k1) orelse obj.get(k2) orelse return a.dupe(u8, "") catch return error.OutOfMemory;
    return switch (v) {
        .integer => |i| formatHashU64Alloc(a, @bitCast(i)),
        .string, .number_string => |s| a.dupe(u8, s) catch return error.OutOfMemory,
        else => return error.InvalidJsonTrace,
    };
}

fn parseEntityHandleJson(obj: std.json.ObjectMap) ReplayError!struct { id: u32, gen: u32 } {
    if (obj.get("entity")) |ev| {
        switch (ev) {
            .integer => |i| {
                const ph: u64 = @bitCast(i);
                return .{ .id = @truncate(ph), .gen = @truncate(ph >> 32) };
            },
            .number_string => |s| {
                const ph = std.fmt.parseInt(u64, s, 0) catch return error.InvalidJsonTrace;
                return .{ .id = @truncate(ph), .gen = @truncate(ph >> 32) };
            },
            .string => |s| {
                if (std.mem.indexOfScalar(u8, s, ':')) |c| {
                    return .{
                        .id = std.fmt.parseInt(u32, s[0..c], 0) catch return error.InvalidJsonTrace,
                        .gen = std.fmt.parseInt(u32, s[c + 1 ..], 0) catch return error.InvalidJsonTrace,
                    };
                }
                const ph = std.fmt.parseInt(u64, s, 0) catch return error.InvalidJsonTrace;
                return .{ .id = @truncate(ph), .gen = @truncate(ph >> 32) };
            },
            .object => |sub| return .{
                .id = jsonGetU32(sub, "entityId") orelse jsonGetU32(sub, "id") orelse jsonGetU32(sub, "index") orelse return error.InvalidJsonTrace,
                .gen = jsonGetU32(sub, "generation") orelse jsonGetU32(sub, "gen") orelse 0,
            },
            else => return error.InvalidJsonTrace,
        }
    }
    return .{
        .id = jsonGetU32(obj, "entityId") orelse jsonGetU32(obj, "id") orelse jsonGetU32(obj, "index") orelse return error.InvalidJsonTrace,
        .gen = jsonGetU32(obj, "generation") orelse jsonGetU32(obj, "gen") orelse 0,
    };
}

fn parseJsonFramesAlloc(a: std.mem.Allocator, data: []const u8) ReplayError![]FrameDigest {
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return error.InvalidJsonTrace;
    defer parsed.deinit();
    const frame_arr: []const std.json.Value = switch (parsed.value) {
        .object => |root| try jsonOptArray(root, "frames"),
        .array => |arr| arr.items,
        else => return error.InvalidJsonTrace,
    };
    if (parsed.value == .object and parsed.value.object.get("frames") == null) return error.InvalidJsonTrace;

    var frames = a.alloc(FrameDigest, frame_arr.len) catch return error.OutOfMemory;
    var fi: usize = 0;
    errdefer {
        for (frames[0..fi]) |*x| x.deinit(a);
        a.free(frames);
    }
    for (frame_arr) |fv| {
        if (fv != .object) return error.InvalidJsonTrace;
        const fobj = fv.object;
        const fnum = jsonGetU32(fobj, "frame") orelse @as(u32, @intCast(fi));
        const fhash = try jsonGetHashAlloc(a, fobj, "hash", "frameHash");
        errdefer a.free(fhash);
        const st_items = try jsonOptArray(fobj, "stages");
        var stages = a.alloc(StageDigest, st_items.len) catch return error.OutOfMemory;
        var sti: usize = 0;
        errdefer {
            for (stages[0..sti]) |*x| x.deinit(a);
            a.free(stages);
        }
        for (st_items) |sv| {
            if (sv != .object) return error.InvalidJsonTrace;
            const sobj = sv.object;
            const st_name = try jsonStrOrEmpty(a, sobj, "name", null);
            errdefer a.free(st_name);
            const st_hash = try jsonGetHashAlloc(a, sobj, "hash", "stageHash");
            errdefer a.free(st_hash);
            const sy_items = try jsonOptArray(sobj, "systems");
            var systems = a.alloc(SystemDigest, sy_items.len) catch return error.OutOfMemory;
            var syi: usize = 0;
            errdefer {
                for (systems[0..syi]) |*x| x.deinit(a);
                a.free(systems);
            }
            for (sy_items) |yv| {
                if (yv != .object) return error.InvalidJsonTrace;
                const yobj = yv.object;
                const sy_name = try jsonStrOrEmpty(a, yobj, "name", null);
                errdefer a.free(sy_name);
                const sy_hash = try jsonGetHashAlloc(a, yobj, "hash", "systemHash");
                errdefer a.free(sy_hash);
                const co_items = try jsonOptArray(yobj, "columns");
                var cols = a.alloc(ColumnDigest, co_items.len) catch return error.OutOfMemory;
                var ci: usize = 0;
                errdefer {
                    for (cols[0..ci]) |*x| x.deinit(a);
                    a.free(cols);
                }
                for (co_items) |cv| {
                    if (cv != .object) return error.InvalidJsonTrace;
                    const cobj = cv.object;
                    const cname = try jsonStrOrEmpty(a, cobj, "compName", "comp_name");
                    errdefer a.free(cname);
                    const chash = try jsonGetHashAlloc(a, cobj, "hash", "columnHash");
                    errdefer a.free(chash);
                    const en_items = try jsonOptArray(cobj, "entities");
                    var ents = a.alloc(EntityDigest, en_items.len) catch return error.OutOfMemory;
                    var ei: usize = 0;
                    errdefer {
                        for (ents[0..ei]) |*x| x.deinit(a);
                        a.free(ents);
                    }
                    for (en_items) |ev| {
                        if (ev != .object) return error.InvalidJsonTrace;
                        const handle = try parseEntityHandleJson(ev.object);
                        const fl_items = try jsonOptArray(ev.object, "fields");
                        var flds = a.alloc(FieldDigest, fl_items.len) catch return error.OutOfMemory;
                        var fli: usize = 0;
                        errdefer {
                            for (flds[0..fli]) |*x| x.deinit(a);
                            a.free(flds);
                        }
                        for (fl_items) |flv| {
                            if (flv != .object) return error.InvalidJsonTrace;
                            const flobj = flv.object;
                            const fl_name = try jsonStrOrEmpty(a, flobj, "name", null);
                            errdefer a.free(fl_name);
                            const vnode = flobj.get("oldOrVal") orelse flobj.get("value") orelse flobj.get("val") orelse return error.InvalidJsonTrace;
                            flds[fli] = .{ .name = fl_name, .value = try jsonValueToStringAlloc(a, vnode), .field_offset = jsonGetU32(flobj, "offset") };
                            fli += 1;
                        }
                        ents[ei] = .{ .entity_id = handle.id, .generation = handle.gen, .fields = flds };
                        ei += 1;
                    }
                    cols[ci] = .{
                        .archetype_id = jsonGetU32(cobj, "archetypeId") orelse jsonGetU32(cobj, "archetype_id") orelse 0,
                        .comp_id = jsonGetU32(cobj, "compId") orelse jsonGetU32(cobj, "comp_id") orelse 0,
                        .comp_name = cname,
                        .hash = chash,
                        .entities = ents,
                    };
                    ci += 1;
                }
                systems[syi] = .{ .name = sy_name, .hash = sy_hash, .columns = cols };
                syi += 1;
            }
            stages[sti] = .{ .name = st_name, .hash = st_hash, .systems = systems };
            sti += 1;
        }
        frames[fi] = .{ .frame = fnum, .hash = fhash, .stages = stages };
        fi += 1;
    }
    return frames;
}

pub fn loadTraceBytesAlloc(a: std.mem.Allocator, bytes: []const u8) ReplayError!TraceDoc {
    const trimmed = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return error.CorruptHeader;

    if (bytes.len >= TREPLAY_MAGIC.len and std.mem.eql(u8, bytes[0..8], TREPLAY_MAGIC)) {
        if (bytes.len < TREPLAY_HEADER_LEN) return error.TruncatedPayload;
        if (std.mem.readInt(u32, bytes[8..12], .little) != TREPLAY_VERSION) return error.UnsupportedVersion;
        const base_len = std.mem.readInt(u32, bytes[32..36], .little);
        const events_len = std.mem.readInt(u32, bytes[36..40], .little);
        const digests_len = std.mem.readInt(u32, bytes[40..44], .little);
        if (@as(usize, TREPLAY_HEADER_LEN) +| base_len +| events_len +| digests_len != bytes.len) return error.TruncatedPayload;
        const ev_off: usize = TREPLAY_HEADER_LEN + base_len;
        const dig_off: usize = ev_off + events_len;
        const dig_slice = bytes[dig_off..bytes.len];
        var doc = TraceDoc{
            .allocator = a,
            .format = "treplay",
            .is_treplay = true,
            .flags = std.mem.readInt(u32, bytes[12..16], .little),
            .start_frame = std.mem.readInt(u32, bytes[16..20], .little),
            .frame_count = std.mem.readInt(u32, bytes[20..24], .little),
            .world_seed = std.mem.readInt(u64, bytes[24..32], .little),
            .base_snapshot_hash = sha256HexFixed(bytes[TREPLAY_HEADER_LEN..ev_off]),
            .base_snapshot_len = base_len,
            .events_hash = sha256HexFixed(bytes[ev_off..dig_off]),
            .events_len = events_len,
            .has_digests = dig_slice.len > 0,
        };
        if (dig_slice.len > 0) {
            const dt = std.mem.trimStart(u8, dig_slice, " \t\r\n");
            if (dt.len > 0 and (dt[0] == '{' or dt[0] == '[')) {
                doc.frames = try parseJsonFramesAlloc(a, dig_slice);
            } else if (dig_slice.len >= 8) {
                if (try decodeBinaryDigestsAlloc(a, dig_slice)) |frames| doc.frames = frames else doc.has_digests = false;
            } else return error.UnsupportedDigestEncoding;
        }
        return doc;
    }

    if (trimmed[0] == '{' or trimmed[0] == '[') {
        const frames = try parseJsonFramesAlloc(a, bytes);
        return .{ .allocator = a, .format = "json", .frame_count = @intCast(frames.len), .has_digests = true, .frames = frames };
    }
    return error.CorruptHeader;
}

// ============================================================================
// Hierarchical O(log F) Desync Bisector & Formatters
// ============================================================================

fn buildSortedIndicesAlloc(a: std.mem.Allocator, frames: []const FrameDigest) ![]usize {
    const idx = try a.alloc(usize, frames.len);
    var sorted = true;
    for (0..frames.len) |i| {
        idx[i] = i;
        if (i > 0 and frames[i].frame < frames[i - 1].frame) sorted = false;
    }
    if (!sorted) {
        const Ctx = struct { fr: []const FrameDigest };
        std.mem.sort(usize, idx, Ctx{ .fr = frames }, struct {
            fn lt(ctx: Ctx, x: usize, y: usize) bool { return ctx.fr[x].frame < ctx.fr[y].frame; }
        }.lt);
    }
    return idx;
}

fn drillIntoFrame(a: std.mem.Allocator, rep: *DiffReport, fa: *const FrameDigest, fb: *const FrameDigest) !void {
    rep.frame = fa.frame;
    rep.frame_hash_a = try a.dupe(u8, fa.hash);
    rep.frame_hash_b = try a.dupe(u8, fb.hash);

    var st_idx: ?usize = null;
    for (0..@min(fa.stages.len, fb.stages.len)) |i| {
        if (!std.mem.eql(u8, fa.stages[i].name, fb.stages[i].name) or !std.mem.eql(u8, fa.stages[i].hash, fb.stages[i].hash)) {
            st_idx = i;
            break;
        }
    }
    const si = st_idx orelse {
        if (fa.stages.len != fb.stages.len) rep.detail = try std.fmt.allocPrint(a, "stage count mismatch at frame {d}: {d} vs {d}", .{ fa.frame, fa.stages.len, fb.stages.len });
        return;
    };
    const sta = &fa.stages[si];
    const stb = &fb.stages[si];
    rep.stage_name = try a.dupe(u8, sta.name);
    rep.stage_hash_a = try a.dupe(u8, sta.hash);
    rep.stage_hash_b = try a.dupe(u8, stb.hash);

    var sy_idx: ?usize = null;
    for (0..@min(sta.systems.len, stb.systems.len)) |i| {
        if (!std.mem.eql(u8, sta.systems[i].name, stb.systems[i].name) or !std.mem.eql(u8, sta.systems[i].hash, stb.systems[i].hash)) {
            sy_idx = i;
            break;
        }
    }
    const yi = sy_idx orelse {
        if (sta.systems.len != stb.systems.len) rep.detail = try std.fmt.allocPrint(a, "system count mismatch in stage '{s}': {d} vs {d}", .{ sta.name, sta.systems.len, stb.systems.len });
        return;
    };
    const sya = &sta.systems[yi];
    const syb = &stb.systems[yi];
    rep.system_name = try a.dupe(u8, sya.name);
    rep.system_hash_a = try a.dupe(u8, sya.hash);
    rep.system_hash_b = try a.dupe(u8, syb.hash);

    var co_idx: ?usize = null;
    for (0..@min(sya.columns.len, syb.columns.len)) |i| {
        const ca = &sya.columns[i];
        const cb = &syb.columns[i];
        if (ca.archetype_id != cb.archetype_id or ca.comp_id != cb.comp_id or
            !std.mem.eql(u8, ca.comp_name, cb.comp_name) or !std.mem.eql(u8, ca.hash, cb.hash))
        {
            co_idx = i;
            break;
        }
    }
    const ci = co_idx orelse {
        if (sya.columns.len != syb.columns.len) rep.detail = try std.fmt.allocPrint(a, "column count mismatch in system '{s}': {d} vs {d}", .{ sya.name, sya.columns.len, syb.columns.len });
        return;
    };
    const coa = &sya.columns[ci];
    const cob = &syb.columns[ci];
    rep.archetype_id = coa.archetype_id;
    rep.comp_id = coa.comp_id;
    rep.comp_name = try a.dupe(u8, coa.comp_name);
    rep.column_hash_a = try a.dupe(u8, coa.hash);
    rep.column_hash_b = try a.dupe(u8, cob.hash);

    for (0..@min(coa.entities.len, cob.entities.len)) |ei| {
        const ea = &coa.entities[ei];
        const eb = &cob.entities[ei];
        if (ea.entity_id != eb.entity_id or ea.generation != eb.generation) {
            rep.entity_id = ea.entity_id;
            rep.generation = ea.generation;
            rep.detail = try std.fmt.allocPrint(a, "entity handle mismatch: ({d}:{d}) vs ({d}:{d})", .{ ea.entity_id, ea.generation, eb.entity_id, eb.generation });
            return;
        }
        for (0..@min(ea.fields.len, eb.fields.len)) |fli| {
            const fla = &ea.fields[fli];
            const flb = &eb.fields[fli];
            const diff = if (fla.is_binary and flb.is_binary) !std.mem.eql(u8, fla.raw_bytes, flb.raw_bytes) else !std.mem.eql(u8, fla.value, flb.value);
            if (!std.mem.eql(u8, fla.name, flb.name) or diff) {
                rep.entity_id = ea.entity_id;
                rep.generation = ea.generation;
                rep.field_name = try a.dupe(u8, fla.name);
                rep.field_offset = fla.field_offset;
                rep.value_a = try a.dupe(u8, fla.value);
                rep.value_b = try a.dupe(u8, flb.value);
                var bd = try computeFieldBitDeltaAlloc(a, fla, flb);
                defer bd.deinit(a);
                rep.xor_bit_delta = try a.dupe(u8, bd.xor_hex);
                rep.first_differing_bit = bd.first_differing_bit;
                return;
            }
        }
        if (ea.fields.len != eb.fields.len) {
            rep.entity_id = ea.entity_id;
            rep.generation = ea.generation;
            rep.detail = try std.fmt.allocPrint(a, "field count mismatch on entity ({d}:{d}): {d} vs {d}", .{ ea.entity_id, ea.generation, ea.fields.len, eb.fields.len });
            return;
        }
    }
    if (coa.entities.len != cob.entities.len) {
        rep.detail = try std.fmt.allocPrint(a, "entity count mismatch in column '{s}': {d} vs {d}", .{ coa.comp_name, coa.entities.len, cob.entities.len });
    }
}

pub fn bisectTracesAlloc(a: std.mem.Allocator, t_a: *const TraceDoc, t_b: *const TraceDoc) !DiffReport {
    var rep = DiffReport{
        .allocator = a,
        .status = .identical,
        .kind = "none",
        .format_a = t_a.format,
        .format_b = t_b.format,
        .total_frames_a = if (t_a.has_digests) t_a.frames.len else t_a.frame_count,
        .total_frames_b = if (t_b.has_digests) t_b.frames.len else t_b.frame_count,
    };
    errdefer rep.deinit();

    if (!t_a.has_digests or !t_b.has_digests) {
        if (t_a.is_treplay and t_b.is_treplay) {
            if (t_a.world_seed != t_b.world_seed) {
                rep.status = .diverged;
                rep.kind = "seed";
                rep.detail = try std.fmt.allocPrint(a, "world_seed mismatch: {d} vs {d}", .{ t_a.world_seed, t_b.world_seed });
            } else if (!std.mem.eql(u8, &t_a.base_snapshot_hash, &t_b.base_snapshot_hash)) {
                rep.status = .diverged;
                rep.kind = "base_snapshot";
                rep.detail = try std.fmt.allocPrint(a, "base_snapshot hash mismatch: {s} vs {s}", .{ t_a.base_snapshot_hash, t_b.base_snapshot_hash });
            } else if (!std.mem.eql(u8, &t_a.events_hash, &t_b.events_hash)) {
                rep.status = .diverged;
                rep.kind = "events";
                rep.detail = try std.fmt.allocPrint(a, "events log hash mismatch: {s} vs {s}", .{ t_a.events_hash, t_b.events_hash });
            } else if (t_a.start_frame != t_b.start_frame or t_a.frame_count != t_b.frame_count) {
                rep.status = .diverged;
                rep.kind = "frame_count";
                rep.detail = try std.fmt.allocPrint(a, "frame window mismatch: start={d} count={d} vs start={d} count={d}", .{ t_a.start_frame, t_a.frame_count, t_b.start_frame, t_b.frame_count });
            }
            return rep;
        }
        rep.status = .diverged;
        rep.kind = "missing_digests";
        rep.detail = try a.dupe(u8, "cannot bisect trace without hierarchical digests against a JSON trace");
        return rep;
    }

    const idx_a = try buildSortedIndicesAlloc(a, t_a.frames);
    defer a.free(idx_a);
    const idx_b = try buildSortedIndicesAlloc(a, t_b.frames);
    defer a.free(idx_b);

    const common = @min(idx_a.len, idx_b.len);
    var lo: usize = 0;
    var hi: usize = common;
    var probes: u32 = 0;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        probes += 1;
        const fa = &t_a.frames[idx_a[mid]];
        const fb = &t_b.frames[idx_b[mid]];
        if (fa.frame == fb.frame and std.mem.eql(u8, fa.hash, fb.hash)) lo = mid + 1 else hi = mid;
    }
    rep.binary_search_probes = probes;
    if (lo == common) {
        if (idx_a.len != idx_b.len) {
            rep.status = .diverged;
            rep.kind = "frame_count";
            rep.detail = try std.fmt.allocPrint(a, "frame count mismatch after {d} matching frames: {d} vs {d}", .{ common, idx_a.len, idx_b.len });
        }
        return rep;
    }

    rep.status = .diverged;
    rep.kind = "frame";
    const fa = &t_a.frames[idx_a[lo]];
    const fb = &t_b.frames[idx_b[lo]];
    if (fa.frame != fb.frame) {
        rep.frame = @min(fa.frame, fb.frame);
        rep.frame_hash_a = try a.dupe(u8, fa.hash);
        rep.frame_hash_b = try a.dupe(u8, fb.hash);
        rep.detail = try std.fmt.allocPrint(a, "frame sequence mismatch: frame {d} vs {d}", .{ fa.frame, fb.frame });
        return rep;
    }
    try drillIntoFrame(a, &rep, fa, fb);
    return rep;
}

fn appendOptStr(out: *std.ArrayList(u8), a: std.mem.Allocator, val: ?[]const u8) !void {
    if (val) |s| try ju.appendJsonString(out, a, s) else try out.appendSlice(a, "null");
}
fn appendOptU32(out: *std.ArrayList(u8), a: std.mem.Allocator, val: ?u32) !void {
    if (val) |n| try out.print(a, "{d}", .{n}) else try out.appendSlice(a, "null");
}

pub fn formatReportJsonAlloc(a: std.mem.Allocator, rep: *const DiffReport) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "{\"status\":");
    try ju.appendJsonString(&out, a, @tagName(rep.status));
    try out.appendSlice(a, ",\"kind\":");
    try ju.appendJsonString(&out, a, rep.kind);
    try out.appendSlice(a, ",\"formatA\":");
    try ju.appendJsonString(&out, a, rep.format_a);
    try out.appendSlice(a, ",\"formatB\":");
    try ju.appendJsonString(&out, a, rep.format_b);
    try out.print(a, ",\"totalFramesA\":{d},\"totalFramesB\":{d},\"binarySearchProbes\":{d}", .{ rep.total_frames_a, rep.total_frames_b, rep.binary_search_probes });
    try out.appendSlice(a, ",\"frame\":"); try appendOptU32(&out, a, rep.frame);
    try out.appendSlice(a, ",\"frameHashA\":"); try appendOptStr(&out, a, rep.frame_hash_a);
    try out.appendSlice(a, ",\"frameHashB\":"); try appendOptStr(&out, a, rep.frame_hash_b);
    inline for (.{
        .{ "stageName", "stage_name" }, .{ "stageHashA", "stage_hash_a" }, .{ "stageHashB", "stage_hash_b" },
        .{ "systemName", "system_name" }, .{ "systemHashA", "system_hash_a" }, .{ "systemHashB", "system_hash_b" },
    }) |p| {
        try out.appendSlice(a, ",\"" ++ p[0] ++ "\":");
        try appendOptStr(&out, a, @field(rep, p[1]));
    }
    try out.appendSlice(a, ",\"archetypeId\":"); try appendOptU32(&out, a, rep.archetype_id);
    try out.appendSlice(a, ",\"compId\":"); try appendOptU32(&out, a, rep.comp_id);
    inline for (.{
        .{ "compName", "comp_name" }, .{ "columnHashA", "column_hash_a" }, .{ "columnHashB", "column_hash_b" },
    }) |p| {
        try out.appendSlice(a, ",\"" ++ p[0] ++ "\":");
        try appendOptStr(&out, a, @field(rep, p[1]));
    }
    try out.appendSlice(a, ",\"entityId\":"); try appendOptU32(&out, a, rep.entity_id);
    try out.appendSlice(a, ",\"generation\":"); try appendOptU32(&out, a, rep.generation);
    try out.appendSlice(a, ",\"fieldName\":"); try appendOptStr(&out, a, rep.field_name);
    try out.appendSlice(a, ",\"fieldOffset\":"); try appendOptU32(&out, a, rep.field_offset);
    try out.appendSlice(a, ",\"valueA\":"); try appendOptStr(&out, a, rep.value_a);
    try out.appendSlice(a, ",\"valueB\":"); try appendOptStr(&out, a, rep.value_b);
    try out.appendSlice(a, ",\"xorBitDelta\":"); try appendOptStr(&out, a, rep.xor_bit_delta);
    try out.appendSlice(a, ",\"firstDifferingBit\":"); try appendOptU32(&out, a, rep.first_differing_bit);
    try out.appendSlice(a, ",\"detail\":"); try appendOptStr(&out, a, rep.detail);
    try out.appendSlice(a, "}\n");
    return out.toOwnedSlice(a);
}

pub fn formatReportHumanAlloc(a: std.mem.Allocator, rep: *const DiffReport) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (rep.status == .identical) {
        try out.print(a, "IDENTICAL: {d} frame(s) matched ({d} binary-search probe(s)).\n", .{ rep.total_frames_a, rep.binary_search_probes });
        return out.toOwnedSlice(a);
    }
    try out.print(a, "DESYNC DETECTED ({s}, {d} binary-search probe(s)):\n", .{ rep.kind, rep.binary_search_probes });
    if (rep.frame) |fr| try out.print(a, "  Frame:     {d} ({s} vs {s})\n", .{ fr, rep.frame_hash_a orelse "-", rep.frame_hash_b orelse "-" });
    if (rep.stage_name) |sn| try out.print(a, "  Stage:     {s} ({s} vs {s})\n", .{ sn, rep.stage_hash_a orelse "-", rep.stage_hash_b orelse "-" });
    if (rep.system_name) |yn| try out.print(a, "  System:    {s} ({s} vs {s})\n", .{ yn, rep.system_hash_a orelse "-", rep.system_hash_b orelse "-" });
    if (rep.comp_name) |cn| try out.print(a, "  Column:    archetype={d} compId={d} compName={s} ({s} vs {s})\n", .{ rep.archetype_id orelse 0, rep.comp_id orelse 0, cn, rep.column_hash_a orelse "-", rep.column_hash_b orelse "-" });
    if (rep.entity_id) |eid| try out.print(a, "  Entity:    entityId={d} generation={d}\n", .{ eid, rep.generation orelse 0 });
    if (rep.field_name) |fnm| {
        try out.print(a, "  Field:     {s}", .{fnm});
        if (rep.field_offset) |foff| try out.print(a, " (offset={d})", .{foff});
        try out.print(a, " {s} vs {s} (xor={s}", .{ rep.value_a orelse "-", rep.value_b orelse "-", rep.xor_bit_delta orelse "-" });
        if (rep.first_differing_bit) |b| try out.print(a, ", firstBit={d})\n", .{b}) else try out.appendSlice(a, ")\n");
    }
    if (rep.detail) |d| try out.print(a, "  Detail:    {s}\n", .{d});
    return out.toOwnedSlice(a);
}

fn emitInvalidInput(io: std.Io, a: std.mem.Allocator, json_mode: bool, code: []const u8, msg: []const u8) !u8 {
    if (json_mode) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try out.appendSlice(a, "{\"status\":\"error\",\"code\":");
        try ju.appendJsonString(&out, a, code);
        try out.appendSlice(a, ",\"message\":");
        try ju.appendJsonString(&out, a, msg);
        try out.appendSlice(a, "}\n");
        try ju.writeStdout(io, out.items);
    }
    try ju.writeStderr(io, msg);
    try ju.writeStderr(io, "\n");
    return 2;
}

pub fn runReplayDiffCommand(a: std.mem.Allocator, io: std.Io, opts: args_mod.ReplayDiffOpts) !u8 {
    const abs_a = try ju.resolvePathAlloc(a, io, opts.trace_a);
    defer a.free(abs_a);
    const abs_b = try ju.resolvePathAlloc(a, io, opts.trace_b);
    defer a.free(abs_b);

    const bytes_a = ju.readFileAlloc(a, io, abs_a, MAX_TRACE_BYTES) catch |err| {
        const m = try std.fmt.allocPrint(a, "replay-diff: failed to read '{s}': {s}", .{ opts.trace_a, @errorName(err) });
        defer a.free(m);
        return emitInvalidInput(io, a, opts.json, "r-replay-io", m);
    };
    defer a.free(bytes_a);
    const bytes_b = ju.readFileAlloc(a, io, abs_b, MAX_TRACE_BYTES) catch |err| {
        const m = try std.fmt.allocPrint(a, "replay-diff: failed to read '{s}': {s}", .{ opts.trace_b, @errorName(err) });
        defer a.free(m);
        return emitInvalidInput(io, a, opts.json, "r-replay-io", m);
    };
    defer a.free(bytes_b);

    var doc_a = loadTraceBytesAlloc(a, bytes_a) catch |err| {
        const m = try std.fmt.allocPrint(a, "replay-diff: invalid traceA '{s}': {s}", .{ opts.trace_a, @errorName(err) });
        defer a.free(m);
        return emitInvalidInput(io, a, opts.json, "r-replay-format", m);
    };
    defer doc_a.deinit();
    var doc_b = loadTraceBytesAlloc(a, bytes_b) catch |err| {
        const m = try std.fmt.allocPrint(a, "replay-diff: invalid traceB '{s}': {s}", .{ opts.trace_b, @errorName(err) });
        defer a.free(m);
        return emitInvalidInput(io, a, opts.json, "r-replay-format", m);
    };
    defer doc_b.deinit();

    var rep = try bisectTracesAlloc(a, &doc_a, &doc_b);
    defer rep.deinit();
    if (rep.status == .diverged and std.mem.eql(u8, rep.kind, "events") and doc_a.is_treplay and doc_b.is_treplay) {
        const ea_off: usize = TREPLAY_HEADER_LEN + doc_a.base_snapshot_len;
        const eb_off: usize = TREPLAY_HEADER_LEN + doc_b.base_snapshot_len;
        if (findFirstDivergentEventFrame(bytes_a[ea_off .. ea_off + doc_a.events_len], bytes_b[eb_off .. eb_off + doc_b.events_len])) |evd| {
            rep.frame = evd.frame;
            if (rep.detail) |old| a.free(old);
            rep.detail = try std.fmt.allocPrint(a, "events log diverged at frame {d} (event_kind={d})", .{ evd.frame, evd.kind });
        }
    }
    const text = if (opts.json) try formatReportJsonAlloc(a, &rep) else try formatReportHumanAlloc(a, &rep);
    defer a.free(text);
    try ju.writeStdout(io, text);
    return rep.exitCode();
}

// ============================================================================
// Unit Tests
// ============================================================================

fn buildSyntheticDigestsAlloc(a: std.mem.Allocator, frame_count: u32, detail_frame: u32, mutate_from: ?u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, DIGEST_MODE_FULL_HIERARCHY);
    try out.appendSlice(a, &.{ 0, 0, 0 });
    try appendU32(&out, a, frame_count);
    for (0..frame_count) |fi| {
        const f: u32 = @intCast(fi);
        const div = if (mutate_from) |mf| f >= mf else false;
        const fhash: u64 = 0x1000_0000_0000_0000 +% (@as(u64, f) *% 0x9e3779b9) +% (if (div) @as(u64, 1) else 0);
        try appendU32(&out, a, f);
        try appendU32(&out, a, if (f == detail_frame) 2 else 0);
        try appendU64(&out, a, fhash);
        if (f == detail_frame) {
            const tag: u64 = if (div) 2 else 1;
            try appendLenStr(&out, a, "@update"); try appendU32(&out, a, 0); try appendU64(&out, a, 0xaaaa_1111);
            try appendLenStr(&out, a, "@physics"); try appendU32(&out, a, 1); try appendU64(&out, a, 0xbbbb_0000 + tag);
            try appendLenStr(&out, a, "integrateVelocity"); try appendU32(&out, a, 1); try appendU64(&out, a, 0xcccc_0000 + tag);
            try appendU32(&out, a, 7); try appendU32(&out, a, 3); try appendLenStr(&out, a, "Health"); try appendU64(&out, a, 0xdddd_0000 + tag);
            try appendU32(&out, a, 2);
            try appendU32(&out, a, 41); try appendU32(&out, a, 1); try appendLenStr(&out, a, "hp"); try appendU32(&out, a, 4); try appendU32(&out, a, 4); try appendU32(&out, a, 100);
            try appendU32(&out, a, 42); try appendU32(&out, a, 5); try appendLenStr(&out, a, "hp"); try appendU32(&out, a, 4); try appendU32(&out, a, 4);
            try appendU32(&out, a, if (div) (0x3f800000 | @as(u32, 0x08)) else 0x3f800000);
        }
    }
    return out.toOwnedSlice(a);
}

test "replay-diff O(log F) bisects 1200-frame binary .treplay with 1-bit mutation at frame 873 in < 50 ms" {
    const alloc = std.testing.allocator;
    const dig_a = try buildSyntheticDigestsAlloc(alloc, 1200, 873, null);
    defer alloc.free(dig_a);
    const dig_b = try buildSyntheticDigestsAlloc(alloc, 1200, 873, 873);
    defer alloc.free(dig_b);
    const rep_a = try encodeTReplayAlloc(alloc, TREPLAY_FLAG_BASE_SNAP | TREPLAY_FLAG_DIGESTS | TREPLAY_FLAG_FULL_HIERARCHY, 0, 1200, 42, "snap0", "ev0", dig_a);
    defer alloc.free(rep_a);
    const rep_b = try encodeTReplayAlloc(alloc, TREPLAY_FLAG_BASE_SNAP | TREPLAY_FLAG_DIGESTS | TREPLAY_FLAG_FULL_HIERARCHY, 0, 1200, 42, "snap0", "ev0", dig_b);
    defer alloc.free(rep_b);

    var doc_a = try loadTraceBytesAlloc(alloc, rep_a);
    defer doc_a.deinit();
    var doc_b = try loadTraceBytesAlloc(alloc, rep_b);
    defer doc_b.deinit();

    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    var rep = try bisectTracesAlloc(alloc, &doc_a, &doc_b);
    defer rep.deinit();
    const elapsed_ms = @as(f64, @floatFromInt(ju.elapsedNs(t0, std.testing.io))) / 1_000_000.0;

    try std.testing.expectEqual(@as(u8, 1), rep.exitCode());
    try std.testing.expect(elapsed_ms < 50.0);
    try std.testing.expect(rep.binary_search_probes <= 12);
    try std.testing.expectEqual(@as(u32, 873), rep.frame.?);
    try std.testing.expectEqualStrings("@physics", rep.stage_name.?);
    try std.testing.expectEqualStrings("integrateVelocity", rep.system_name.?);
    try std.testing.expectEqual(@as(u32, 7), rep.archetype_id.?);
    try std.testing.expectEqual(@as(u32, 3), rep.comp_id.?);
    try std.testing.expectEqualStrings("Health", rep.comp_name.?);
    try std.testing.expectEqual(@as(u32, 42), rep.entity_id.?);
    try std.testing.expectEqual(@as(u32, 5), rep.generation.?);
    try std.testing.expectEqualStrings("hp", rep.field_name.?);
    try std.testing.expectEqual(@as(u32, 4), rep.field_offset.?);
    try std.testing.expectEqualStrings("0x3f800000", rep.value_a.?);
    try std.testing.expectEqualStrings("0x3f800008", rep.value_b.?);
    try std.testing.expectEqualStrings("0x00000008", rep.xor_bit_delta.?);
    try std.testing.expectEqual(@as(u32, 3), rep.first_differing_bit.?);

    const json_out = try formatReportJsonAlloc(alloc, &rep);
    defer alloc.free(json_out);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_out, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("diverged", parsed.value.object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 873), parsed.value.object.get("frame").?.integer);
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("firstDifferingBit").?.integer);
}

test "replay-diff handles JSON 1200-frame bisection, identical traces, corrupt headers, and CLI args" {
    const alloc = std.testing.allocator;
    var ja: std.ArrayList(u8) = .empty;
    defer ja.deinit(alloc);
    var jb: std.ArrayList(u8) = .empty;
    defer jb.deinit(alloc);
    try ja.appendSlice(alloc, "{\"frames\":[");
    try jb.appendSlice(alloc, "{\"frames\":[");
    const entity_packed: u64 = (@as(u64, 9) << 32) | 123;
    for (0..1200) |i| {
        if (i > 0) {
            try ja.append(alloc, ',');
            try jb.append(alloc, ',');
        }
        const ha: u64 = 0x5500 +% i;
        const hb: u64 = if (i >= 873) ha ^ 0x10 else ha;
        if (i == 873) {
            try ja.print(alloc, "{{\"frame\":{d},\"hash\":\"0x{x:0>16}\",\"stages\":[{{\"name\":\"sim\",\"hash\":\"0x1\",\"systems\":[{{\"name\":\"dmg\",\"hash\":\"0x1\",\"columns\":[{{\"archetypeId\":2,\"compId\":4,\"compName\":\"Vital\",\"hash\":\"0x1\",\"entities\":[{{\"entity\":{d},\"fields\":[{{\"name\":\"hp\",\"oldOrVal\":\"0x3f800000\"}}]}}]}}]}}]}}]}}", .{ i, ha, entity_packed });
            try jb.print(alloc, "{{\"frame\":{d},\"hash\":\"0x{x:0>16}\",\"stages\":[{{\"name\":\"sim\",\"hash\":\"0x2\",\"systems\":[{{\"name\":\"dmg\",\"hash\":\"0x2\",\"columns\":[{{\"archetypeId\":2,\"compId\":4,\"compName\":\"Vital\",\"hash\":\"0x2\",\"entities\":[{{\"entity\":{d},\"fields\":[{{\"name\":\"hp\",\"oldOrVal\":\"0x3f800001\"}}]}}]}}]}}]}}]}}", .{ i, hb, entity_packed });
        } else {
            try ja.print(alloc, "{{\"frame\":{d},\"hash\":\"0x{x:0>16}\"}}", .{ i, ha });
            try jb.print(alloc, "{{\"frame\":{d},\"hash\":\"0x{x:0>16}\"}}", .{ i, hb });
        }
    }
    try ja.appendSlice(alloc, "]}");
    try jb.appendSlice(alloc, "]}");

    var doc_a = try loadTraceBytesAlloc(alloc, ja.items);
    defer doc_a.deinit();
    var doc_b = try loadTraceBytesAlloc(alloc, jb.items);
    defer doc_b.deinit();

    var rep = try bisectTracesAlloc(alloc, &doc_a, &doc_b);
    defer rep.deinit();
    try std.testing.expectEqual(@as(u8, 1), rep.exitCode());
    try std.testing.expectEqual(@as(u32, 873), rep.frame.?);
    try std.testing.expectEqual(@as(u32, 123), rep.entity_id.?);
    try std.testing.expectEqual(@as(u32, 9), rep.generation.?);
    try std.testing.expectEqualStrings("0x1", rep.xor_bit_delta.?);
    try std.testing.expectEqual(@as(u32, 0), rep.first_differing_bit.?);

    var rep_eq = try bisectTracesAlloc(alloc, &doc_a, &doc_a);
    defer rep_eq.deinit();
    try std.testing.expectEqual(@as(u8, 0), rep_eq.exitCode());
    try std.testing.expect(rep_eq.binary_search_probes <= 12);

    try std.testing.expectError(error.CorruptHeader, loadTraceBytesAlloc(alloc, "BADMAGIC123456"));
    var bad_ver = try encodeTReplayAlloc(alloc, 0, 0, 1, 1, "", "", "");
    defer alloc.free(bad_ver);
    std.mem.writeInt(u32, bad_ver[8..12], 99, .little);
    try std.testing.expectError(error.UnsupportedVersion, loadTraceBytesAlloc(alloc, bad_ver));
    try std.testing.expectError(error.TruncatedPayload, loadTraceBytesAlloc(alloc, bad_ver[0..20]));
    try std.testing.expectError(error.InvalidJsonTrace, loadTraceBytesAlloc(alloc, "{\"notFrames\":[]}"));
    const bad_dig = [_]u8{ 99, 0, 0, 0, 0, 0, 0, 0 };
    const bad_dig_rep = try encodeTReplayAlloc(alloc, TREPLAY_FLAG_DIGESTS, 0, 0, 1, "", "", &bad_dig);
    defer alloc.free(bad_dig_rep);
    try std.testing.expectError(error.UnsupportedDigestEncoding, loadTraceBytesAlloc(alloc, bad_dig_rep));

    const dl_a = try encodeTReplayAlloc(alloc, 0, 0, 60, 7, "base", "ev-1", "");
    defer alloc.free(dl_a);
    const dl_b = try encodeTReplayAlloc(alloc, 0, 0, 60, 7, "base", "ev-2", "");
    defer alloc.free(dl_b);
    var ddoc_a = try loadTraceBytesAlloc(alloc, dl_a);
    defer ddoc_a.deinit();
    var ddoc_b = try loadTraceBytesAlloc(alloc, dl_b);
    defer ddoc_b.deinit();
    var dl_eq = try bisectTracesAlloc(alloc, &ddoc_a, &ddoc_a);
    defer dl_eq.deinit();
    try std.testing.expectEqual(@as(u8, 0), dl_eq.exitCode());
    var dl_diff = try bisectTracesAlloc(alloc, &ddoc_a, &ddoc_b);
    defer dl_diff.deinit();
    try std.testing.expectEqual(@as(u8, 1), dl_diff.exitCode());
    try std.testing.expectEqualStrings("events", dl_diff.kind);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const rd = try args_mod.parseArgs(aa, &.{ "replay-diff", "a.treplay", "b.treplay", "--json" });
    try std.testing.expect(rd == .replay_diff and rd.replay_diff.json);
    const tr_pf = try args_mod.parseArgs(aa, &.{ "trace", "m.ts", "--trace-perfetto", "p.json" });
    try std.testing.expect(tr_pf == .trace and tr_pf.trace.out_path == null and std.mem.eql(u8, tr_pf.trace.trace_perfetto.?, "p.json"));
    const rn_pf = try args_mod.parseArgs(aa, &.{ "run", "m.tbc", "--trace-perfetto=p.json" });
    try std.testing.expect(rn_pf == .run and std.mem.eql(u8, rn_pf.run.trace_perfetto.?, "p.json"));
    try std.testing.expect((try args_mod.parseArgs(aa, &.{"replay-diff", "only_one"})) == .usage_error);
}
