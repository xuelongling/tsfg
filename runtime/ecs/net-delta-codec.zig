// SPDX-License-Identifier: MIT
//! Deterministic LSB-First Bit-Packed Delta Codec for `@net_sync`, `@net_bits(N)`,
//! and `@net_quantize(min, max, step)` (Spec Ch.4.3).
//!
//! Wire format (LSB-first bit stream):
//!   - Bits are appended starting at bit 0 (LSB) of byte 0 and advance toward bit 7 (MSB),
//!     then byte 1 bit 0, etc. Any trailing unused bits in the final byte are zero-padded.
//!   - Row delta:
//!       * 1 bit `row_changed` (0 => skip entire row, 1 => dirty mask + changed fields follow).
//!       * `synced_field_count` bits `dirty_mask` (bit `k` set iff k-th `@net_sync` field changed).
//!       * Changed field payloads encoded in ascending field index order using `@net_quantize`,
//!         `@net_bits(N)` (unsigned or ZigZag signed), or natural bit width.
//!   - Chunk delta:
//!       * 16 bits `row_count` (LE in LSB-first bit order).
//!       * 1 bit `any_changed` (0 => entire chunk unchanged, 0 extra bits!).
//!       * If `any_changed == 1`, `row_count` sequential row deltas follow.
const std = @import("std");
const storage = @import("archetype-storage.zig");

const DynamicColumn = storage.DynamicColumn;

pub const NetCodecError = error{
    InvalidBitWidth,
    InvalidQuantizeSpec,
    QuantizeBitsOverflow,
    ValueOutOfRange,
    NonFiniteFloat,
    TruncatedBitstream,
    CorruptBitstream,
    FieldMismatch,
    RowCountMismatch,
    OutOfMemory,
};

pub const NetFieldKind = enum(u8) {
    unsigned_int = 0,
    signed_int = 1,
    boolean = 2,
    float32 = 3,
    float64 = 4,
};

/// Network serialization field descriptor matching Core IR Wave 0 `FieldMetaRec`
/// (`netSync`, `hasNetBits`, `netBits`, `hasNetQuantize`, `quantMin`, `quantMax`, `quantStep`).
pub const NetFieldSpec = struct {
    name: []const u8 = "",
    kind: NetFieldKind = .unsigned_int,
    net_sync: bool = false,
    has_net_bits: bool = false,
    net_bits: u32 = 0,
    has_net_quantize: bool = false,
    quant_min: f64 = 0.0,
    quant_max: f64 = 0.0,
    quant_step: f64 = 0.0,
};

pub const NetValue = union(NetFieldKind) {
    unsigned_int: u64,
    signed_int: i64,
    boolean: bool,
    float32: f32,
    float64: f64,
};

// ============================================================================
// Integer Bit Helpers & ZigZag Signed Encoding
// ============================================================================
pub inline fn zigzagEncode(v: i64) u64 {
    const u: u64 = @bitCast(v);
    const sign: u64 = @bitCast(v >> 63);
    return (u << 1) ^ sign;
}

pub inline fn zigzagDecode(z: u64) i64 {
    const sign: u64 = 0 -% (z & 1);
    return @bitCast((z >> 1) ^ sign);
}

pub fn bitsRequiredU64(max_val: u64) u7 {
    if (max_val == 0) return 1;
    return @intCast(64 - @clz(max_val));
}

pub fn validateQuantize(spec: NetFieldSpec) NetCodecError!struct { max_code: u64, bit_width: u7 } {
    if (!std.math.isFinite(spec.quant_min) or
        !std.math.isFinite(spec.quant_max) or
        !std.math.isFinite(spec.quant_step) or
        spec.quant_step <= 0.0 or
        spec.quant_max <= spec.quant_min)
    {
        return error.InvalidQuantizeSpec;
    }
    const span = spec.quant_max - spec.quant_min;
    if (!std.math.isFinite(span)) return error.InvalidQuantizeSpec;
    const steps_f = @ceil(span / spec.quant_step);
    if (!std.math.isFinite(steps_f) or steps_f < 0.0 or steps_f >= 18446744073709551616.0) {
        return error.InvalidQuantizeSpec;
    }
    const max_code: u64 = @intFromFloat(steps_f);
    const min_bits = bitsRequiredU64(max_code);
    if (spec.has_net_bits) {
        if (spec.net_bits == 0 or spec.net_bits > 64) return error.InvalidBitWidth;
        if (min_bits > spec.net_bits) return error.QuantizeBitsOverflow;
        return .{ .max_code = max_code, .bit_width = @intCast(spec.net_bits) };
    }
    return .{ .max_code = max_code, .bit_width = min_bits };
}

pub fn quantizeF64(value: f64, spec: NetFieldSpec) NetCodecError!struct { code: u64, bit_width: u7 } {
    if (!std.math.isFinite(value)) return error.NonFiniteFloat;
    const q = try validateQuantize(spec);
    const clamped = @min(@max(value, spec.quant_min), spec.quant_max);
    const scaled = (clamped - spec.quant_min) / spec.quant_step;
    const rounded = @round(scaled);
    const max_f: f64 = @floatFromInt(q.max_code);
    const bounded = @min(@max(rounded, 0.0), max_f);
    return .{ .code = @intFromFloat(bounded), .bit_width = q.bit_width };
}

