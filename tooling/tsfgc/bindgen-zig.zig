// SPDX-License-Identifier: MIT
//! Zig 0.17.1 source emitter for `tsfgc bindgen --lang zig`.
//! Generates `extern struct` / `extern union` value-plane types with `comptime` `@sizeOf`,
//! `@alignOf`, and `@offsetOf` assertions matching `include/tsfg_runtime.h` and
//! `runtime/core/vec-math.zig`, typed host trampolines, `--exports`, and `--compartment` wrappers.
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
    if (isZigKeyword(name)) {
        try out.print(allocator, "@\"{s}\"", .{name});
        return;
    }
    for (name) |c| try out.append(allocator, if (c == '$') '_' else c);
}

fn zigScalarTypeName(ty: HostType) []const u8 {
    return switch (ty) {
        .void => "void",
        .bool => "bool",
        .u8 => "u8",
        .i8 => "i8",
        .u16 => "u16",
        .i16 => "i16",
        .i32 => "i32",
        .u32 => "u32",
        .i64 => "i64",
        .u64 => "u64",
        .f32 => "f32",
        .f64 => "f64",
        .vec2f => "TsfgVec2f",
        .vec3f => "TsfgVec3f",
        .vec4f => "TsfgVec4f",
        .quatf => "TsfgQuatf",
        .mat4f => "TsfgMat4f",
        .fx32 => "TsfgFx32",
        .fx64 => "TsfgFx64",
        .vec2fx => "TsfgVec2fx",
        .vec3fx => "TsfgVec3fx",
        .handle => "TsfgResourceHandle",
        .string => "[]const u8",
        .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => "[]const u8",
        else => "?*anyopaque",
    };
}

fn appendZigTypeRef(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
    switch (tr.ty) {
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => {
            try out.print(allocator, "[{d}]", .{tr.array_len});
            try appendZigTypeRef(out, allocator, tr.elem.?.*);
        },
        .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const cn = try bg.containerNameAlloc(allocator, tr);
            defer allocator.free(cn);
            try out.appendSlice(allocator, cn);
        },
        .read_span, .read_scratch_span => {
            try out.appendSlice(allocator, "[]const ");
            if (tr.elem) |e| try appendZigTypeRef(out, allocator, e.*) else try out.appendSlice(allocator, "u8");
        },
        .mut_span, .scratch_span => {
            try out.appendSlice(allocator, "[]");
            if (tr.elem) |e| try appendZigTypeRef(out, allocator, e.*) else try out.appendSlice(allocator, "u8");
        },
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
            try out.appendSlice(allocator, " = std.mem.zeroes([");
            try out.print(allocator, "{d}]", .{dc.tr.array_len});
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
    try out.appendSlice(allocator, "};\ncomptime {\n");
    try out.print(allocator, "    std.debug.assert(@sizeOf({s}) == {d});\n    std.debug.assert(@alignOf({s}) == {d});\n", .{ dc.name, dc.byte_size, dc.name, dc.alignment });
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
        if (tr.ty == .string) {
            try out.appendSlice(allocator, "StrView");
        } else {
            try appendZigTypeRef(out, allocator, tr);
        }
        try out.appendSlice(allocator, ",\n");
        emitted += 1;
    }
    if (emitted == 0) try out.appendSlice(allocator, "    _empty: u8 = 0,\n");
    try out.appendSlice(allocator, "};\n");
    if (st.needsStaticAssert()) {
        try out.appendSlice(allocator, "comptime {\n");
        try out.print(allocator, "    std.debug.assert(@sizeOf({s}) == {d});\n    std.debug.assert(@alignOf({s}) == {d});\n", .{ st.name, st.byte_size, st.name, st.alignment });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            try out.print(allocator, "    std.debug.assert(@offsetOf({s}, \"{s}\") == {d});\n", .{ st.name, fld.name, fld.byte_offset });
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
    try out.appendSlice(allocator, "};\n\n");
    try out.print(allocator, "pub const {s}Payload = extern union {{\n", .{u.name});
    for (u.variants) |v| {
        try out.appendSlice(allocator, "    ");
        try appendZigIdent(out, allocator, v.member_name);
        try out.print(allocator, ": {s},\n", .{v.struct_name});
    }
    try out.appendSlice(allocator, "};\n\n");
    try out.print(allocator, "pub const {s} = extern struct {{\n    tag: {s}Tag,\n    payload: {s}Payload,\n}};\ncomptime {{\n", .{ u.name, u.name, u.name });
    try out.print(allocator, "    std.debug.assert(@sizeOf({s}) == {d});\n    std.debug.assert(@alignOf({s}) == {d});\n    std.debug.assert(@offsetOf({s}, \"payload\") == {d});\n}}\n\n", .{ u.name, u.byte_size, u.name, u.alignment, u.name, u.payload_offset });
}

