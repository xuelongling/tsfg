// SPDX-License-Identifier: MIT
//! Rust 1.100 (`--edition 2021`) source emitter for `tsfgc bindgen --lang rust`.
//! Generates `#[repr(C)]` structs/unions with compile-time `size_of`/`align_of`/`offset_of!`
//! assertions, lifetime-bounded `ReadSpan<'a, T>` / `MutSpan<'a, T>` wrappers preventing
//! slice escape across synchronous host calls, `--exports`, and `--compartment` wrappers.
const std = @import("std");
const bg = @import("bindgen.zig");

const HostType = bg.HostType;
const TypeRef = bg.TypeRef;
const StructDecl = bg.StructDecl;
const TaggedUnionDecl = bg.TaggedUnionDecl;
const DerivedContainer = bg.DerivedContainer;
const ParsedSpec = bg.ParsedSpec;
const RustGenOpts = bg.RustGenOpts;

fn isRustKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else",
        "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop",
        "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static",
        "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while",
        "abstract", "become", "box", "do", "final", "macro", "override", "priv", "try",
        "typeof", "unsized", "virtual", "yield",
    };
    for (kws) |kw| if (std.mem.eql(u8, name, kw)) return true;
    return false;
}

fn appendRustIdent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (isRustKeyword(name)) {
        try out.print(allocator, "r#{s}", .{name});
        return;
    }
    for (name) |c| try out.append(allocator, if (c == '$') '_' else c);
}

fn rustScalarTypeName(ty: HostType) []const u8 {
    return switch (ty) {
        .void => "()",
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
        .string => "StrView",
        .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => "ReadSpan<'a, u8>",
        else => "*mut core::ffi::c_void",
    };
}

fn appendRustTypeRef(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, with_lifetime: bool) !void {
    switch (tr.ty) {
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => {
            try out.append(allocator, '[');
            try appendRustTypeRef(out, allocator, tr.elem.?.*, with_lifetime);
            try out.print(allocator, "; {d}]", .{tr.array_len});
        },
        .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const cn = try bg.containerNameAlloc(allocator, tr);
            defer allocator.free(cn);
            try out.appendSlice(allocator, cn);
        },
        .read_span, .read_scratch_span => {
            try out.appendSlice(allocator, if (with_lifetime) "ReadSpan<'a, " else "ReadSpan<'_, ");
            if (tr.elem) |e| try appendRustTypeRef(out, allocator, e.*, with_lifetime) else try out.appendSlice(allocator, "u8");
            try out.append(allocator, '>');
        },
        .mut_span, .scratch_span => {
            try out.appendSlice(allocator, if (with_lifetime) "MutSpan<'a, " else "MutSpan<'_, ");
            if (tr.elem) |e| try appendRustTypeRef(out, allocator, e.*, with_lifetime) else try out.appendSlice(allocator, "u8");
            try out.append(allocator, '>');
        },
        else => try out.appendSlice(allocator, rustScalarTypeName(tr.ty)),
    }
}

fn fnNeedsLifetime(f: bg.FnDecl) bool {
    for (f.params) |p| if (p.ty.isSpan() or p.ty == .arr_u8) return true;
    return false;
}

