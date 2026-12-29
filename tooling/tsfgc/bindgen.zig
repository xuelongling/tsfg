// SPDX-License-Identifier: MIT
//! Native `tsfgc bindgen`: Zero-Node TypeScript / `.tmeta` / `.tsfgabi` Host Bridge ->
//! C11 / C++20 / Zig 0.17 / Rust 1.100 Binding Generator.
//! Orchestrates `bindgen-parser.zig`, `bindgen-c.zig`, `bindgen-cpp.zig`, `bindgen-zig.zig`,
//! and `bindgen-rust.zig`, sharing IR types, value-plane ABI layout calculation, and formatting.
const std = @import("std");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const parser_mod = @import("bindgen-parser.zig");
const cpp_mod = @import("bindgen-cpp.zig");
const c_mod = @import("bindgen-c.zig");
const zig_mod = @import("bindgen-zig.zig");
const rust_mod = @import("bindgen-rust.zig");

pub const parseHostSourceAlloc = parser_mod.parseHostSourceAlloc;
pub const ParseOutcome = parser_mod.ParseOutcome;
pub const generateCppHeaderAlloc = cpp_mod.generateCppHeaderAlloc;
pub const generateCppHeaderWithOptionsAlloc = cpp_mod.generateCppHeaderWithOptionsAlloc;
pub const generateCHeaderAlloc = c_mod.generateCHeaderAlloc;
pub const generateCHeaderWithOptionsAlloc = c_mod.generateCHeaderWithOptionsAlloc;
pub const generateZigAlloc = zig_mod.generateZigWithOptionsAlloc;
pub const generateRustAlloc = rust_mod.generateRustWithOptionsAlloc;

pub const MAX_FIXED_ARRAY_LEN: u32 = 65536;

pub const HostType = enum {
    void, bool, u8, i8, u16, i16, i32, u32, i64, u64, f32, f64, string,
    vec2f, vec3f, vec4f, quatf, mat4f, fx32, fx64, vec2fx, vec3fx, handle,
    arr_u8, arr_u64, arr_i32, arr_u32, arr_i64, arr_f32, arr_f64,
    scratch_span_u8, read_scratch_span_u8, read_span, mut_span,
    read_scratch_span, scratch_span,
    fixed_array, small_vec, bit_set, fixed_map, fixed_set,
    tagged_union, value_struct,

    pub fn isScalarInt(self: HostType) bool {
        return switch (self) { .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64 => true, else => false };
    }
    pub fn isUnsigned(self: HostType) bool {
        return switch (self) { .u8, .u16, .u32, .u64 => true, else => false };
    }
    pub fn isFloat(self: HostType) bool { return self == .f32 or self == .f64; }
    pub fn isMathValue(self: HostType) bool {
        return switch (self) { .vec2f, .vec3f, .vec4f, .quatf, .mat4f, .fx32, .fx64, .vec2fx, .vec3fx => true, else => false };
    }
    pub fn isSpan(self: HostType) bool {
        return switch (self) { .scratch_span_u8, .read_scratch_span_u8, .read_span, .mut_span, .read_scratch_span, .scratch_span => true, else => false };
    }
    pub fn isInlineContainer(self: HostType) bool {
        return switch (self) { .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => true, else => false };
    }
    pub fn isFlatFieldType(self: HostType) bool {
        return switch (self) { .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .string, .vec2f, .handle => true, else => false };
    }
    pub fn isPureValueScalar(self: HostType) bool {
        return switch (self) {
            .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64,
            .vec2f, .vec3f, .vec4f, .quatf, .mat4f, .fx32, .fx64, .vec2fx, .vec3fx, .handle => true,
            else => false,
        };
    }
    pub fn isInlineValueType(self: HostType) bool {
        return self.isPureValueScalar() or self.isInlineContainer() or self == .tagged_union or self == .value_struct;
    }
    pub fn isWideVec(self: HostType) bool {
        return self == .vec3f or self == .vec4f or self == .quatf or self == .mat4f;
    }
    pub fn valTagName(self: HostType) []const u8 {
        return switch (self) {
            .vec2f => "TSFG_TAG_VEC2F", .vec3f => "TSFG_TAG_VEC3F",
            .vec4f => "TSFG_TAG_VEC4F", .quatf => "TSFG_TAG_QUATF",
            .mat4f => "TSFG_TAG_MAT4F", else => "TSFG_TAG_UNDEFINED",
        };
    }
    pub fn cTypeName(self: HostType) []const u8 {
        return switch (self) {
            .void => "void", .bool => "bool", .u8 => "uint8_t", .i8 => "int8_t",
            .u16 => "uint16_t", .i16 => "int16_t", .i32 => "int32_t", .u32 => "uint32_t",
            .i64 => "int64_t", .u64, .handle => "uint64_t", .f32 => "float", .f64 => "double",
            .string => "const char*", .vec2f => "TsfgVec2f", .vec3f => "TsfgVec3f",
            .vec4f => "TsfgVec4f", .quatf => "TsfgQuatf", .mat4f => "TsfgMat4f",
            .fx32 => "TsfgFx32", .fx64 => "TsfgFx64", .vec2fx => "TsfgVec2fx", .vec3fx => "TsfgVec3fx",
            .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => "const uint8_t*",
            else => "void*",
        };
    }
};

pub const TypeRef = struct { ty: HostType, type_name: ?[]const u8 = null, elem: ?*const TypeRef = null, val: ?*const TypeRef = null, array_len: u32 = 0 };
pub const TypeLayout = struct { size: usize, alignment: usize };
pub const ConstDecl = struct { name: []const u8, ty: ?HostType, raw_value: []const u8, is_negative: bool = false, is_float: bool = false, is_bool: bool = false, is_hex: bool = false };
pub const EnumMember = struct { name: []const u8, value: i64, raw_value: ?[]const u8 = null };
pub const EnumDecl = struct { name: []const u8, members: []EnumMember };
pub const StructField = struct { name: []const u8, ty: HostType, type_ref: ?TypeRef = null, slot_index: usize = 0, byte_offset: usize = 0, is_discriminant_literal: bool = false };

pub const StructDecl = struct {
    name: []const u8,
    fields: []StructField,
    has_string_field: bool = false,
    is_type_alias: bool = false,
    is_value_type: bool = false,
    has_inline_layout: bool = false,
    is_synthetic_variant: bool = false,
    disc_lit: ?[]const u8 = null,
    disc_is_int: bool = false,
    byte_size: usize = 0,
    alignment: usize = 1,

    pub fn needsStaticAssert(self: *const StructDecl) bool {
        if (self.has_string_field or self.byte_size == 0) return false;
        return self.is_value_type or self.has_inline_layout;
    }

    pub fn isPureValue(self: *const StructDecl) bool {
        return !self.has_string_field;
    }

    pub fn isFlatMarshalable(self: *const StructDecl) bool {
        for (self.fields) |f| {
            if (f.is_discriminant_literal or !f.ty.isFlatFieldType() or f.ty == .handle) return false;
        }
        return true;
    }
    pub fn hasStringField(self: *const StructDecl) bool { return self.has_string_field; }
    pub fn maxSlotCount(self: *const StructDecl) usize { return structMaxSlot(self); }
    pub fn isScalarOrMathStruct(self: *const StructDecl) bool {
        for (self.fields) |f| if (!f.is_discriminant_literal and (f.ty.isInlineContainer() or f.ty == .tagged_union or f.ty == .value_struct or f.ty == .vec2fx or f.ty == .vec3fx or f.ty == .string)) return false;
        return true;
    }
};