pub fn dequantizeF64(code: u64, spec: NetFieldSpec) NetCodecError!f64 {
    const q = try validateQuantize(spec);
    if (code > q.max_code) return error.CorruptBitstream;
    const raw = spec.quant_min + @as(f64, @floatFromInt(code)) * spec.quant_step;
    return @min(raw, spec.quant_max);
}

fn validateBitWidth(bits: u32) NetCodecError!u7 {
    if (bits == 0 or bits > 64) return error.InvalidBitWidth;
    return @intCast(bits);
}

// ============================================================================
// LSB-First BitWriter & Bounds-Checked BitReader (Zero UB)
// ============================================================================
pub const BitWriter = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    cur_byte: u8 = 0,
    cur_bits: u4 = 0, // 0..7
    total_bits: usize = 0,

    pub fn init(allocator: std.mem.Allocator) BitWriter {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BitWriter) void {
        self.bytes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn writeBit(self: *BitWriter, bit: bool) NetCodecError!void {
        if (bit) self.cur_byte |= (@as(u8, 1) << @intCast(self.cur_bits));
        self.cur_bits += 1;
        self.total_bits += 1;
        if (self.cur_bits == 8) {
            self.bytes.append(self.allocator, self.cur_byte) catch return error.OutOfMemory;
            self.cur_byte = 0;
            self.cur_bits = 0;
        }
    }

    pub fn writeBits(self: *BitWriter, value: u64, bit_count: u7) NetCodecError!void {
        if (bit_count == 0 or bit_count > 64) return error.InvalidBitWidth;
        var remaining: u7 = bit_count;
        var val: u64 = value;
        while (remaining > 0) {
            const avail: u7 = @intCast(8 - @as(u8, self.cur_bits));
            const take: u7 = @min(remaining, avail);
            const mask: u64 = if (take == 8) 0xFF else (@as(u64, 1) << @intCast(take)) - 1;
            self.cur_byte |= @as(u8, @intCast(val & mask)) << @intCast(self.cur_bits);
            self.cur_bits += @intCast(take);
            self.total_bits += take;
            val >>= @intCast(take);
            remaining -= take;
            if (self.cur_bits == 8) {
                self.bytes.append(self.allocator, self.cur_byte) catch return error.OutOfMemory;
                self.cur_byte = 0;
                self.cur_bits = 0;
            }
        }
    }

    pub fn flush(self: *BitWriter) NetCodecError![]const u8 {
        if (self.cur_bits > 0) {
            self.bytes.append(self.allocator, self.cur_byte) catch return error.OutOfMemory;
            self.cur_byte = 0;
            self.cur_bits = 0;
        }
        return self.bytes.items;
    }

    pub fn toOwnedBytes(self: *BitWriter) NetCodecError![]u8 {
        _ = try self.flush();
        return self.bytes.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    }
};

pub const BitReader = struct {
    bytes: []const u8,
    bit_pos: usize = 0,
    total_bits: usize,

    pub fn init(bytes: []const u8) BitReader {
        return .{
            .bytes = bytes,
            .bit_pos = 0,
            .total_bits = bytes.len * 8,
        };
    }

    pub fn bitsRemaining(self: *const BitReader) usize {
        return self.total_bits - self.bit_pos;
    }

    pub fn readBit(self: *BitReader) NetCodecError!bool {
        if (self.bitsRemaining() < 1) return error.TruncatedBitstream;
        const byte_idx = self.bit_pos >> 3;
        const bit_idx: u3 = @intCast(self.bit_pos & 7);
        self.bit_pos += 1;
        return ((self.bytes[byte_idx] >> bit_idx) & 1) != 0;
    }

    pub fn readBits(self: *BitReader, bit_count: u7) NetCodecError!u64 {
        if (bit_count == 0 or bit_count > 64) return error.InvalidBitWidth;
        if (self.bitsRemaining() < bit_count) return error.TruncatedBitstream;
        var out: u64 = 0;
        var written: u7 = 0;
        var remaining: u7 = bit_count;
        while (remaining > 0) {
            const byte_idx = self.bit_pos >> 3;
            const bit_idx: u4 = @intCast(self.bit_pos & 7);
            const avail: u7 = @intCast(8 - bit_idx);
            const take: u7 = @min(remaining, avail);
            const mask: u8 = if (take == 8) 0xFF else @intCast((@as(u16, 1) << @intCast(take)) - 1);
            const chunk: u64 = (self.bytes[byte_idx] >> @intCast(bit_idx)) & mask;
            out |= chunk << @intCast(written);
            self.bit_pos += take;
            written += take;
            remaining -= take;
        }
        return out;
    }
};