fn emitRustDerivedContainer(out: *std.ArrayList(u8), allocator: std.mem.Allocator, dc: *const DerivedContainer) !void {
    try out.print(allocator, "#[repr(C)]\n#[derive(Copy, Clone)]\npub struct {s} {{\n", .{dc.name});
    switch (dc.kind) {
        .small_vec => {
            try out.appendSlice(allocator, "    pub data: [");
            try appendRustTypeRef(out, allocator, dc.tr.elem.?.*, false);
            try out.print(allocator, "; {d}],\n    pub len: u32,\n", .{dc.tr.array_len});
        },
        .bit_set => try out.print(allocator, "    pub words: [u64; {d}],\n", .{dc.word_count}),
        .fixed_map => {
            try out.appendSlice(allocator, "    pub keys: [");
            try appendRustTypeRef(out, allocator, dc.tr.elem.?.*, false);
            try out.print(allocator, "; {d}],\n    pub vals: [", .{dc.tr.array_len});
            try appendRustTypeRef(out, allocator, dc.tr.val.?.*, false);
            try out.print(allocator, "; {d}],\n    pub states: [u8; {d}],\n    pub size: u32,\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
        .fixed_set => {
            try out.appendSlice(allocator, "    pub keys: [");
            try appendRustTypeRef(out, allocator, dc.tr.elem.?.*, false);
            try out.print(allocator, "; {d}],\n    pub states: [u8; {d}],\n    pub size: u32,\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
    }
    try out.appendSlice(allocator, "}\nimpl Default for ");
    try out.print(allocator, "{s} {{\n    fn default() -> Self {{ unsafe {{ core::mem::zeroed() }} }}\n}}\n", .{dc.name});
    try out.print(allocator, "const _: () = {{\n    assert!(core::mem::size_of::<{s}>() == {d});\n    assert!(core::mem::align_of::<{s}>() == {d});\n", .{ dc.name, dc.byte_size, dc.name, dc.alignment });
    if (dc.kind == .small_vec) try out.print(allocator, "    assert!(core::mem::offset_of!({s}, len) == {d});\n", .{ dc.name, dc.len_or_vals_offset });
    if (dc.kind == .fixed_map) try out.print(allocator, "    assert!(core::mem::offset_of!({s}, size) == {d});\n", .{ dc.name, dc.extra_offset2 });
    if (dc.kind == .fixed_set) try out.print(allocator, "    assert!(core::mem::offset_of!({s}, size) == {d});\n", .{ dc.name, dc.extra_offset });
    try out.appendSlice(allocator, "};\n\n");
}

fn emitRustStruct(out: *std.ArrayList(u8), allocator: std.mem.Allocator, st: *const StructDecl) !void {
    try out.print(allocator, "#[repr(C)]\n#[derive(Copy, Clone)]\npub struct {s} {{\n", .{st.name});
    var emitted: usize = 0;
    for (st.fields) |fld| {
        if (fld.is_discriminant_literal) continue;
        try out.appendSlice(allocator, "    pub ");
        try appendRustIdent(out, allocator, fld.name);
        try out.appendSlice(allocator, ": ");
        try appendRustTypeRef(out, allocator, fld.type_ref orelse .{ .ty = fld.ty }, false);
        try out.appendSlice(allocator, ",\n");
        emitted += 1;
    }
    if (emitted == 0) try out.appendSlice(allocator, "    pub _empty: u8,\n");
    try out.print(allocator, "}}\nimpl Default for {s} {{\n    fn default() -> Self {{ unsafe {{ core::mem::zeroed() }} }}\n}}\n", .{st.name});
    if (st.needsStaticAssert()) {
        try out.print(allocator, "const _: () = {{\n    assert!(core::mem::size_of::<{s}>() == {d});\n    assert!(core::mem::align_of::<{s}>() == {d});\n", .{ st.name, st.byte_size, st.name, st.alignment });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var fn_id: std.ArrayList(u8) = .empty;
            defer fn_id.deinit(allocator);
            try appendRustIdent(&fn_id, allocator, fld.name);
            try out.print(allocator, "    assert!(core::mem::offset_of!({s}, {s}) == {d});\n", .{ st.name, fn_id.items, fld.byte_offset });
        }
        try out.appendSlice(allocator, "};\n");
    }
    try out.append(allocator, '\n');
}

fn emitRustTaggedUnion(out: *std.ArrayList(u8), allocator: std.mem.Allocator, u: *const TaggedUnionDecl) !void {
    const tag_ty: []const u8 = if (u.tag_width_bytes == 1) "u8" else "u16";
    try out.print(allocator, "#[repr({s})]\n#[derive(Copy, Clone, Debug, PartialEq, Eq)]\npub enum {s}Tag {{\n", .{ tag_ty, u.name });
    for (u.variants) |v| {
        try out.appendSlice(allocator, "    ");
        try appendRustIdent(out, allocator, v.tag_name);
        try out.print(allocator, " = {d},\n", .{v.tag_value});
    }
    try out.appendSlice(allocator, "}\n\n");
    try out.print(allocator, "#[repr(C)]\n#[derive(Copy, Clone)]\npub union {s}Payload {{\n", .{u.name});
    for (u.variants) |v| {
        try out.appendSlice(allocator, "    pub ");
        try appendRustIdent(out, allocator, v.member_name);
        try out.print(allocator, ": {s},\n", .{v.struct_name});
    }
    try out.appendSlice(allocator, "}\n\n");
    try out.print(allocator, "#[repr(C)]\n#[derive(Copy, Clone)]\npub struct {s} {{\n    pub tag: {s},\n    pub payload: {s}Payload,\n}}\nimpl Default for {s} {{\n    fn default() -> Self {{ unsafe {{ core::mem::zeroed() }} }}\n}}\n", .{ u.name, tag_ty, u.name, u.name });
    try out.print(allocator, "const _: () = {{\n    assert!(core::mem::size_of::<{s}>() == {d});\n    assert!(core::mem::align_of::<{s}>() == {d});\n    assert!(core::mem::offset_of!({s}, payload) == {d});\n}};\n\n", .{ u.name, u.byte_size, u.name, u.alignment, u.name, u.payload_offset });
}

fn emitRustTypesTopo(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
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
            try emitRustDerivedContainer(self.out, self.allocator, dc);
            self.states[node] = 2;
        }
        fn visitStruct(self: *const @This(), si: usize) anyerror!void {
            if (self.states[si] != 0) return;
            self.states[si] = 1;
            const st = &self.spec.structs[si];
            for (st.fields) |fld| if (!fld.is_discriminant_literal) try self.visitTypeRef(fld.type_ref orelse .{ .ty = fld.ty });
            try emitRustStruct(self.out, self.allocator, st);
            self.states[si] = 2;
        }
        fn visitUnion(self: *const @This(), ui: usize) anyerror!void {
            const node = self.spec.structs.len + ui;
            if (self.states[node] != 0) return;
            self.states[node] = 1;
            const u = &self.spec.tagged_unions[ui];
            for (u.variants) |v| if (self.findStructIdx(v.struct_name)) |si| try self.visitStruct(si);
            try emitRustTaggedUnion(self.out, self.allocator, u);
            self.states[node] = 2;
        }
    };
    const ctx = Ctx{ .out = out, .allocator = allocator, .spec = spec, .states = states };
    for (0..spec.derived_containers.len) |ci| try ctx.visitContainer(ci);
    for (0..spec.structs.len) |si| try ctx.visitStruct(si);
    for (0..spec.tagged_unions.len) |ui| try ctx.visitUnion(ui);
}

fn appendRustBoxExpr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "val_bool({s})", .{expr}),
        .u8, .u16 => try out.print(allocator, "val_u32({s} as u32)", .{expr}),
        .i8, .i16 => try out.print(allocator, "val_i32({s} as i32)", .{expr}),
        .i32 => try out.print(allocator, "val_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "val_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "val_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "val_u64({s})", .{expr}),
        .fx32 => try out.print(allocator, "val_i32({s}.raw)", .{expr}),
        .fx64 => try out.print(allocator, "val_i64({s}.raw)", .{expr}),
        .handle => try out.print(allocator, "val_u64({s}.to_u64())", .{expr}),
        .f32 => try out.print(allocator, "val_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "val_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "val_vec2f({s}.x, {s}.y)", .{ expr, expr }),
        .vec2fx => try out.print(allocator, "val_u64(({s}.x as u32 as u64) | (({s}.y as u32 as u64) << 32))", .{ expr, expr }),
        else => try out.appendSlice(allocator, "TsfgVal::undef()"),
    }
}

fn appendRustUnboxExpr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "val_as_bool({s})", .{expr}),
        .u8 => try out.print(allocator, "val_as_u32({s}) as u8", .{expr}),
        .i8 => try out.print(allocator, "val_as_i32({s}) as i8", .{expr}),
        .u16 => try out.print(allocator, "val_as_u32({s}) as u16", .{expr}),
        .i16 => try out.print(allocator, "val_as_i32({s}) as i16", .{expr}),
        .i32 => try out.print(allocator, "val_as_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "val_as_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "val_as_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "val_as_u64({s})", .{expr}),
        .fx32 => try out.print(allocator, "TsfgFx32 {{ raw: val_as_i32({s}) }}", .{expr}),
        .fx64 => try out.print(allocator, "TsfgFx64 {{ raw: val_as_i64({s}) }}", .{expr}),
        .handle => try out.print(allocator, "TsfgResourceHandle::from_u64(val_as_u64({s}))", .{expr}),
        .f32 => try out.print(allocator, "val_as_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "val_as_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "val_as_vec2f({s})", .{expr}),
        .vec2fx => try out.print(allocator, "TsfgVec2fx {{ x: val_as_u64({s}) as u32 as i32, y: (val_as_u64({s}) >> 32) as u32 as i32 }}", .{ expr, expr }),
        else => try out.appendSlice(allocator, "Default::default()"),
    }
}