pub const TaggedUnionVariant = struct { member_name: []const u8, struct_name: []const u8, tag_name: []const u8, tag_value: u16 };
pub const TaggedUnionDecl = struct { name: []const u8, variants: []TaggedUnionVariant, discriminant_field: ?[]const u8 = null, tag_width_bytes: u8 = 1, payload_offset: usize = 1, payload_size: usize = 1, payload_align: usize = 1, byte_size: usize = 2, alignment: usize = 1 };
pub const DerivedContainerKind = enum { small_vec, bit_set, fixed_map, fixed_set };
pub const DerivedContainer = struct { kind: DerivedContainerKind, name: []const u8, tr: TypeRef, byte_size: usize = 0, alignment: usize = 1, len_or_vals_offset: usize = 0, extra_offset: usize = 0, extra_offset2: usize = 0, word_count: u32 = 0 };
pub const ParamDecl = struct { name: []const u8, ty: HostType, struct_name: ?[]const u8 = null, type_ref: ?TypeRef = null };

pub const FnDecl = struct {
    name: []const u8,
    params: []ParamDecl,
    ret: HostType,
    ret_struct_name: ?[]const u8 = null,
    ret_type_ref: ?TypeRef = null,

    pub fn canUseFastEvalI32(self: FnDecl) bool {
        if (self.params.len > 2) return false;
        for (self.params) |p| {
            switch (p.ty) {
                .i8, .u8, .i16, .u16, .i32 => {},
                else => return false,
            }
        }
        return switch (self.ret) {
            .void, .bool, .i8, .u8, .i16, .u16, .i32, .u32 => true,
            else => false,
        };
    }
};

pub const CppGenOpts = struct { namespace: ?[]const u8 = null, class_name: ?[]const u8 = null, emit_exports: bool = false, exports_class: ?[]const u8 = null, exports_prefix: ?[]const u8 = null, emit_compartment: bool = false };
pub const CGenOpts = struct { prefix: ?[]const u8 = null, emit_exports: bool = false, exports_prefix: ?[]const u8 = null, emit_compartment: bool = false };
pub const ZigGenOpts = struct { prefix: ?[]const u8 = null, emit_exports: bool = false, exports_prefix: ?[]const u8 = null, emit_compartment: bool = false };
pub const RustGenOpts = struct { prefix: ?[]const u8 = null, emit_exports: bool = false, exports_prefix: ?[]const u8 = null, emit_compartment: bool = false };

pub const ParsedSpec = struct {
    allocator: std.mem.Allocator,
    type_arena: std.heap.ArenaAllocator,
    consts: []ConstDecl,
    enums: []EnumDecl,
    structs: []StructDecl = &.{},
    tagged_unions: []TaggedUnionDecl = &.{},
    derived_containers: []DerivedContainer = &.{},
    functions: []FnDecl,
    exports: []FnDecl = &.{},
    has_compartment_exports: bool = false,

    pub fn findStruct(self: *const ParsedSpec, name: []const u8) ?*const StructDecl {
        for (self.structs) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    pub fn findTaggedUnion(self: *const ParsedSpec, name: []const u8) ?*const TaggedUnionDecl {
        for (self.tagged_unions) |*u| {
            if (std.mem.eql(u8, u.name, name)) return u;
        }
        return null;
    }

    pub fn findContainer(self: *const ParsedSpec, name: []const u8) ?*const DerivedContainer {
        for (self.derived_containers) |*dc| {
            if (std.mem.eql(u8, dc.name, name)) return dc;
        }
        return null;
    }

    pub fn shouldEmitCompartment(self: *const ParsedSpec, explicit_flag: bool) bool {
        return explicit_flag or self.has_compartment_exports;
    }

    pub fn hasFixedArray(self: *const ParsedSpec) bool {
        for (self.structs) |s| {
            for (s.fields) |f| {
                if (f.ty == .fixed_array) return true;
            }
        }
        return false;
    }

    pub fn deinit(self: *ParsedSpec) void {
        self.allocator.free(self.consts);
        for (self.enums) |e| self.allocator.free(e.members);
        self.allocator.free(self.enums);
        for (self.structs) |s| self.allocator.free(s.fields);
        self.allocator.free(self.structs);
        for (self.tagged_unions) |u| self.allocator.free(u.variants);
        self.allocator.free(self.tagged_unions);
        self.allocator.free(self.derived_containers);
        for (self.functions) |f| self.allocator.free(f.params);
        self.allocator.free(self.functions);
        for (self.exports) |f| self.allocator.free(f.params);
        self.allocator.free(self.exports);
        self.type_arena.deinit();
        self.* = undefined;
    }
};

pub fn alignUp(val: usize, alignment: usize) usize {
    if (alignment <= 1) return val;
    const rem = val % alignment;
    return if (rem == 0) val else val + (alignment - rem);
}

fn findStructMut(structs: []StructDecl, name: []const u8) ?*StructDecl {
    for (structs) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

pub fn formatTypeRefIdentAlloc(allocator: std.mem.Allocator, tr: TypeRef) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try appendTypeRefIdent(&buf, allocator, tr);
    return buf.toOwnedSlice(allocator);
}

pub const TuLeaf = struct {
    field_idx: usize,
    leaf_path: []const u8,
    leaf_ty: HostType,
    word_slot: u32,
    is_u64: bool,
};
pub const TuVariantPlan = struct { variant: TaggedUnionVariant, struct_name: []const u8, leaves: []TuLeaf };
pub const TuPlan = struct {
    tag_is_u16: bool,
    word_count: u32,
    word_is_u64: []bool,
    variants: []TuVariantPlan,
    pub fn deinit(self: *TuPlan, allocator: std.mem.Allocator) void {
        for (self.variants) |vp| {
            for (vp.leaves) |lf| allocator.free(lf.leaf_path);
            allocator.free(vp.leaves);
        }
        allocator.free(self.variants);
        allocator.free(self.word_is_u64);
    }
};

fn collectTuLeavesRec(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    tr: TypeRef,
    prefix: []const u8,
    out_ty: *std.ArrayList(HostType),
    out_paths: *std.ArrayList([]u8),
) !void {
    const appendLeaf = struct {
        fn add(a: std.mem.Allocator, tys: *std.ArrayList(HostType), ps: *std.ArrayList([]u8), pfx: []const u8, suffix: []const u8, ty: HostType) !void {
            try tys.append(a, ty);
            try ps.append(a, if (suffix.len == 0) try a.dupe(u8, pfx) else try a.print("{s}.{s}", .{ pfx, suffix }));
        }
    }.add;
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .f32, .fx32, .i64, .u64, .f64, .fx64, .handle => try appendLeaf(allocator, out_ty, out_paths, prefix, "", tr.ty),
        .vec2f => { try appendLeaf(allocator, out_ty, out_paths, prefix, "x", .f32); try appendLeaf(allocator, out_ty, out_paths, prefix, "y", .f32); },
        .vec3f => { try appendLeaf(allocator, out_ty, out_paths, prefix, "x", .f32); try appendLeaf(allocator, out_ty, out_paths, prefix, "y", .f32); try appendLeaf(allocator, out_ty, out_paths, prefix, "z", .f32); },
        .vec4f, .quatf => { inline for (.{ "x", "y", "z", "w" }) |k| try appendLeaf(allocator, out_ty, out_paths, prefix, k, .f32); },
        .mat4f => { inline for (.{ "c0", "c1", "c2", "c3" }) |col| inline for (.{ "x", "y", "z", "w" }) |k| try appendLeaf(allocator, out_ty, out_paths, prefix, col ++ "." ++ k, .f32); },
        .vec2fx => { try appendLeaf(allocator, out_ty, out_paths, prefix, "x", .i32); try appendLeaf(allocator, out_ty, out_paths, prefix, "y", .i32); },
        .vec3fx => { try appendLeaf(allocator, out_ty, out_paths, prefix, "x", .i32); try appendLeaf(allocator, out_ty, out_paths, prefix, "y", .i32); try appendLeaf(allocator, out_ty, out_paths, prefix, "z", .i32); },
        .value_struct => if (spec.findStruct(tr.type_name orelse "")) |st| for (st.fields) |f| {
            if (f.is_discriminant_literal) continue;
            const sub = if (prefix.len == 0) try allocator.dupe(u8, f.name) else try allocator.print("{s}.{s}", .{ prefix, f.name });
            defer allocator.free(sub);
            try collectTuLeavesRec(allocator, spec, f.type_ref orelse .{ .ty = f.ty }, sub, out_ty, out_paths);
        },
        else => {},
    }
}

