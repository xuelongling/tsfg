// SPDX-License-Identifier: MIT
//! Zig 0.17.1 source emitter for `tsfgc bindgen --lang zig`.
//! Generates `extern struct` / `extern union` value-plane types with `comptime` `@sizeOf`,
//! `@alignOf`, and `@offsetOf` assertions matching `include/tsfg_runtime.h` and
//! `runtime/core/vec-math.zig`, full `TSFG_TAG_REF`/`TSFG_TAG_ARRAY`/`TSFG_TAG_SPAN`
//! marshaling with `TsfgAotShadowFrame` GC rooting, `--exports`, and `--compartment` wrappers.
const std = @import("std");
const bg = @import("bindgen.zig");

const HostType = bg.HostType;
const TypeRef = bg.TypeRef;
const StructDecl = bg.StructDecl;
const TaggedUnionDecl = bg.TaggedUnionDecl;
const DerivedContainer = bg.DerivedContainer;
const ParsedSpec = bg.ParsedSpec;
const ZigGenOpts = bg.ZigGenOpts;

fn isZigKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm", "break",
        "callconv", "catch", "comptime", "const", "continue", "defer", "else", "enum",
        "errdefer", "error", "export", "extern", "false", "fn", "for", "if", "inline",
        "linksection", "noalias", "noinline", "nosuspend", "null", "opaque", "or",
        "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch",
        "test", "threadlocal", "true", "try", "type", "undefined", "union", "unreachable",
        "var", "volatile", "while",
    };
    for (kws) |kw| if (std.mem.eql(u8, name, kw)) return true;
    return false;
}

fn appendZigIdent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (isZigKeyword(name)) { try out.print(allocator, "@\"{s}\"", .{name}); return; }
    for (name) |c| try out.append(allocator, if (c == '$') '_' else c);
}

fn appendZigOffsetName(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    var ident: std.ArrayList(u8) = .empty;
    defer ident.deinit(allocator);
    try appendZigIdent(&ident, allocator, name);
    if (std.mem.startsWith(u8, ident.items, "@\"") and std.mem.endsWith(u8, ident.items, "\"")) {
        try out.appendSlice(allocator, ident.items[2 .. ident.items.len - 1]);
    } else {
        try out.appendSlice(allocator, ident.items);
    }
}

fn zigScalarTypeName(ty: HostType) []const u8 {
    return switch (ty) {
        .void => "void", .bool => "bool", .u8 => "u8", .i8 => "i8", .u16 => "u16", .i16 => "i16",
        .i32 => "i32", .u32 => "u32", .i64 => "i64", .u64 => "u64", .f32 => "f32", .f64 => "f64",
        .vec2f => "TsfgVec2f", .vec3f => "TsfgVec3f", .vec4f => "TsfgVec4f", .quatf => "TsfgQuatf",
        .mat4f => "TsfgMat4f", .fx32 => "TsfgFx32", .fx64 => "TsfgFx64", .vec2fx => "TsfgVec2fx",
        .vec3fx => "TsfgVec3fx", .handle => "TsfgResourceHandle", .string => "[]const u8",
        .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => "[]const u8",
        else => "?*anyopaque",
    };
}

fn appendZigTypeRef(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
    switch (tr.ty) {
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => { try out.print(allocator, "[{d}]", .{tr.array_len}); try appendZigTypeRef(out, allocator, tr.elem.?.*); },
        .small_vec, .bit_set, .fixed_map, .fixed_set => { const cn = try bg.containerNameAlloc(allocator, tr); defer allocator.free(cn); try out.appendSlice(allocator, cn); },
        .read_span, .read_scratch_span => { try out.appendSlice(allocator, "[]const "); if (tr.elem) |e| try appendZigTypeRef(out, allocator, e.*) else try out.appendSlice(allocator, "u8"); },
        .mut_span, .scratch_span => { try out.appendSlice(allocator, "[]"); if (tr.elem) |e| try appendZigTypeRef(out, allocator, e.*) else try out.appendSlice(allocator, "u8"); },
        else => try out.appendSlice(allocator, zigScalarTypeName(tr.ty)),
    }
}

fn appendZigConstLiteral(out: *std.ArrayList(u8), allocator: std.mem.Allocator, c: bg.ConstDecl) !void {
    if (c.is_bool) { try out.appendSlice(allocator, c.raw_value); return; }
    if (c.is_negative) try out.append(allocator, '-');
    try bg.appendCleanedNumeric(out, allocator, c.raw_value);
}

fn emitZigDerivedContainer(out: *std.ArrayList(u8), allocator: std.mem.Allocator, dc: *const DerivedContainer) !void {
    try out.print(allocator, "pub const {s} = extern struct {{\n", .{dc.name});
    switch (dc.kind) {
        .small_vec => {
            try out.print(allocator, "    data: [{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, " = std.mem.zeroes([{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.appendSlice(allocator, "),\n    len: u32 = 0,\n");
        },
        .bit_set => try out.print(allocator, "    words: [{d}]u64 = @splat(0),\n", .{dc.word_count}),
        .fixed_map => {
            try out.print(allocator, "    keys: [{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, " = std.mem.zeroes([{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, "),\n    vals: [{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.val.?.*);
            try out.print(allocator, " = std.mem.zeroes([{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.val.?.*);
            try out.print(allocator, "),\n    states: [{d}]u8 = @splat(0),\n    size: u32 = 0,\n", .{dc.tr.array_len});
        },
        .fixed_set => {
            try out.print(allocator, "    keys: [{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, " = std.mem.zeroes([{d}]", .{dc.tr.array_len});
            try appendZigTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, "),\n    states: [{d}]u8 = @splat(0),\n    size: u32 = 0,\n", .{dc.tr.array_len});
        },
    }
    try out.print(allocator, "}};\ncomptime {{\n    std.debug.assert(@sizeOf({s}) == {d});\n    std.debug.assert(@alignOf({s}) == {d});\n", .{ dc.name, dc.byte_size, dc.name, dc.alignment });
    if (dc.kind == .small_vec) try out.print(allocator, "    std.debug.assert(@offsetOf({s}, \"len\") == {d});\n", .{ dc.name, dc.len_or_vals_offset });
    if (dc.kind == .fixed_map) try out.print(allocator, "    std.debug.assert(@offsetOf({s}, \"size\") == {d});\n", .{ dc.name, dc.extra_offset2 });
    if (dc.kind == .fixed_set) try out.print(allocator, "    std.debug.assert(@offsetOf({s}, \"size\") == {d});\n", .{ dc.name, dc.extra_offset });
    try out.appendSlice(allocator, "}\n\n");
}

fn emitZigStruct(out: *std.ArrayList(u8), allocator: std.mem.Allocator, st: *const StructDecl) !void {
    try out.print(allocator, "pub const {s} = extern struct {{\n", .{st.name});
    var emitted: usize = 0;
    for (st.fields) |fld| {
        if (fld.is_discriminant_literal) continue;
        try out.appendSlice(allocator, "    ");
        try appendZigIdent(out, allocator, fld.name);
        try out.appendSlice(allocator, ": ");
        const tr: TypeRef = fld.type_ref orelse .{ .ty = fld.ty };
        if (tr.ty == .string) try out.appendSlice(allocator, "StrView") else try appendZigTypeRef(out, allocator, tr);
        try out.appendSlice(allocator, ",\n");
        emitted += 1;
    }
    if (emitted == 0) try out.appendSlice(allocator, "    _empty: u8 = 0,\n");
    try out.appendSlice(allocator, "};\n");
    if (st.needsStaticAssert()) {
        try out.print(allocator, "comptime {{\n    std.debug.assert(@sizeOf({s}) == {d});\n    std.debug.assert(@alignOf({s}) == {d});\n", .{ st.name, st.byte_size, st.name, st.alignment });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var off_name: std.ArrayList(u8) = .empty;
            defer off_name.deinit(allocator);
            try appendZigOffsetName(&off_name, allocator, fld.name);
            try out.print(allocator, "    std.debug.assert(@offsetOf({s}, \"{s}\") == {d});\n", .{ st.name, off_name.items, fld.byte_offset });
        }
        try out.appendSlice(allocator, "}\n");
    }
    try out.append(allocator, '\n');
}

fn emitZigTaggedUnion(out: *std.ArrayList(u8), allocator: std.mem.Allocator, u: *const TaggedUnionDecl) !void {
    const tag_ty: []const u8 = if (u.tag_width_bytes == 1) "u8" else "u16";
    try out.print(allocator, "pub const {s}Tag = enum({s}) {{\n", .{ u.name, tag_ty });
    for (u.variants) |v| {
        try out.appendSlice(allocator, "    ");
        try appendZigIdent(out, allocator, v.tag_name);
        try out.print(allocator, " = {d},\n", .{v.tag_value});
    }
    try out.print(allocator, "}};\n\npub const {s}Payload = extern union {{\n", .{u.name});
    for (u.variants) |v| {
        try out.appendSlice(allocator, "    ");
        try appendZigIdent(out, allocator, v.member_name);
        try out.print(allocator, ": {s},\n", .{v.struct_name});
    }
    try out.print(allocator, "}};\n\npub const {s} = extern struct {{\n    tag: {s}Tag,\n    payload: {s}Payload,\n}};\ncomptime {{\n    std.debug.assert(@sizeOf({s}) == {d});\n    std.debug.assert(@alignOf({s}) == {d});\n    std.debug.assert(@offsetOf({s}, \"payload\") == {d});\n}}\n\n", .{ u.name, u.name, u.name, u.name, u.byte_size, u.name, u.alignment, u.name, u.payload_offset });
}

fn appendZigBoxExpr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "valBool({s})", .{expr}),
        .u8, .u16 => try out.print(allocator, "valU32({s})", .{expr}),
        .i8, .i16 => try out.print(allocator, "valI32({s})", .{expr}),
        .i32 => try out.print(allocator, "valI32({s})", .{expr}),
        .u32 => try out.print(allocator, "valU32({s})", .{expr}),
        .i64 => try out.print(allocator, "valI64({s})", .{expr}),
        .u64 => try out.print(allocator, "valU64({s})", .{expr}),
        .fx32 => try out.print(allocator, "valI32({s}.raw)", .{expr}),
        .fx64 => try out.print(allocator, "valI64({s}.raw)", .{expr}),
        .handle => try out.print(allocator, "valU64({s}.toU64())", .{expr}),
        .f32 => try out.print(allocator, "valF32({s})", .{expr}),
        .f64 => try out.print(allocator, "valF64({s})", .{expr}),
        .vec2f => try out.print(allocator, "valVec2f({s}.x, {s}.y)", .{ expr, expr }),
        else => try out.appendSlice(allocator, "TsfgVal.undef()"),
    }
}

fn appendZigUnboxExpr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "valAsBool({s})", .{expr}),
        .u8 => try out.print(allocator, "@as(u8, @truncate(valAsU32({s})))", .{expr}),
        .i8 => try out.print(allocator, "@as(i8, @bitCast(@as(u8, @truncate(valAsU32({s})))))", .{expr}),
        .u16 => try out.print(allocator, "@as(u16, @truncate(valAsU32({s})))", .{expr}),
        .i16 => try out.print(allocator, "@as(i16, @bitCast(@as(u16, @truncate(valAsU32({s})))))", .{expr}),
        .i32 => try out.print(allocator, "valAsI32({s})", .{expr}),
        .u32 => try out.print(allocator, "valAsU32({s})", .{expr}),
        .i64 => try out.print(allocator, "valAsI64({s})", .{expr}),
        .u64 => try out.print(allocator, "valAsU64({s})", .{expr}),
        .fx32 => try out.print(allocator, "TsfgFx32{{ .raw = valAsI32({s}) }}", .{expr}),
        .fx64 => try out.print(allocator, "TsfgFx64{{ .raw = valAsI64({s}) }}", .{expr}),
        .handle => try out.print(allocator, "TsfgResourceHandle.fromU64(valAsU64({s}))", .{expr}),
        .f32 => try out.print(allocator, "valAsF32({s})", .{expr}),
        .f64 => try out.print(allocator, "valAsF64({s})", .{expr}),
        .vec2f => try out.print(allocator, "valAsVec2f({s})", .{expr}),
        else => try out.appendSlice(allocator, "undefined"),
    }
}

fn appendZigDecElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, eng_e: []const u8, val_e: []const u8, dst_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
            try out.print(allocator, "{s} = ", .{dst_e});
            try appendZigUnboxExpr(out, allocator, tr.ty, val_e);
            try out.appendSlice(allocator, ";");
        },
        .vec3f => try out.print(allocator, "if ({s}.tag == TSFG_TAG_VEC3F) {{ var tsfg_v: [4]f32 = @splat(0.0); if (tsfg_rt_vec4_unpack({s}, TSFG_TAG_VEC3F, {s}.tag, {s}.payload, &tsfg_v) != 0) {s} = .{{ .x = tsfg_v[0], .y = tsfg_v[1], .z = tsfg_v[2] }}; }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec4f, .quatf => try out.print(allocator, "if ({s}.tag == {s}) {{ var tsfg_v: [4]f32 = @splat(0.0); if (tsfg_rt_vec4_unpack({s}, {s}, {s}.tag, {s}.payload, &tsfg_v) != 0) {s} = .{{ .x = tsfg_v[0], .y = tsfg_v[1], .z = tsfg_v[2], .w = tsfg_v[3] }}; }}", .{ val_e, tr.ty.valTagName(), eng_e, tr.ty.valTagName(), val_e, val_e, dst_e }),
        .mat4f => try out.print(allocator, "if ({s}.tag == TSFG_TAG_MAT4F) {{ var tsfg_m: [16]f32 = undefined; if (tsfg_rt_mat4_unpack({s}, {s}.tag, {s}.payload, &tsfg_m) != 0) @memcpy(std.mem.asBytes(&{s}), std.mem.sliceAsBytes(&tsfg_m)); }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec2fx => try out.print(allocator, "tsfgDec_TsfgVec2fx({s}, {s}, &{s});", .{ eng_e, val_e, dst_e }),
        .vec3fx => try out.print(allocator, "tsfgDec_TsfgVec3fx({s}, {s}, &{s});", .{ eng_e, val_e, dst_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "tsfgDec_{s}({s}, {s}, &{s});", .{ nm, eng_e, val_e, dst_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "tsfgDec_{s}({s}, {s}, &{s});", .{ tr.type_name.?, eng_e, val_e, dst_e }),
        else => {},
    }
}

fn appendZigEncElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, eng_e: []const u8, src_e: []const u8, out_slot_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
            try out.print(allocator, "({s}).* = ", .{out_slot_e});
            try appendZigBoxExpr(out, allocator, tr.ty, src_e);
            try out.appendSlice(allocator, ";");
        },
        .vec3f => try out.print(allocator, "({s}).* = .{{ .tag = TSFG_TAG_VEC3F, .payload = tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, 0.0) }};", .{ out_slot_e, eng_e, src_e, src_e, src_e }),
        .vec4f, .quatf => try out.print(allocator, "({s}).* = .{{ .tag = {s}, .payload = tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, {s}.w) }};", .{ out_slot_e, tr.ty.valTagName(), eng_e, src_e, src_e, src_e, src_e }),
        .mat4f => try out.print(allocator, "({s}).* = .{{ .tag = TSFG_TAG_MAT4F, .payload = tsfg_rt_mat4_pack({s}, @ptrCast(&{s}.c0.x)) }};", .{ out_slot_e, eng_e, src_e }),
        .string => try out.print(allocator, "{{ const tsfg_s = tsfg_rt_alloc_string_utf8({s}, if ({s}.data) |p| p else \"\".ptr, {s}.len); ({s}).* = .{{ .tag = if (tsfg_s != null) TSFG_TAG_STRING else TSFG_TAG_NULL, .payload = if (tsfg_s) |p| @intFromPtr(p) else 0 }}; }}", .{ eng_e, src_e, src_e, out_slot_e }),
        .vec2fx => try out.print(allocator, "tsfgEnc_TsfgVec2fx({s}, &{s}, {s});", .{ eng_e, src_e, out_slot_e }),
        .vec3fx => try out.print(allocator, "tsfgEnc_TsfgVec3fx({s}, &{s}, {s});", .{ eng_e, src_e, out_slot_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "tsfgEnc_{s}({s}, &{s}, {s});", .{ nm, eng_e, src_e, out_slot_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "tsfgEnc_{s}({s}, &{s}, {s});", .{ tr.type_name.?, eng_e, src_e, out_slot_e }),
        else => try out.print(allocator, "{s}.* = TsfgVal.undef();", .{out_slot_e}),
    }
}

fn appendZigTuUnpack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, raw: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "({s} != 0)", .{raw}),
        .u8 => try out.print(allocator, "@as(u8, @truncate({s}))", .{raw}),
        .i8 => try out.print(allocator, "@as(i8, @bitCast(@as(u8, @truncate({s}))))", .{raw}),
        .u16 => try out.print(allocator, "@as(u16, @truncate({s}))", .{raw}),
        .i16 => try out.print(allocator, "@as(i16, @bitCast(@as(u16, @truncate({s}))))", .{raw}),
        .i32 => try out.print(allocator, "@as(i32, @bitCast(@as(u32, @truncate({s}))))", .{raw}),
        .u32 => try out.print(allocator, "@as(u32, @truncate({s}))", .{raw}),
        .f32 => try out.print(allocator, "@as(f32, @bitCast(@as(u32, @truncate({s}))))", .{raw}),
        .fx32 => try out.print(allocator, "TsfgFx32{{ .raw = @as(i32, @bitCast(@as(u32, @truncate({s})))) }}", .{raw}),
        .i64 => try out.print(allocator, "@as(i64, @bitCast({s}))", .{raw}),
        .u64 => try out.print(allocator, "{s}", .{raw}),
        .f64 => try out.print(allocator, "@as(f64, @bitCast({s}))", .{raw}),
        .fx64 => try out.print(allocator, "TsfgFx64{{ .raw = @as(i64, @bitCast({s})) }}", .{raw}),
        .handle => try out.print(allocator, "TsfgResourceHandle.fromU64({s})", .{raw}),
        else => try out.appendSlice(allocator, "undefined"),
    }
}