pub fn generateRustWithOptionsAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, opts: RustGenOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "// SPDX-License-Identifier: MIT\n//! Auto-generated by `tsfgc bindgen --lang rust` from {s}. DO NOT EDIT.\n#![allow(non_camel_case_types, non_snake_case, dead_code)]\n\n", .{input_label});

    try out.appendSlice(allocator,
        \\pub type TsfgEngineHandle = *mut core::ffi::c_void;
        \\pub type TsfgModuleHandle = *mut core::ffi::c_void;
        \\pub type TsfgCompartmentHandle = *mut core::ffi::c_void;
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
        \\pub const TSFG_TRAP_INVALID_HANDLE: i32 = 13;
        \\pub const TSFG_TRAP_CAPABILITY_DENIED: i32 = 17;
        \\
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgVal {
        \\    pub tag: u16,
        \\    pub flags: u16,
        \\    pub aux: u32,
        \\    pub payload: u64,
        \\}
        \\impl TsfgVal {
        \\    #[inline]
        \\    pub const fn undef() -> Self { Self { tag: 0, flags: 0, aux: 0, payload: 0 } }
        \\}
        \\const _: () = {
        \\    assert!(core::mem::size_of::<TsfgVal>() == 16);
        \\    assert!(core::mem::align_of::<TsfgVal>() == 8);
        \\};
        \\
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug, PartialEq, Eq)]
        \\pub struct TsfgResourceHandle {
        \\    pub index: u32,
        \\    pub generation: u32,
        \\}
        \\impl TsfgResourceHandle {
        \\    #[inline]
        \\    pub const fn to_u64(self) -> u64 { (self.index as u64) | ((self.generation as u64) << 32) }
        \\    #[inline]
        \\    pub const fn from_u64(raw: u64) -> Self { Self { index: raw as u32, generation: (raw >> 32) as u32 } }
        \\}
        \\const _: () = {
        \\    assert!(core::mem::size_of::<TsfgResourceHandle>() == 8);
        \\    assert!(core::mem::align_of::<TsfgResourceHandle>() == 4);
        \\    assert!(core::mem::offset_of!(TsfgResourceHandle, generation) == 4);
        \\};
        \\
        \\/// Synchronous call-bounded immutable slice wrapper preventing escape beyond host call.
        \\#[repr(transparent)]
        \\#[derive(Copy, Clone, Debug)]
        \\pub struct ReadSpan<'a, T>(pub &'a [T]);
        \\impl<'a, T> ReadSpan<'a, T> {
        \\    #[inline]
        \\    pub fn as_slice(&self) -> &'a [T] { self.0 }
        \\    #[inline]
        \\    pub fn len(&self) -> usize { self.0.len() }
        \\    #[inline]
        \\    pub fn is_empty(&self) -> bool { self.0.is_empty() }
        \\    #[inline]
        \\    pub fn from_slice(s: &'a [T]) -> Self { Self(s) }
        \\}
        \\impl<'a, T> core::ops::Deref for ReadSpan<'a, T> {
        \\    type Target = [T];
        \\    #[inline]
        \\    fn deref(&self) -> &[T] { self.0 }
        \\}
        \\
        \\/// Synchronous call-bounded mutable slice wrapper preventing escape beyond host call.
        \\#[repr(transparent)]
        \\#[derive(Debug)]
        \\pub struct MutSpan<'a, T>(pub &'a mut [T]);
        \\impl<'a, T> MutSpan<'a, T> {
        \\    #[inline]
        \\    pub fn as_slice(&self) -> &[T] { self.0 }
        \\    #[inline]
        \\    pub fn as_mut_slice(&mut self) -> &mut [T] { self.0 }
        \\    #[inline]
        \\    pub fn len(&self) -> usize { self.0.len() }
        \\    #[inline]
        \\    pub fn is_empty(&self) -> bool { self.0.is_empty() }
        \\    #[inline]
        \\    pub fn from_slice_mut(s: &'a mut [T]) -> Self { Self(s) }
        \\}
        \\impl<'a, T> core::ops::Deref for MutSpan<'a, T> {
        \\    type Target = [T];
        \\    #[inline]
        \\    fn deref(&self) -> &[T] { self.0 }
        \\}
        \\impl<'a, T> core::ops::DerefMut for MutSpan<'a, T> {
        \\    #[inline]
        \\    fn deref_mut(&mut self) -> &mut [T] { self.0 }
        \\}
        \\
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Debug)]
        \\pub struct StrView { pub data: *const u8, pub len: u32 }
        \\impl Default for StrView { fn default() -> Self { Self { data: core::ptr::null(), len: 0 } } }
        \\
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgVec2f { pub x: f32, pub y: f32 }
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgVec3f { pub x: f32, pub y: f32, pub z: f32, pub _pad: f32 }
        \\#[repr(C, align(16))]
        \\#[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgVec4f { pub x: f32, pub y: f32, pub z: f32, pub w: f32 }
        \\#[repr(C, align(16))]
        \\#[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgQuatf { pub x: f32, pub y: f32, pub z: f32, pub w: f32 }
        \\#[repr(C, align(16))]
        \\#[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgMat4f { pub c0: TsfgVec4f, pub c1: TsfgVec4f, pub c2: TsfgVec4f, pub c3: TsfgVec4f }
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug, PartialEq, Eq)]
        \\pub struct TsfgFx32 { pub raw: i32 }
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug, PartialEq, Eq)]
        \\pub struct TsfgFx64 { pub raw: i64 }
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug, PartialEq, Eq)]
        \\pub struct TsfgVec2fx { pub x: i32, pub y: i32 }
        \\#[repr(C)]
        \\#[derive(Copy, Clone, Default, Debug, PartialEq, Eq)]
        \\pub struct TsfgVec3fx { pub x: i32, pub y: i32, pub z: i32 }
        \\const _: () = {
        \\    assert!(core::mem::size_of::<TsfgVec2f>() == 8 && core::mem::align_of::<TsfgVec2f>() == 4);
        \\    assert!(core::mem::size_of::<TsfgVec3f>() == 16 && core::mem::align_of::<TsfgVec3f>() == 4);
        \\    assert!(core::mem::size_of::<TsfgVec4f>() == 16 && core::mem::align_of::<TsfgVec4f>() == 16);
        \\    assert!(core::mem::size_of::<TsfgQuatf>() == 16 && core::mem::align_of::<TsfgQuatf>() == 16);
        \\    assert!(core::mem::size_of::<TsfgMat4f>() == 64 && core::mem::align_of::<TsfgMat4f>() == 16);
        \\    assert!(core::mem::size_of::<TsfgFx32>() == 4 && core::mem::align_of::<TsfgFx32>() == 4);
        \\    assert!(core::mem::size_of::<TsfgFx64>() == 8 && core::mem::align_of::<TsfgFx64>() == 8);
        \\    assert!(core::mem::size_of::<TsfgVec2fx>() == 8 && core::mem::align_of::<TsfgVec2fx>() == 4);
        \\    assert!(core::mem::size_of::<TsfgVec3fx>() == 12 && core::mem::align_of::<TsfgVec3fx>() == 4);
        \\};
        \\
        \\pub type TsfgHotNativeFn = Option<unsafe extern "C" fn(TsfgEngineHandle, *mut core::ffi::c_void, *const TsfgVal, u32, *mut TsfgVal) -> i32>;
        \\extern "C" {
        \\    fn tsfg_engine_get_user_data(eng: TsfgEngineHandle) -> *mut core::ffi::c_void;
        \\    fn tsfg_rt_register_host_fn(eng: TsfgEngineHandle, name: *const core::ffi::c_char, fn_ptr: TsfgHotNativeFn) -> i32;
        \\    fn tsfg_rt_set_trap(eng: TsfgEngineHandle, trap_code: i32);
        \\    fn tsfg_rt_get_trap(eng: TsfgEngineHandle) -> i32;
        \\    fn tsfg_rt_scratch_mark_gen(eng: TsfgEngineHandle) -> u64;
        \\    fn tsfg_rt_scratch_rewind_gen(eng: TsfgEngineHandle, mark_gen: u64) -> i32;
        \\    fn tsfg_rt_scratch_alloc_span_h(eng: TsfgEngineHandle, elem_kind: u32, len: u32, is_mut: u32) -> u64;
        \\    fn tsfg_rt_scratch_span_bytes(eng: TsfgEngineHandle, handle: u64, out_len: *mut u32) -> *const u8;
        \\    fn tsfg_rt_vec4_pack(eng: TsfgEngineHandle, x: f32, y: f32, z: f32, w: f32) -> u64;
        \\    fn tsfg_rt_vec4_unpack(eng: TsfgEngineHandle, expected_tag: u32, actual_tag: u32, payload: u64, out_xyzw: *mut f32) -> i32;
        \\    fn tsfg_rt_mat4_pack(eng: TsfgEngineHandle, cols_f32x16: *const f32) -> u64;
        \\    fn tsfg_rt_mat4_unpack(eng: TsfgEngineHandle, actual_tag: u32, payload: u64, out_f32x16: *mut f32) -> i32;
        \\    fn tsfg_rt_alloc_string_utf8(eng: TsfgEngineHandle, utf8: *const u8, byte_len: u32) -> *mut core::ffi::c_void;
        \\    fn tsfg_rt_string_copy_utf8_lossy(str_obj: *mut core::ffi::c_void, out_buf: *mut u8, out_cap: usize) -> usize;
        \\    fn tsfg_module_find_export(mod_h: TsfgModuleHandle, export_name: *const core::ffi::c_char, out_fn_idx: *mut u32) -> i32;
        \\    fn tsfg_module_eval_i32(mod_h: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *mut i32) -> i32;
        \\    fn tsfg_module_call_idx(mod_h: TsfgModuleHandle, fn_idx: u32, args: *const TsfgVal, argc: u32, out_val: *mut TsfgVal) -> i32;
        \\    fn tsfg_compartment_register_host_fn(comp: TsfgCompartmentHandle, name: *const core::ffi::c_char, fn_ptr: TsfgHotNativeFn) -> i32;
        \\    fn tsfg_compartment_is_tripped(comp: TsfgCompartmentHandle) -> i32;
        \\    fn tsfg_compartment_call_i32(comp: TsfgCompartmentHandle, mod_h: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *mut i32) -> i32;
        \\    fn tsfg_compartment_call(comp: TsfgCompartmentHandle, mod_h: TsfgModuleHandle, export_name: *const core::ffi::c_char, args: *const TsfgVal, argc: u32, out_val: *mut TsfgVal) -> i32;
        \\    fn tsfg_compartment_get_last_error(comp: TsfgCompartmentHandle, out_buf: *mut u8, out_cap: usize) -> usize;
        \\}
        \\
        \\#[inline] pub fn val_bool(b: bool) -> TsfgVal { TsfgVal { tag: TSFG_TAG_BOOL, flags: 0, aux: 0, payload: if b { 1 } else { 0 } } }
        \\#[inline] pub fn val_i32(x: i32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_I32, flags: 0, aux: 0, payload: x as u32 as u64 } }
        \\#[inline] pub fn val_u32(x: u32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_U32, flags: 0, aux: 0, payload: x as u64 } }
        \\#[inline] pub fn val_i64(x: i64) -> TsfgVal { TsfgVal { tag: TSFG_TAG_I64, flags: 0, aux: 0, payload: x as u64 } }
        \\#[inline] pub fn val_u64(x: u64) -> TsfgVal { TsfgVal { tag: TSFG_TAG_U64, flags: 0, aux: 0, payload: x } }
        \\#[inline] pub fn val_f32(x: f32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_F32, flags: 0, aux: 0, payload: if x.is_nan() { 0x7fc00000 } else { x.to_bits() as u64 } } }
        \\#[inline] pub fn val_f64(x: f64) -> TsfgVal { TsfgVal { tag: TSFG_TAG_F64, flags: 0, aux: 0, payload: if x.is_nan() { 0x7ff8000000000000 } else { x.to_bits() } } }
        \\#[inline] pub fn val_vec2f(x: f32, y: f32) -> TsfgVal {
        \\    let lo = if x.is_nan() { 0x7fc00000u64 } else { x.to_bits() as u64 };
        \\    let hi = if y.is_nan() { 0x7fc00000u64 } else { y.to_bits() as u64 };
        \\    TsfgVal { tag: TSFG_TAG_VEC2F, flags: 0, aux: 0, payload: lo | (hi << 32) }
        \\}
        \\#[inline] pub fn val_as_bool(v: TsfgVal) -> bool { v.tag != TSFG_TAG_UNDEFINED && v.tag != TSFG_TAG_NULL && v.payload != 0 }
        \\#[inline] pub fn val_as_i32(v: TsfgVal) -> i32 { v.payload as u32 as i32 }
        \\#[inline] pub fn val_as_u32(v: TsfgVal) -> u32 { v.payload as u32 }
        \\#[inline] pub fn val_as_i64(v: TsfgVal) -> i64 { v.payload as i64 }
        \\#[inline] pub fn val_as_u64(v: TsfgVal) -> u64 { v.payload }
        \\#[inline] pub fn val_as_f32(v: TsfgVal) -> f32 { f32::from_bits(v.payload as u32) }
        \\#[inline] pub fn val_as_f64(v: TsfgVal) -> f64 { f64::from_bits(v.payload) }
        \\#[inline] pub fn val_as_vec2f(v: TsfgVal) -> TsfgVec2f { TsfgVec2f { x: f32::from_bits(v.payload as u32), y: f32::from_bits((v.payload >> 32) as u32) } }
        \\
        \\
    );

    if (spec.consts.len > 0) {
        for (spec.consts) |c| {
            const ty = bg.inferConstType(c);
            try out.print(allocator, "pub const {s}: {s} = ", .{ c.name, rustScalarTypeName(ty) });
            if (c.is_bool) try out.appendSlice(allocator, c.raw_value) else {
                if (c.is_negative) try out.append(allocator, '-');
                try bg.appendCleanedNumeric(&out, allocator, c.raw_value);
                if (ty == .f32 and !c.is_float) try out.appendSlice(allocator, ".0") else if (ty == .f64 and !c.is_float) try out.appendSlice(allocator, ".0");
            }
            try out.appendSlice(allocator, ";\n");
        }
        try out.append(allocator, '\n');
    }

    if (spec.enums.len > 0) {
        for (spec.enums) |e| {
            try out.print(allocator, "#[repr(i32)]\n#[derive(Copy, Clone, Debug, PartialEq, Eq)]\npub enum {s} {{\n", .{e.name});
            for (e.members) |m| {
                try out.appendSlice(allocator, "    ");
                try appendRustIdent(&out, allocator, m.name);
                if (m.raw_value) |rv| {
                    try out.appendSlice(allocator, " = ");
                    try bg.appendCleanedNumeric(&out, allocator, rv);
                    try out.appendSlice(allocator, ",\n");
                } else try out.print(allocator, " = {d},\n", .{m.value});
            }
            try out.appendSlice(allocator, "}\n\n");
        }
    }

    try emitRustTypesTopo(&out, allocator, spec);

    // Safe Host trait enforcing synchronous call-boundary lifetimes on ReadSpan/MutSpan!
    try out.appendSlice(allocator, "pub trait HostApi {\n");
    for (spec.functions) |f| {
        var fid: std.ArrayList(u8) = .empty;
        defer fid.deinit(allocator);
        try appendRustIdent(&fid, allocator, f.name);
        try out.print(allocator, "    fn {s}{s}(&mut self", .{ fid.items, if (fnNeedsLifetime(f)) "<'a>" else "" });
        for (f.params) |p| {
            try out.appendSlice(allocator, ", ");
            try appendRustIdent(&out, allocator, p.name);
            try out.appendSlice(allocator, ": ");
            try appendRustTypeRef(&out, allocator, p.type_ref orelse .{ .ty = p.ty, .type_name = p.struct_name }, true);
        }
        try out.appendSlice(allocator, ") -> ");
        try appendRustTypeRef(&out, allocator, f.ret_type_ref orelse .{ .ty = f.ret, .type_name = f.ret_struct_name }, true);
        try out.appendSlice(allocator, ";\n");
    }
    try out.appendSlice(allocator, "}\n\n");

    for (spec.functions) |f| try emitRustTrampoline(&out, allocator, f);

    try out.appendSlice(allocator, "/// Register all host callbacks for `H: HostApi` onto `eng`.\n/// # Safety\n/// `eng` must stay valid and `tsfg_engine_get_user_data(eng)` must point to a live `H`.\npub unsafe fn register_all_host_fns<H: HostApi>(eng: TsfgEngineHandle) -> bool {\n    if eng.is_null() { return false; }\n");
    for (spec.functions) |f| {
        var fid: std.ArrayList(u8) = .empty;
        defer fid.deinit(allocator);
        try appendRustIdent(&fid, allocator, f.name);
        try out.print(allocator, "    if tsfg_rt_register_host_fn(eng, b\"{s}\\0\".as_ptr() as *const core::ffi::c_char, Some(trampoline_{s}::<H>)) != 0 {{ return false; }}\n", .{ f.name, fid.items });
    }
    try out.appendSlice(allocator, "    true\n}\n");

    const emit_comp = spec.shouldEmitCompartment(opts.emit_compartment);
    if (opts.emit_exports) try emitRustExports(&out, allocator, spec, opts.exports_prefix, false);
    if (emit_comp) try emitRustExports(&out, allocator, spec, opts.exports_prefix, true);
    return out.toOwnedSlice(allocator);
}