fn emitZigTypesTopo(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
    const total = spec.structs.len + spec.tagged_unions.len + spec.derived_containers.len;
    if (total == 0) return;
    const states = try allocator.alloc(u8, total);
    defer allocator.free(states);
    @memset(states, 0);

    const Ctx = struct {
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        spec: *const ParsedSpec,
        states: []u8,

        fn findStructIdx(self: *const @This(), nm: []const u8) ?usize {
            for (self.spec.structs, 0..) |s, i| if (std.mem.eql(u8, s.name, nm)) return i;
            return null;
        }
        fn findUnionIdx(self: *const @This(), nm: []const u8) ?usize {
            for (self.spec.tagged_unions, 0..) |u, i| if (std.mem.eql(u8, u.name, nm)) return i;
            return null;
        }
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
        .vec2fx => try out.print(allocator, "valU64(@as(u64, @as(u32, @bitCast({s}.x))) | (@as(u64, @as(u32, @bitCast({s}.y))) << 32))", .{ expr, expr }),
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
        .vec2fx => try out.print(allocator, "TsfgVec2fx{{ .x = @bitCast(@as(u32, @truncate(valAsU64({s})))), .y = @bitCast(@as(u32, @truncate(valAsU64({s}) >> 32))) }}", .{ expr, expr }),
        else => try out.appendSlice(allocator, "undefined"),
    }
}

