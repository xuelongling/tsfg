// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");

const MAGIC = bc.MAGIC;
const VERSION = bc.VERSION;
const VERSION_V2 = bc.VERSION_V2;
const VERSION_V3 = bc.VERSION_V3;
const RawModuleSpec = bc.RawModuleSpec;
fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(allocator, &buf);
}

fn isZero32(buf: [32]u8) bool {
    for (buf) |b| if (b != 0) return false;
    return true;
}

fn needsVersionV3(spec: RawModuleSpec) bool {
    if (spec.force_v3 or spec.type_table.len > 0 or spec.debug_files.len > 0) return true;
    for (spec.functions) |f| {
        if (f.is_exported or f.name.len > 0 or f.debug_lines.len > 0 or !isZero32(f.sig_hash) or !isZero32(f.effect_hash) or !isZero32(f.capture_layout_hash)) {
            return true;
        }
        for (f.ops) |o| {
            if (@intFromEnum(o.op) >= 106) return true;
        }
    }
    return false;
}

/// Encode a `RawModuleSpec` into canonical `TSFGR05B` binary wire format (v1, v2, or v3)
/// with SHA-256 integrity header.
pub fn encodeModule(allocator: std.mem.Allocator, spec: RawModuleSpec) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    const wire_ver: u32 = if (needsVersionV3(spec))
        VERSION_V3
    else if (spec.const_pool_str.len > 0)
        VERSION_V2
    else
        VERSION;

    try payload.appendSlice(allocator, &spec.module_id);
    try payload.appendSlice(allocator, &spec.abi_hash);
    try payload.appendSlice(allocator, &spec.static_schema_hash);
    try appendInt(allocator, &payload, u64, spec.code_version);
    try appendInt(allocator, &payload, u16, spec.global_count);
    try appendInt(allocator, &payload, u16, @intCast(spec.required_capabilities.len));
    for (spec.required_capabilities) |c| try appendInt(allocator, &payload, u32, c);
    try appendInt(allocator, &payload, u16, @intCast(spec.const_pool_f64.len));
    for (spec.const_pool_f64) |bits| try appendInt(allocator, &payload, u64, bits);
    if (wire_ver >= VERSION_V2) {
        try appendInt(allocator, &payload, u16, @intCast(spec.const_pool_str.len));
        for (spec.const_pool_str) |s| {
            try appendInt(allocator, &payload, u32, @intCast(s.len));
            for (s) |cu| try appendInt(allocator, &payload, u16, cu);
        }
    }
    if (wire_ver >= VERSION_V3) {
        try appendInt(allocator, &payload, u16, @intCast(spec.type_table.len));
        for (spec.type_table) |t| {
            try appendInt(allocator, &payload, u32, t.numeric_type_id);
            try appendInt(allocator, &payload, u8, @intFromEnum(t.kind));
            try appendInt(allocator, &payload, u16, t.scalar_fields);
            try appendInt(allocator, &payload, u16, t.ref_fields);
            try appendInt(allocator, &payload, u16, @intCast(t.vtable_fn_indices.len));
            for (t.vtable_fn_indices) |vfn| try appendInt(allocator, &payload, u32, vfn);
        }
    }
    try appendInt(allocator, &payload, u16, @intCast(spec.functions.len));

    for (spec.functions) |f| {
        try payload.appendSlice(allocator, &f.function_id);
        try appendInt(allocator, &payload, u16, f.param_count);
        try appendInt(allocator, &payload, u16, f.reg_count);
        try appendInt(allocator, &payload, u64, f.ref_reg_mask);
        if (wire_ver >= VERSION_V3) {
            try appendInt(allocator, &payload, u8, if (f.is_exported) 1 else 0);
            try appendInt(allocator, &payload, u16, @intCast(f.name.len));
            try payload.appendSlice(allocator, f.name);
            try payload.appendSlice(allocator, &f.sig_hash);
            try payload.appendSlice(allocator, &f.effect_hash);
            try payload.appendSlice(allocator, &f.capture_layout_hash);
        }
        try appendInt(allocator, &payload, u16, @intCast(f.handlers.len));
        for (f.handlers) |h| {
            try appendInt(allocator, &payload, u32, h.try_start);
            try appendInt(allocator, &payload, u32, h.try_end);
            try appendInt(allocator, &payload, u32, h.handler_pc);
            try appendInt(allocator, &payload, u8, if (h.is_finally) 1 else 0);
        }
        try appendInt(allocator, &payload, u32, @intCast(f.ops.len));
        for (f.ops) |op| {
            try appendInt(allocator, &payload, u8, @intFromEnum(op.op));
            try appendInt(allocator, &payload, u8, 0);
            try appendInt(allocator, &payload, u16, op.dst);
            try appendInt(allocator, &payload, u16, op.a);
            try appendInt(allocator, &payload, u16, op.b);
            try appendInt(allocator, &payload, i32, op.imm32);
            try appendInt(allocator, &payload, u32, op.start);
            try appendInt(allocator, &payload, u32, op.end);
        }
    }

    var has_debug_lines = false;
    for (spec.functions) |f| {
        if (f.debug_lines.len > 0) {
            has_debug_lines = true;
            break;
        }
    }
    if (wire_ver >= VERSION_V3 and (spec.debug_files.len > 0 or has_debug_lines)) {
        try payload.appendSlice(allocator, bc.DEBUG_MAGIC);
        try appendInt(allocator, &payload, u16, @intCast(spec.debug_files.len));
        for (spec.debug_files) |df| {
            try appendInt(allocator, &payload, u16, @intCast(df.len));
            try payload.appendSlice(allocator, df);
        }
        try appendInt(allocator, &payload, u16, @intCast(spec.functions.len));
        for (spec.functions) |f| {
            try appendInt(allocator, &payload, u32, @intCast(f.debug_lines.len));
            for (f.debug_lines) |dl| {
                try appendInt(allocator, &payload, u32, dl.pc);
                try appendInt(allocator, &payload, u16, dl.file_id);
                try appendInt(allocator, &payload, u32, dl.line);
                try appendInt(allocator, &payload, u32, dl.column);
            }
        }
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload.items, &digest, .{});

    const total_len: u32 = @intCast(48 + payload.items.len);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, MAGIC); // 8
    try appendInt(allocator, &out, u32, wire_ver); // 4
    try appendInt(allocator, &out, u32, total_len); // 4
    try out.appendSlice(allocator, &digest); // 32 (header = 48 bytes)
    try out.appendSlice(allocator, payload.items);
    return out.toOwnedSlice(allocator);
}