// ============================================================================
// Single-Field Encode / Decode / Equality Helpers
// ============================================================================
pub fn validateFieldValue(spec: NetFieldSpec, val: NetValue) NetCodecError!void {
    if (std.meta.activeTag(val) != spec.kind) return error.FieldMismatch;
    if (spec.has_net_quantize) {
        _ = try validateQuantize(spec);
        switch (val) {
            .float32 => |f| if (!std.math.isFinite(f)) return error.NonFiniteFloat,
            .float64 => |f| if (!std.math.isFinite(f)) return error.NonFiniteFloat,
            else => return error.InvalidQuantizeSpec,
        }
        return;
    }
    if (spec.has_net_bits) {
        const bw = try validateBitWidth(spec.net_bits);
        switch (val) {
            .unsigned_int => |u| {
                if (bw < 64 and u >= (@as(u64, 1) << @intCast(bw))) return error.ValueOutOfRange;
            },
            .signed_int => |s| {
                const zz = zigzagEncode(s);
                if (bw < 64 and zz >= (@as(u64, 1) << @intCast(bw))) return error.ValueOutOfRange;
            },
            .boolean => {},
            .float32, .float64 => return error.InvalidBitWidth,
        }
    } else {
        switch (val) {
            .float32 => |f| if (!std.math.isFinite(f)) return error.NonFiniteFloat,
            .float64 => |f| if (!std.math.isFinite(f)) return error.NonFiniteFloat,
            else => {},
        }
    }
}

fn fieldsEqualForSync(spec: NetFieldSpec, a: NetValue, b: NetValue) NetCodecError!bool {
    if (std.meta.activeTag(a) != spec.kind or std.meta.activeTag(b) != spec.kind) return error.FieldMismatch;
    if (spec.has_net_quantize) {
        const fa: f64 = switch (a) {
            .float32 => |v| @floatCast(v),
            .float64 => |v| v,
            else => return error.InvalidQuantizeSpec,
        };
        const fb: f64 = switch (b) {
            .float32 => |v| @floatCast(v),
            .float64 => |v| v,
            else => return error.InvalidQuantizeSpec,
        };
        const qa = try quantizeF64(fa, spec);
        const qb = try quantizeF64(fb, spec);
        return qa.code == qb.code;
    }
    return switch (a) {
        .unsigned_int => |v| v == b.unsigned_int,
        .signed_int => |v| v == b.signed_int,
        .boolean => |v| v == b.boolean,
        .float32 => |v| blk: {
            if (!std.math.isFinite(v) or !std.math.isFinite(b.float32)) return error.NonFiniteFloat;
            break :blk @as(u32, @bitCast(v)) == @as(u32, @bitCast(b.float32));
        },
        .float64 => |v| blk: {
            if (!std.math.isFinite(v) or !std.math.isFinite(b.float64)) return error.NonFiniteFloat;
            break :blk @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.float64));
        },
    };
}

pub fn encodeField(writer: *BitWriter, spec: NetFieldSpec, val: NetValue) NetCodecError!void {
    try validateFieldValue(spec, val);
    if (spec.has_net_quantize) {
        const f: f64 = switch (val) {
            .float32 => |v| @floatCast(v),
            .float64 => |v| v,
            else => return error.InvalidQuantizeSpec,
        };
        const q = try quantizeF64(f, spec);
        return writer.writeBits(q.code, q.bit_width);
    }
    switch (val) {
        .unsigned_int => |u| {
            const bw: u7 = if (spec.has_net_bits) try validateBitWidth(spec.net_bits) else 64;
            return writer.writeBits(u, bw);
        },
        .signed_int => |s| {
            const bw: u7 = if (spec.has_net_bits) try validateBitWidth(spec.net_bits) else 64;
            return writer.writeBits(zigzagEncode(s), bw);
        },
        .boolean => |b| return writer.writeBit(b),
        .float32 => |f| return writer.writeBits(@as(u32, @bitCast(f)), 32),
        .float64 => |f| return writer.writeBits(@as(u64, @bitCast(f)), 64),
    }
}

pub fn decodeField(reader: *BitReader, spec: NetFieldSpec) NetCodecError!NetValue {
    if (spec.has_net_quantize) {
        const q = try validateQuantize(spec);
        const code = try reader.readBits(q.bit_width);
        const f = try dequantizeF64(code, spec);
        return switch (spec.kind) {
            .float32 => .{ .float32 = @floatCast(f) },
            .float64 => .{ .float64 = f },
            else => error.InvalidQuantizeSpec,
        };
    }
    return switch (spec.kind) {
        .unsigned_int => blk: {
            const bw: u7 = if (spec.has_net_bits) try validateBitWidth(spec.net_bits) else 64;
            break :blk .{ .unsigned_int = try reader.readBits(bw) };
        },
        .signed_int => blk: {
            const bw: u7 = if (spec.has_net_bits) try validateBitWidth(spec.net_bits) else 64;
            break :blk .{ .signed_int = zigzagDecode(try reader.readBits(bw)) };
        },
        .boolean => .{ .boolean = try reader.readBit() },
        .float32 => blk: {
            const bits: u32 = @intCast(try reader.readBits(32));
            const f: f32 = @bitCast(bits);
            if (!std.math.isFinite(f)) return error.NonFiniteFloat;
            break :blk .{ .float32 = f };
        },
        .float64 => blk: {
            const bits = try reader.readBits(64);
            const f: f64 = @bitCast(bits);
            if (!std.math.isFinite(f)) return error.NonFiniteFloat;
            break :blk .{ .float64 = f };
        },
    };
}

// ============================================================================
// Row-Level & Chunk-Level `@net_sync` Delta Codec
// ============================================================================
pub fn countSyncedFields(specs: []const NetFieldSpec) usize {
    var n: usize = 0;
    for (specs) |s| {
        if (s.net_sync) n += 1;
    }
    return n;
}