pub fn buildTuPlanAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, u: *const TaggedUnionDecl) !TuPlan {
    const sorted = try allocator.dupe(TaggedUnionVariant, u.variants);
    defer allocator.free(sorted);
    std.mem.sort(TaggedUnionVariant, sorted, {}, struct {
        fn lt(_: void, a: TaggedUnionVariant, b: TaggedUnionVariant) bool {
            if (a.tag_value != b.tag_value) return a.tag_value < b.tag_value;
            return std.mem.order(u8, a.struct_name, b.struct_name) == .lt;
        }
    }.lt);
    var word_is_u64: std.ArrayList(bool) = .empty;
    errdefer word_is_u64.deinit(allocator);
    var u32_slots: std.ArrayList(u32) = .empty;
    defer u32_slots.deinit(allocator);
    var u64_slots: std.ArrayList(u32) = .empty;
    defer u64_slots.deinit(allocator);
    var vplans: std.ArrayList(TuVariantPlan) = .empty;
    errdefer {
        for (vplans.items) |vp| { for (vp.leaves) |lf| allocator.free(lf.leaf_path); allocator.free(vp.leaves); }
        vplans.deinit(allocator);
    }
    for (sorted) |v| {
        var leaves: std.ArrayList(TuLeaf) = .empty;
        errdefer { for (leaves.items) |lf| allocator.free(lf.leaf_path); leaves.deinit(allocator); }
        var used32: usize = 0;
        var used64: usize = 0;
        if (spec.findStruct(v.struct_name)) |vtd| for (vtd.fields, 0..) |f, fi| {
            if (f.is_discriminant_literal) continue;
            if (u.discriminant_field) |df| if (std.mem.eql(u8, f.name, df)) continue;
            var ltys: std.ArrayList(HostType) = .empty;
            defer ltys.deinit(allocator);
            var lpaths: std.ArrayList([]u8) = .empty;
            defer { for (lpaths.items) |p| allocator.free(p); lpaths.deinit(allocator); }
            try collectTuLeavesRec(allocator, spec, f.type_ref orelse .{ .ty = f.ty }, "", &ltys, &lpaths);
            for (ltys.items, lpaths.items) |lty, lp| {
                const is64 = switch (lty) { .i64, .u64, .f64, .fx64, .handle => true, else => false };
                var ws: u32 = 0;
                if (is64) {
                    if (used64 < u64_slots.items.len) ws = u64_slots.items[used64] else {
                        ws = @intCast(1 + word_is_u64.items.len);
                        try word_is_u64.append(allocator, true);
                        try u64_slots.append(allocator, ws);
                    }
                    used64 += 1;
                } else {
                    if (used32 < u32_slots.items.len) ws = u32_slots.items[used32] else {
                        ws = @intCast(1 + word_is_u64.items.len);
                        try word_is_u64.append(allocator, false);
                        try u32_slots.append(allocator, ws);
                    }
                    used32 += 1;
                }
                try leaves.append(allocator, .{ .field_idx = fi, .leaf_path = try allocator.dupe(u8, lp), .leaf_ty = lty, .word_slot = ws, .is_u64 = is64 });
            }
        };
        try vplans.append(allocator, .{ .variant = v, .struct_name = v.struct_name, .leaves = try leaves.toOwnedSlice(allocator) });
    }
    const wc: u32 = @intCast(word_is_u64.items.len);
    return .{ .tag_is_u16 = u.tag_width_bytes == 2, .word_count = wc, .word_is_u64 = try word_is_u64.toOwnedSlice(allocator), .variants = try vplans.toOwnedSlice(allocator) };
}

pub fn structMaxSlot(st: *const StructDecl) usize {
    var m: usize = 0;
    for (st.fields) |f| if (!f.is_discriminant_literal and f.slot_index + 1 > m) { m = f.slot_index + 1; };
    return @max(m, st.fields.len);
}

pub fn appendTypeRefIdent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
    switch (tr.ty) {
        .bool => try out.appendSlice(allocator, "bool"), .u8 => try out.appendSlice(allocator, "u8"), .i8 => try out.appendSlice(allocator, "i8"),
        .u16 => try out.appendSlice(allocator, "u16"), .i16 => try out.appendSlice(allocator, "i16"), .i32 => try out.appendSlice(allocator, "i32"),
        .u32 => try out.appendSlice(allocator, "u32"), .i64 => try out.appendSlice(allocator, "i64"), .u64 => try out.appendSlice(allocator, "u64"),
        .f32 => try out.appendSlice(allocator, "f32"), .f64 => try out.appendSlice(allocator, "f64"), .vec2f => try out.appendSlice(allocator, "Vec2f"),
        .vec3f => try out.appendSlice(allocator, "Vec3f"), .vec4f => try out.appendSlice(allocator, "Vec4f"), .quatf => try out.appendSlice(allocator, "Quatf"),
        .mat4f => try out.appendSlice(allocator, "Mat4f"), .fx32 => try out.appendSlice(allocator, "Fx32"), .fx64 => try out.appendSlice(allocator, "Fx64"),
        .vec2fx => try out.appendSlice(allocator, "Vec2fx"), .vec3fx => try out.appendSlice(allocator, "Vec3fx"), .handle => try out.appendSlice(allocator, "Handle"),
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name orelse "Val"),
        .fixed_array => { try out.appendSlice(allocator, "Arr_"); try appendTypeRefIdent(out, allocator, tr.elem.?.*); try out.print(allocator, "_{d}", .{tr.array_len}); },
        .small_vec => { try out.appendSlice(allocator, "SmallVec_"); try appendTypeRefIdent(out, allocator, tr.elem.?.*); try out.print(allocator, "_{d}", .{tr.array_len}); },
        .bit_set => try out.print(allocator, "BitSet_{d}", .{tr.array_len}),
        .fixed_map => { try out.appendSlice(allocator, "FixedMap_"); try appendTypeRefIdent(out, allocator, tr.elem.?.*); try out.append(allocator, '_'); try appendTypeRefIdent(out, allocator, tr.val.?.*); try out.print(allocator, "_{d}", .{tr.array_len}); },
        .fixed_set => { try out.appendSlice(allocator, "FixedSet_"); try appendTypeRefIdent(out, allocator, tr.elem.?.*); try out.print(allocator, "_{d}", .{tr.array_len}); },
        else => try out.appendSlice(allocator, "u8"),
    }
}