fn appendZigTuPack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "if ({s}) @as(u64, 1) else 0", .{expr}),
        .u8, .u16, .u32 => try out.print(allocator, "@as(u64, {s})", .{expr}),
        .i8, .i16, .i32 => try out.print(allocator, "@as(u64, @as(u32, @bitCast(@as(i32, {s}))))", .{expr}),
        .f32 => try out.print(allocator, "@as(u64, @as(u32, @bitCast({s})))", .{expr}),
        .fx32 => try out.print(allocator, "@as(u64, @as(u32, @bitCast({s}.raw)))", .{expr}),
        .i64 => try out.print(allocator, "@as(u64, @bitCast({s}))", .{expr}),
        .u64 => try out.print(allocator, "{s}", .{expr}),
        .f64 => try out.print(allocator, "@as(u64, @bitCast({s}))", .{expr}),
        .fx64 => try out.print(allocator, "@as(u64, @bitCast({s}.raw))", .{expr}),
        .handle => try out.print(allocator, "{s}.toU64()", .{expr}),
        else => try out.appendSlice(allocator, "0"),
    }
}

fn emitZigMarshalHelpers(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
    try out.appendSlice(allocator,
        \\fn tsfgPushSf(eng: TsfgEngineHandle, sf: *TsfgAotShadowFrame, slots: []TsfgVal) void {
        \\    sf.* = .{ .frame_mem = @ptrCast(slots.ptr), .frame_len = slots.len * @sizeOf(TsfgVal) };
        \\    if (eng != null) tsfg_rt_push_shadow_frame(eng, sf);
        \\}
        \\fn tsfgSetRefField(eng: TsfgEngineHandle, parent_slot: *const TsfgVal, field_idx: u32, child_slot: *const TsfgVal) void {
        \\    if (parent_slot.payload == 0) return;
        \\    const o: ?*anyopaque = @ptrFromInt(parent_slot.payload);
        \\    tsfg_rt_obj_set_scalar(o, 1 + 2 * field_idx, child_slot.tag);
        \\    tsfg_rt_obj_set_scalar(o, 1 + 2 * field_idx + 1, 0);
        \\    const ch: ?*anyopaque = if (child_slot.payload != 0) @ptrFromInt(child_slot.payload) else null;
        \\    tsfg_rt_obj_set_ref(eng, o, field_idx, ch);
        \\}
        \\fn tsfgDec_TsfgVec2fx(eng: TsfgEngineHandle, v: TsfgVal, out: *TsfgVec2fx) void {
        \\    if (v.tag == TSFG_TAG_REF and v.payload != 0) {
        \\        const o: ?*anyopaque = @ptrFromInt(v.payload);
        \\        out.x = valAsI32(.{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 1)), .payload = tsfg_rt_obj_get_scalar(o, 2) });
        \\        out.y = valAsI32(.{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 3)), .payload = tsfg_rt_obj_get_scalar(o, 4) });
        \\    } else if (v.tag == TSFG_TAG_U64) {
        \\        out.x = @bitCast(@as(u32, @truncate(v.payload))); out.y = @bitCast(@as(u32, @truncate(v.payload >> 32)));
        \\    } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {
        \\        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf(TsfgVec2fx)) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf(TsfgVec2fx)]);
        \\    }
        \\}
        \\fn tsfgEnc_TsfgVec2fx(eng: TsfgEngineHandle, src: *const TsfgVec2fx, out_slot: *TsfgVal) void {
        \\    const o = tsfg_rt_alloc_obj(eng, 1, 5, 2) orelse { out_slot.* = TsfgVal.undef(); return; };
        \\    out_slot.* = .{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) };
        \\    tsfg_rt_obj_set_scalar(o, 1, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 2, @as(u32, @bitCast(src.x)));
        \\    tsfg_rt_obj_set_scalar(o, 3, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 4, @as(u32, @bitCast(src.y)));
        \\}
        \\fn tsfgDec_TsfgVec3fx(eng: TsfgEngineHandle, v: TsfgVal, out: *TsfgVec3fx) void {
        \\    if (v.tag == TSFG_TAG_REF and v.payload != 0) {
        \\        const o: ?*anyopaque = @ptrFromInt(v.payload);
        \\        out.x = valAsI32(.{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 1)), .payload = tsfg_rt_obj_get_scalar(o, 2) });
        \\        out.y = valAsI32(.{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 3)), .payload = tsfg_rt_obj_get_scalar(o, 4) });
        \\        out.z = valAsI32(.{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 5)), .payload = tsfg_rt_obj_get_scalar(o, 6) });
        \\    } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {
        \\        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf(TsfgVec3fx)) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf(TsfgVec3fx)]);
        \\    }
        \\}
        \\fn tsfgEnc_TsfgVec3fx(eng: TsfgEngineHandle, src: *const TsfgVec3fx, out_slot: *TsfgVal) void {
        \\    const o = tsfg_rt_alloc_obj(eng, 1, 7, 3) orelse { out_slot.* = TsfgVal.undef(); return; };
        \\    out_slot.* = .{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) };
        \\    tsfg_rt_obj_set_scalar(o, 1, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 2, @as(u32, @bitCast(src.x)));
        \\    tsfg_rt_obj_set_scalar(o, 3, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 4, @as(u32, @bitCast(src.y)));
        \\    tsfg_rt_obj_set_scalar(o, 5, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 6, @as(u32, @bitCast(src.z)));
        \\}
        \\
    );

    var fa_arena = std.heap.ArenaAllocator.init(allocator);
    defer fa_arena.deinit();
    const fas = try bg.collectFixedArraysAlloc(allocator, fa_arena.allocator(), spec);
    defer allocator.free(fas);

    for (fas) |fa| {
        var ty_s: std.ArrayList(u8) = .empty;
        defer ty_s.deinit(allocator);
        try appendZigTypeRef(&ty_s, allocator, fa.tr);
        try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n    if ((v.tag == TSFG_TAG_ARRAY or v.tag == TSFG_TAG_SPAN) and v.payload != 0) {{\n        const a: ?*anyopaque = @ptrFromInt(v.payload);\n        const n = @min(tsfg_rt_array_len(a), @as(u32, {d}));\n        var i: u32 = 0;\n        while (i < n) : (i += 1) {{ const ev = tsfg_rt_array_get(eng, a, i); ", .{ fa.name, ty_s.items, fa.tr.array_len });
        try appendZigDecElemStmt(out, allocator, fa.tr.elem.?.*, "eng", "ev", "out[i]");
        try out.print(allocator, " }}\n    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n    }}\n}}\n", .{ ty_s.items, ty_s.items });
        try out.print(allocator, "fn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n    var tsfg_tmp: [2]TsfgVal = @splat(TsfgVal.undef());\n    var tsfg_sf: TsfgAotShadowFrame = undefined;\n    tsfgPushSf(eng, &tsfg_sf, &tsfg_tmp);\n    defer if (eng != null) tsfg_rt_pop_shadow_frame(eng, &tsfg_sf);\n    const a = tsfg_rt_alloc_array(eng, 0) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    tsfg_tmp[0] = .{{ .tag = TSFG_TAG_ARRAY, .payload = @intFromPtr(a) }};\n    var i: usize = 0;\n    while (i < {d}) : (i += 1) {{\n        ", .{ fa.name, ty_s.items, fa.tr.array_len });
        try appendZigEncElemStmt(out, allocator, fa.tr.elem.?.*, "eng", "src[i]", "&tsfg_tmp[1]");
        try out.appendSlice(allocator, "\n        if (tsfg_tmp[0].payload != 0) _ = tsfg_rt_array_push(eng, @ptrFromInt(tsfg_tmp[0].payload), tsfg_tmp[1]);\n    }\n    out_slot.* = tsfg_tmp[0];\n}\n");
    }

    for (spec.derived_containers) |dc| {
        switch (dc.kind) {
            .small_vec => {
                try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n    if (v.tag == TSFG_TAG_REF and v.payload != 0) {{\n        const o: ?*anyopaque = @ptrFromInt(v.payload);\n        if (tsfg_rt_obj_get_ref(o, 0)) |a| {{\n            const n = @min(tsfg_rt_array_len(a), @as(u32, {d}));\n            var i: u32 = 0; while (i < n) : (i += 1) {{ const ev = tsfg_rt_array_get(eng, a, i); ", .{ dc.name, dc.name, dc.tr.array_len });
                try appendZigDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.data[i]");
                try out.print(allocator, " }}\n        }}\n        out.len = @min(valAsU32(.{{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 3)), .payload = tsfg_rt_obj_get_scalar(o, 4) }}), @as(u32, {d}));\n    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n    }}\n}}\n", .{ dc.tr.array_len, dc.name, dc.name });
                try out.print(allocator, "fn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n    var tsfg_tmp: [3]TsfgVal = @splat(TsfgVal.undef()); var tsfg_sf: TsfgAotShadowFrame = undefined;\n    tsfgPushSf(eng, &tsfg_sf, &tsfg_tmp); defer if (eng != null) tsfg_rt_pop_shadow_frame(eng, &tsfg_sf);\n    const o = tsfg_rt_alloc_obj(eng, 1, 5, 2) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    tsfg_tmp[0] = .{{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) }};\n    const a = tsfg_rt_alloc_array(eng, 0) orelse {{ out_slot.* = tsfg_tmp[0]; return; }};\n    tsfg_tmp[1] = .{{ .tag = TSFG_TAG_ARRAY, .payload = @intFromPtr(a) }};\n    var i: usize = 0; while (i < {d}) : (i += 1) {{ ", .{ dc.name, dc.name, dc.tr.array_len });
                try appendZigEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.data[i]", "&tsfg_tmp[2]");
                try out.appendSlice(allocator, " if (tsfg_tmp[1].payload != 0) _ = tsfg_rt_array_push(eng, @ptrFromInt(tsfg_tmp[1].payload), tsfg_tmp[2]); }\n    tsfgSetRefField(eng, &tsfg_tmp[0], 0, &tsfg_tmp[1]);\n    if (tsfg_tmp[0].payload != 0) { const op: ?*anyopaque = @ptrFromInt(tsfg_tmp[0].payload); tsfg_rt_obj_set_scalar(op, 3, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 4, src.len); }\n    out_slot.* = tsfg_tmp[0];\n}\n");
            },
            .bit_set => {
                try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n    if (v.tag == TSFG_TAG_REF and v.payload != 0) {{\n        if (tsfg_rt_obj_get_ref(@ptrFromInt(v.payload), 0)) |a| {{\n            const n = @min(tsfg_rt_array_len(a), @as(u32, {d}));\n            var i: u32 = 0; while (i < n) : (i += 1) out.words[i] = valAsU64(tsfg_rt_array_get(eng, a, i));\n        }}\n    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n    }}\n}}\n", .{ dc.name, dc.name, dc.word_count, dc.name, dc.name });
                try out.print(allocator, "fn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n    var tsfg_tmp: [2]TsfgVal = @splat(TsfgVal.undef()); var tsfg_sf: TsfgAotShadowFrame = undefined;\n    tsfgPushSf(eng, &tsfg_sf, &tsfg_tmp); defer if (eng != null) tsfg_rt_pop_shadow_frame(eng, &tsfg_sf);\n    const o = tsfg_rt_alloc_obj(eng, 1, 3, 1) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    tsfg_tmp[0] = .{{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) }};\n    const a = tsfg_rt_alloc_array(eng, 0) orelse {{ out_slot.* = tsfg_tmp[0]; return; }};\n    tsfg_tmp[1] = .{{ .tag = TSFG_TAG_ARRAY, .payload = @intFromPtr(a) }};\n    var i: usize = 0; while (i < {d}) : (i += 1) {{ if (tsfg_tmp[1].payload != 0) _ = tsfg_rt_array_push(eng, @ptrFromInt(tsfg_tmp[1].payload), valU64(src.words[i])); }}\n    tsfgSetRefField(eng, &tsfg_tmp[0], 0, &tsfg_tmp[1]); out_slot.* = tsfg_tmp[0];\n}}\n", .{ dc.name, dc.name, dc.word_count });
            },
            .fixed_map => {
                try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n    if (v.tag == TSFG_TAG_REF and v.payload != 0) {{\n        const o: ?*anyopaque = @ptrFromInt(v.payload);\n        if (tsfg_rt_obj_get_ref(o, 0)) |a| {{ const n = @min(tsfg_rt_array_len(a), @as(u32, {d})); var i: u32 = 0; while (i < n) : (i += 1) {{ const ev = tsfg_rt_array_get(eng, a, i); ", .{ dc.name, dc.name, dc.tr.array_len });
                try appendZigDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.keys[i]");
                try out.print(allocator, " }} }}\n        if (tsfg_rt_obj_get_ref(o, 1)) |a| {{ const n = @min(tsfg_rt_array_len(a), @as(u32, {d})); var i: u32 = 0; while (i < n) : (i += 1) {{ const ev = tsfg_rt_array_get(eng, a, i); ", .{dc.tr.array_len});
                try appendZigDecElemStmt(out, allocator, dc.tr.val.?.*, "eng", "ev", "out.vals[i]");
                try out.print(allocator, " }} }}\n        if (tsfg_rt_obj_get_ref(o, 2)) |a| {{ _ = tsfg_rt_array_copy_u8(a, &out.states, {d}); }}\n        out.size = valAsU32(.{{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 7)), .payload = tsfg_rt_obj_get_scalar(o, 8) }});\n    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n    }}\n}}\n", .{ dc.tr.array_len, dc.name, dc.name });
                try out.print(allocator, "fn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n    var tsfg_tmp: [3]TsfgVal = @splat(TsfgVal.undef()); var tsfg_sf: TsfgAotShadowFrame = undefined;\n    tsfgPushSf(eng, &tsfg_sf, &tsfg_tmp); defer if (eng != null) tsfg_rt_pop_shadow_frame(eng, &tsfg_sf);\n    const o = tsfg_rt_alloc_obj(eng, 1, 9, 4) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    tsfg_tmp[0] = .{{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) }};\n    inline for (0..3) |fi| {{\n        const a = tsfg_rt_alloc_array(eng, 0) orelse {{ out_slot.* = tsfg_tmp[0]; return; }}; tsfg_tmp[1] = .{{ .tag = TSFG_TAG_ARRAY, .payload = @intFromPtr(a) }};\n        var i: usize = 0; while (i < {d}) : (i += 1) {{\n            if (fi == 0) {{ ", .{ dc.name, dc.name, dc.tr.array_len });
                try appendZigEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.keys[i]", "&tsfg_tmp[2]");
                try out.appendSlice(allocator, " } else if (fi == 1) { ");
                try appendZigEncElemStmt(out, allocator, dc.tr.val.?.*, "eng", "src.vals[i]", "&tsfg_tmp[2]");
                try out.appendSlice(allocator, " } else tsfg_tmp[2] = valU32(src.states[i]);\n            if (tsfg_tmp[1].payload != 0) _ = tsfg_rt_array_push(eng, @ptrFromInt(tsfg_tmp[1].payload), tsfg_tmp[2]);\n        }\n        tsfgSetRefField(eng, &tsfg_tmp[0], fi, &tsfg_tmp[1]);\n    }\n    if (tsfg_tmp[0].payload != 0) { const op: ?*anyopaque = @ptrFromInt(tsfg_tmp[0].payload); tsfg_rt_obj_set_scalar(op, 7, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 8, src.size); }\n    out_slot.* = tsfg_tmp[0];\n}\n");
            },
            .fixed_set => {
                try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n    if (v.tag == TSFG_TAG_REF and v.payload != 0) {{\n        const o: ?*anyopaque = @ptrFromInt(v.payload);\n        if (tsfg_rt_obj_get_ref(o, 0)) |a| {{ const n = @min(tsfg_rt_array_len(a), @as(u32, {d})); var i: u32 = 0; while (i < n) : (i += 1) {{ const ev = tsfg_rt_array_get(eng, a, i); ", .{ dc.name, dc.name, dc.tr.array_len });
                try appendZigDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.keys[i]");
                try out.print(allocator, " }} }}\n        if (tsfg_rt_obj_get_ref(o, 1)) |a| {{ _ = tsfg_rt_array_copy_u8(a, &out.states, {d}); }}\n        out.size = valAsU32(.{{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, 5)), .payload = tsfg_rt_obj_get_scalar(o, 6) }});\n    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n    }}\n}}\n", .{ dc.tr.array_len, dc.name, dc.name });
                try out.print(allocator, "fn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n    var tsfg_tmp: [3]TsfgVal = @splat(TsfgVal.undef()); var tsfg_sf: TsfgAotShadowFrame = undefined;\n    tsfgPushSf(eng, &tsfg_sf, &tsfg_tmp); defer if (eng != null) tsfg_rt_pop_shadow_frame(eng, &tsfg_sf);\n    const o = tsfg_rt_alloc_obj(eng, 1, 7, 3) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    tsfg_tmp[0] = .{{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) }};\n    inline for (0..2) |fi| {{\n        const a = tsfg_rt_alloc_array(eng, 0) orelse {{ out_slot.* = tsfg_tmp[0]; return; }}; tsfg_tmp[1] = .{{ .tag = TSFG_TAG_ARRAY, .payload = @intFromPtr(a) }};\n        var i: usize = 0; while (i < {d}) : (i += 1) {{\n            if (fi == 0) {{ ", .{ dc.name, dc.name, dc.tr.array_len });
                try appendZigEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.keys[i]", "&tsfg_tmp[2]");
                try out.appendSlice(allocator, " } else tsfg_tmp[2] = valU32(src.states[i]);\n            if (tsfg_tmp[1].payload != 0) _ = tsfg_rt_array_push(eng, @ptrFromInt(tsfg_tmp[1].payload), tsfg_tmp[2]);\n        }\n        tsfgSetRefField(eng, &tsfg_tmp[0], fi, &tsfg_tmp[1]);\n    }\n    if (tsfg_tmp[0].payload != 0) { const op: ?*anyopaque = @ptrFromInt(tsfg_tmp[0].payload); tsfg_rt_obj_set_scalar(op, 5, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 6, src.size); }\n    out_slot.* = tsfg_tmp[0];\n}\n");
            },
        }
    }

    for (spec.structs) |st| {
        const ms = st.maxSlotCount();
        var has_dec_field = false;
        var dec_uses_eng = !st.has_string_field;
        var has_enc_field = false;
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            has_enc_field = true;
            if (fld.ty == .string) continue;
            has_dec_field = true;
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            if (tr.ty.isWideVec() or tr.ty == .vec2fx or tr.ty == .vec3fx or tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union) dec_uses_eng = true;
        }
        try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n", .{ st.name, st.name });
        if (!dec_uses_eng) try out.appendSlice(allocator, "    _ = eng;\n");
        if (!has_dec_field and st.has_string_field) try out.appendSlice(allocator, "    _ = out;\n");
        try out.appendSlice(allocator, "    if (v.tag == TSFG_TAG_REF and v.payload != 0) {\n");
        if (has_dec_field) try out.appendSlice(allocator, "        const o: ?*anyopaque = @ptrFromInt(v.payload);\n");
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal or fld.ty == .string) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try appendZigIdent(&fnb, allocator, fld.name);
            const dst = try allocator.print("out.{s}", .{fnb.items});
            defer allocator.free(dst);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            if (tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, "        {{ const ct: u16 = @truncate(tsfg_rt_obj_get_scalar(o, {d})); const cp = tsfg_rt_obj_get_ref(o, {d}); const fv: TsfgVal = if (cp) |p| .{{ .tag = if (ct != 0) ct else {s}, .payload = @intFromPtr(p) }} else .{{ .tag = ct, .payload = tsfg_rt_obj_get_scalar(o, {d}) }}; ", .{ 1 + 2 * fld.slot_index, fld.slot_index, if (tr.ty == .fixed_array) "TSFG_TAG_ARRAY" else "TSFG_TAG_REF", 1 + 2 * fld.slot_index + 1 });
                try appendZigDecElemStmt(out, allocator, tr, "eng", "fv", dst);
                try out.appendSlice(allocator, " }\n");
            } else {
                try out.print(allocator, "        {{ const fv: TsfgVal = .{{ .tag = @truncate(tsfg_rt_obj_get_scalar(o, {d})), .payload = tsfg_rt_obj_get_scalar(o, {d}) }}; ", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
                try appendZigDecElemStmt(out, allocator, tr, "eng", "fv", dst);
                try out.appendSlice(allocator, " }\n");
            }
        }
        if (!st.has_string_field) {
            try out.print(allocator, "    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n", .{ st.name, st.name });
        }
        try out.print(allocator, "    }}\n}}\nfn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n", .{ st.name, st.name });
        if (!has_enc_field) try out.appendSlice(allocator, "    _ = src;\n");
        try out.print(allocator, "    var tsfg_tmp: [2]TsfgVal = @splat(TsfgVal.undef()); var tsfg_sf: TsfgAotShadowFrame = undefined;\n    tsfgPushSf(eng, &tsfg_sf, &tsfg_tmp); defer if (eng != null) tsfg_rt_pop_shadow_frame(eng, &tsfg_sf);\n    const o = tsfg_rt_alloc_obj(eng, 1, {d}, {d}) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    tsfg_tmp[0] = .{{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) }};\n", .{ 1 + 2 * ms, ms });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try appendZigIdent(&fnb, allocator, fld.name);
            const src_e = try allocator.print("src.{s}", .{fnb.items});
            defer allocator.free(src_e);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            try out.appendSlice(allocator, "    ");
            try appendZigEncElemStmt(out, allocator, tr, "eng", src_e, "&tsfg_tmp[1]");
            if (tr.ty == .string or tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, " tsfgSetRefField(eng, &tsfg_tmp[0], {d}, &tsfg_tmp[1]);\n", .{fld.slot_index});
            } else {
                try out.print(allocator, " if (tsfg_tmp[0].payload != 0) {{ const op: ?*anyopaque = @ptrFromInt(tsfg_tmp[0].payload); tsfg_rt_obj_set_scalar(op, {d}, tsfg_tmp[1].tag); tsfg_rt_obj_set_scalar(op, {d}, tsfg_tmp[1].payload); }}\n", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
            }
        }
        try out.appendSlice(allocator, "    out_slot.* = tsfg_tmp[0];\n}\n");
    }

    for (spec.tagged_unions) |*u| {
        var plan = try bg.buildTuPlanAlloc(allocator, spec, u);
        defer plan.deinit(allocator);
        try out.print(allocator, "fn tsfgDec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: *{s}) void {{\n    if (v.tag == TSFG_TAG_REF and v.payload != 0) {{\n        const o: ?*anyopaque = @ptrFromInt(v.payload);\n        const tv: {s} = @truncate(tsfg_rt_obj_get_scalar(o, 2));\n        switch (tv) {{\n", .{ u.name, u.name, if (plan.tag_is_u16) "u16" else "u8" });
        for (plan.variants) |vp| {
            const vtd = spec.findStruct(vp.struct_name) orelse continue;
            try out.print(allocator, "            {d} => {{\n                {s} pl: {s} = std.mem.zeroes({s});\n", .{ vp.variant.tag_value, if (vp.leaves.len > 0) "var" else "const", vp.struct_name, vp.struct_name });
            for (vp.leaves) |lf| {
                var fnb: std.ArrayList(u8) = .empty;
                defer fnb.deinit(allocator);
                try appendZigIdent(&fnb, allocator, vtd.fields[lf.field_idx].name);
                const raw = try allocator.print("tsfg_rt_obj_get_scalar(o, {d})", .{1 + 2 * lf.word_slot + 1});
                defer allocator.free(raw);
                try out.print(allocator, "                pl.{s}{s} = ", .{ fnb.items, lf.leaf_path });
                try appendZigTuUnpack(out, allocator, lf.leaf_ty, raw);
                try out.appendSlice(allocator, ";\n");
            }
            var mnb: std.ArrayList(u8) = .empty;
            defer mnb.deinit(allocator);
            try appendZigIdent(&mnb, allocator, vp.variant.member_name);
            var tnb: std.ArrayList(u8) = .empty;
            defer tnb.deinit(allocator);
            try appendZigIdent(&tnb, allocator, vp.variant.tag_name);
            try out.print(allocator, "                out.* = .{{ .tag = .{s}, .payload = .{{ .{s} = pl }} }};\n            }},\n", .{ tnb.items, mnb.items });
        }
        try out.print(allocator, "            else => {{}},\n        }}\n    }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{\n        var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, v.payload, &bl)) |bp| if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(out), bp[0..@sizeOf({s})]);\n    }}\n}}\n", .{ u.name, u.name });
        const nfields = 1 + plan.word_count;
        try out.print(allocator, "fn tsfgEnc_{s}(eng: TsfgEngineHandle, src: *const {s}, out_slot: *TsfgVal) void {{\n    const o = tsfg_rt_alloc_obj(eng, 1, {d}, {d}) orelse {{ out_slot.* = TsfgVal.undef(); return; }};\n    out_slot.* = .{{ .tag = TSFG_TAG_REF, .payload = @intFromPtr(o) }};\n    tsfg_rt_obj_set_scalar(o, 1, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(o, 2, @intFromEnum(src.tag));\n", .{ u.name, u.name, 1 + 2 * nfields, nfields });
        for (plan.word_is_u64, 0..) |is64, wi| {
            const ws = 1 + wi;
            try out.print(allocator, "    tsfg_rt_obj_set_scalar(o, {d}, {s}); tsfg_rt_obj_set_scalar(o, {d}, 0);\n", .{ 1 + 2 * ws, if (is64) "TSFG_TAG_U64" else "TSFG_TAG_U32", 1 + 2 * ws + 1 });
        }
        try out.appendSlice(allocator, "    switch (src.tag) {\n");
        for (plan.variants) |vp| {
            const vtd = spec.findStruct(vp.struct_name) orelse continue;
            var tnb: std.ArrayList(u8) = .empty;
            defer tnb.deinit(allocator);
            try appendZigIdent(&tnb, allocator, vp.variant.tag_name);
            var mnb: std.ArrayList(u8) = .empty;
            defer mnb.deinit(allocator);
            try appendZigIdent(&mnb, allocator, vp.variant.member_name);
            try out.print(allocator, "        .{s} => {{\n", .{tnb.items});
            for (vp.leaves) |lf| {
                var fnb: std.ArrayList(u8) = .empty;
                defer fnb.deinit(allocator);
                try appendZigIdent(&fnb, allocator, vtd.fields[lf.field_idx].name);
                const expr = try allocator.print("src.payload.{s}.{s}{s}", .{ mnb.items, fnb.items, lf.leaf_path });
                defer allocator.free(expr);
                try out.print(allocator, "            tsfg_rt_obj_set_scalar(o, {d}, ", .{1 + 2 * lf.word_slot + 1});
                try appendZigTuPack(out, allocator, lf.leaf_ty, expr);
                try out.appendSlice(allocator, ");\n");
            }
            try out.appendSlice(allocator, "        },\n");
        }
        try out.appendSlice(allocator, "    }\n}\n");
    }
    try out.append(allocator, '\n');
}

fn emitZigTypesTopo(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
    const total = spec.structs.len + spec.tagged_unions.len + spec.derived_containers.len;
    if (total == 0) return;
    const states = try allocator.alloc(u8, total);
    defer allocator.free(states);
    @memset(states, 0);
    const Ctx = struct {
        out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, states: []u8,
        fn findStructIdx(self: *const @This(), nm: []const u8) ?usize { for (self.spec.structs, 0..) |s, i| if (std.mem.eql(u8, s.name, nm)) return i; return null; }
        fn findUnionIdx(self: *const @This(), nm: []const u8) ?usize { for (self.spec.tagged_unions, 0..) |u, i| if (std.mem.eql(u8, u.name, nm)) return i; return null; }
        fn findContainerIdx(self: *const @This(), tr: TypeRef) ?usize {
            const cn = bg.containerNameAlloc(self.allocator, tr) catch return null;
            defer self.allocator.free(cn);
            for (self.spec.derived_containers, 0..) |dc, i| if (std.mem.eql(u8, dc.name, cn)) return i;
            return null;
        }
        fn visitTypeRef(self: *const @This(), tr: TypeRef) anyerror!void {
            switch (tr.ty) {
                .fixed_array => if (tr.elem) |e| try self.visitTypeRef(e.*),
                .small_vec, .bit_set, .fixed_map, .fixed_set => if (self.findContainerIdx(tr)) |ci| try self.visitContainer(ci),
                .value_struct => if (tr.type_name) |nm| if (self.findStructIdx(nm)) |si| try self.visitStruct(si),
                .tagged_union => if (tr.type_name) |nm| if (self.findUnionIdx(nm)) |ui| try self.visitUnion(ui),
                else => {},
            }
        }
        fn visitContainer(self: *const @This(), ci: usize) anyerror!void {
            const node = self.spec.structs.len + self.spec.tagged_unions.len + ci;
            if (self.states[node] != 0) return;
            self.states[node] = 1;
            const dc = &self.spec.derived_containers[ci];
            if (dc.tr.elem) |e| try self.visitTypeRef(e.*);
            if (dc.tr.val) |v| try self.visitTypeRef(v.*);
            try emitZigDerivedContainer(self.out, self.allocator, dc);
            self.states[node] = 2;
        }
        fn visitStruct(self: *const @This(), si: usize) anyerror!void {
            if (self.states[si] != 0) return;
            self.states[si] = 1;
            const st = &self.spec.structs[si];
            for (st.fields) |fld| if (!fld.is_discriminant_literal) try self.visitTypeRef(fld.type_ref orelse .{ .ty = fld.ty });
            try emitZigStruct(self.out, self.allocator, st);
            self.states[si] = 2;
        }
        fn visitUnion(self: *const @This(), ui: usize) anyerror!void {
            const node = self.spec.structs.len + ui;
            if (self.states[node] != 0) return;
            self.states[node] = 1;
            const u = &self.spec.tagged_unions[ui];
            for (u.variants) |v| if (self.findStructIdx(v.struct_name)) |si| try self.visitStruct(si);
            try emitZigTaggedUnion(self.out, self.allocator, u);
            self.states[node] = 2;
        }
    };
    const ctx = Ctx{ .out = out, .allocator = allocator, .spec = spec, .states = states };
    for (0..spec.derived_containers.len) |ci| try ctx.visitContainer(ci);
    for (0..spec.structs.len) |si| try ctx.visitStruct(si);
    for (0..spec.tagged_unions.len) |ui| try ctx.visitUnion(ui);
}

pub fn generateZigWithOptionsAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, opts: ZigGenOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "// SPDX-License-Identifier: MIT\n//! Auto-generated by `tsfgc bindgen --lang zig` from {s}. DO NOT EDIT.\nconst std = @import(\"std\");\n\n", .{input_label});
    try out.appendSlice(allocator,
        \\pub const TsfgEngineHandle = ?*anyopaque;
        \\pub const TsfgModuleHandle = ?*anyopaque;
        \\pub const TsfgCompartmentHandle = ?*anyopaque;
        \\pub const TSFG_TAG_UNDEFINED: u16 = 0; pub const TSFG_TAG_NULL: u16 = 1; pub const TSFG_TAG_BOOL: u16 = 2;
        \\pub const TSFG_TAG_I32: u16 = 3; pub const TSFG_TAG_F64: u16 = 4; pub const TSFG_TAG_REF: u16 = 5;
        \\pub const TSFG_TAG_ARRAY: u16 = 7; pub const TSFG_TAG_SPAN: u16 = 8; pub const TSFG_TAG_STRING: u16 = 9;
        \\pub const TSFG_TAG_I64: u16 = 10; pub const TSFG_TAG_U32: u16 = 11; pub const TSFG_TAG_U64: u16 = 12;
        \\pub const TSFG_TAG_F32: u16 = 13; pub const TSFG_TAG_SCRATCH_SPAN: u16 = 16; pub const TSFG_TAG_VEC2F: u16 = 17;
        \\pub const TSFG_TAG_VEC3F: u16 = 18; pub const TSFG_TAG_VEC4F: u16 = 19; pub const TSFG_TAG_QUATF: u16 = 20; pub const TSFG_TAG_MAT4F: u16 = 21;
        \\pub const TSFG_TRAP_NONE: i32 = 0; pub const TSFG_TRAP_OOM: i32 = 12; pub const TSFG_TRAP_INVALID_HANDLE: i32 = 13; pub const TSFG_TRAP_CAPABILITY_DENIED: i32 = 17;
        \\
        \\pub const TsfgVal = extern struct { tag: u16 = 0, flags: u16 = 0, aux: u32 = 0, payload: u64 = 0, pub inline fn undef() TsfgVal { return .{}; } };
        \\pub const TsfgAotShadowFrame = extern struct { code_id: u64 = 0, pc_offset: u32 = 0, reserved: u32 = 0, frame_mem: ?[*]u8 = null, frame_len: usize = 0, prev: ?*TsfgAotShadowFrame = null };
        \\pub const TsfgResourceHandle = extern struct {
        \\    index: u32 = 0, generation: u32 = 0,
        \\    pub inline fn toU64(self: TsfgResourceHandle) u64 { return @as(u64, self.index) | (@as(u64, self.generation) << 32); }
        \\    pub inline fn fromU64(raw: u64) TsfgResourceHandle { return .{ .index = @truncate(raw), .generation = @truncate(raw >> 32) }; }
        \\};
        \\comptime {
        \\    std.debug.assert(@sizeOf(TsfgVal) == 16 and @alignOf(TsfgVal) == 8);
        \\    std.debug.assert(@sizeOf(TsfgAotShadowFrame) == 40 and @offsetOf(TsfgAotShadowFrame, "pc_offset") == 8 and @offsetOf(TsfgAotShadowFrame, "prev") == 32);
        \\    std.debug.assert(@sizeOf(TsfgResourceHandle) == 8 and @alignOf(TsfgResourceHandle) == 4 and @offsetOf(TsfgResourceHandle, "generation") == 4);
        \\}
        \\
        \\pub const StrView = extern struct { data: ?[*]const u8 = null, len: u32 = 0 };
        \\pub const ByteSlice = extern struct { data: ?[*]const u8 = null, len: u32 = 0 };
        \\pub const TsfgVec2f = extern struct { x: f32 = 0.0, y: f32 = 0.0 };
        \\pub const TsfgVec3f = extern struct { x: f32 = 0.0, y: f32 = 0.0, z: f32 = 0.0, _pad: f32 = 0.0 };
        \\pub const TsfgVec4f = extern struct { x: f32 align(16) = 0.0, y: f32 = 0.0, z: f32 = 0.0, w: f32 = 0.0 };
        \\pub const TsfgQuatf = extern struct { x: f32 align(16) = 0.0, y: f32 = 0.0, z: f32 = 0.0, w: f32 = 1.0 };
        \\pub const TsfgMat4f = extern struct { c0: TsfgVec4f align(16) = .{}, c1: TsfgVec4f = .{}, c2: TsfgVec4f = .{}, c3: TsfgVec4f = .{} };
        \\pub const TsfgFx32 = extern struct { raw: i32 = 0 };
        \\pub const TsfgFx64 = extern struct { raw: i64 = 0 };
        \\pub const TsfgVec2fx = extern struct { x: i32 = 0, y: i32 = 0 };
        \\pub const TsfgVec3fx = extern struct { x: i32 = 0, y: i32 = 0, z: i32 = 0 };
        \\comptime {
        \\    std.debug.assert(@sizeOf(TsfgVec2f) == 8 and @alignOf(TsfgVec2f) == 4);
        \\    std.debug.assert(@sizeOf(TsfgVec3f) == 16 and @alignOf(TsfgVec3f) == 4);
        \\    std.debug.assert(@sizeOf(TsfgVec4f) == 16 and @alignOf(TsfgVec4f) == 16);
        \\    std.debug.assert(@sizeOf(TsfgQuatf) == 16 and @alignOf(TsfgQuatf) == 16);
        \\    std.debug.assert(@sizeOf(TsfgMat4f) == 64 and @alignOf(TsfgMat4f) == 16);
        \\    std.debug.assert(@sizeOf(TsfgFx32) == 4 and @alignOf(TsfgFx32) == 4);
        \\    std.debug.assert(@sizeOf(TsfgFx64) == 8 and @alignOf(TsfgFx64) == 8);
        \\    std.debug.assert(@sizeOf(TsfgVec2fx) == 8 and @alignOf(TsfgVec2fx) == 4);
        \\    std.debug.assert(@sizeOf(TsfgVec3fx) == 12 and @alignOf(TsfgVec3fx) == 4);
        \\}
        \\
        \\pub const TsfgHotNativeFn = *const fn (TsfgEngineHandle, ?*anyopaque, ?[*]const TsfgVal, u32, ?*TsfgVal) callconv(.c) i32;
        \\pub extern fn tsfg_engine_get_user_data(eng: TsfgEngineHandle) ?*anyopaque;
        \\pub extern fn tsfg_engine_set_user_data(eng: TsfgEngineHandle, user_data: ?*anyopaque) void;
        \\pub extern fn tsfg_rt_set_gc_stress(eng: TsfgEngineHandle, enabled: i32) void;
        \\pub extern fn tsfg_rt_clear_trap_if_idle(eng: TsfgEngineHandle) void;
        \\pub extern fn tsfg_rt_push_shadow_frame(eng: TsfgEngineHandle, frame: *TsfgAotShadowFrame) void;
        \\pub extern fn tsfg_rt_pop_shadow_frame(eng: TsfgEngineHandle, frame: *TsfgAotShadowFrame) void;
        \\pub extern fn tsfg_rt_register_host_fn(eng: TsfgEngineHandle, name: [*:0]const u8, fn_ptr: TsfgHotNativeFn) i32;
        \\pub extern fn tsfg_rt_set_trap(eng: TsfgEngineHandle, trap_code: i32) void;
        \\pub extern fn tsfg_rt_get_trap(eng: TsfgEngineHandle) i32;
        \\pub extern fn tsfg_rt_alloc_obj(eng: TsfgEngineHandle, type_id: u64, scalar_fields: u32, ref_fields: u32) ?*anyopaque;
        \\pub extern fn tsfg_rt_obj_get_scalar(obj: ?*anyopaque, idx: u32) u64;
        \\pub extern fn tsfg_rt_obj_set_scalar(obj: ?*anyopaque, idx: u32, val: u64) void;
        \\pub extern fn tsfg_rt_obj_get_ref(obj: ?*anyopaque, idx: u32) ?*anyopaque;
        \\pub extern fn tsfg_rt_obj_set_ref(eng: TsfgEngineHandle, obj: ?*anyopaque, idx: u32, child: ?*anyopaque) void;
        \\pub extern fn tsfg_rt_alloc_array(eng: TsfgEngineHandle, initial_len: u32) ?*anyopaque;
        \\pub extern fn tsfg_rt_array_len(arr: ?*anyopaque) u32;
        \\pub extern fn tsfg_rt_array_get(eng: TsfgEngineHandle, arr: ?*anyopaque, idx: u32) TsfgVal;
        \\pub extern fn tsfg_rt_array_set(eng: TsfgEngineHandle, arr: ?*anyopaque, idx: u32, val: TsfgVal) void;
        \\pub extern fn tsfg_rt_array_push(eng: TsfgEngineHandle, arr: ?*anyopaque, val: TsfgVal) u32;
        \\pub extern fn tsfg_rt_byte_array_data(arr_obj: ?*anyopaque, out_len: *u32) ?[*]const u8;
        \\pub extern fn tsfg_rt_array_copy_u8(arr_obj: ?*anyopaque, out_buf: [*]u8, out_cap: usize) usize;
        \\pub extern fn tsfg_rt_span_len(eng: TsfgEngineHandle, span_obj: ?*anyopaque) u32;
        \\pub extern fn tsfg_rt_span_is_mutable(eng: TsfgEngineHandle, span_obj: ?*anyopaque) i32;
        \\pub extern fn tsfg_rt_span_get_unchecked(eng: TsfgEngineHandle, span_obj: ?*anyopaque, idx: u32) TsfgVal;
        \\pub extern fn tsfg_rt_span_set_unchecked(eng: TsfgEngineHandle, span_obj: ?*anyopaque, idx: u32, val: TsfgVal) void;
        \\pub extern fn tsfg_rt_scratch_mark_gen(eng: TsfgEngineHandle) u64;
        \\pub extern fn tsfg_rt_scratch_rewind_gen(eng: TsfgEngineHandle, mark_gen: u64) i32;
        \\pub extern fn tsfg_rt_scratch_alloc_span_h(eng: TsfgEngineHandle, elem_kind: u32, len: u32, is_mut: u32) u64;
        \\pub extern fn tsfg_rt_scratch_span_bytes(eng: TsfgEngineHandle, handle: u64, out_len: *u32) ?[*]const u8;
        \\pub extern fn tsfg_rt_vec4_pack(eng: TsfgEngineHandle, x: f32, y: f32, z: f32, w: f32) u64;
        \\pub extern fn tsfg_rt_vec4_unpack(eng: TsfgEngineHandle, expected_tag: u32, actual_tag: u32, payload: u64, out_xyzw: [*]f32) i32;
        \\pub extern fn tsfg_rt_mat4_pack(eng: TsfgEngineHandle, cols_f32x16: [*]const f32) u64;
        \\pub extern fn tsfg_rt_mat4_unpack(eng: TsfgEngineHandle, actual_tag: u32, payload: u64, out_f32x16: [*]f32) i32;
        \\pub extern fn tsfg_rt_alloc_string_utf8(eng: TsfgEngineHandle, utf8: [*]const u8, byte_len: u32) ?*anyopaque;
        \\pub extern fn tsfg_rt_string_copy_utf8_lossy(str: ?*anyopaque, out_buf: [*]u8, out_cap: usize) usize;
        \\pub extern fn tsfg_module_find_export(mod: TsfgModuleHandle, export_name: [*:0]const u8, out_fn_idx: *u32) i32;
        \\pub extern fn tsfg_module_eval_i32(mod: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *i32) i32;
        \\pub extern fn tsfg_module_call_idx(mod: TsfgModuleHandle, fn_idx: u32, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) i32;
        \\pub extern fn tsfg_compartment_register_host_fn(comp: TsfgCompartmentHandle, name: [*:0]const u8, fn_ptr: TsfgHotNativeFn) i32;
        \\pub extern fn tsfg_compartment_is_tripped(comp: TsfgCompartmentHandle) i32;
        \\pub extern fn tsfg_compartment_call_i32(comp: TsfgCompartmentHandle, mod: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *i32) i32;
        \\pub extern fn tsfg_compartment_call(comp: TsfgCompartmentHandle, mod: TsfgModuleHandle, export_name: [*:0]const u8, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) i32;
        \\pub extern fn tsfg_compartment_get_last_error(comp: TsfgCompartmentHandle, out_buf: [*]u8, out_cap: usize) usize;
        \\
        \\pub inline fn valBool(b: bool) TsfgVal { return .{ .tag = TSFG_TAG_BOOL, .payload = if (b) 1 else 0 }; }
        \\pub inline fn valI32(x: i32) TsfgVal { return .{ .tag = TSFG_TAG_I32, .payload = @as(u32, @bitCast(x)) }; }
        \\pub inline fn valU32(x: u32) TsfgVal { return .{ .tag = TSFG_TAG_U32, .payload = x }; }
        \\pub inline fn valI64(x: i64) TsfgVal { return .{ .tag = TSFG_TAG_I64, .payload = @bitCast(x) }; }
        \\pub inline fn valU64(x: u64) TsfgVal { return .{ .tag = TSFG_TAG_U64, .payload = x }; }
        \\pub inline fn valF32(x: f32) TsfgVal { return .{ .tag = TSFG_TAG_F32, .payload = if (std.math.isNan(x)) 0x7fc00000 else @as(u32, @bitCast(x)) }; }
        \\pub inline fn valF64(x: f64) TsfgVal { return .{ .tag = TSFG_TAG_F64, .payload = if (std.math.isNan(x)) 0x7ff8000000000000 else @bitCast(x) }; }
        \\pub inline fn valVec2f(x: f32, y: f32) TsfgVal { const lo: u64 = if (std.math.isNan(x)) 0x7fc00000 else @as(u32, @bitCast(x)); const hi: u64 = if (std.math.isNan(y)) 0x7fc00000 else @as(u32, @bitCast(y)); return .{ .tag = TSFG_TAG_VEC2F, .payload = lo | (hi << 32) }; }
        \\pub inline fn valAsBool(v: TsfgVal) bool { return v.tag != TSFG_TAG_UNDEFINED and v.tag != TSFG_TAG_NULL and v.payload != 0; }
        \\pub inline fn valAsI32(v: TsfgVal) i32 { return @bitCast(@as(u32, @truncate(v.payload))); }
        \\pub inline fn valAsU32(v: TsfgVal) u32 { return @truncate(v.payload); }
        \\pub inline fn valAsI64(v: TsfgVal) i64 { return @bitCast(v.payload); }
        \\pub inline fn valAsU64(v: TsfgVal) u64 { return v.payload; }
        \\pub inline fn valAsF32(v: TsfgVal) f32 { return @bitCast(@as(u32, @truncate(v.payload))); }
        \\pub inline fn valAsF64(v: TsfgVal) f64 { return @bitCast(v.payload); }
        \\pub inline fn valAsVec2f(v: TsfgVal) TsfgVec2f { return .{ .x = @bitCast(@as(u32, @truncate(v.payload))), .y = @bitCast(@as(u32, @truncate(v.payload >> 32))) }; }
        \\
        \\
    );

    if (spec.consts.len > 0) {
        for (spec.consts) |c| {
            try out.print(allocator, "pub const {s}: {s} = ", .{ c.name, zigScalarTypeName(bg.inferConstType(c)) });
            try appendZigConstLiteral(&out, allocator, c);
            try out.appendSlice(allocator, ";\n");
        }
        try out.append(allocator, '\n');
    }
    if (spec.enums.len > 0) {
        for (spec.enums) |e| {
            try out.print(allocator, "pub const {s} = enum(i32) {{\n", .{e.name});
            for (e.members) |m| {
                try out.appendSlice(allocator, "    ");
                try appendZigIdent(&out, allocator, m.name);
                if (m.raw_value) |rv| { try out.appendSlice(allocator, " = "); try bg.appendCleanedNumeric(&out, allocator, rv); try out.appendSlice(allocator, ",\n"); } else try out.print(allocator, " = {d},\n", .{m.value});
            }
            try out.appendSlice(allocator, "};\n\n");
        }
    }

    try emitZigTypesTopo(&out, allocator, spec);
    try emitZigMarshalHelpers(&out, allocator, spec);

    try out.print(allocator, "pub fn HostBindings(comptime Host: type) type {{\n    return struct {{\n        pub const function_count: u32 = {d};\n", .{spec.functions.len});
    for (spec.functions) |f| try emitZigTrampoline(&out, allocator, spec, f);
    try out.appendSlice(allocator, "        pub fn registerAll(eng: TsfgEngineHandle) bool {\n            if (eng == null) return false;\n");
    for (spec.functions) |f| {
        var fid: std.ArrayList(u8) = .empty;
        defer fid.deinit(allocator);
        try appendZigIdent(&fid, allocator, f.name);
        try out.print(allocator, "            if (tsfg_rt_register_host_fn(eng, \"{s}\", &trampoline_{s}) != 0) return false;\n", .{ f.name, fid.items });
    }
    try out.appendSlice(allocator, "            return true;\n        }\n    };\n}\n");

    if (opts.emit_exports) try emitZigExports(&out, allocator, spec, opts.exports_prefix, false);
    if (spec.shouldEmitCompartment(opts.emit_compartment)) try emitZigExports(&out, allocator, spec, opts.exports_prefix, true);
    return out.toOwnedSlice(allocator);
}

fn emitZigTrampoline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, f: bg.FnDecl) !void {
    var fid: std.ArrayList(u8) = .empty;
    defer fid.deinit(allocator);
    try appendZigIdent(&fid, allocator, f.name);
    try out.print(allocator, "        pub fn trampoline_{s}(eng: TsfgEngineHandle, env_obj: ?*anyopaque, args_opt: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 {{\n            _ = env_obj;\n            const raw = tsfg_engine_get_user_data(eng) orelse {{\n                if (out_val) |ov| ov.* = TsfgVal.undef();\n                tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n                return TSFG_TRAP_INVALID_HANDLE;\n            }};\n            const host: *Host = @ptrCast(@alignCast(raw));\n            const args = if (args_opt) |p| p[0..argc] else &[_]TsfgVal{{}};\n", .{fid.items});
    if (f.params.len == 0) try out.appendSlice(allocator, "            _ = args;\n");

    for (f.params, 0..) |p, idx| {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
        switch (p.ty) {
            .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
                const expr = try allocator.print("args[{d}]", .{idx});
                defer allocator.free(expr);
                try out.print(allocator, "            const p{d}: {s} = if (args.len > {d}) ", .{ idx, zigScalarTypeName(p.ty), idx });
                try appendZigUnboxExpr(out, allocator, p.ty, expr);
                try out.print(allocator, " else std.mem.zeroes({s});\n", .{zigScalarTypeName(p.ty)});
            },
            .vec3f, .vec4f, .quatf, .mat4f, .vec2fx, .vec3fx, .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                var ty_buf: std.ArrayList(u8) = .empty;
                defer ty_buf.deinit(allocator);
                try appendZigTypeRef(&ty_buf, allocator, tr);
                try out.print(allocator, "            var p{d}: {s} = std.mem.zeroes({s});\n", .{ idx, ty_buf.items, ty_buf.items });
                if (p.ty == .value_struct) if (spec.findStruct(p.struct_name.?)) |st| {
                    for (st.fields, 0..) |fld, fi| if (fld.ty == .string) {
                        var fnb: std.ArrayList(u8) = .empty;
                        defer fnb.deinit(allocator);
                        try appendZigIdent(&fnb, allocator, fld.name);
                        try out.print(allocator, "            var p{d}_f{d}_sbuf: [256]u8 = undefined; var p{d}_f{d}_hbuf: ?[]u8 = null; defer if (p{d}_f{d}_hbuf) |b| std.heap.page_allocator.free(b);\n", .{ idx, fi, idx, fi, idx, fi });
                        try out.print(allocator, "            if (args.len > {d} and args[{d}].tag == TSFG_TAG_REF and args[{d}].payload != 0) if (tsfg_rt_obj_get_ref(@ptrFromInt(args[{d}].payload), {d})) |so| {{\n                const need = tsfg_rt_string_copy_utf8_lossy(so, &p{d}_f{d}_sbuf, p{d}_f{d}_sbuf.len);\n                if (need <= p{d}_f{d}_sbuf.len) {{ p{d}.{s} = .{{ .data = &p{d}_f{d}_sbuf, .len = @intCast(need) }}; }} else if (std.heap.page_allocator.alloc(u8, need)) |hb| {{ p{d}_f{d}_hbuf = hb; _ = tsfg_rt_string_copy_utf8_lossy(so, hb.ptr, need); p{d}.{s} = .{{ .data = hb.ptr, .len = @intCast(need) }}; }} else |_| {{}}\n            }};\n", .{ idx, idx, idx, idx, fld.slot_index, idx, fi, idx, fi, idx, fi, idx, fnb.items, idx, fi, idx, fi, idx, fnb.items });
                    };
                };
                try out.print(allocator, "            if (args.len > {d}) {{ ", .{idx});
                const arg_e = try allocator.print("args[{d}]", .{idx});
                defer allocator.free(arg_e);
                const dst_e = try allocator.print("p{d}", .{idx});
                defer allocator.free(dst_e);
                try appendZigDecElemStmt(out, allocator, tr, "eng", arg_e, dst_e);
                try out.appendSlice(allocator, " }\n");
            },
            .string => try out.print(allocator, "            var p{[i]d}_sbuf: [256]u8 = undefined; var p{[i]d}_hbuf: ?[]u8 = null; defer if (p{[i]d}_hbuf) |b| std.heap.page_allocator.free(b);\n            var p{[i]d}: []const u8 = \"\";\n            if (args.len > {[i]d} and args[{[i]d}].tag == TSFG_TAG_STRING and args[{[i]d}].payload != 0) {{\n                const so: ?*anyopaque = @ptrFromInt(args[{[i]d}].payload);\n                const need = tsfg_rt_string_copy_utf8_lossy(so, &p{[i]d}_sbuf, p{[i]d}_sbuf.len);\n                if (need <= p{[i]d}_sbuf.len) {{ p{[i]d} = p{[i]d}_sbuf[0..need]; }} else if (std.heap.page_allocator.alloc(u8, need)) |hb| {{ p{[i]d}_hbuf = hb; _ = tsfg_rt_string_copy_utf8_lossy(so, hb.ptr, need); p{[i]d} = hb; }} else |_| {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); return TSFG_TRAP_OOM; }}\n            }}\n", .{ .i = idx }),
            .arr_u8 => try out.print(allocator, "            var p{[i]d}_sbuf: [4096]u8 = undefined; var p{[i]d}_hbuf: ?[]u8 = null; defer if (p{[i]d}_hbuf) |b| std.heap.page_allocator.free(b);\n            var p{[i]d}: []const u8 = &.{{}};\n            if (args.len > {[i]d} and (args[{[i]d}].tag == TSFG_TAG_ARRAY or args[{[i]d}].tag == TSFG_TAG_SPAN) and args[{[i]d}].payload != 0) {{\n                const ao: ?*anyopaque = @ptrFromInt(args[{[i]d}].payload); var dl: u32 = 0;\n                if (tsfg_rt_byte_array_data(ao, &dl)) |dp| {{ p{[i]d} = dp[0..dl]; }} else {{\n                    const total = tsfg_rt_array_copy_u8(ao, &p{[i]d}_sbuf, p{[i]d}_sbuf.len);\n                    if (total <= p{[i]d}_sbuf.len) {{ p{[i]d} = p{[i]d}_sbuf[0..total]; }} else if (std.heap.page_allocator.alloc(u8, total)) |hb| {{ p{[i]d}_hbuf = hb; _ = tsfg_rt_array_copy_u8(ao, hb.ptr, total); p{[i]d} = hb; }} else |_| {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); return TSFG_TRAP_OOM; }}\n                }}\n            }} else if (args.len > {[i]d} and args[{[i]d}].tag == TSFG_TAG_SCRATCH_SPAN) {{ var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, args[{[i]d}].payload, &bl)) |bp| p{[i]d} = bp[0..bl]; }}\n", .{ .i = idx }),
            .scratch_span_u8, .read_scratch_span_u8 => try out.print(allocator, "            var p{d}: []const u8 = &.{{}};\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_SCRATCH_SPAN) {{ var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &bl)) |bp| p{d} = bp[0..bl]; }}\n", .{ idx, idx, idx, idx, idx }),
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                const is_ro = p.ty == .read_span or p.ty == .read_scratch_span;
                const elem_tr = tr.elem.?.*;
                var et: std.ArrayList(u8) = .empty;
                defer et.deinit(allocator);
                try appendZigTypeRef(&et, allocator, elem_tr);
                try out.print(allocator, "            var p{[i]d}_sbuf: [64]{[et]s} = undefined; var p{[i]d}_hbuf: ?[]{[et]s} = null; defer if (p{[i]d}_hbuf) |b| std.heap.page_allocator.free(b);\n            var p{[i]d}_sp_slot: [1]TsfgVal = .{{TsfgVal.undef()}}; var p{[i]d}_sp_sf: TsfgAotShadowFrame = undefined; var p{[i]d}_sp_pinned = false; defer if (p{[i]d}_sp_pinned) tsfg_rt_pop_shadow_frame(eng, &p{[i]d}_sp_sf);\n            var p{[i]d}: []{[c]s}{[et]s} = &.{{}};\n            if (args.len > {[i]d} and args[{[i]d}].tag == TSFG_TAG_SPAN and args[{[i]d}].payload != 0) {{\n                p{[i]d}_sp_slot[0] = args[{[i]d}]; tsfgPushSf(eng, &p{[i]d}_sp_sf, &p{[i]d}_sp_slot); p{[i]d}_sp_pinned = true;\n                const slen = tsfg_rt_span_len(eng, @ptrFromInt(p{[i]d}_sp_slot[0].payload));\n                const buf: []{[et]s} = if (slen <= p{[i]d}_sbuf.len) p{[i]d}_sbuf[0..slen] else blk: {{ const hb = std.heap.page_allocator.alloc({[et]s}, slen) catch {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); return TSFG_TRAP_OOM; }}; p{[i]d}_hbuf = hb; break :blk hb; }};\n                var si: u32 = 0; while (si < slen) : (si += 1) {{ const ev = tsfg_rt_span_get_unchecked(eng, @ptrFromInt(p{[i]d}_sp_slot[0].payload), si); ", .{ .i = idx, .et = et.items, .c = if (is_ro) "const " else "" });
                try appendZigDecElemStmt(out, allocator, elem_tr, "eng", "ev", "buf[si]");
                try out.print(allocator, " }}\n                p{d} = buf;\n            }} else if (args.len > {d} and args[{d}].tag == TSFG_TAG_SCRATCH_SPAN) {{\n                var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &bl)) |bp| if (bl % @sizeOf({s}) == 0 and (@intFromPtr(bp) % @alignOf({s})) == 0) {{ const typed: [*]{s}{s} = @ptrCast(@alignCast({s})); p{d} = typed[0 .. bl / @sizeOf({s})]; }};\n            }}\n", .{ idx, idx, idx, idx, et.items, et.items, if (is_ro) "const " else "", et.items, if (is_ro) "bp" else "@constCast(bp)", idx, et.items });
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.print(allocator, "            const p{d}: ?*anyopaque = if (args.len > {d} and args[{d}].payload != 0) @ptrFromInt(args[{d}].payload) else null;\n", .{ idx, idx, idx, idx }),
            .void => {},
        }
    }

    if (f.ret == .void) try out.print(allocator, "            host.{s}(", .{fid.items}) else try out.print(allocator, "            const ret = host.{s}(", .{fid.items});
    for (f.params, 0..) |_, idx| { if (idx > 0) try out.appendSlice(allocator, ", "); try out.print(allocator, "p{d}", .{idx}); }
    try out.appendSlice(allocator, ");\n");

    for (f.params, 0..) |p, idx| if (p.ty == .mut_span or p.ty == .scratch_span) {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty };
        try out.print(allocator, "            if (p{d}_sp_pinned and p{d}_sp_slot[0].payload != 0 and tsfg_rt_span_is_mutable(eng, @ptrFromInt(p{d}_sp_slot[0].payload)) != 0) {{\n                var wb_slot: [1]TsfgVal = @splat(TsfgVal.undef()); var wb_sf: TsfgAotShadowFrame = undefined;\n                tsfgPushSf(eng, &wb_sf, &wb_slot); defer tsfg_rt_pop_shadow_frame(eng, &wb_sf);\n                for (p{d}, 0..) |wb_item, wi| {{ ", .{ idx, idx, idx, idx });
        try appendZigEncElemStmt(out, allocator, tr.elem.?.*, "eng", "wb_item", "&wb_slot[0]");
        try out.print(allocator, " if (p{d}_sp_slot[0].payload != 0) tsfg_rt_span_set_unchecked(eng, @ptrFromInt(p{d}_sp_slot[0].payload), @intCast(wi), wb_slot[0]); }}\n            }}\n", .{ idx, idx });
    };

    switch (f.ret) {
        .void => try out.appendSlice(allocator, "            if (out_val) |ov| ov.* = TsfgVal.undef();\n"),
        .string => try out.appendSlice(allocator, "            if (out_val) |ov| { const s = tsfg_rt_alloc_string_utf8(eng, ret.ptr, @intCast(ret.len)); ov.* = .{ .tag = if (s != null) TSFG_TAG_STRING else TSFG_TAG_NULL, .payload = if (s) |p| @intFromPtr(p) else 0 }; }\n"),
        .vec3f, .vec4f, .quatf, .mat4f, .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
            try out.appendSlice(allocator, "            if (out_val) |ov| { ");
            try appendZigEncElemStmt(out, allocator, f.ret_type_ref orelse .{ .ty = f.ret }, "eng", "ret", "ov");
            try out.appendSlice(allocator, " }\n");
        },
        .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec2fx, .vec3fx => {
            try out.appendSlice(allocator, "            if (out_val) |ov| {\n                var ret_slot: [1]TsfgVal = @splat(TsfgVal.undef()); var ret_sf: TsfgAotShadowFrame = undefined;\n                tsfgPushSf(eng, &ret_sf, &ret_slot); defer tsfg_rt_pop_shadow_frame(eng, &ret_sf);\n                ");
            try appendZigEncElemStmt(out, allocator, f.ret_type_ref orelse .{ .ty = f.ret, .type_name = f.ret_struct_name }, "eng", "ret", "&ret_slot[0]");
            try out.appendSlice(allocator, "\n                ov.* = ret_slot[0];\n            }\n");
        },
        else => try out.appendSlice(allocator, "            if (out_val) |ov| ov.* = TsfgVal.undef();\n"),
    }
    try out.appendSlice(allocator, "            return tsfg_rt_get_trap(eng);\n        }\n");
}

fn emitZigExports(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, exports_prefix: ?[]const u8, is_comp: bool) !void {
    var filtered: std.ArrayList(bg.FnDecl) = .empty;
    defer filtered.deinit(allocator);
    for (spec.exports) |ex| if (bg.matchesExportFilter(ex.name, exports_prefix)) try filtered.append(allocator, ex);

    const s_name = if (is_comp) "CompartmentExports" else "ScriptExports";
    try out.print(allocator, "\npub const {s} = struct {{\n    pub const export_count: u32 = {d};\n    pub const invalid_fn: u32 = 0xFFFFFFFF;\n", .{ s_name, filtered.items.len });
    if (is_comp) try out.appendSlice(allocator, "    comp: TsfgCompartmentHandle = null,\n");
    try out.appendSlice(allocator, "    eng: TsfgEngineHandle = null,\n    mod: TsfgModuleHandle = null,\n    bound_count: u32 = 0,\n    last_status: i32 = 0,\n");
    for (filtered.items) |ex| {
        var id: std.ArrayList(u8) = .empty;
        defer id.deinit(allocator);
        try appendZigIdent(&id, allocator, ex.name);
        try out.print(allocator, "    fn_{s}: u32 = invalid_fn,\n", .{id.items});
    }
    if (is_comp) {
        try out.print(allocator, "    pub fn bind(self: *{s}, comp: TsfgCompartmentHandle, eng: TsfgEngineHandle, mod: TsfgModuleHandle) bool {{\n        self.* = .{{ .comp = comp, .eng = eng, .mod = mod }};\n        if (comp == null or mod == null) return false;\n", .{s_name});
    } else {
        try out.print(allocator, "    pub fn bind(self: *{s}, eng: TsfgEngineHandle, mod: TsfgModuleHandle) bool {{\n        self.* = .{{ .eng = eng, .mod = mod }};\n        if (eng == null or mod == null) return false;\n", .{s_name});
    }
    if (filtered.items.len > 0) {
        if (is_comp) {
            for (filtered.items, 0..) |ex, fi| {
                var id: std.ArrayList(u8) = .empty;
                defer id.deinit(allocator);
                try appendZigIdent(&id, allocator, ex.name);
                try out.print(allocator, "        self.fn_{s} = {d}; self.bound_count += 1;\n", .{ id.items, fi });
            }
        } else {
            try out.appendSlice(allocator, "        var idx: u32 = 0;\n");
            for (filtered.items) |ex| {
                var id: std.ArrayList(u8) = .empty;
                defer id.deinit(allocator);
                try appendZigIdent(&id, allocator, ex.name);
                try out.print(allocator, "        if (tsfg_module_find_export(mod, \"{s}\", &idx) == 0) {{ self.fn_{s} = idx; self.bound_count += 1; }}\n", .{ ex.name, id.items });
            }
        }
    }
    try out.appendSlice(allocator, "        return export_count == 0 or self.bound_count > 0;\n    }\n");
    if (is_comp) {
        try out.print(allocator, "    pub fn isTripped(self: *const {s}) bool {{ return self.comp == null or tsfg_compartment_is_tripped(self.comp) != 0; }}\n", .{s_name});
        try out.print(allocator, "    pub fn lastError(self: *const {s}, buf: []u8) []const u8 {{ const n = tsfg_compartment_get_last_error(self.comp, buf.ptr, buf.len); return buf[0..@min(n, buf.len)]; }}\n", .{s_name});
    }
    for (filtered.items) |ex| {
        var id: std.ArrayList(u8) = .empty;
        defer id.deinit(allocator);
        try appendZigIdent(&id, allocator, ex.name);
        try out.print(allocator, "    pub fn {s}(self: *{s}", .{ id.items, s_name });
        for (ex.params) |p| {
            try out.appendSlice(allocator, ", ");
            try appendZigIdent(out, allocator, p.name);
            try out.appendSlice(allocator, ": ");
            try appendZigTypeRef(out, allocator, p.type_ref orelse .{ .ty = p.ty, .type_name = p.struct_name });
        }
        try out.appendSlice(allocator, ") error{Unbound,CallFailed,Tripped}!");
        if (ex.ret == .string) try out.appendSlice(allocator, "void") else try appendZigTypeRef(out, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name });
        try out.appendSlice(allocator, " {\n");
        if (is_comp) try out.appendSlice(allocator, "        if (self.isTripped()) { self.last_status = TSFG_TRAP_CAPABILITY_DENIED; return error.Tripped; }\n");
        try out.print(allocator, "        if (self.mod == null or self.fn_{s} == invalid_fn) {{ self.last_status = -1; return error.Unbound; }}\n", .{id.items});
        if (!is_comp and ex.canUseFastEvalI32()) {
            try out.print(allocator, "        var out_i32: i32 = 0;\n        self.last_status = {s}({s}self.mod, self.fn_{s}", .{ if (is_comp) "tsfg_compartment_call_i32" else "tsfg_module_eval_i32", if (is_comp) "self.comp, " else "", id.items });
            if (ex.params.len >= 1) { try out.appendSlice(allocator, ", @intCast("); try appendZigIdent(out, allocator, ex.params[0].name); try out.append(allocator, ')'); } else try out.appendSlice(allocator, ", 0");
            if (ex.params.len >= 2) { try out.appendSlice(allocator, ", @intCast("); try appendZigIdent(out, allocator, ex.params[1].name); try out.append(allocator, ')'); } else try out.appendSlice(allocator, ", 0");
            try out.appendSlice(allocator, ", &out_i32);\n        if (self.last_status != 0) return error.CallFailed;\n");
            switch (ex.ret) {
                .void => try out.appendSlice(allocator, "        return;\n"),
                .bool => try out.appendSlice(allocator, "        return out_i32 != 0;\n"),
                .u32 => try out.appendSlice(allocator, "        return @bitCast(out_i32);\n"),
                .i32 => try out.appendSlice(allocator, "        return out_i32;\n"),
                else => try out.appendSlice(allocator, "        return @intCast(out_i32);\n"),
            }
            try out.appendSlice(allocator, "    }\n");
            continue;
        }
        var has_managed = false;
        for (ex.params) |p| if (p.ty == .string or p.ty.isInlineContainer() or p.ty == .tagged_union or p.ty == .value_struct or p.ty == .vec2fx or p.ty == .vec3fx) { has_managed = true; };
        if (ex.params.len > 0) {
            try out.print(allocator, "        var args: [{d}]TsfgVal = @splat(TsfgVal.undef());\n", .{ex.params.len});
            if (has_managed) try out.appendSlice(allocator, "        if (self.eng != null) tsfg_rt_clear_trap_if_idle(self.eng);\n        var tsfg_sf: TsfgAotShadowFrame = undefined;\n        tsfgPushSf(self.eng, &tsfg_sf, &args);\n        defer if (self.eng != null) tsfg_rt_pop_shadow_frame(self.eng, &tsfg_sf);\n");
            for (ex.params, 0..) |p, idx| {
                var pnm: std.ArrayList(u8) = .empty;
                defer pnm.deinit(allocator);
                try appendZigIdent(&pnm, allocator, p.name);
                const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
                if (p.ty == .string) {
                    try out.print(allocator, "        {{ const s = tsfg_rt_alloc_string_utf8(self.eng, {s}.ptr, @intCast({s}.len)); args[{d}] = .{{ .tag = if (s != null) TSFG_TAG_STRING else TSFG_TAG_NULL, .payload = if (s) |sp| @intFromPtr(sp) else 0 }}; }}\n", .{ pnm.items, pnm.items, idx });
                } else {
                    try out.appendSlice(allocator, "        ");
                    const slot_e = try allocator.print("&args[{d}]", .{idx});
                    defer allocator.free(slot_e);
                    try appendZigEncElemStmt(out, allocator, tr, "self.eng", pnm.items, slot_e);
                    try out.append(allocator, '\n');
                }
            }
            if (has_managed) try out.appendSlice(allocator, "        if (self.eng != null and tsfg_rt_get_trap(self.eng) != TSFG_TRAP_NONE) { self.last_status = tsfg_rt_get_trap(self.eng); return error.CallFailed; }\n");
        }
        try out.appendSlice(allocator, "        var ret_v = TsfgVal.undef();\n");
        const args_expr = if (ex.params.len > 0) "&args" else "null";
        if (is_comp) {
            try out.print(allocator, "        self.last_status = tsfg_compartment_call(self.comp, self.mod, \"{s}\", {s}, {d}, &ret_v);\n", .{ ex.name, args_expr, ex.params.len });
        } else {
            try out.print(allocator, "        self.last_status = tsfg_module_call_idx(self.mod, self.fn_{s}, {s}, {d}, &ret_v);\n", .{ id.items, args_expr, ex.params.len });
        }
        try out.appendSlice(allocator, "        if (self.last_status != 0) return error.CallFailed;\n");
        switch (ex.ret) {
            .void, .string => try out.appendSlice(allocator, "        return;\n"),
            else => {
                var rty: std.ArrayList(u8) = .empty;
                defer rty.deinit(allocator);
                try appendZigTypeRef(&rty, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name });
                try out.print(allocator, "        var tsfg_out_r: {s} = std.mem.zeroes({s});\n        ", .{ rty.items, rty.items });
                try appendZigDecElemStmt(out, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name }, "self.eng", "ret_v", "tsfg_out_r");
                try out.appendSlice(allocator, "\n        return tsfg_out_r;\n");
            },
        }
        try out.appendSlice(allocator, "    }\n");
    }
    try out.appendSlice(allocator, "};\n");
}

test "bindgen-zig emits extern struct, comptime asserts, TSFG_TAG_REF/SPAN/ARRAY marshaling, shadow frames, and compartment wrappers" {
    const alloc = std.testing.allocator;
    const src =
        \\@value export class PhysicsItem {
        \\  pos: Vec3f; rot: Quatf; mat: Mat4f; speed: Fx32;
        \\  weights: FixedArray<f32, 4>; ids: SmallVec<i32, 8>; mask: BitSet<128>; owner: Handle<Entity>;
        \\}
        \\@value export class Hit { readonly kind: "hit"; dmg: i32; }
        \\@value export class Miss { readonly kind: "miss"; }
        \\export type Evt = Hit | Miss;
        \\declare function apply_samples(samples: ReadSpan<f32>, raw: u8[], item: PhysicsItem): Fx32;
        \\@compartment
        \\export function step_item(item: PhysicsItem, evt: Evt): PhysicsItem { return item; }
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const zig_src = try generateZigWithOptionsAlloc(alloc, &spec, "full.ts", .{ .emit_exports = true, .emit_compartment = true });
    defer alloc.free(zig_src);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub extern fn tsfg_engine_set_user_data") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const TsfgAotShadowFrame = extern struct") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "tsfg_rt_push_shadow_frame") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "tsfg_rt_span_get_unchecked") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "tsfg_rt_byte_array_data") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "fn tsfgDec_PhysicsItem(") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "fn tsfgEnc_Evt(") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const CompartmentExports = struct") != null);
}

test "bindgen-zig @offsetOf matches sanitized struct field declarations for keywords and dollar signs" {
    const alloc = std.testing.allocator;
    const src =
        \\@value export class KwFields { type: i32; error: u32; align: f32; foo$bar: i32; }
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const zig_src = try generateZigWithOptionsAlloc(alloc, &spec, "kw.ts", .{});
    defer alloc.free(zig_src);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@\"type\": i32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@\"error\": u32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@\"align\": f32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "foo_bar: i32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@offsetOf(KwFields, \"type\") == 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@offsetOf(KwFields, \"error\") == 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@offsetOf(KwFields, \"align\") == 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "@offsetOf(KwFields, \"foo_bar\") == 12") != null);
}