/// Encode a single entity row delta (`@net_sync` dirty bitmask + changed fields only).
/// Returns true if any `@net_sync` field changed.
pub fn encodeRowDelta(
    writer: *BitWriter,
    specs: []const NetFieldSpec,
    baseline: []const NetValue,
    current: []const NetValue,
) NetCodecError!bool {
    if (baseline.len != specs.len or current.len != specs.len) return error.FieldMismatch;
    const synced_n = countSyncedFields(specs);
    if (synced_n == 0) {
        try writer.writeBit(false);
        return false;
    }

    var dirty = writer.allocator.alloc(bool, specs.len) catch return error.OutOfMemory;
    defer writer.allocator.free(dirty);
    var any_dirty = false;
    for (specs, 0..) |spec, i| {
        if (!spec.net_sync) {
            dirty[i] = false;
            continue;
        }
        const eq = try fieldsEqualForSync(spec, baseline[i], current[i]);
        dirty[i] = !eq;
        if (!eq) any_dirty = true;
    }

    try writer.writeBit(any_dirty);
    if (!any_dirty) return false;

    for (specs, 0..) |spec, i| {
        if (spec.net_sync) try writer.writeBit(dirty[i]);
    }
    for (specs, 0..) |spec, i| {
        if (dirty[i]) try encodeField(writer, spec, current[i]);
    }
    return true;
}

/// Decode a single entity row delta into `out_row`, preserving unchanged & non-synced fields from `baseline`.
pub fn decodeRowDelta(
    allocator: std.mem.Allocator,
    reader: *BitReader,
    specs: []const NetFieldSpec,
    baseline: []const NetValue,
    out_row: []NetValue,
) NetCodecError!bool {
    if (baseline.len != specs.len or out_row.len != specs.len) return error.FieldMismatch;
    @memcpy(out_row, baseline);

    const any_dirty = try reader.readBit();
    if (!any_dirty) return false;

    const dirty = allocator.alloc(bool, specs.len) catch return error.OutOfMemory;
    defer allocator.free(dirty);
    for (specs, 0..) |spec, i| {
        dirty[i] = if (spec.net_sync) try reader.readBit() else false;
    }
    for (specs, 0..) |spec, i| {
        if (dirty[i]) out_row[i] = try decodeField(reader, spec);
    }
    return true;
}

/// Encode a chunk delta across `baseline_rows` -> `current_rows`.
/// Each row slice must have length `specs.len`. Returns number of dirty rows encoded.
pub fn encodeChunkDelta(
    writer: *BitWriter,
    specs: []const NetFieldSpec,
    baseline_rows: []const []const NetValue,
    current_rows: []const []const NetValue,
) NetCodecError!usize {
    if (baseline_rows.len != current_rows.len or baseline_rows.len > std.math.maxInt(u16)) {
        return error.RowCountMismatch;
    }
    const row_count: u16 = @intCast(baseline_rows.len);
    try writer.writeBits(row_count, 16);

    var any_row_dirty = false;
    for (0..row_count) |r| {
        if (baseline_rows[r].len != specs.len or current_rows[r].len != specs.len) return error.FieldMismatch;
        for (specs, 0..) |spec, i| {
            if (!spec.net_sync) continue;
            if (!try fieldsEqualForSync(spec, baseline_rows[r][i], current_rows[r][i])) {
                any_row_dirty = true;
                break;
            }
        }
        if (any_row_dirty) break;
    }

    try writer.writeBit(any_row_dirty);
    if (!any_row_dirty) return 0;

    var dirty_rows: usize = 0;
    for (0..row_count) |r| {
        if (try encodeRowDelta(writer, specs, baseline_rows[r], current_rows[r])) dirty_rows += 1;
    }
    return dirty_rows;
}

/// Decode a chunk delta into `out_rows` (using an explicit allocator for temporary dirty flags).
pub fn decodeChunkDelta(
    allocator: std.mem.Allocator,
    reader: *BitReader,
    specs: []const NetFieldSpec,
    baseline_rows: []const []const NetValue,
    out_rows: [][]NetValue,
) NetCodecError!usize {
    const row_count: usize = @intCast(try reader.readBits(16));
    if (row_count != baseline_rows.len or row_count != out_rows.len) return error.RowCountMismatch;
    for (0..row_count) |r| {
        if (baseline_rows[r].len != specs.len or out_rows[r].len != specs.len) return error.FieldMismatch;
        @memcpy(out_rows[r], baseline_rows[r]);
    }
    const any_row_dirty = try reader.readBit();
    if (!any_row_dirty) return 0;

    const dirty = allocator.alloc(bool, specs.len) catch return error.OutOfMemory;
    defer allocator.free(dirty);

    var dirty_rows: usize = 0;
    for (0..row_count) |r| {
        const row_dirty = try reader.readBit();
        if (!row_dirty) continue;
        dirty_rows += 1;
        for (specs, 0..) |spec, i| {
            dirty[i] = if (spec.net_sync) try reader.readBit() else false;
        }
        for (specs, 0..) |spec, i| {
            if (dirty[i]) out_rows[r][i] = try decodeField(reader, spec);
        }
    }
    return dirty_rows;
}