pub fn containerNameAlloc(allocator: std.mem.Allocator, tr: TypeRef) ![]u8 {
    return formatTypeRefIdentAlloc(allocator, tr);
}

pub fn typeRefHas(tr: TypeRef, target: HostType) bool {
    if (tr.ty == target) return true;
    if (tr.elem) |e| if (typeRefHas(e.*, target)) return true;
    if (tr.val) |v| if (typeRefHas(v.*, target)) return true;
    return false;
}

pub fn specHasType(spec: *const ParsedSpec, target: HostType) bool {
    for (spec.structs) |st| {
        for (st.fields) |f| {
            const tr: TypeRef = f.type_ref orelse .{ .ty = f.ty };
            if (typeRefHas(tr, target)) return true;
        }
    }
    for (spec.functions) |fn_d| {
        for (fn_d.params) |p| {
            const tr: TypeRef = p.type_ref orelse .{ .ty = p.ty };
            if (typeRefHas(tr, target)) return true;
        }
        const rtr: TypeRef = fn_d.ret_type_ref orelse .{ .ty = fn_d.ret };
        if (typeRefHas(rtr, target)) return true;
    }
    for (spec.exports) |fn_d| {
        for (fn_d.params) |p| {
            const tr: TypeRef = p.type_ref orelse .{ .ty = p.ty };
            if (typeRefHas(tr, target)) return true;
        }
        const rtr: TypeRef = fn_d.ret_type_ref orelse .{ .ty = fn_d.ret };
        if (typeRefHas(rtr, target)) return true;
    }
    return false;
}

pub fn specUsesMathExt(spec: *const ParsedSpec) bool {
    const ext = [_]HostType{ .vec3f, .vec4f, .quatf, .mat4f, .fx32, .fx64, .vec2fx, .vec3fx };
    for (ext) |t| if (specHasType(spec, t)) return true;
    return false;
}

pub fn specUsesHandle(spec: *const ParsedSpec) bool {
    return specHasType(spec, .handle);
}

pub fn specUsesSpans(spec: *const ParsedSpec) bool {
    const spans = [_]HostType{ .read_span, .mut_span, .read_scratch_span, .scratch_span };
    for (spans) |t| if (specHasType(spec, t)) return true;
    return false;
}

pub fn specUsesInlineValMarshal(spec: *const ParsedSpec) bool {
    for (spec.functions) |f| {
        for (f.params) |p| if (p.ty.isInlineContainer() or p.ty == .tagged_union) return true;
        if (f.ret.isInlineContainer() or f.ret == .tagged_union) return true;
    }
    for (spec.exports) |f| {
        for (f.params) |p| if (p.ty.isInlineContainer() or p.ty == .tagged_union) return true;
        if (f.ret.isInlineContainer() or f.ret == .tagged_union) return true;
    }
    return false;
}

pub fn computeTypeRefLayout(tr: TypeRef, structs: []const StructDecl, unions: []const TaggedUnionDecl) ?TypeLayout {
    return switch (tr.ty) {
        .bool, .u8, .i8 => .{ .size = 1, .alignment = 1 },
        .u16, .i16 => .{ .size = 2, .alignment = 2 },
        .i32, .u32, .f32, .fx32 => .{ .size = 4, .alignment = 4 },
        .i64, .u64, .f64, .fx64 => .{ .size = 8, .alignment = 8 },
        .handle => .{ .size = 8, .alignment = 4 },
        .vec2f, .vec2fx => .{ .size = 8, .alignment = 4 },
        .vec3fx => .{ .size = 12, .alignment = 4 },
        // Matches `runtime/core/vec-math.zig` exact ABI (`Vec3f`: 16B/4B pad; `Vec4f`/`Quatf`: 16B/16B; `Mat4f`: 64B/16B).
        .vec3f => .{ .size = 16, .alignment = 4 },
        .vec4f, .quatf => .{ .size = 16, .alignment = 16 },
        .mat4f => .{ .size = 64, .alignment = 16 },
        .fixed_array => {
            const elem = tr.elem orelse return null;
            const el = computeTypeRefLayout(elem.*, structs, unions) orelse return null;
            return .{ .size = alignUp(el.size, el.alignment) * @as(usize, tr.array_len), .alignment = el.alignment };
        },
        .small_vec => {
            const elem = tr.elem orelse return null;
            const el = computeTypeRefLayout(elem.*, structs, unions) orelse return null;
            const data_sz = alignUp(el.size, el.alignment) * @as(usize, tr.array_len);
            const len_off = alignUp(data_sz, 4);
            const al = @max(el.alignment, 4);
            return .{ .size = alignUp(len_off + 4, al), .alignment = al };
        },
        .bit_set => {
            const words: usize = (@as(usize, tr.array_len) + 63) / 64;
            return .{ .size = words * 8, .alignment = 8 };
        },
        .fixed_map => {
            const k = tr.elem orelse return null;
            const v = tr.val orelse return null;
            const kl = computeTypeRefLayout(k.*, structs, unions) orelse return null;
            const vl = computeTypeRefLayout(v.*, structs, unions) orelse return null;
            const cap: usize = tr.array_len;
            const k_sz = alignUp(kl.size, kl.alignment) * cap;
            const v_off = alignUp(k_sz, vl.alignment);
            const v_sz = alignUp(vl.size, vl.alignment) * cap;
            const st_off = v_off + v_sz;
            const sz_off = alignUp(st_off + cap, 4);
            const al = @max(@max(kl.alignment, vl.alignment), 4);
            return .{ .size = alignUp(sz_off + 4, al), .alignment = al };
        },
        .fixed_set => {
            const k = tr.elem orelse return null;
            const kl = computeTypeRefLayout(k.*, structs, unions) orelse return null;
            const cap: usize = tr.array_len;
            const k_sz = alignUp(kl.size, kl.alignment) * cap;
            const st_off = k_sz;
            const sz_off = alignUp(st_off + cap, 4);
            const al = @max(kl.alignment, 4);
            return .{ .size = alignUp(sz_off + 4, al), .alignment = al };
        },
        .value_struct => {
            const name = tr.type_name orelse return null;
            for (structs) |s| {
                if (std.mem.eql(u8, s.name, name)) return if (s.byte_size == 0) null else .{ .size = s.byte_size, .alignment = s.alignment };
            }
            return null;
        },
        .tagged_union => {
            const name = tr.type_name orelse return null;
            for (unions) |u| {
                if (std.mem.eql(u8, u.name, name)) return if (u.byte_size == 0) null else .{ .size = u.byte_size, .alignment = u.alignment };
            }
            return null;
        },
        else => null,
    };
}