pub fn generateZigWithOptionsAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, opts: ZigGenOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\// SPDX-License-Identifier: MIT
        \\//! Auto-generated by `tsfgc bindgen --lang zig` from 
    );
    try out.print(allocator, "{s}. DO NOT EDIT.\nconst std = @import(\"std\");\n\n", .{input_label});

    try out.appendSlice(allocator,
        \\pub const TsfgEngineHandle = ?*anyopaque;
        \\pub const TsfgModuleHandle = ?*anyopaque;
        \\pub const TsfgCompartmentHandle = ?*anyopaque;
        \\
        \\pub const TSFG_TAG_UNDEFINED: u16 = 0;
        \\pub const TSFG_TAG_NULL: u16 = 1;
        \\pub const TSFG_TAG_BOOL: u16 = 2;
        \\pub const TSFG_TAG_I32: u16 = 3;
        \\pub const TSFG_TAG_F64: u16 = 4;
        \\pub const TSFG_TAG_REF: u16 = 5;
        \\pub const TSFG_TAG_ARRAY: u16 = 7;
        \\pub const TSFG_TAG_SPAN: u16 = 8;
        \\pub const TSFG_TAG_STRING: u16 = 9;
        \\pub const TSFG_TAG_I64: u16 = 10;
        \\pub const TSFG_TAG_U32: u16 = 11;
        \\pub const TSFG_TAG_U64: u16 = 12;
        \\pub const TSFG_TAG_F32: u16 = 13;
        \\pub const TSFG_TAG_SCRATCH_SPAN: u16 = 16;
        \\pub const TSFG_TAG_VEC2F: u16 = 17;
        \\pub const TSFG_TAG_VEC3F: u16 = 18;
        \\pub const TSFG_TAG_VEC4F: u16 = 19;
        \\pub const TSFG_TAG_QUATF: u16 = 20;
        \\pub const TSFG_TAG_MAT4F: u16 = 21;
        \\
        \\pub const TSFG_TRAP_NONE: i32 = 0;
        \\pub const TSFG_TRAP_OOM: i32 = 12;
        \\pub const TSFG_TRAP_INVALID_HANDLE: i32 = 13;
        \\pub const TSFG_TRAP_CAPABILITY_DENIED: i32 = 17;
        \\
        \\pub const TsfgVal = extern struct {
        \\    tag: u16 = 0,
        \\    flags: u16 = 0,
        \\    aux: u32 = 0,
        \\    payload: u64 = 0,
        \\    pub inline fn undef() TsfgVal { return .{}; }
        \\};
        \\comptime {
        \\    std.debug.assert(@sizeOf(TsfgVal) == 16);
        \\    std.debug.assert(@alignOf(TsfgVal) == 8);
        \\}
        \\
        \\pub const TsfgResourceHandle = extern struct {
        \\    index: u32 = 0,
        \\    generation: u32 = 0,
        \\    pub inline fn toU64(self: TsfgResourceHandle) u64 {
        \\        return @as(u64, self.index) | (@as(u64, self.generation) << 32);
        \\    }
        \\    pub inline fn fromU64(raw: u64) TsfgResourceHandle {
        \\        return .{ .index = @truncate(raw), .generation = @truncate(raw >> 32) };
        \\    }
        \\};
        \\comptime {
        \\    std.debug.assert(@sizeOf(TsfgResourceHandle) == 8);
        \\    std.debug.assert(@alignOf(TsfgResourceHandle) == 4);
        \\    std.debug.assert(@offsetOf(TsfgResourceHandle, "generation") == 4);
        \\}
        \\
        \\pub const StrView = extern struct { data: ?[*]const u8 = null, len: u32 = 0 };
        \\pub const ByteSlice = extern struct { data: ?[*]const u8 = null, len: u32 = 0 };
        \\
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
        \\extern fn tsfg_engine_get_user_data(eng: TsfgEngineHandle) ?*anyopaque;
        \\extern fn tsfg_engine_set_user_data(eng: TsfgEngineHandle, user_data: ?*anyopaque) void;
        \\extern fn tsfg_rt_register_host_fn(eng: TsfgEngineHandle, name: [*:0]const u8, fn_ptr: TsfgHotNativeFn) i32;
        \\extern fn tsfg_rt_set_trap(eng: TsfgEngineHandle, trap_code: i32) void;
        \\extern fn tsfg_rt_get_trap(eng: TsfgEngineHandle) i32;
        \\extern fn tsfg_rt_scratch_mark_gen(eng: TsfgEngineHandle) u64;
        \\extern fn tsfg_rt_scratch_rewind_gen(eng: TsfgEngineHandle, mark_gen: u64) i32;
        \\extern fn tsfg_rt_scratch_alloc_span_h(eng: TsfgEngineHandle, elem_kind: u32, len: u32, is_mut: u32) u64;
        \\extern fn tsfg_rt_scratch_span_bytes(eng: TsfgEngineHandle, handle: u64, out_len: *u32) ?[*]const u8;
        \\extern fn tsfg_rt_vec4_pack(eng: TsfgEngineHandle, x: f32, y: f32, z: f32, w: f32) u64;
        \\extern fn tsfg_rt_vec4_unpack(eng: TsfgEngineHandle, expected_tag: u32, actual_tag: u32, payload: u64, out_xyzw: [*]f32) i32;
        \\extern fn tsfg_rt_mat4_pack(eng: TsfgEngineHandle, cols_f32x16: [*]const f32) u64;
        \\extern fn tsfg_rt_mat4_unpack(eng: TsfgEngineHandle, actual_tag: u32, payload: u64, out_f32x16: [*]f32) i32;
        \\extern fn tsfg_rt_alloc_string_utf8(eng: TsfgEngineHandle, utf8: [*]const u8, byte_len: u32) ?*anyopaque;
        \\extern fn tsfg_rt_string_copy_utf8_lossy(str: ?*anyopaque, out_buf: [*]u8, out_cap: usize) usize;
        \\extern fn tsfg_rt_byte_array_data(arr_obj: ?*anyopaque, out_len: *u32) ?[*]const u8;
        \\extern fn tsfg_rt_array_copy_u8(arr_obj: ?*anyopaque, out_buf: [*]u8, out_cap: usize) usize;
        \\extern fn tsfg_module_find_export(mod: TsfgModuleHandle, export_name: [*:0]const u8, out_fn_idx: *u32) i32;
        \\extern fn tsfg_module_eval_i32(mod: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *i32) i32;
        \\extern fn tsfg_module_call_idx(mod: TsfgModuleHandle, fn_idx: u32, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) i32;
        \\extern fn tsfg_compartment_register_host_fn(comp: TsfgCompartmentHandle, name: [*:0]const u8, fn_ptr: TsfgHotNativeFn) i32;
        \\extern fn tsfg_compartment_is_tripped(comp: TsfgCompartmentHandle) i32;
        \\extern fn tsfg_compartment_call_i32(comp: TsfgCompartmentHandle, mod: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *i32) i32;
        \\extern fn tsfg_compartment_call(comp: TsfgCompartmentHandle, mod: TsfgModuleHandle, export_name: [*:0]const u8, args: ?[*]const TsfgVal, argc: u32, out_val: *TsfgVal) i32;
        \\extern fn tsfg_compartment_get_last_error(comp: TsfgCompartmentHandle, out_buf: [*]u8, out_cap: usize) usize;
        \\
        \\pub inline fn valBool(b: bool) TsfgVal { return .{ .tag = TSFG_TAG_BOOL, .payload = if (b) 1 else 0 }; }
        \\pub inline fn valI32(x: i32) TsfgVal { return .{ .tag = TSFG_TAG_I32, .payload = @as(u32, @bitCast(x)) }; }
        \\pub inline fn valU32(x: u32) TsfgVal { return .{ .tag = TSFG_TAG_U32, .payload = x }; }
        \\pub inline fn valI64(x: i64) TsfgVal { return .{ .tag = TSFG_TAG_I64, .payload = @bitCast(x) }; }
        \\pub inline fn valU64(x: u64) TsfgVal { return .{ .tag = TSFG_TAG_U64, .payload = x }; }
        \\pub inline fn valF32(x: f32) TsfgVal { return .{ .tag = TSFG_TAG_F32, .payload = if (std.math.isNan(x)) 0x7fc00000 else @as(u32, @bitCast(x)) }; }
        \\pub inline fn valF64(x: f64) TsfgVal { return .{ .tag = TSFG_TAG_F64, .payload = if (std.math.isNan(x)) 0x7ff8000000000000 else @bitCast(x) }; }
        \\pub inline fn valVec2f(x: f32, y: f32) TsfgVal {
        \\    const lo: u64 = if (std.math.isNan(x)) 0x7fc00000 else @as(u32, @bitCast(x));
        \\    const hi: u64 = if (std.math.isNan(y)) 0x7fc00000 else @as(u32, @bitCast(y));
        \\    return .{ .tag = TSFG_TAG_VEC2F, .payload = lo | (hi << 32) };
        \\}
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
            const ty = bg.inferConstType(c);
            try out.print(allocator, "pub const {s}: {s} = ", .{ c.name, zigScalarTypeName(ty) });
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
                if (m.raw_value) |rv| {
                    try out.appendSlice(allocator, " = ");
                    try bg.appendCleanedNumeric(&out, allocator, rv);
                    try out.appendSlice(allocator, ",\n");
                } else try out.print(allocator, " = {d},\n", .{m.value});
            }
            try out.appendSlice(allocator, "};\n\n");
        }
    }

    try emitZigTypesTopo(&out, allocator, spec);

    try out.print(allocator, "pub fn HostBindings(comptime Host: type) type {{\n    return struct {{\n        pub const function_count: u32 = {d};\n", .{spec.functions.len});
    for (spec.functions) |f| try emitZigTrampoline(&out, allocator, f);
    try out.appendSlice(allocator, "        pub fn registerAll(eng: TsfgEngineHandle) bool {\n            if (eng == null) return false;\n");
    for (spec.functions) |f| {
        var fid: std.ArrayList(u8) = .empty;
        defer fid.deinit(allocator);
        try appendZigIdent(&fid, allocator, f.name);
        try out.print(allocator, "            if (tsfg_rt_register_host_fn(eng, \"{s}\", &trampoline_{s}) != 0) return false;\n", .{ f.name, fid.items });
    }
    try out.appendSlice(allocator, "            return true;\n        }\n    };\n}\n");

    const emit_comp = spec.shouldEmitCompartment(opts.emit_compartment);
    if (opts.emit_exports) try emitZigExports(&out, allocator, spec, opts.exports_prefix, false);
    if (emit_comp) try emitZigExports(&out, allocator, spec, opts.exports_prefix, true);
    return out.toOwnedSlice(allocator);
}