fn readColumnNetValue(col: *const DynamicColumn, field_idx: usize, row: usize) NetCodecError!NetValue {
    const spec = col.field_specs[field_idx];
    const fb = col.field_buffers[field_idx];
    return switch (spec.kind) {
        .u8 => .{ .unsigned_int = fb[row] },
        .u16 => .{ .unsigned_int = std.mem.readInt(u16, fb[row * 2 ..][0..2], .little) },
        .u32 => .{ .unsigned_int = std.mem.readInt(u32, fb[row * 4 ..][0..4], .little) },
        .u64 => .{ .unsigned_int = std.mem.readInt(u64, fb[row * 8 ..][0..8], .little) },
        .i8 => .{ .signed_int = @as(i8, @bitCast(fb[row])) },
        .i16 => .{ .signed_int = std.mem.readInt(i16, fb[row * 2 ..][0..2], .little) },
        .i32 => .{ .signed_int = std.mem.readInt(i32, fb[row * 4 ..][0..4], .little) },
        .i64 => .{ .signed_int = std.mem.readInt(i64, fb[row * 8 ..][0..8], .little) },
        .bool => .{ .boolean = fb[row] != 0 },
        .f32 => .{ .float32 = @bitCast(std.mem.readInt(u32, fb[row * 4 ..][0..4], .little)) },
        .f64 => .{ .float64 = @bitCast(std.mem.readInt(u64, fb[row * 8 ..][0..8], .little)) },
        .fixed_blob => error.FieldMismatch,
    };
}

fn writeColumnNetValue(col: *DynamicColumn, field_idx: usize, row: usize, val: NetValue) NetCodecError!void {
    const spec = col.field_specs[field_idx];
    const fb = col.field_buffers[field_idx];
    switch (spec.kind) {
        .u8 => {
            if (val != .unsigned_int or val.unsigned_int > std.math.maxInt(u8)) return error.ValueOutOfRange;
            fb[row] = @intCast(val.unsigned_int);
        },
        .u16 => {
            if (val != .unsigned_int or val.unsigned_int > std.math.maxInt(u16)) return error.ValueOutOfRange;
            std.mem.writeInt(u16, fb[row * 2 ..][0..2], @intCast(val.unsigned_int), .little);
        },
        .u32 => {
            if (val != .unsigned_int or val.unsigned_int > std.math.maxInt(u32)) return error.ValueOutOfRange;
            std.mem.writeInt(u32, fb[row * 4 ..][0..4], @intCast(val.unsigned_int), .little);
        },
        .u64 => {
            if (val != .unsigned_int) return error.FieldMismatch;
            std.mem.writeInt(u64, fb[row * 8 ..][0..8], val.unsigned_int, .little);
        },
        .i8 => {
            if (val != .signed_int or val.signed_int < std.math.minInt(i8) or val.signed_int > std.math.maxInt(i8)) return error.ValueOutOfRange;
            fb[row] = @bitCast(@as(i8, @intCast(val.signed_int)));
        },
        .i16 => {
            if (val != .signed_int or val.signed_int < std.math.minInt(i16) or val.signed_int > std.math.maxInt(i16)) return error.ValueOutOfRange;
            std.mem.writeInt(i16, fb[row * 2 ..][0..2], @intCast(val.signed_int), .little);
        },
        .i32 => {
            if (val != .signed_int or val.signed_int < std.math.minInt(i32) or val.signed_int > std.math.maxInt(i32)) return error.ValueOutOfRange;
            std.mem.writeInt(i32, fb[row * 4 ..][0..4], @intCast(val.signed_int), .little);
        },
        .i64 => {
            if (val != .signed_int) return error.FieldMismatch;
            std.mem.writeInt(i64, fb[row * 8 ..][0..8], val.signed_int, .little);
        },
        .bool => {
            if (val != .boolean) return error.FieldMismatch;
            fb[row] = if (val.boolean) 1 else 0;
        },
        .f32 => {
            if (val != .float32) return error.FieldMismatch;
            std.mem.writeInt(u32, fb[row * 4 ..][0..4], @bitCast(val.float32), .little);
        },
        .f64 => {
            if (val != .float64) return error.FieldMismatch;
            std.mem.writeInt(u64, fb[row * 8 ..][0..8], @bitCast(val.float64), .little);
        },
        .fixed_blob => return error.FieldMismatch,
    }
    col.syncRowToPacked(row);
}

/// Encode delta directly between two matching `DynamicColumn` SoA buffers (Spec Ch.4.3).
pub fn encodeDynamicColumnDelta(
    writer: *BitWriter,
    specs: []const NetFieldSpec,
    baseline_col: *const DynamicColumn,
    current_col: *const DynamicColumn,
    row_count: usize,
) NetCodecError!usize {
    if (baseline_col.field_specs.len != specs.len or current_col.field_specs.len != specs.len) return error.FieldMismatch;
    if (row_count > storage.CHUNK_CAP) return error.RowCountMismatch;
    const base_row = writer.allocator.alloc(NetValue, specs.len) catch return error.OutOfMemory;
    defer writer.allocator.free(base_row);
    const cur_row = writer.allocator.alloc(NetValue, specs.len) catch return error.OutOfMemory;
    defer writer.allocator.free(cur_row);

    try writer.writeBits(@intCast(row_count), 16);
    var any_dirty = false;
    for (0..row_count) |r| {
        for (specs, 0..) |spec, fi| {
            if (!spec.net_sync) continue;
            const bv = try readColumnNetValue(baseline_col, fi, r);
            const cv = try readColumnNetValue(current_col, fi, r);
            if (!try fieldsEqualForSync(spec, bv, cv)) {
                any_dirty = true;
                break;
            }
        }
        if (any_dirty) break;
    }
    try writer.writeBit(any_dirty);
    if (!any_dirty) return 0;

    var dirty_rows: usize = 0;
    for (0..row_count) |r| {
        for (specs, 0..) |spec, fi| {
            if (!spec.net_sync) continue;
            base_row[fi] = try readColumnNetValue(baseline_col, fi, r);
            cur_row[fi] = try readColumnNetValue(current_col, fi, r);
        }
        if (try encodeRowDelta(writer, specs, base_row, cur_row)) dirty_rows += 1;
    }
    return dirty_rows;
}