/// Resolve C-ABI sizes, alignments, and payload offsets for pure-value structs and tagged unions.
pub fn computeValueLayouts(structs: []StructDecl, unions: []TaggedUnionDecl) void {
    var pass: usize = 0;
    const max_passes = structs.len + unions.len + 2;
    while (pass < max_passes) : (pass += 1) {
        var changed = false;
        for (structs) |*st| {
            if (st.has_string_field) continue;
            var offset: usize = 0;
            var max_align: usize = 1;
            var emitted_count: usize = 0;
            var ok = true;
            for (st.fields) |*fld| {
                if (fld.is_discriminant_literal) continue;
                const tr: TypeRef = fld.type_ref orelse .{ .ty = fld.ty };
                const lay = computeTypeRefLayout(tr, structs, unions) orelse {
                    ok = false;
                    break;
                };
                offset = alignUp(offset, lay.alignment);
                if (fld.byte_offset != offset) {
                    fld.byte_offset = offset;
                    changed = true;
                }
                offset += lay.size;
                max_align = @max(max_align, lay.alignment);
                emitted_count += 1;
            }
            if (!ok) continue;
            const total_size = if (emitted_count == 0) 1 else alignUp(offset, max_align);
            if (st.byte_size != total_size or st.alignment != max_align) {
                st.byte_size = total_size;
                st.alignment = max_align;
                changed = true;
            }
        }
        for (unions) |*u| {
            const tag_bytes: usize = if (u.variants.len <= 256) 1 else 2;
            var p_size: usize = 0;
            var p_align: usize = 1;
            var ok = true;
            for (u.variants) |v| {
                const st = findStructMut(structs, v.struct_name) orelse {
                    ok = false;
                    break;
                };
                if (st.byte_size == 0) {
                    ok = false;
                    break;
                }
                p_size = @max(p_size, st.byte_size);
                p_align = @max(p_align, st.alignment);
            }
            if (!ok) continue;
            // Matches `compiler/core-ir/unified/value-types-layout.cpp:486-492`.
            const aligned_p_size = alignUp(@max(p_size, 1), p_align);
            const p_off = alignUp(tag_bytes, p_align);
            const u_align = @max(tag_bytes, p_align);
            const u_size = alignUp(p_off + aligned_p_size, u_align);
            if (u.tag_width_bytes != tag_bytes or u.payload_offset != p_off or
                u.payload_size != aligned_p_size or u.payload_align != p_align or
                u.byte_size != u_size or u.alignment != u_align)
            {
                u.tag_width_bytes = @intCast(tag_bytes);
                u.payload_offset = p_off;
                u.payload_size = aligned_p_size;
                u.payload_align = p_align;
                u.byte_size = u_size;
                u.alignment = u_align;
                changed = true;
            }
        }
        if (!changed) break;
    }
}

pub fn collectDerivedContainersAlloc(
    allocator: std.mem.Allocator,
    type_arena: std.mem.Allocator,
    structs: []const StructDecl,
    unions: []const TaggedUnionDecl,
    functions: []const FnDecl,
    exports: []const FnDecl,
) ![]DerivedContainer {
    var list: std.ArrayList(DerivedContainer) = .empty;
    errdefer list.deinit(allocator);

    const Collector = struct {
        allocator: std.mem.Allocator,
        type_arena: std.mem.Allocator,
        structs: []const StructDecl,
        unions: []const TaggedUnionDecl,
        list: *std.ArrayList(DerivedContainer),

        fn exists(self: *const @This(), name: []const u8) bool {
            for (self.list.items) |it| if (std.mem.eql(u8, it.name, name)) return true;
            return false;
        }

        fn visit(self: *const @This(), tr: TypeRef) anyerror!void {
            if (tr.elem) |e| try self.visit(e.*);
            if (tr.val) |v| try self.visit(v.*);
            const kind: DerivedContainerKind = switch (tr.ty) {
                .small_vec => .small_vec,
                .bit_set => .bit_set,
                .fixed_map => .fixed_map,
                .fixed_set => .fixed_set,
                else => return,
            };
            const name = try containerNameAlloc(self.type_arena, tr);
            if (self.exists(name)) return;
            const lay = computeTypeRefLayout(tr, self.structs, self.unions) orelse return;
            var dc = DerivedContainer{
                .kind = kind,
                .name = name,
                .tr = tr,
                .byte_size = lay.size,
                .alignment = lay.alignment,
            };
            const cap: usize = tr.array_len;
            switch (kind) {
                .small_vec => {
                    const el = computeTypeRefLayout(tr.elem.?.*, self.structs, self.unions).?;
                    dc.len_or_vals_offset = alignUp(alignUp(el.size, el.alignment) * cap, 4);
                },
                .bit_set => {
                    dc.word_count = @intCast((cap + 63) / 64);
                },
                .fixed_map => {
                    const kl = computeTypeRefLayout(tr.elem.?.*, self.structs, self.unions).?;
                    const vl = computeTypeRefLayout(tr.val.?.*, self.structs, self.unions).?;
                    dc.len_or_vals_offset = alignUp(alignUp(kl.size, kl.alignment) * cap, vl.alignment);
                    dc.extra_offset = dc.len_or_vals_offset + alignUp(vl.size, vl.alignment) * cap;
                    dc.extra_offset2 = alignUp(dc.extra_offset + cap, 4);
                },
                .fixed_set => {
                    const kl = computeTypeRefLayout(tr.elem.?.*, self.structs, self.unions).?;
                    dc.len_or_vals_offset = alignUp(kl.size, kl.alignment) * cap;
                    dc.extra_offset = alignUp(dc.len_or_vals_offset + cap, 4);
                },
            }
            try self.list.append(self.allocator, dc);
        }
    };

    const col = Collector{
        .allocator = allocator,
        .type_arena = type_arena,
        .structs = structs,
        .unions = unions,
        .list = &list,
    };
    for (structs) |s| {
        for (s.fields) |f| {
            if (f.is_discriminant_literal) continue;
            try col.visit(f.type_ref orelse .{ .ty = f.ty });
        }
    }
    for (functions) |fn_d| {
        for (fn_d.params) |p| try col.visit(p.type_ref orelse .{ .ty = p.ty });
        try col.visit(fn_d.ret_type_ref orelse .{ .ty = fn_d.ret });
    }
    for (exports) |fn_d| {
        for (fn_d.params) |p| try col.visit(p.type_ref orelse .{ .ty = p.ty });
        try col.visit(fn_d.ret_type_ref orelse .{ .ty = fn_d.ret });
    }
    return list.toOwnedSlice(allocator);
}