fn emitZigTrampoline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: bg.FnDecl) !void {
    var fid: std.ArrayList(u8) = .empty;
    defer fid.deinit(allocator);
    try appendZigIdent(&fid, allocator, f.name);
    try out.print(allocator, "        pub fn trampoline_{s}(eng: TsfgEngineHandle, env_obj: ?*anyopaque, args_opt: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 {{\n            _ = env_obj;\n            const raw = tsfg_engine_get_user_data(eng) orelse {{\n                if (out_val) |ov| ov.* = TsfgVal.undef();\n                tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n                return TSFG_TRAP_INVALID_HANDLE;\n            }};\n            const host: *Host = @ptrCast(@alignCast(raw));\n            const args = if (args_opt) |p| p[0..argc] else &[_]TsfgVal{{}};\n", .{fid.items});
    if (f.params.len == 0) try out.appendSlice(allocator, "            _ = args;\n");

    for (f.params, 0..) |p, idx| {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
        switch (p.ty) {
            .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .vec2fx, .handle => {
                const expr = try allocator.print("args[{d}]", .{idx});
                defer allocator.free(expr);
                try out.print(allocator, "            const p{d}: {s} = if (args.len > {d}) ", .{ idx, zigScalarTypeName(p.ty), idx });
                try appendZigUnboxExpr(out, allocator, p.ty, expr);
                try out.appendSlice(allocator, " else std.mem.zeroes(");
                try out.appendSlice(allocator, zigScalarTypeName(p.ty));
                try out.appendSlice(allocator, ");\n");
            },
            .vec3f => try out.print(allocator, "            var p{d}: TsfgVec3f = .{{}};\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_VEC3F) {{\n                var xyzw: [4]f32 = @splat(0.0);\n                if (tsfg_rt_vec4_unpack(eng, TSFG_TAG_VEC3F, args[{d}].tag, args[{d}].payload, &xyzw) != 0) p{d} = .{{ .x = xyzw[0], .y = xyzw[1], .z = xyzw[2] }};\n            }}\n", .{ idx, idx, idx, idx, idx, idx }),
            .vec4f, .quatf => try out.print(allocator, "            var p{d}: {s} = .{{}};\n            if (args.len > {d} and args[{d}].tag == {s}) {{\n                var xyzw: [4]f32 = @splat(0.0);\n                if (tsfg_rt_vec4_unpack(eng, {s}, args[{d}].tag, args[{d}].payload, &xyzw) != 0) p{d} = .{{ .x = xyzw[0], .y = xyzw[1], .z = xyzw[2], .w = xyzw[3] }};\n            }}\n", .{ idx, zigScalarTypeName(p.ty), idx, idx, p.ty.valTagName(), p.ty.valTagName(), idx, idx, idx }),
            .mat4f => try out.print(allocator, "            var p{d}: TsfgMat4f = .{{}};\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_MAT4F) {{\n                var m16: [16]f32 = undefined;\n                if (tsfg_rt_mat4_unpack(eng, args[{d}].tag, args[{d}].payload, &m16) != 0) @memcpy(std.mem.asBytes(&p{d}), std.mem.sliceAsBytes(&m16));\n            }}\n", .{ idx, idx, idx, idx, idx, idx }),
            .string => try out.print(allocator, "            var p{d}_buf: [256]u8 = undefined;\n            var p{d}: []const u8 = \"\";\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_STRING and args[{d}].payload != 0) {{\n                const s_obj: ?*anyopaque = @ptrFromInt(args[{d}].payload);\n                const need = tsfg_rt_string_copy_utf8_lossy(s_obj, &p{d}_buf, p{d}_buf.len);\n                p{d} = p{d}_buf[0..@min(need, p{d}_buf.len)];\n            }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx }),
            .scratch_span_u8, .read_scratch_span_u8, .arr_u8 => try out.print(allocator, "            var p{d}: []const u8 = &.{{}};\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_SCRATCH_SPAN) {{\n                var bl: u32 = 0;\n                if (tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &bl)) |bp| p{d} = bp[0..bl];\n            }}\n", .{ idx, idx, idx, idx, idx }),
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                const is_ro = p.ty == .read_span or p.ty == .read_scratch_span;
                var et: std.ArrayList(u8) = .empty;
                defer et.deinit(allocator);
                try appendZigTypeRef(&et, allocator, tr.elem.?.*);
                try out.print(allocator, "            var p{d}: []{s}{s} = &.{{}};\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_SCRATCH_SPAN) {{\n                var bl: u32 = 0;\n                if (tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &bl)) |bp| {{\n                    if (bl % @sizeOf({s}) == 0 and (@intFromPtr(bp) % @alignOf({s})) == 0) {{\n                        const cnt = bl / @sizeOf({s});\n                        const typed: [*]{s}{s} = @ptrCast(@alignCast({s}));\n                        p{d} = typed[0..cnt];\n                    }}\n                }}\n            }}\n", .{ idx, if (is_ro) "const " else "", et.items, idx, idx, idx, et.items, et.items, et.items, if (is_ro) "const " else "", et.items, if (is_ro) "bp" else "@constCast(bp)", idx });
            },
            .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec3fx => {
                var ty_buf: std.ArrayList(u8) = .empty;
                defer ty_buf.deinit(allocator);
                try appendZigTypeRef(&ty_buf, allocator, tr);
                try out.print(allocator, "            var p{d}: {s} = std.mem.zeroes({s});\n            if (args.len > {d} and args[{d}].tag == TSFG_TAG_SCRATCH_SPAN) {{\n                var bl: u32 = 0;\n                if (tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &bl)) |bp| {{\n                    if (bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(&p{d}), bp[0..@sizeOf({s})]);\n                }}\n            }}\n", .{ idx, ty_buf.items, ty_buf.items, idx, idx, idx, ty_buf.items, idx, ty_buf.items });
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.print(allocator, "            const p{d}: ?*anyopaque = if (args.len > {d} and args[{d}].payload != 0) @ptrFromInt(args[{d}].payload) else null;\n", .{ idx, idx, idx, idx }),
            .void => {},
        }
    }

    if (f.ret == .void) try out.print(allocator, "            host.{s}(", .{fid.items}) else try out.print(allocator, "            const ret = host.{s}(", .{fid.items});
    for (f.params, 0..) |_, idx| {
        if (idx > 0) try out.appendSlice(allocator, ", ");
        try out.print(allocator, "p{d}", .{idx});
    }
    try out.appendSlice(allocator, ");\n");
    switch (f.ret) {
        .void => try out.appendSlice(allocator, "            if (out_val) |ov| ov.* = TsfgVal.undef();\n"),
        .string => try out.appendSlice(allocator, "            if (out_val) |ov| { const s = tsfg_rt_alloc_string_utf8(eng, ret.ptr, @intCast(ret.len)); ov.* = .{ .tag = if (s != null) TSFG_TAG_STRING else TSFG_TAG_NULL, .payload = if (s) |p| @intFromPtr(p) else 0 }; }\n"),
        .vec3f => try out.appendSlice(allocator, "            if (out_val) |ov| ov.* = .{ .tag = TSFG_TAG_VEC3F, .payload = tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, 0.0) };\n"),
        .vec4f, .quatf => try out.print(allocator, "            if (out_val) |ov| ov.* = .{{ .tag = {s}, .payload = tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, ret.w) }};\n", .{f.ret.valTagName()}),
        .mat4f => try out.appendSlice(allocator, "            if (out_val) |ov| ov.* = .{ .tag = TSFG_TAG_MAT4F, .payload = tsfg_rt_mat4_pack(eng, @ptrCast(&ret.c0.x)) };\n"),
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .vec2fx, .handle => {
            try out.appendSlice(allocator, "            if (out_val) |ov| ov.* = ");
            try appendZigBoxExpr(out, allocator, f.ret, "ret");
            try out.appendSlice(allocator, ";\n");
        },
        else => try out.appendSlice(allocator, "            if (out_val) |ov| { const h = tsfg_rt_scratch_alloc_span_h(eng, 0, @sizeOf(@TypeOf(ret)), 1); var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(eng, h, &bl)) |bp| { if (bl >= @sizeOf(@TypeOf(ret))) @memcpy(@constCast(bp)[0..@sizeOf(@TypeOf(ret))], std.mem.asBytes(&ret)); } ov.* = .{ .tag = TSFG_TAG_SCRATCH_SPAN, .payload = h }; }\n"),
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
        try out.appendSlice(allocator, "        var idx: u32 = 0;\n");
        for (filtered.items) |ex| {
            var id: std.ArrayList(u8) = .empty;
            defer id.deinit(allocator);
            try appendZigIdent(&id, allocator, ex.name);
            try out.print(allocator, "        if (tsfg_module_find_export(mod, \"{s}\", &idx) == 0) {{ self.fn_{s} = idx; self.bound_count += 1; }}\n", .{ ex.name, id.items });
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
        if (ex.canUseFastEvalI32()) {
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
        var has_scratch = false;
        for (ex.params) |p| if (p.ty.isInlineContainer() or p.ty == .tagged_union or p.ty == .value_struct or p.ty == .vec3fx) { has_scratch = true; };
        if (ex.params.len > 0) {
            try out.print(allocator, "        var args: [{d}]TsfgVal = @splat(TsfgVal.undef());\n", .{ex.params.len});
            if (has_scratch) try out.appendSlice(allocator, "        const mark = if (self.eng != null) tsfg_rt_scratch_mark_gen(self.eng) else 0;\n        defer if (self.eng != null) { _ = tsfg_rt_scratch_rewind_gen(self.eng, mark); };\n");
            for (ex.params, 0..) |p, idx| {
                var pnm: std.ArrayList(u8) = .empty;
                defer pnm.deinit(allocator);
                try appendZigIdent(&pnm, allocator, p.name);
                switch (p.ty) {
                    .vec3f => try out.print(allocator, "        args[{d}] = .{{ .tag = TSFG_TAG_VEC3F, .payload = tsfg_rt_vec4_pack(self.eng, {s}.x, {s}.y, {s}.z, 0.0) }};\n", .{ idx, pnm.items, pnm.items, pnm.items }),
                    .vec4f, .quatf => try out.print(allocator, "        args[{d}] = .{{ .tag = {s}, .payload = tsfg_rt_vec4_pack(self.eng, {s}.x, {s}.y, {s}.z, {s}.w) }};\n", .{ idx, p.ty.valTagName(), pnm.items, pnm.items, pnm.items, pnm.items }),
                    .mat4f => try out.print(allocator, "        args[{d}] = .{{ .tag = TSFG_TAG_MAT4F, .payload = tsfg_rt_mat4_pack(self.eng, @ptrCast(&{s}.c0.x)) }};\n", .{ idx, pnm.items }),
                    .string => try out.print(allocator, "        {{ const s = tsfg_rt_alloc_string_utf8(self.eng, {s}.ptr, @intCast({s}.len)); args[{d}] = .{{ .tag = if (s != null) TSFG_TAG_STRING else TSFG_TAG_NULL, .payload = if (s) |sp| @intFromPtr(sp) else 0 }}; }}\n", .{ pnm.items, pnm.items, idx }),
                    .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec3fx => try out.print(allocator, "        {{ const h = tsfg_rt_scratch_alloc_span_h(self.eng, 0, @sizeOf(@TypeOf({s})), 1); var bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(self.eng, h, &bl)) |bp| {{ if (bl >= @sizeOf(@TypeOf({s}))) @memcpy(@constCast(bp)[0..@sizeOf(@TypeOf({s}))], std.mem.asBytes(&{s})); }} args[{d}] = .{{ .tag = TSFG_TAG_SCRATCH_SPAN, .payload = h }}; }}\n", .{ pnm.items, pnm.items, pnm.items, pnm.items, idx }),
                    else => { try out.print(allocator, "        args[{d}] = ", .{idx}); try appendZigBoxExpr(out, allocator, p.ty, pnm.items); try out.appendSlice(allocator, ";\n"); },
                }
            }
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
            .vec3f => try out.appendSlice(allocator, "        var tsfg_xyzw: [4]f32 = @splat(0.0); _ = tsfg_rt_vec4_unpack(self.eng, TSFG_TAG_VEC3F, ret_v.tag, ret_v.payload, &tsfg_xyzw); return .{ .x = tsfg_xyzw[0], .y = tsfg_xyzw[1], .z = tsfg_xyzw[2] };\n"),
            .vec4f, .quatf => try out.print(allocator, "        var tsfg_xyzw: [4]f32 = @splat(0.0); _ = tsfg_rt_vec4_unpack(self.eng, {s}, ret_v.tag, ret_v.payload, &tsfg_xyzw); return .{{ .x = tsfg_xyzw[0], .y = tsfg_xyzw[1], .z = tsfg_xyzw[2], .w = tsfg_xyzw[3] }};\n", .{ex.ret.valTagName()}),
            .mat4f => try out.appendSlice(allocator, "        var tsfg_out_m: TsfgMat4f = .{}; var tsfg_m16: [16]f32 = undefined; if (tsfg_rt_mat4_unpack(self.eng, ret_v.tag, ret_v.payload, &tsfg_m16) != 0) @memcpy(std.mem.asBytes(&tsfg_out_m), std.mem.sliceAsBytes(&tsfg_m16)); return tsfg_out_m;\n"),
            .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec3fx => {
                var rty: std.ArrayList(u8) = .empty;
                defer rty.deinit(allocator);
                try appendZigTypeRef(&rty, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name });
                try out.print(allocator, "        var tsfg_out_s = std.mem.zeroes({s}); if (ret_v.tag == TSFG_TAG_SCRATCH_SPAN) {{ var tsfg_bl: u32 = 0; if (tsfg_rt_scratch_span_bytes(self.eng, ret_v.payload, &tsfg_bl)) |bp| {{ if (tsfg_bl >= @sizeOf({s})) @memcpy(std.mem.asBytes(&tsfg_out_s), bp[0..@sizeOf({s})]); }} }} return tsfg_out_s;\n", .{ rty.items, rty.items, rty.items });
            },
            else => { try out.appendSlice(allocator, "        return "); try appendZigUnboxExpr(out, allocator, ex.ret, "ret_v"); try out.appendSlice(allocator, ";\n"); },
        }
        try out.appendSlice(allocator, "    }\n");
    }
    try out.appendSlice(allocator, "};\n");
}

test "bindgen-zig emits extern struct, comptime asserts, containers, tagged unions, and compartment wrappers" {
    const alloc = std.testing.allocator;
    const src =
        \\@value export class PhysicsItem {
        \\  pos: Vec3f;
        \\  rot: Quatf;
        \\  mat: Mat4f;
        \\  speed: Fx32;
        \\  weights: FixedArray<f32, 4>;
        \\  ids: SmallVec<i32, 8>;
        \\  mask: BitSet<128>;
        \\  owner: Handle<Entity>;
        \\}
        \\@value export class Hit { readonly kind: "hit"; dmg: i32; }
        \\@value export class Miss { readonly kind: "miss"; }
        \\export type Evt = Hit | Miss;
        \\declare function apply_samples(samples: ReadSpan<f32>, item: PhysicsItem): Fx32;
        \\@compartment
        \\export function step_sim(dt: f32): i32 { return 1; }
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const zig_src = try generateZigWithOptionsAlloc(alloc, &spec, "full.ts", .{ .emit_exports = true, .emit_compartment = true });
    defer alloc.free(zig_src);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const TsfgMat4f = extern struct") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const SmallVec_i32_8 = extern struct") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const BitSet_128 = extern struct") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const EvtPayload = extern union") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const CompartmentExports = struct") != null);
}