/// Apply an encoded delta stream directly onto `dst_col` (keeping SoA + AoS layers in sync).
pub fn decodeDynamicColumnDelta(
    allocator: std.mem.Allocator,
    reader: *BitReader,
    specs: []const NetFieldSpec,
    dst_col: *DynamicColumn,
    row_count: usize,
) NetCodecError!usize {
    if (dst_col.field_specs.len != specs.len) return error.FieldMismatch;
    if (row_count > storage.CHUNK_CAP) return error.RowCountMismatch;
    const encoded_rows: usize = @intCast(try reader.readBits(16));
    if (encoded_rows != row_count) return error.RowCountMismatch;
    const any_dirty = try reader.readBit();
    if (!any_dirty) return 0;

    const dirty = allocator.alloc(bool, specs.len) catch return error.OutOfMemory;
    defer allocator.free(dirty);

    var dirty_rows: usize = 0;
    for (0..row_count) |r| {
        const row_dirty = try reader.readBit();
        if (!row_dirty) continue;
        dirty_rows += 1;
        for (specs, 0..) |spec, fi| {
            dirty[fi] = if (spec.net_sync) try reader.readBit() else false;
        }
        for (specs, 0..) |spec, fi| {
            if (!dirty[fi]) continue;
            const v = try decodeField(reader, spec);
            try writeColumnNetValue(dst_col, fi, r, v);
        }
    }
    return dirty_rows;
}

// ============================================================================
// Unit Tests
// ============================================================================
test "net-delta-codec @net_bits(1..64) unsigned/signed zigzag and overflow checks" {
    const allocator = std.testing.allocator;

    // Test every single bit width 1..64 unsigned
    var bw: u32 = 1;
    while (bw <= 64) : (bw += 1) {
        const max_u: u64 = if (bw == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bw)) - 1;
        const spec = NetFieldSpec{
            .name = "u",
            .kind = .unsigned_int,
            .net_sync = true,
            .has_net_bits = true,
            .net_bits = bw,
        };
        var w = BitWriter.init(allocator);
        defer w.deinit();
        try encodeField(&w, spec, .{ .unsigned_int = 0 });
        try encodeField(&w, spec, .{ .unsigned_int = max_u });
        const bytes = try w.flush();

        var r = BitReader.init(bytes);
        try std.testing.expectEqual(@as(u64, 0), (try decodeField(&r, spec)).unsigned_int);
        try std.testing.expectEqual(max_u, (try decodeField(&r, spec)).unsigned_int);
        if (bw < 64) {
            try std.testing.expectError(error.ValueOutOfRange, encodeField(&w, spec, .{ .unsigned_int = max_u + 1 }));
        }
    }

    // Test signed ZigZag across extreme values and narrow bit widths
    try std.testing.expectEqual(@as(i64, 0), zigzagDecode(zigzagEncode(0)));
    try std.testing.expectEqual(@as(i64, -1), zigzagDecode(zigzagEncode(-1)));
    try std.testing.expectEqual(@as(i64, 1), zigzagDecode(zigzagEncode(1)));
    try std.testing.expectEqual(std.math.minInt(i64), zigzagDecode(zigzagEncode(std.math.minInt(i64))));
    try std.testing.expectEqual(std.math.maxInt(i64), zigzagDecode(zigzagEncode(std.math.maxInt(i64))));

    const s_spec = NetFieldSpec{
        .name = "s12",
        .kind = .signed_int,
        .net_sync = true,
        .has_net_bits = true,
        .net_bits = 12, // zigzag range 0..4095 => i64 in [-2048 .. 2047]
    };
    var sw = BitWriter.init(allocator);
    defer sw.deinit();
    try encodeField(&sw, s_spec, .{ .signed_int = -2048 });
    try encodeField(&sw, s_spec, .{ .signed_int = 2047 });
    try std.testing.expectError(error.ValueOutOfRange, encodeField(&sw, s_spec, .{ .signed_int = 2048 }));
    try std.testing.expectError(error.ValueOutOfRange, encodeField(&sw, s_spec, .{ .signed_int = -2049 }));

    var sr = BitReader.init(try sw.flush());
    try std.testing.expectEqual(@as(i64, -2048), (try decodeField(&sr, s_spec)).signed_int);
    try std.testing.expectEqual(@as(i64, 2047), (try decodeField(&sr, s_spec)).signed_int);

    // Invalid bit widths rejected cleanly
    try std.testing.expectError(error.InvalidBitWidth, validateBitWidth(0));
    try std.testing.expectError(error.InvalidBitWidth, validateBitWidth(65));
}