pub fn isCKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "alignas", "alignof", "and", "and_eq", "asm", "auto", "bitand", "bitor", "bool", "break", "case", "catch",
        "char", "char8_t", "char16_t", "char32_t", "class", "co_await", "co_return", "co_yield", "compl", "concept",
        "const", "consteval", "constexpr", "constinit", "continue", "decltype", "default", "delete", "do", "double",
        "else", "enum", "explicit", "export", "extern", "false", "final", "float", "for", "friend", "goto", "if",
        "inline", "int", "long", "mutable", "namespace", "new", "noexcept", "not", "not_eq", "nullptr", "operator",
        "or", "or_eq", "override", "private", "protected", "public", "register", "requires", "restrict", "return",
        "short", "signed", "sizeof", "static", "struct", "switch", "template", "this", "thread_local", "throw",
        "true", "try", "typedef", "typeid", "typename", "union", "unsigned", "using", "virtual", "void", "volatile",
        "wchar_t", "while", "xor", "xor_eq",
    };
    for (kws) |kw| if (std.mem.eql(u8, name, kw)) return true;
    return false;
}

pub fn collectFixedArraysAlloc(allocator: std.mem.Allocator, type_arena: std.mem.Allocator, spec: *const ParsedSpec) ![]DerivedContainer {
    var list: std.ArrayList(DerivedContainer) = .empty;
    errdefer list.deinit(allocator);
    const Col = struct {
        a: std.mem.Allocator, ta: std.mem.Allocator, spec: *const ParsedSpec, list: *std.ArrayList(DerivedContainer),
        fn visit(self: *const @This(), tr: TypeRef) anyerror!void {
            if (tr.elem) |e| try self.visit(e.*);
            if (tr.val) |v| try self.visit(v.*);
            if (tr.ty != .fixed_array) return;
            const nm = try formatTypeRefIdentAlloc(self.ta, tr);
            for (self.list.items) |it| if (std.mem.eql(u8, it.name, nm)) return;
            try self.list.append(self.a, .{ .kind = .small_vec, .name = nm, .tr = tr });
        }
    };
    const c = Col{ .a = allocator, .ta = type_arena, .spec = spec, .list = &list };
    for (spec.derived_containers) |dc| { if (dc.tr.elem) |e| try c.visit(e.*); if (dc.tr.val) |v| try c.visit(v.*); }
    for (spec.structs) |s| for (s.fields) |f| if (!f.is_discriminant_literal) try c.visit(f.type_ref orelse .{ .ty = f.ty });
    for (spec.functions) |f| { for (f.params) |p| try c.visit(p.type_ref orelse .{ .ty = p.ty }); try c.visit(f.ret_type_ref orelse .{ .ty = f.ret }); }
    for (spec.exports) |f| { for (f.params) |p| try c.visit(p.type_ref orelse .{ .ty = p.ty }); try c.visit(f.ret_type_ref orelse .{ .ty = f.ret }); }
    return list.toOwnedSlice(allocator);
}

pub fn specUsesVecFx(spec: *const ParsedSpec, target: HostType) bool { return specHasType(spec, target); }

pub fn isScriptExportsReserved(name: []const u8) bool {
    const reserved = [_][]const u8{
        "bind", "bindAll", "reset", "eng", "mod", "bound_count", "last_status",
        "kExportCount", "kInvalidFn", "decodeReturnString",
    };
    for (reserved) |r| if (std.mem.eql(u8, name, r)) return true;
    return false;
}

pub fn appendSanitizedIdent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    for (name) |c| try out.append(allocator, if (c == '$') '_' else c);
    if (isCKeyword(name)) try out.append(allocator, '_');
}

pub fn appendSanitizedExportMethodName(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    for (name) |c| try out.append(allocator, if (c == '$') '_' else c);
    if (isCKeyword(name) or isScriptExportsReserved(name)) try out.append(allocator, '_');
}

pub fn inferConstType(c: ConstDecl) HostType {
    if (c.ty) |t| return t;
    if (c.is_bool) return .bool;
    if (c.is_float) return .f64;
    if (c.is_negative) return .i32;
    return .u32;
}

pub fn appendCleanedNumeric(out: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8) !void {
    for (raw) |ch| if (ch != '_') try out.append(allocator, ch);
}

pub fn parseNormalizedConstU64(c: ConstDecl) ?u64 {
    const is_bin = c.raw_value.len >= 3 and c.raw_value[0] == '0' and (c.raw_value[1] == 'b' or c.raw_value[1] == 'B');
    const is_oct = c.raw_value.len >= 3 and c.raw_value[0] == '0' and (c.raw_value[1] == 'o' or c.raw_value[1] == 'O');
    if (!is_bin and !is_oct and !c.is_hex) return null;
    var buf: [128]u8 = undefined;
    var len: usize = 0;
    for (c.raw_value[2..]) |ch| {
        if (ch == '_') continue;
        if (len < buf.len) { buf[len] = ch; len += 1; }
    }
    const base: u8 = if (is_bin) 2 else if (is_oct) 8 else 16;
    return std.fmt.parseInt(u64, buf[0..len], base) catch null;
}

pub fn appendConstLiteral(out: *std.ArrayList(u8), allocator: std.mem.Allocator, c: ConstDecl, ty: HostType) !void {
    if (c.is_bool) {
        try out.appendSlice(allocator, c.raw_value);
        return;
    }
    if (c.is_negative) try out.append(allocator, '-');
    const is_bin = c.raw_value.len >= 3 and c.raw_value[0] == '0' and (c.raw_value[1] == 'b' or c.raw_value[1] == 'B');
    const is_oct = c.raw_value.len >= 3 and c.raw_value[0] == '0' and (c.raw_value[1] == 'o' or c.raw_value[1] == 'O');
    var normalized = false;
    if (is_bin or is_oct or (c.is_hex and ty.isFloat())) {
        if (parseNormalizedConstU64(c)) |val| {
            if (ty.isFloat() or !is_bin) try out.print(allocator, "{d}", .{val}) else try out.print(allocator, "0x{x}", .{val});
            normalized = true;
        }
    }
    if (!normalized) try appendCleanedNumeric(out, allocator, c.raw_value);

    if (ty == .f32) {
        try out.appendSlice(allocator, if (!c.is_float) ".0f" else "f");
    } else if (ty == .f64) {
        if (!c.is_float) try out.appendSlice(allocator, ".0");
    } else if (ty == .u64) {
        try out.appendSlice(allocator, "ULL");
    } else if (ty == .i64) {
        try out.appendSlice(allocator, "LL");
    } else if (ty.isUnsigned()) {
        try out.append(allocator, 'u');
    }
}

pub fn appendPrefixVariants(
    allocator: std.mem.Allocator,
    raw_prefix: ?[]const u8,
) !struct { snake: []u8, pascal: []u8, upper: []u8 } {
    const base = std.mem.trimEnd(u8, raw_prefix orelse "tsfg", "_");
    const effective = if (base.len > 0) base else "tsfg";
    var snake: std.ArrayList(u8) = .empty;
    errdefer snake.deinit(allocator);
    var pascal: std.ArrayList(u8) = .empty;
    errdefer pascal.deinit(allocator);
    var upper: std.ArrayList(u8) = .empty;
    errdefer upper.deinit(allocator);
    var cap_next = true;
    for (effective) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try snake.append(allocator, std.ascii.toLower(ch));
            try upper.append(allocator, std.ascii.toUpper(ch));
            try pascal.append(allocator, if (cap_next) std.ascii.toUpper(ch) else ch);
            cap_next = false;
        } else {
            try snake.append(allocator, '_');
            try upper.append(allocator, '_');
            cap_next = true;
        }
    }
    return .{
        .snake = try snake.toOwnedSlice(allocator),
        .pascal = try pascal.toOwnedSlice(allocator),
        .upper = try upper.toOwnedSlice(allocator),
    };
}