fn emitRustTrampoline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, f: bg.FnDecl) !void {
    var fid: std.ArrayList(u8) = .empty;
    defer fid.deinit(allocator);
    try appendRustIdent(&fid, allocator, f.name);
    try out.print(allocator, "unsafe extern \"C\" fn trampoline_{s}<H: HostApi>(eng: TsfgEngineHandle, _env: *mut core::ffi::c_void, args_ptr: *const TsfgVal, argc: u32, out_val: *mut TsfgVal) -> i32 {{\n    let raw = tsfg_engine_get_user_data(eng);\n    if raw.is_null() {{\n        if !out_val.is_null() {{ *out_val = TsfgVal::undef(); }}\n        tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n        return TSFG_TRAP_INVALID_HANDLE;\n    }}\n    let host = &mut *(raw as *mut H);\n    let args: &[TsfgVal] = if !args_ptr.is_null() && argc > 0 {{ core::slice::from_raw_parts(args_ptr, argc as usize) }} else {{ &[] }};\n", .{fid.items});

    for (f.params, 0..) |p, idx| {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
        switch (p.ty) {
            .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .vec2fx, .handle => {
                const expr = try allocator.print("args[{d}]", .{idx});
                defer allocator.free(expr);
                try out.print(allocator, "    let p{d}: {s} = if args.len() > {d} {{ ", .{ idx, rustScalarTypeName(p.ty), idx });
                try appendRustUnboxExpr(out, allocator, p.ty, expr);
                try out.appendSlice(allocator, " } else { Default::default() };\n");
            },
            .vec3f => try out.print(allocator, "    let mut p{d} = TsfgVec3f::default();\n    if args.len() > {d} && args[{d}].tag == TSFG_TAG_VEC3F {{\n        let mut xyzw = [0.0f32; 4];\n        if tsfg_rt_vec4_unpack(eng, TSFG_TAG_VEC3F as u32, args[{d}].tag as u32, args[{d}].payload, xyzw.as_mut_ptr()) != 0 {{\n            p{d} = TsfgVec3f {{ x: xyzw[0], y: xyzw[1], z: xyzw[2], _pad: 0.0 }};\n        }}\n    }}\n", .{ idx, idx, idx, idx, idx, idx }),
            .vec4f, .quatf => try out.print(allocator, "    let mut p{d} = {s}::default();\n    if args.len() > {d} && args[{d}].tag == {s} {{\n        let mut xyzw = [0.0f32; 4];\n        if tsfg_rt_vec4_unpack(eng, {s} as u32, args[{d}].tag as u32, args[{d}].payload, xyzw.as_mut_ptr()) != 0 {{\n            p{d} = {s} {{ x: xyzw[0], y: xyzw[1], z: xyzw[2], w: xyzw[3] }};\n        }}\n    }}\n", .{ idx, rustScalarTypeName(p.ty), idx, idx, p.ty.valTagName(), p.ty.valTagName(), idx, idx, idx, rustScalarTypeName(p.ty) }),
            .mat4f => try out.print(allocator, "    let mut p{d} = TsfgMat4f::default();\n    if args.len() > {d} && args[{d}].tag == TSFG_TAG_MAT4F {{\n        let mut m16 = [0.0f32; 16];\n        if tsfg_rt_mat4_unpack(eng, args[{d}].tag as u32, args[{d}].payload, m16.as_mut_ptr()) != 0 {{\n            core::ptr::copy_nonoverlapping(m16.as_ptr(), &mut p{d}.c0.x as *mut f32, 16);\n        }}\n    }}\n", .{ idx, idx, idx, idx, idx, idx }),
            .string => try out.print(allocator, "    let mut p{d}_buf = [0u8; 256];\n    let mut p{d} = StrView::default();\n    if args.len() > {d} && args[{d}].tag == TSFG_TAG_STRING && args[{d}].payload != 0 {{\n        let need = tsfg_rt_string_copy_utf8_lossy(args[{d}].payload as usize as *mut core::ffi::c_void, p{d}_buf.as_mut_ptr(), p{d}_buf.len());\n        p{d} = StrView {{ data: p{d}_buf.as_ptr(), len: need.min(p{d}_buf.len()) as u32 }};\n    }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx }),
            .scratch_span_u8, .read_scratch_span_u8, .arr_u8 => try out.print(allocator, "    let p{d}_slice: &[u8] = if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{\n        let mut bl = 0u32;\n        let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl);\n        if !bp.is_null() && bl > 0 {{ core::slice::from_raw_parts(bp, bl as usize) }} else {{ &[] }}\n    }} else {{ &[] }};\n    let p{d} = ReadSpan(p{d}_slice);\n", .{ idx, idx, idx, idx, idx, idx }),
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                const is_ro = p.ty == .read_span or p.ty == .read_scratch_span;
                var et: std.ArrayList(u8) = .empty;
                defer et.deinit(allocator);
                try appendRustTypeRef(&et, allocator, tr.elem.?.*, false);
                if (is_ro) {
                    try out.print(allocator, "    let p{d}_slice: &[{s}] = if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{\n        let mut bl = 0u32;\n        let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl);\n        let esz = core::mem::size_of::<{s}>();\n        if !bp.is_null() && bl > 0 && (bl as usize) % esz == 0 && (bp as usize) % core::mem::align_of::<{s}>() == 0 {{\n            core::slice::from_raw_parts(bp as *const {s}, (bl as usize) / esz)\n        }} else {{ &[] }}\n    }} else {{ &[] }};\n    let p{d} = ReadSpan(p{d}_slice);\n", .{ idx, et.items, idx, idx, idx, et.items, et.items, et.items, idx, idx });
                } else {
                    try out.print(allocator, "    let p{d}_slice: &mut [{s}] = if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{\n        let mut bl = 0u32;\n        let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl);\n        let esz = core::mem::size_of::<{s}>();\n        if !bp.is_null() && bl > 0 && (bl as usize) % esz == 0 && (bp as usize) % core::mem::align_of::<{s}>() == 0 {{\n            core::slice::from_raw_parts_mut(bp as *mut {s}, (bl as usize) / esz)\n        }} else {{ &mut [] }}\n    }} else {{ &mut [] }};\n    let p{d} = MutSpan(p{d}_slice);\n", .{ idx, et.items, idx, idx, idx, et.items, et.items, et.items, idx, idx });
                }
            },
            .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec3fx => {
                var ty_buf: std.ArrayList(u8) = .empty;
                defer ty_buf.deinit(allocator);
                try appendRustTypeRef(&ty_buf, allocator, tr, false);
                try out.print(allocator, "    let mut p{d}: {s} = Default::default();\n    if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{\n        let mut bl = 0u32;\n        let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl);\n        if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{\n            core::ptr::copy_nonoverlapping(bp, &mut p{d} as *mut {s} as *mut u8, core::mem::size_of::<{s}>());\n        }}\n    }}\n", .{ idx, ty_buf.items, idx, idx, idx, ty_buf.items, idx, ty_buf.items, ty_buf.items });
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.print(allocator, "    let p{d}: *mut core::ffi::c_void = if args.len() > {d} {{ args[{d}].payload as usize as *mut core::ffi::c_void }} else {{ core::ptr::null_mut() }};\n", .{ idx, idx, idx }),
            .void => {},
        }
    }

    try out.print(allocator, "    let ret = host.{s}(", .{fid.items});
    for (f.params, 0..) |_, idx| { if (idx > 0) try out.appendSlice(allocator, ", "); try out.print(allocator, "p{d}", .{idx}); }
    try out.appendSlice(allocator, ");\n");
    switch (f.ret) {
        .void => try out.appendSlice(allocator, "    let _ = ret;\n    if !out_val.is_null() { *out_val = TsfgVal::undef(); }\n"),
        .string => try out.appendSlice(allocator, "    if !out_val.is_null() { let s = tsfg_rt_alloc_string_utf8(eng, ret.data, ret.len); *out_val = TsfgVal { tag: if s.is_null() { TSFG_TAG_NULL } else { TSFG_TAG_STRING }, flags: 0, aux: 0, payload: s as usize as u64 }; }\n"),
        .vec3f => try out.appendSlice(allocator, "    if !out_val.is_null() { *out_val = TsfgVal { tag: TSFG_TAG_VEC3F, flags: 0, aux: 0, payload: tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, 0.0) }; }\n"),
        .vec4f, .quatf => try out.print(allocator, "    if !out_val.is_null() {{ *out_val = TsfgVal {{ tag: {s}, flags: 0, aux: 0, payload: tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, ret.w) }}; }}\n", .{f.ret.valTagName()}),
        .mat4f => try out.appendSlice(allocator, "    if !out_val.is_null() { *out_val = TsfgVal { tag: TSFG_TAG_MAT4F, flags: 0, aux: 0, payload: tsfg_rt_mat4_pack(eng, &ret.c0.x as *const f32) }; }\n"),
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .vec2fx, .handle => {
            try out.appendSlice(allocator, "    if !out_val.is_null() { *out_val = ");
            try appendRustBoxExpr(out, allocator, f.ret, "ret");
            try out.appendSlice(allocator, "; }\n");
        },
        else => try out.appendSlice(allocator, "    if !out_val.is_null() { let sz = core::mem::size_of_val(&ret); let h = tsfg_rt_scratch_alloc_span_h(eng, 0, sz as u32, 1); let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, h, &mut bl) as *mut u8; if !bp.is_null() && (bl as usize) >= sz { core::ptr::copy_nonoverlapping(&ret as *const _ as *const u8, bp, sz); } *out_val = TsfgVal { tag: TSFG_TAG_SCRATCH_SPAN, flags: 0, aux: 0, payload: h }; }\n"),
    }
    try out.appendSlice(allocator, "    tsfg_rt_get_trap(eng)\n}\n\n");
}

fn emitRustExports(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, exports_prefix: ?[]const u8, is_comp: bool) !void {
    var filtered: std.ArrayList(bg.FnDecl) = .empty;
    defer filtered.deinit(allocator);
    for (spec.exports) |ex| if (bg.matchesExportFilter(ex.name, exports_prefix)) try filtered.append(allocator, ex);

    const s_name = if (is_comp) "CompartmentExports" else "ScriptExports";
    try out.print(allocator, "\npub struct {s} {{\n", .{s_name});
    if (is_comp) try out.appendSlice(allocator, "    pub comp: TsfgCompartmentHandle,\n");
    try out.appendSlice(allocator, "    pub eng: TsfgEngineHandle,\n    pub mod_h: TsfgModuleHandle,\n    pub bound_count: u32,\n    pub last_status: i32,\n");
    for (filtered.items) |ex| {
        var id: std.ArrayList(u8) = .empty;
        defer id.deinit(allocator);
        try appendRustIdent(&id, allocator, ex.name);
        try out.print(allocator, "    pub fn_{s}: u32,\n", .{id.items});
    }
    try out.print(allocator, "}}\nimpl {s} {{\n    pub const EXPORT_COUNT: u32 = {d};\n    pub const INVALID_FN: u32 = 0xFFFF_FFFF;\n", .{ s_name, filtered.items.len });
    if (is_comp) {
        try out.appendSlice(allocator, "    pub fn bind(comp: TsfgCompartmentHandle, eng: TsfgEngineHandle, mod_h: TsfgModuleHandle) -> Self {\n        let mut s = Self { comp, eng, mod_h, bound_count: 0, last_status: 0, ");
    } else {
        try out.appendSlice(allocator, "    pub fn bind(eng: TsfgEngineHandle, mod_h: TsfgModuleHandle) -> Self {\n        let mut s = Self { eng, mod_h, bound_count: 0, last_status: 0, ");
    }
    for (filtered.items) |ex| {
        var id: std.ArrayList(u8) = .empty;
        defer id.deinit(allocator);
        try appendRustIdent(&id, allocator, ex.name);
        try out.print(allocator, "fn_{s}: Self::INVALID_FN, ", .{id.items});
    }
    try out.print(allocator, "}};\n        if {s}mod_h.is_null() {{ return s; }}\n", .{if (is_comp) "comp.is_null() || " else "eng.is_null() || "});
    if (filtered.items.len > 0) {
        try out.appendSlice(allocator, "        unsafe {\n            let mut idx = 0u32;\n");
        for (filtered.items) |ex| {
            var id: std.ArrayList(u8) = .empty;
            defer id.deinit(allocator);
            try appendRustIdent(&id, allocator, ex.name);
            try out.print(allocator, "            if tsfg_module_find_export(mod_h, b\"{s}\\0\".as_ptr() as *const core::ffi::c_char, &mut idx) == 0 {{ s.fn_{s} = idx; s.bound_count += 1; }}\n", .{ ex.name, id.items });
        }
        try out.appendSlice(allocator, "        }\n");
    }
    try out.appendSlice(allocator, "        s\n    }\n");
    if (is_comp) {
        try out.appendSlice(allocator, "    pub fn is_tripped(&self) -> bool { self.comp.is_null() || unsafe { tsfg_compartment_is_tripped(self.comp) != 0 } }\n");
        try out.appendSlice(allocator, "    pub fn last_error(&self, buf: &mut [u8]) -> usize { if self.comp.is_null() { return 0; } unsafe { tsfg_compartment_get_last_error(self.comp, buf.as_mut_ptr(), buf.len()) } }\n");
    }
    for (filtered.items) |ex| {
        var id: std.ArrayList(u8) = .empty;
        defer id.deinit(allocator);
        try appendRustIdent(&id, allocator, ex.name);
        try out.print(allocator, "    pub fn {s}(&mut self", .{id.items});
        for (ex.params) |p| {
            try out.appendSlice(allocator, ", ");
            try appendRustIdent(out, allocator, p.name);
            try out.appendSlice(allocator, ": ");
            try appendRustTypeRef(out, allocator, p.type_ref orelse .{ .ty = p.ty, .type_name = p.struct_name }, false);
        }
        try out.appendSlice(allocator, ") -> Result<");
        if (ex.ret == .string) try out.appendSlice(allocator, "()") else try appendRustTypeRef(out, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name }, false);
        try out.appendSlice(allocator, ", i32> {\n");
        if (is_comp) try out.appendSlice(allocator, "        if self.is_tripped() { self.last_status = TSFG_TRAP_CAPABILITY_DENIED; return Err(self.last_status); }\n");
        try out.print(allocator, "        if self.mod_h.is_null() || self.fn_{s} == Self::INVALID_FN {{ self.last_status = -1; return Err(-1); }}\n", .{id.items});
        if (ex.canUseFastEvalI32()) {
            try out.print(allocator, "        let mut out_i32 = 0i32;\n        self.last_status = unsafe {{ {s}({s}self.mod_h, self.fn_{s}", .{ if (is_comp) "tsfg_compartment_call_i32" else "tsfg_module_eval_i32", if (is_comp) "self.comp, " else "", id.items });
            if (ex.params.len >= 1) { try out.appendSlice(allocator, ", "); try appendRustIdent(out, allocator, ex.params[0].name); try out.appendSlice(allocator, " as i32"); } else try out.appendSlice(allocator, ", 0");
            if (ex.params.len >= 2) { try out.appendSlice(allocator, ", "); try appendRustIdent(out, allocator, ex.params[1].name); try out.appendSlice(allocator, " as i32"); } else try out.appendSlice(allocator, ", 0");
            try out.appendSlice(allocator, ", &mut out_i32) };\n        if self.last_status != 0 { return Err(self.last_status); }\n");
            switch (ex.ret) {
                .void => try out.appendSlice(allocator, "        Ok(())\n"),
                .bool => try out.appendSlice(allocator, "        Ok(out_i32 != 0)\n"),
                .u32 => try out.appendSlice(allocator, "        Ok(out_i32 as u32)\n"),
                .i32 => try out.appendSlice(allocator, "        Ok(out_i32)\n"),
                else => try out.print(allocator, "        Ok(out_i32 as {s})\n", .{rustScalarTypeName(ex.ret)}),
            }
            try out.appendSlice(allocator, "    }\n");
            continue;
        }
        try out.print(allocator, "        unsafe {{\n            let mut args = [TsfgVal::undef(); {d}];\n", .{@max(ex.params.len, 1)});
        var has_scratch = false;
        for (ex.params) |p| if (p.ty.isInlineContainer() or p.ty == .tagged_union or p.ty == .value_struct or p.ty == .vec3fx) { has_scratch = true; };
        if (has_scratch) try out.appendSlice(allocator, "            let mark = if !self.eng.is_null() { tsfg_rt_scratch_mark_gen(self.eng) } else { 0 };\n");
        for (ex.params, 0..) |p, idx| {
            var pnm: std.ArrayList(u8) = .empty;
            defer pnm.deinit(allocator);
            try appendRustIdent(&pnm, allocator, p.name);
            switch (p.ty) {
                .vec3f => try out.print(allocator, "            args[{d}] = TsfgVal {{ tag: TSFG_TAG_VEC3F, flags: 0, aux: 0, payload: tsfg_rt_vec4_pack(self.eng, {s}.x, {s}.y, {s}.z, 0.0) }};\n", .{ idx, pnm.items, pnm.items, pnm.items }),
                .vec4f, .quatf => try out.print(allocator, "            args[{d}] = TsfgVal {{ tag: {s}, flags: 0, aux: 0, payload: tsfg_rt_vec4_pack(self.eng, {s}.x, {s}.y, {s}.z, {s}.w) }};\n", .{ idx, p.ty.valTagName(), pnm.items, pnm.items, pnm.items, pnm.items }),
                .mat4f => try out.print(allocator, "            args[{d}] = TsfgVal {{ tag: TSFG_TAG_MAT4F, flags: 0, aux: 0, payload: tsfg_rt_mat4_pack(self.eng, &{s}.c0.x as *const f32) }};\n", .{ idx, pnm.items }),
                .string => try out.print(allocator, "            let so = tsfg_rt_alloc_string_utf8(self.eng, {s}.data, {s}.len);\n            args[{d}] = TsfgVal {{ tag: if so.is_null() {{ TSFG_TAG_NULL }} else {{ TSFG_TAG_STRING }}, flags: 0, aux: 0, payload: so as usize as u64 }};\n", .{ pnm.items, pnm.items, idx }),
                .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec3fx => try out.print(allocator, "            let sz = core::mem::size_of_val(&{s});\n            let h = tsfg_rt_scratch_alloc_span_h(self.eng, 0, sz as u32, 1);\n            let mut bl = 0u32;\n            let bp = tsfg_rt_scratch_span_bytes(self.eng, h, &mut bl) as *mut u8;\n            if !bp.is_null() && (bl as usize) >= sz {{ core::ptr::copy_nonoverlapping(&{s} as *const _ as *const u8, bp, sz); }}\n            args[{d}] = TsfgVal {{ tag: TSFG_TAG_SCRATCH_SPAN, flags: 0, aux: 0, payload: h }};\n", .{ pnm.items, pnm.items, idx }),
                else => { try out.print(allocator, "            args[{d}] = ", .{idx}); try appendRustBoxExpr(out, allocator, p.ty, pnm.items); try out.appendSlice(allocator, ";\n"); },
            }
        }
        try out.appendSlice(allocator, "            let mut ret_v = TsfgVal::undef();\n");
        if (is_comp) {
            try out.print(allocator, "            self.last_status = tsfg_compartment_call(self.comp, self.mod_h, b\"{s}\\0\".as_ptr() as *const core::ffi::c_char, {s}, {d}, &mut ret_v);\n", .{ ex.name, if (ex.params.len > 0) "args.as_ptr()" else "core::ptr::null()", ex.params.len });
        } else {
            try out.print(allocator, "            self.last_status = tsfg_module_call_idx(self.mod_h, self.fn_{s}, {s}, {d}, &mut ret_v);\n", .{ id.items, if (ex.params.len > 0) "args.as_ptr()" else "core::ptr::null()", ex.params.len });
        }
        try out.appendSlice(allocator, "            if self.last_status != 0 {\n");
        if (has_scratch) try out.appendSlice(allocator, "                if !self.eng.is_null() { tsfg_rt_scratch_rewind_gen(self.eng, mark); }\n");
        try out.appendSlice(allocator, "                return Err(self.last_status);\n            }\n");
        switch (ex.ret) {
            .void, .string => try out.appendSlice(allocator, "            let out_r = ();\n"),
            .vec3f => try out.appendSlice(allocator, "            let mut xyzw = [0.0f32; 4]; let _ = tsfg_rt_vec4_unpack(self.eng, TSFG_TAG_VEC3F as u32, ret_v.tag as u32, ret_v.payload, xyzw.as_mut_ptr()); let out_r = TsfgVec3f { x: xyzw[0], y: xyzw[1], z: xyzw[2], _pad: 0.0 };\n"),
            .vec4f, .quatf => try out.print(allocator, "            let mut xyzw = [0.0f32; 4]; let _ = tsfg_rt_vec4_unpack(self.eng, {s} as u32, ret_v.tag as u32, ret_v.payload, xyzw.as_mut_ptr()); let out_r = {s} {{ x: xyzw[0], y: xyzw[1], z: xyzw[2], w: xyzw[3] }};\n", .{ ex.ret.valTagName(), rustScalarTypeName(ex.ret) }),
            .mat4f => try out.appendSlice(allocator, "            let mut out_r = TsfgMat4f::default(); let mut m16 = [0.0f32; 16]; if tsfg_rt_mat4_unpack(self.eng, ret_v.tag as u32, ret_v.payload, m16.as_mut_ptr()) != 0 { core::ptr::copy_nonoverlapping(m16.as_ptr(), &mut out_r.c0.x as *mut f32, 16); }\n"),
            .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec3fx => {
                var rty: std.ArrayList(u8) = .empty;
                defer rty.deinit(allocator);
                try appendRustTypeRef(&rty, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name }, false);
                try out.print(allocator, "            let mut out_r = {s}::default(); if ret_v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(self.eng, ret_v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, &mut out_r as *mut {s} as *mut u8, core::mem::size_of::<{s}>()); }} }}\n", .{ rty.items, rty.items, rty.items, rty.items });
            },
            else => { try out.appendSlice(allocator, "            let out_r = "); try appendRustUnboxExpr(out, allocator, ex.ret, "ret_v"); try out.appendSlice(allocator, ";\n"); },
        }
        if (has_scratch) try out.appendSlice(allocator, "            if !self.eng.is_null() { tsfg_rt_scratch_rewind_gen(self.eng, mark); }\n");
        try out.appendSlice(allocator, "            Ok(out_r)\n        }\n    }\n");
    }
    try out.appendSlice(allocator, "}\n");
}

test "bindgen-rust emits repr(C), offset_of!, lifetime-bounded ReadSpan, tagged unions, and compartment wrappers" {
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
    const rs = try generateRustWithOptionsAlloc(alloc, &spec, "full.ts", .{ .emit_exports = true, .emit_compartment = true });
    defer alloc.free(rs);
    try std.testing.expect(std.mem.indexOf(u8, rs, "pub struct ReadSpan<'a, T>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "fn apply_samples<'a>(&mut self, samples: ReadSpan<'a, f32>, item: PhysicsItem) -> TsfgFx32;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "assert!(core::mem::offset_of!(PhysicsItem,") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "pub union EvtPayload") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "pub struct CompartmentExports") != null);
}