test "net-delta-codec @net_quantize precision <= step/2, NaN/Inf rejection, and truncation safety" {
    const allocator = std.testing.allocator;
    const qspec = NetFieldSpec{
        .name = "posX",
        .kind = .float32,
        .net_sync = true,
        .has_net_quantize = true,
        .quant_min = -512.0,
        .quant_max = 512.0,
        .quant_step = 0.05,
    };

    const samples = [_]f32{ -512.0, -123.456, -0.02, 0.0, 0.025, 42.13, 511.99, 512.0 };
    var w = BitWriter.init(allocator);
    defer w.deinit();
    for (samples) |sv| {
        try encodeField(&w, qspec, .{ .float32 = sv });
    }
    const bytes = try w.flush();
    var r = BitReader.init(bytes);
    for (samples) |sv| {
        const dv = (try decodeField(&r, qspec)).float32;
        const err = @abs(@as(f64, dv) - @as(f64, sv));
        try std.testing.expect(err <= qspec.quant_step * 0.5 + 1e-4);
    }

    // Clamp out-of-range finite values to [min, max]
    var cw = BitWriter.init(allocator);
    defer cw.deinit();
    try encodeField(&cw, qspec, .{ .float32 = -9999.0 });
    try encodeField(&cw, qspec, .{ .float32 = 9999.0 });
    var cr = BitReader.init(try cw.flush());
    try std.testing.expectEqual(@as(f32, -512.0), (try decodeField(&cr, qspec)).float32);
    try std.testing.expectEqual(@as(f32, 512.0), (try decodeField(&cr, qspec)).float32);

    // Deterministic NaN / +Inf / -Inf rejection
    try std.testing.expectError(error.NonFiniteFloat, encodeField(&w, qspec, .{ .float32 = std.math.nan(f32) }));
    try std.testing.expectError(error.NonFiniteFloat, encodeField(&w, qspec, .{ .float32 = std.math.inf(f32) }));
    try std.testing.expectError(error.NonFiniteFloat, encodeField(&w, qspec, .{ .float32 = -std.math.inf(f32) }));

    // Truncated / corrupt bitstream rejection (zero UB)
    var trunc_r = BitReader.init(bytes[0..1]);
    try std.testing.expectError(error.TruncatedBitstream, decodeField(&trunc_r, qspec));

    // Reject invalid quantize spec & out-of-range code
    const bad_q = NetFieldSpec{
        .name = "bad",
        .kind = .float32,
        .net_sync = true,
        .has_net_quantize = true,
        .quant_min = 0.0,
        .quant_max = 1.0,
        .quant_step = 0.0,
    };
    try std.testing.expectError(error.InvalidQuantizeSpec, validateQuantize(bad_q));
    try std.testing.expectError(error.CorruptBitstream, dequantizeF64(999999, qspec));
}

test "net-delta-codec @net_sync skips unchanged fields and entities and compresses chunk" {
    const allocator = std.testing.allocator;
    const specs = [_]NetFieldSpec{
        .{ .name = "x", .kind = .float32, .net_sync = true, .has_net_quantize = true, .quant_min = -512.0, .quant_max = 512.0, .quant_step = 0.05 },
        .{ .name = "hp", .kind = .unsigned_int, .net_sync = true, .has_net_bits = true, .net_bits = 10 },
        .{ .name = "localOnly", .kind = .unsigned_int, .net_sync = false },
        .{ .name = "alive", .kind = .boolean, .net_sync = true },
    };

    const r0_base = [_]NetValue{ .{ .float32 = 1.0 }, .{ .unsigned_int = 100 }, .{ .unsigned_int = 111 }, .{ .boolean = true } };
    const r0_cur = [_]NetValue{ .{ .float32 = 1.0 }, .{ .unsigned_int = 100 }, .{ .unsigned_int = 999 }, .{ .boolean = true } };
    const r1_base = [_]NetValue{ .{ .float32 = 2.0 }, .{ .unsigned_int = 50 }, .{ .unsigned_int = 222 }, .{ .boolean = true } };
    const r1_cur = [_]NetValue{ .{ .float32 = 10.5 }, .{ .unsigned_int = 50 }, .{ .unsigned_int = 888 }, .{ .boolean = false } };

    const base_rows = [_][]const NetValue{ &r0_base, &r1_base };
    const cur_rows = [_][]const NetValue{ &r0_cur, &r1_cur };

    var w = BitWriter.init(allocator);
    defer w.deinit();
    const dirty_count = try encodeChunkDelta(&w, &specs, &base_rows, &cur_rows);
    try std.testing.expectEqual(@as(usize, 1), dirty_count); // row 0 skipped (only localOnly changed!)
    const pkt = try w.flush();
    // 16b count + 1b any + 1b r0 + 1b r1 + 3b mask + 15b quantX + 1b alive = 38 bits = 5 bytes!
    try std.testing.expect(pkt.len <= 6);

    var out0 = [_]NetValue{undefined} ** 4;
    var out1 = [_]NetValue{undefined} ** 4;
    var out_rows = [_][]NetValue{ &out0, &out1 };
    var r = BitReader.init(pkt);
    const dec_dirty = try decodeChunkDelta(allocator, &r, &specs, &base_rows, &out_rows);
    try std.testing.expectEqual(@as(usize, 1), dec_dirty);
    try std.testing.expectEqual(@as(u64, 111), out0[2].unsigned_int); // non-synced preserved from baseline
    try std.testing.expectEqual(@as(u64, 222), out1[2].unsigned_int);
    try std.testing.expect(!out1[3].boolean);
    try std.testing.expect(@abs(@as(f64, out1[0].float32) - 10.5) <= 0.025 + 1e-4);

    // Unchanged chunk encodes to just 17 bits (3 bytes)!
    var w_same = BitWriter.init(allocator);
    defer w_same.deinit();
    try std.testing.expectEqual(@as(usize, 0), try encodeChunkDelta(&w_same, &specs, &base_rows, &base_rows));
    try std.testing.expectEqual(@as(usize, 3), (try w_same.flush()).len);

    // Truncating packet yields TruncatedBitstream, never UB
    var trunc = BitReader.init(pkt[0..2]);
    try std.testing.expectError(error.TruncatedBitstream, decodeChunkDelta(allocator, &trunc, &specs, &base_rows, &out_rows));
}