pub fn matchesExportFilter(name: []const u8, filter_prefix: ?[]const u8) bool {
    const pfx = filter_prefix orelse return true;
    return pfx.len == 0 or std.mem.startsWith(u8, name, pfx);
}

pub fn appendValBoxExpr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8, comptime cpp_cast: bool) !void {
    switch (ty) {
        .bool => try out.print(allocator, "tsfg_val_bool({s})", .{expr}),
        .u8, .u16 => try out.print(allocator, if (cpp_cast) "tsfg_val_u32(static_cast<uint32_t>({s}))" else "tsfg_val_u32((uint32_t){s})", .{expr}),
        .i8, .i16 => try out.print(allocator, if (cpp_cast) "tsfg_val_i32(static_cast<int32_t>({s}))" else "tsfg_val_i32((int32_t){s})", .{expr}),
        .i32 => try out.print(allocator, "tsfg_val_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "tsfg_val_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "tsfg_val_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "tsfg_val_u64({s})", .{expr}),
        .fx32 => try out.print(allocator, "tsfg_val_i32({s}.raw)", .{expr}),
        .fx64 => try out.print(allocator, "tsfg_val_i64({s}.raw)", .{expr}),
        .handle => try out.print(allocator, "tsfg_val_u64({s})", .{expr}),
        .f32 => try out.print(allocator, "tsfg_val_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "tsfg_val_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "tsfg_val_vec2f({s}.x, {s}.y)", .{ expr, expr }),
        else => try out.appendSlice(allocator, "tsfg_val_undef()"),
    }
}

pub fn appendValUnboxExpr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8, comptime cpp_cast: bool) !void {
    switch (ty) {
        .bool => try out.print(allocator, "tsfg_val_as_bool({s})", .{expr}),
        .u8 => try out.print(allocator, if (cpp_cast) "static_cast<uint8_t>(tsfg_val_as_u32({s}))" else "(uint8_t)tsfg_val_as_u32({s})", .{expr}),
        .i8 => try out.print(allocator, if (cpp_cast) "static_cast<int8_t>(tsfg_val_as_i32({s}))" else "(int8_t)tsfg_val_as_i32({s})", .{expr}),
        .u16 => try out.print(allocator, if (cpp_cast) "static_cast<uint16_t>(tsfg_val_as_u32({s}))" else "(uint16_t)tsfg_val_as_u32({s})", .{expr}),
        .i16 => try out.print(allocator, if (cpp_cast) "static_cast<int16_t>(tsfg_val_as_i32({s}))" else "(int16_t)tsfg_val_as_i32({s})", .{expr}),
        .i32 => try out.print(allocator, "tsfg_val_as_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "tsfg_val_as_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "tsfg_val_as_i64({s})", .{expr}),
        .u64, .handle => try out.print(allocator, "tsfg_val_as_u64({s})", .{expr}),
        .fx32 => try out.print(allocator, if (cpp_cast) "TsfgFx32{{tsfg_val_as_i32({s})}}" else "((TsfgFx32){{ tsfg_val_as_i32({s}) }})", .{expr}),
        .fx64 => try out.print(allocator, if (cpp_cast) "TsfgFx64{{tsfg_val_as_i64({s})}}" else "((TsfgFx64){{ tsfg_val_as_i64({s}) }})", .{expr}),
        .f32 => try out.print(allocator, "tsfg_val_as_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "tsfg_val_as_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "tsfg_val_as_vec2f({s})", .{expr}),
        else => try out.appendSlice(allocator, "0"),
    }
}

pub fn runBindgenCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: args_mod.BindgenOpts,
) !u8 {
    const abs_in = try ju.resolvePathAlloc(allocator, io, opts.input_path);
    defer allocator.free(abs_in);
    const abs_out = try ju.resolvePathAlloc(allocator, io, opts.output_path);
    defer allocator.free(abs_out);

    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(allocator);

    const first_src = ju.readFileAlloc(allocator, io, abs_in, 16 * 1024 * 1024) catch |err| {
        const msg = try allocator.print("tsfgc bindgen: failed to read input '{s}': {s}\n", .{ opts.input_path, @errorName(err) });
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };
    defer allocator.free(first_src);
    const first_clean = stripUtf8Bom(first_src);
    try combined.appendSlice(allocator, first_clean);

    for (opts.extra_inputs) |extra_in| {
        const abs_extra = try ju.resolvePathAlloc(allocator, io, extra_in);
        defer allocator.free(abs_extra);
        const extra_src = ju.readFileAlloc(allocator, io, abs_extra, 16 * 1024 * 1024) catch |err| {
            const msg = try allocator.print("tsfgc bindgen: failed to read input '{s}': {s}\n", .{ extra_in, @errorName(err) });
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return 2;
        };
        defer allocator.free(extra_src);
        try combined.append(allocator, '\n');
        try combined.appendSlice(allocator, stripUtf8Bom(extra_src));
    }

    var spec = switch (try parseHostSourceAlloc(allocator, combined.items)) {
        .ok => |s| s,
        .err => |msg| {
            defer allocator.free(msg);
            const full = try allocator.print("tsfgc bindgen: parse error in '{s}': {s}\n", .{ opts.input_path, msg });
            defer allocator.free(full);
            try ju.writeStderr(io, full);
            return 2;
        },
    };
    defer spec.deinit();

    var exported_count: usize = 0;
    if (opts.exports or spec.shouldEmitCompartment(opts.compartment)) {
        for (spec.exports) |ex| if (matchesExportFilter(ex.name, opts.exports_prefix)) { exported_count += 1; };
    }

    const input_base = std.fs.path.basename(abs_in);
    const generated = if (std.mem.eql(u8, opts.lang, "cpp"))
        try generateCppHeaderWithOptionsAlloc(allocator, &spec, input_base, .{
            .namespace = opts.namespace,
            .class_name = opts.class_name,
            .emit_exports = opts.exports,
            .exports_class = opts.exports_class,
            .exports_prefix = opts.exports_prefix,
            .emit_compartment = opts.compartment,
        })
    else if (std.mem.eql(u8, opts.lang, "c"))
        try generateCHeaderWithOptionsAlloc(allocator, &spec, input_base, .{
            .prefix = opts.prefix,
            .emit_exports = opts.exports,
            .exports_prefix = opts.exports_prefix,
            .emit_compartment = opts.compartment,
        })
    else if (std.mem.eql(u8, opts.lang, "zig"))
        try generateZigAlloc(allocator, &spec, input_base, .{
            .prefix = opts.prefix,
            .emit_exports = opts.exports,
            .exports_prefix = opts.exports_prefix,
            .emit_compartment = opts.compartment,
        })
    else if (std.mem.eql(u8, opts.lang, "rust"))
        try generateRustAlloc(allocator, &spec, input_base, .{
            .prefix = opts.prefix,
            .emit_exports = opts.exports,
            .exports_prefix = opts.exports_prefix,
            .emit_compartment = opts.compartment,
        })
    else {
        const msg = try allocator.print("tsfgc bindgen: unsupported --lang '{s}' (expected 'c', 'cpp', 'zig', or 'rust')\n", .{opts.lang});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };
    defer allocator.free(generated);

    try ju.writeFileBytes(io, abs_out, generated);

    var summary: std.ArrayList(u8) = .empty;
    defer summary.deinit(allocator);
    try summary.appendSlice(allocator, "{\"status\":\"ok\",\"lang\":");
    try ju.appendJsonString(&summary, allocator, opts.lang);
    try summary.appendSlice(allocator, ",\"input\":");
    try ju.appendJsonString(&summary, allocator, abs_in);
    try summary.appendSlice(allocator, ",\"output\":");
    try ju.appendJsonString(&summary, allocator, abs_out);
    try summary.print(
        allocator,
        ",\"constants\":{d},\"enums\":{d},\"structs\":{d},\"taggedUnions\":{d},\"containers\":{d},\"functions\":{d},\"exports\":{d},\"compartment\":{s},\"bytes\":{d}}}\n",
        .{
            spec.consts.len,
            spec.enums.len,
            spec.structs.len,
            spec.tagged_unions.len,
            spec.derived_containers.len,
            spec.functions.len,
            exported_count,
            if (spec.shouldEmitCompartment(opts.compartment)) "true" else "false",
            generated.len,
        },
    );
    try ju.writeStdout(io, summary.items);
    return 0;
}