test "net-delta-codec DynamicColumn round-trip keeps SoA and AoS synced" {
    const allocator = std.testing.allocator;
    var base_world = storage.DynamicEcsWorld.init(allocator);
    defer base_world.deinit();
    var cur_world = storage.DynamicEcsWorld.init(allocator);
    defer cur_world.deinit();

    const fields = [_]storage.ComponentFieldInit{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "hp", .kind = .u16 },
        .{ .name = "local", .kind = .u32 },
    };
    const cid_b = try base_world.registerComponentSchema("NetUnit", &fields);
    const cid_c = try cur_world.registerComponentSchema("NetUnit", &fields);
    const m = storage.DynamicEcsWorld.maskFor(cid_b);
    const eb0 = try base_world.spawn(m);
    const eb1 = try base_world.spawn(m);
    const ec0 = try cur_world.spawn(m);
    const ec1 = try cur_world.spawn(m);

    try base_world.setFieldF32(eb0, cid_b, 0, 1.0);
    try base_world.setFieldValue(eb0, cid_b, 1, .{ .u16 = 100 });
    try base_world.setFieldU32(eb0, cid_b, 2, 42);
    try base_world.setFieldF32(eb1, cid_b, 0, 2.0);
    try base_world.setFieldValue(eb1, cid_b, 1, .{ .u16 = 80 });
    try base_world.setFieldU32(eb1, cid_b, 2, 77);

    try cur_world.setFieldF32(ec0, cid_c, 0, 1.0);
    try cur_world.setFieldValue(ec0, cid_c, 1, .{ .u16 = 100 });
    try cur_world.setFieldU32(ec0, cid_c, 2, 999); // ignored (net_sync=false)
    try cur_world.setFieldF32(ec1, cid_c, 0, -12.5);
    try cur_world.setFieldValue(ec1, cid_c, 1, .{ .u16 = 55 });
    try cur_world.setFieldU32(ec1, cid_c, 2, 888);

    const net_specs = [_]NetFieldSpec{
        .{ .name = "x", .kind = .float32, .net_sync = true, .has_net_quantize = true, .quant_min = -100.0, .quant_max = 100.0, .quant_step = 0.25 },
        .{ .name = "hp", .kind = .unsigned_int, .net_sync = true, .has_net_bits = true, .net_bits = 8 },
        .{ .name = "local", .kind = .unsigned_int, .net_sync = false },
    };
    const base_col = &base_world.archetypes.items[0].chunks.items[0].columns[0];
    const cur_col = &cur_world.archetypes.items[0].chunks.items[0].columns[0];

    var w = BitWriter.init(allocator);
    defer w.deinit();
    const dirty_rows = try encodeDynamicColumnDelta(&w, &net_specs, base_col, cur_col, 2);
    try std.testing.expectEqual(@as(usize, 1), dirty_rows);

    var r = BitReader.init(try w.flush());
    const dec_dirty = try decodeDynamicColumnDelta(allocator, &r, &net_specs, base_col, 2);
    try std.testing.expectEqual(@as(usize, 1), dec_dirty);
    try std.testing.expectEqual(@as(f32, -12.5), try base_world.getFieldF32(eb1, cid_b, 0));
    try std.testing.expectEqual(@as(u16, 55), (try base_world.getFieldValue(eb1, cid_b, 1)).u16);
    try std.testing.expectEqual(@as(u32, 42), try base_world.getFieldU32(eb0, cid_b, 2));
    try std.testing.expectEqual(@as(u32, 77), try base_world.getFieldU32(eb1, cid_b, 2));
    try std.testing.expectEqual(@as(usize, 0), @import("command-buffer.zig").countSoaPackedMismatches(&base_world));

    try std.testing.expectError(error.RowCountMismatch, encodeDynamicColumnDelta(&w, &net_specs, base_col, cur_col, storage.CHUNK_CAP + 1));
    var r_oob = BitReader.init(&.{ 0, 0, 0 });
    try std.testing.expectError(error.RowCountMismatch, decodeDynamicColumnDelta(allocator, &r_oob, &net_specs, base_col, storage.CHUNK_CAP + 1));
}