pub fn stripUtf8Bom(raw: []const u8) []const u8 {
    return if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) raw[3..] else raw;
}

pub const TokKind = enum { ident, number, string, decorator, lparen, rparen, lbrace, rbrace, lbracket, rbracket, langle, rangle, colon, semi, comma, eq, minus, plus, pipe, other, eof };

pub const Token = struct {
    kind: TokKind,
    text: []const u8,
    line: u32,
};

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
}

fn isIdentContinue(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

pub fn tokenizeAlloc(allocator: std.mem.Allocator, src_raw: []const u8) ![]Token {
    const src = stripUtf8Bom(src_raw);
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var i: usize = 0;
    var line: u32 = 1;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == 0x0b or c == 0x0c) { i += 1; continue; }
        if (c == '\n') { line += 1; i += 1; continue; }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len) {
                if (src[i] == '\n') line += 1;
                if (src[i] == '*' and src[i + 1] == '/') { i += 2; break; }
                i += 1;
            } else i = src.len;
            continue;
        }
        if (c == '"' or c == '\'') {
            const q = c;
            const start = i;
            const tline = line;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) { if (src[i + 1] == '\n') line += 1; i += 2; continue; }
                if (src[i] == '\n') line += 1;
                if (src[i] == q) { i += 1; break; }
                i += 1;
            }
            try tokens.append(allocator, .{ .kind = .string, .text = src[start..i], .line = tline });
            continue;
        }
        if (c == '`') {
            const start = i;
            const tline = line;
            i += 1;
            var depth: u32 = 0;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) { if (src[i + 1] == '\n') line += 1; i += 2; continue; }
                if (src[i] == '\n') line += 1;
                if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') { depth += 1; i += 2; continue; }
                if (depth > 0) { if (src[i] == '{') depth += 1 else if (src[i] == '}') depth -= 1; i += 1; continue; }
                if (src[i] == '`') { i += 1; break; }
                i += 1;
            }
            try tokens.append(allocator, .{ .kind = .string, .text = src[start..i], .line = tline });
            continue;
        }
        if (c == '@' or isIdentStart(c)) {
            const start = i;
            const tline = line;
            const k: TokKind = if (c == '@') .decorator else .ident;
            i += 1;
            while (i < src.len and isIdentContinue(src[i])) : (i += 1) {}
            try tokens.append(allocator, .{ .kind = k, .text = src[start..i], .line = tline });
            continue;
        }
        if ((c >= '0' and c <= '9') or (c == '.' and i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9')) {
            const start = i;
            const tline = line;
            if (c == '0' and i + 1 < src.len and (src[i + 1] == 'x' or src[i + 1] == 'X' or src[i + 1] == 'b' or src[i + 1] == 'B' or src[i + 1] == 'o' or src[i + 1] == 'O')) {
                i += 2;
                while (i < src.len and (std.ascii.isHex(src[i]) or src[i] == '_')) : (i += 1) {}
            } else {
                while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                if (i < src.len and src[i] == '.') {
                    i += 1;
                    while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                }
                if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                    i += 1;
                    if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                    while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                }
            }
            try tokens.append(allocator, .{ .kind = .number, .text = src[start..i], .line = tline });
            continue;
        }
        const kind: TokKind = switch (c) {
            '(' => .lparen, ')' => .rparen, '{' => .lbrace, '}' => .rbrace,
            '[' => .lbracket, ']' => .rbracket, '<' => .langle, '>' => .rangle,
            ':' => .colon, ';' => .semi, ',' => .comma, '=' => .eq,
            '-' => .minus, '+' => .plus, '|' => .pipe, else => .other,
        };
        try tokens.append(allocator, .{ .kind = kind, .text = src[i .. i + 1], .line = line });
        i += 1;
    }
    try tokens.append(allocator, .{ .kind = .eof, .text = "", .line = line });
    return tokens.toOwnedSlice(allocator);
}

pub fn stripQuotes(raw: []const u8) []const u8 {
    if (raw.len >= 2 and ((raw[0] == '"' and raw[raw.len - 1] == '"') or (raw[0] == '\'' and raw[raw.len - 1] == '\''))) {
        return raw[1 .. raw.len - 1];
    }
    return raw;
}

pub fn sanitizeMemberNameAlloc(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return a.dupe(u8, "variant");
    var buf: std.ArrayList(u8) = .empty;
    for (raw, 0..) |ch, i| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
        try buf.append(a, if (ok) (if (i == 0 and ch >= 'A' and ch <= 'Z') std.ascii.toLower(ch) else ch) else '_');
    }
    if (buf.items[0] >= '0' and buf.items[0] <= '9') try buf.insert(a, 0, 'v');
    return buf.toOwnedSlice(a);
}

pub fn capitalizeAlloc(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return a.dupe(u8, "Variant");
    var buf: std.ArrayList(u8) = .empty;
    var cap = true;
    for (raw) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try buf.append(a, if (cap) std.ascii.toUpper(ch) else ch);
            cap = false;
        } else cap = true;
    }
    if (buf.items.len == 0) return a.dupe(u8, "Variant");
    if (buf.items[0] >= '0' and buf.items[0] <= '9') try buf.insert(a, 0, 'V');
    return buf.toOwnedSlice(a);
}

pub fn parseIntLiteral(raw: []const u8, negative: bool) !i64 {
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (raw) |c| {
        if (c == '_') continue;
        if (len >= buf.len) return error.Overflow;
        buf[len] = c;
        len += 1;
    }
    const mag = std.fmt.parseInt(u64, buf[0..len], 0) catch return error.InvalidLiteral;
    if (negative) {
        if (mag == 9223372036854775808) return std.math.minInt(i64);
        if (mag > 9223372036854775807) return error.Overflow;
        return -@as(i64, @intCast(mag));
    }
    if (mag > 9223372036854775807) return error.Overflow;
    return @intCast(mag);
}
