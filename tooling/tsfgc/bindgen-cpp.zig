// SPDX-License-Identifier: MIT
//! C++20/17 header emitter for `tsfgc bindgen --lang cpp`.
//! Covers full value-plane math/fixed-point (`Vec2f..Mat4f`, `Fx32..Vec3fx`), `FixedArray`,
//! `SmallVec`, `BitSet`, `FixedMap`, `FixedSet`, unboxed `@value` tagged unions with
//! `static_assert` size/align/offsetof checks, `Handle<T>`, `ReadSpan`/`MutSpan`,
//! `--exports`, and `--compartment` sandboxed wrappers.
const std = @import("std");
const bg = @import("bindgen.zig");

const HostType = bg.HostType;
const TypeRef = bg.TypeRef;
const StructDecl = bg.StructDecl;
const TaggedUnionDecl = bg.TaggedUnionDecl;
const DerivedContainer = bg.DerivedContainer;
const ParsedSpec = bg.ParsedSpec;
const CppGenOpts = bg.CppGenOpts;

fn cppFieldDefault(ty: HostType) []const u8 {
    return switch (ty) {
        .bool => "false",
        .u8, .u16, .u32 => "0u",
        .i8, .i16, .i32 => "0",
        .i64 => "0LL",
        .u64 => "0ULL",
        .handle => "{0u, 0u}",
        .f32 => "0.0f",
        .f64 => "0.0",
        .string, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .value_struct, .tagged_union, .vec3f, .vec4f, .quatf, .mat4f, .fx32, .fx64, .vec2fx, .vec3fx => "{}",
        .vec2f => "{0.0f, 0.0f}",
        else => "0",
    };
}

fn appendCppTypeRef(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
    switch (tr.ty) {
        .string => try out.appendSlice(allocator, "std::string_view"),
        .vec2f => try out.appendSlice(allocator, "Vec2f"),
        .handle => try out.appendSlice(allocator, "TsfgResourceHandle"),
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => {
            try out.appendSlice(allocator, "std::array<");
            try appendCppTypeRef(out, allocator, tr.elem.?.*);
            try out.print(allocator, ", {d}>", .{tr.array_len});
        },
        .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const cn = try bg.containerNameAlloc(allocator, tr);
            defer allocator.free(cn);
            try out.appendSlice(allocator, cn);
        },
        .read_span, .read_scratch_span => {
            try out.appendSlice(allocator, "ReadSpan<");
            if (tr.elem) |e| try appendCppTypeRef(out, allocator, e.*) else try out.appendSlice(allocator, "uint8_t");
            try out.append(allocator, '>');
        },
        .mut_span, .scratch_span => {
            try out.appendSlice(allocator, "MutSpan<");
            if (tr.elem) |e| try appendCppTypeRef(out, allocator, e.*) else try out.appendSlice(allocator, "uint8_t");
            try out.append(allocator, '>');
        },
        else => try out.appendSlice(allocator, tr.ty.cTypeName()),
    }
}

fn emitCppMathTypes(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try out.appendSlice(allocator,
        \\#ifndef TSFG_MATH_TYPES_DEFINED
        \\#define TSFG_MATH_TYPES_DEFINED
        \\struct TsfgVec3f { float x = 0.0f; float y = 0.0f; float z = 0.0f; float _pad = 0.0f; };
        \\struct alignas(16) TsfgVec4f { float x = 0.0f; float y = 0.0f; float z = 0.0f; float w = 0.0f; };
        \\struct alignas(16) TsfgQuatf { float x = 0.0f; float y = 0.0f; float z = 0.0f; float w = 1.0f; };
        \\struct alignas(16) TsfgMat4f { TsfgVec4f c0{}; TsfgVec4f c1{}; TsfgVec4f c2{}; TsfgVec4f c3{}; };
        \\struct TsfgFx32 { int32_t raw = 0; };
        \\struct TsfgFx64 { int64_t raw = 0; };
        \\struct TsfgVec2fx { int32_t x = 0; int32_t y = 0; };
        \\struct TsfgVec3fx { int32_t x = 0; int32_t y = 0; int32_t z = 0; };
        \\static_assert(sizeof(TsfgVec3f) == 16u && alignof(TsfgVec3f) == 4u, "TsfgVec3f layout mismatch");
        \\static_assert(sizeof(TsfgVec4f) == 16u && alignof(TsfgVec4f) == 16u, "TsfgVec4f layout mismatch");
        \\static_assert(sizeof(TsfgQuatf) == 16u && alignof(TsfgQuatf) == 16u, "TsfgQuatf layout mismatch");
        \\static_assert(sizeof(TsfgMat4f) == 64u && alignof(TsfgMat4f) == 16u, "TsfgMat4f layout mismatch");
        \\static_assert(sizeof(TsfgFx32) == 4u && alignof(TsfgFx32) == 4u, "TsfgFx32 layout mismatch");
        \\static_assert(sizeof(TsfgFx64) == 8u && alignof(TsfgFx64) == 8u, "TsfgFx64 layout mismatch");
        \\static_assert(sizeof(TsfgVec2fx) == 8u && alignof(TsfgVec2fx) == 4u, "TsfgVec2fx layout mismatch");
        \\static_assert(sizeof(TsfgVec3fx) == 12u && alignof(TsfgVec3fx) == 4u, "TsfgVec3fx layout mismatch");
        \\#endif // TSFG_MATH_TYPES_DEFINED
        \\
        \\
    );
}

fn emitCppDerivedContainer(out: *std.ArrayList(u8), allocator: std.mem.Allocator, dc: *const DerivedContainer) !void {
    try out.print(allocator, "struct {s} {{\n", .{dc.name});
    switch (dc.kind) {
        .small_vec => {
            try out.appendSlice(allocator, "    std::array<");
            try appendCppTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, ", {d}> data{{}};\n    uint32_t len = 0u;\n", .{dc.tr.array_len});
        },
        .bit_set => try out.print(allocator, "    std::array<uint64_t, {d}> words{{}};\n", .{dc.word_count}),
        .fixed_map => {
            try out.appendSlice(allocator, "    std::array<");
            try appendCppTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, ", {d}> keys{{}};\n    std::array<", .{dc.tr.array_len});
            try appendCppTypeRef(out, allocator, dc.tr.val.?.*);
            try out.print(allocator, ", {d}> vals{{}};\n    std::array<uint8_t, {d}> states{{}};\n    uint32_t size = 0u;\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
        .fixed_set => {
            try out.appendSlice(allocator, "    std::array<");
            try appendCppTypeRef(out, allocator, dc.tr.elem.?.*);
            try out.print(allocator, ", {d}> keys{{}};\n    std::array<uint8_t, {d}> states{{}};\n    uint32_t size = 0u;\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
    }
    try out.appendSlice(allocator, "};\n");
    try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ dc.name, dc.byte_size, dc.name });
    try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ dc.name, dc.alignment, dc.name });
    if (dc.kind == .small_vec) try out.print(allocator, "static_assert(offsetof({s}, len) == {d}u, \"{s}.len offset mismatch\");\n", .{ dc.name, dc.len_or_vals_offset, dc.name });
    if (dc.kind == .fixed_map) try out.print(allocator, "static_assert(offsetof({s}, size) == {d}u, \"{s}.size offset mismatch\");\n", .{ dc.name, dc.extra_offset2, dc.name });
    if (dc.kind == .fixed_set) try out.print(allocator, "static_assert(offsetof({s}, size) == {d}u, \"{s}.size offset mismatch\");\n", .{ dc.name, dc.extra_offset, dc.name });
    try out.append(allocator, '\n');
}

fn cppStructIsInlineFlatOrStr(st: *const StructDecl) bool {
    for (st.fields) |f| {
        if (f.is_discriminant_literal) continue;
        if (!f.ty.isFlatFieldType() or f.ty == .handle) return false;
    }
    return true;
}

fn appendCppDecElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, eng_e: []const u8, val_e: []const u8, dst_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f => {
            try out.print(allocator, "{s} = ", .{dst_e});
            try bg.appendValUnboxExpr(out, allocator, tr.ty, val_e, true);
            try out.appendSlice(allocator, ";");
        },
        .handle => try out.print(allocator, "{{ const uint64_t th = tsfg_val_as_u64({s}); {s} = {{static_cast<uint32_t>(th & 0xFFFFFFFFULL), static_cast<uint32_t>(th >> 32)}}; }}", .{ val_e, dst_e }),
        .vec3f => try out.print(allocator, "if ({s}.tag == TSFG_TAG_VEC3F) {{ float tv[4] = {{}}; if (tsfg_rt_vec4_unpack({s}, TSFG_TAG_VEC3F, {s}.tag, {s}.payload, tv)) {s} = {{tv[0], tv[1], tv[2], 0.0f}}; }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec4f, .quatf => try out.print(allocator, "if ({s}.tag == {s}) {{ float tv[4] = {{}}; if (tsfg_rt_vec4_unpack({s}, {s}, {s}.tag, {s}.payload, tv)) {s} = {{tv[0], tv[1], tv[2], tv[3]}}; }}", .{ val_e, tr.ty.valTagName(), eng_e, tr.ty.valTagName(), val_e, val_e, dst_e }),
        .mat4f => try out.print(allocator, "if ({s}.tag == TSFG_TAG_MAT4F) {{ float tm[16]; if (tsfg_rt_mat4_unpack({s}, {s}.tag, {s}.payload, tm)) std::memcpy(&{s}, tm, sizeof(tm)); }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec2fx => try out.print(allocator, "tsfgDec_TsfgVec2fx({s}, {s}, {s});", .{ eng_e, val_e, dst_e }),
        .vec3fx => try out.print(allocator, "tsfgDec_TsfgVec3fx({s}, {s}, {s});", .{ eng_e, val_e, dst_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "tsfgDec_{s}({s}, {s}, {s});", .{ nm, eng_e, val_e, dst_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "tsfgDec_{s}({s}, {s}, {s});", .{ tr.type_name.?, eng_e, val_e, dst_e }),
        else => {},
    }
}

fn appendCppEncElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, eng_e: []const u8, src_e: []const u8, out_slot_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f => {
            try out.print(allocator, "{s} = ", .{out_slot_e});
            try bg.appendValBoxExpr(out, allocator, tr.ty, src_e, true);
            try out.appendSlice(allocator, ";");
        },
        .handle => try out.print(allocator, "{s} = tsfg_val_u64(static_cast<uint64_t>({s}.index) | (static_cast<uint64_t>({s}.generation) << 32));", .{ out_slot_e, src_e, src_e }),
        .vec3f => try out.print(allocator, "{{ TsfgVal tv = tsfg_val_undef(); tv.tag = static_cast<uint16_t>(TSFG_TAG_VEC3F); tv.payload = tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, 0.0f); {s} = tv; }}", .{ eng_e, src_e, src_e, src_e, out_slot_e }),
        .vec4f, .quatf => try out.print(allocator, "{{ TsfgVal tv = tsfg_val_undef(); tv.tag = static_cast<uint16_t>({s}); tv.payload = tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, {s}.w); {s} = tv; }}", .{ tr.ty.valTagName(), eng_e, src_e, src_e, src_e, src_e, out_slot_e }),
        .mat4f => try out.print(allocator, "{{ TsfgVal tv = tsfg_val_undef(); tv.tag = static_cast<uint16_t>(TSFG_TAG_MAT4F); tv.payload = tsfg_rt_mat4_pack({s}, &{s}.c0.x); {s} = tv; }}", .{ eng_e, src_e, out_slot_e }),
        .string => try out.print(allocator, "{{ void* so = tsfg_rt_alloc_string_utf8({s}, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size())); {s} = tsfg_val_string(so); }}", .{ eng_e, src_e, src_e, src_e, out_slot_e }),
        .vec2fx => try out.print(allocator, "tsfgEnc_TsfgVec2fx({s}, {s}, {s});", .{ eng_e, src_e, out_slot_e }),
        .vec3fx => try out.print(allocator, "tsfgEnc_TsfgVec3fx({s}, {s}, {s});", .{ eng_e, src_e, out_slot_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "tsfgEnc_{s}({s}, {s}, {s});", .{ nm, eng_e, src_e, out_slot_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "tsfgEnc_{s}({s}, {s}, {s});", .{ tr.type_name.?, eng_e, src_e, out_slot_e }),
        else => try out.print(allocator, "{s} = tsfg_val_undef();", .{out_slot_e}),
    }
}

fn appendCppTuUnpack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, raw: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "({s} != 0ULL)", .{raw}),
        .u8 => try out.print(allocator, "static_cast<uint8_t>({s})", .{raw}),
        .i8 => try out.print(allocator, "static_cast<int8_t>(static_cast<uint8_t>({s}))", .{raw}),
        .u16 => try out.print(allocator, "static_cast<uint16_t>({s})", .{raw}),
        .i16 => try out.print(allocator, "static_cast<int16_t>(static_cast<uint16_t>({s}))", .{raw}),
        .i32 => try out.print(allocator, "static_cast<int32_t>(static_cast<uint32_t>({s}))", .{raw}),
        .u32 => try out.print(allocator, "static_cast<uint32_t>({s})", .{raw}),
        .f32 => try out.print(allocator, "tsfg_detail_bits_to_f32(static_cast<uint32_t>({s}))", .{raw}),
        .fx32 => try out.print(allocator, "TsfgFx32{{static_cast<int32_t>(static_cast<uint32_t>({s}))}}", .{raw}),
        .i64 => try out.print(allocator, "static_cast<int64_t>({s})", .{raw}),
        .u64 => try out.print(allocator, "{s}", .{raw}),
        .handle => try out.print(allocator, "TsfgResourceHandle{{static_cast<uint32_t>(({s}) & 0xFFFFFFFFULL), static_cast<uint32_t>(({s}) >> 32)}}", .{ raw, raw }),
        .f64 => try out.print(allocator, "tsfg_detail_bits_to_f64({s})", .{raw}),
        .fx64 => try out.print(allocator, "TsfgFx64{{static_cast<int64_t>({s})}}", .{raw}),
        else => try out.appendSlice(allocator, "{}"),
    }
}

fn appendCppTuPack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "({s} ? 1ULL : 0ULL)", .{expr}),
        .u8, .u16, .u32 => try out.print(allocator, "static_cast<uint64_t>({s})", .{expr}),
        .i8, .i16, .i32 => try out.print(allocator, "static_cast<uint64_t>(static_cast<uint32_t>(static_cast<int32_t>({s})))", .{expr}),
        .f32 => try out.print(allocator, "static_cast<uint64_t>(tsfg_detail_canon_f32_bits({s}))", .{expr}),
        .fx32 => try out.print(allocator, "static_cast<uint64_t>(static_cast<uint32_t>({s}.raw))", .{expr}),
        .i64 => try out.print(allocator, "static_cast<uint64_t>({s})", .{expr}),
        .u64 => try out.print(allocator, "{s}", .{expr}),
        .handle => try out.print(allocator, "(static_cast<uint64_t>({s}.index) | (static_cast<uint64_t>({s}.generation) << 32))", .{ expr, expr }),
        .f64 => try out.print(allocator, "tsfg_detail_canon_f64_bits({s})", .{expr}),
        .fx64 => try out.print(allocator, "static_cast<uint64_t>({s}.raw)", .{expr}),
        else => try out.appendSlice(allocator, "0ULL"),
    }
}

fn emitCppMarshalHelpers(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
    try out.appendSlice(allocator, "inline void tsfgSetRefField(TsfgEngineHandle eng, const TsfgVal& pslot, uint32_t fi, const TsfgVal& cslot) {\n    void* o = tsfg_val_as_ptr(pslot); if (!o) return;\n    tsfg_rt_obj_set_scalar(o, 1u + 2u * fi, static_cast<uint64_t>(cslot.tag));\n    tsfg_rt_obj_set_scalar(o, 1u + 2u * fi + 1u, 0ULL);\n    tsfg_rt_obj_set_ref(eng, o, fi, tsfg_val_as_ptr(cslot));\n}\n");
    if (bg.specUsesVecFx(spec, .vec2fx)) {
        try out.appendSlice(allocator, "inline void tsfgDec_TsfgVec2fx(TsfgEngineHandle eng, TsfgVal v, TsfgVec2fx& out) {\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) { void* o = tsfg_val_as_ptr(v); out.x = static_cast<int32_t>(static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 2u))); out.y = static_cast<int32_t>(static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 4u))); } else if (v.tag == TSFG_TAG_U64) { out.x = static_cast<int32_t>(v.payload & 0xffffffffULL); out.y = static_cast<int32_t>(v.payload >> 32); } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }\n}\ninline void tsfgEnc_TsfgVec2fx(TsfgEngineHandle eng, const TsfgVec2fx& src, TsfgVal& out_slot) {\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 5u, 2u); if (!o) { out_slot = tsfg_val_undef(); return; }\n    out_slot = tsfg_val_ref(o); tsfg_rt_obj_set_scalar(o, 1u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 2u, static_cast<uint64_t>(static_cast<uint32_t>(src.x))); tsfg_rt_obj_set_scalar(o, 3u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 4u, static_cast<uint64_t>(static_cast<uint32_t>(src.y)));\n}\n");
    }
    if (bg.specUsesVecFx(spec, .vec3fx)) {
        try out.appendSlice(allocator, "inline void tsfgDec_TsfgVec3fx(TsfgEngineHandle eng, TsfgVal v, TsfgVec3fx& out) {\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) { void* o = tsfg_val_as_ptr(v); out.x = static_cast<int32_t>(static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 2u))); out.y = static_cast<int32_t>(static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 4u))); out.z = static_cast<int32_t>(static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 6u))); } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }\n}\ninline void tsfgEnc_TsfgVec3fx(TsfgEngineHandle eng, const TsfgVec3fx& src, TsfgVal& out_slot) {\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 7u, 3u); if (!o) { out_slot = tsfg_val_undef(); return; }\n    out_slot = tsfg_val_ref(o); tsfg_rt_obj_set_scalar(o, 1u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 2u, static_cast<uint64_t>(static_cast<uint32_t>(src.x))); tsfg_rt_obj_set_scalar(o, 3u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 4u, static_cast<uint64_t>(static_cast<uint32_t>(src.y))); tsfg_rt_obj_set_scalar(o, 5u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 6u, static_cast<uint64_t>(static_cast<uint32_t>(src.z)));\n}\n");
    }
    var fa_arena = std.heap.ArenaAllocator.init(allocator);
    defer fa_arena.deinit();
    const fas = try bg.collectFixedArraysAlloc(allocator, fa_arena.allocator(), spec);
    defer allocator.free(fas);
    for (fas) |fa| {
        var ty_s: std.ArrayList(u8) = .empty;
        defer ty_s.deinit(allocator);
        try appendCppTypeRef(&ty_s, allocator, fa.tr);
        try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    if ((v.tag == TSFG_TAG_ARRAY || v.tag == TSFG_TAG_SPAN) && v.payload != 0) {{ void* a = tsfg_val_as_ptr(v); uint32_t n = tsfg_rt_array_len(a); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ const TsfgVal ev = tsfg_rt_array_get(eng, a, i); ", .{ fa.name, ty_s.items, fa.tr.array_len, fa.tr.array_len });
        try appendCppDecElemStmt(out, allocator, fa.tr.elem.?.*, "eng", "ev", "out[i]");
        try out.appendSlice(allocator, " } } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }\n}\n");
        try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    alignas(8) TsfgVal tmp[2] = {{}}; ::tsfg::ScopedShadowFrame sf(eng, tmp, 2u);\n    void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_array(a);\n    for (uint32_t i = 0u; i < {d}u; ++i) {{ ", .{ fa.name, ty_s.items, fa.tr.array_len });
        try appendCppEncElemStmt(out, allocator, fa.tr.elem.?.*, "eng", "src[i]", "tmp[1]");
        try out.appendSlice(allocator, " if (tmp[0].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[0]), tmp[1]); }\n    out_slot = tmp[0];\n}\n");
    }
    for (spec.derived_containers) |dc| switch (dc.kind) {
        .small_vec => {
            try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); void* a = tsfg_rt_obj_get_ref(o, 0u); if (a) {{ uint32_t n = tsfg_rt_array_len(a); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ const TsfgVal ev = tsfg_rt_array_get(eng, a, i); ", .{ dc.name, dc.name, dc.tr.array_len, dc.tr.array_len });
            try appendCppDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.data[i]");
            try out.print(allocator, " }} }} out.len = static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 4u)); if (out.len > {d}u) out.len = {d}u; }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }}\n}}\n", .{ dc.tr.array_len, dc.tr.array_len });
            try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    alignas(8) TsfgVal tmp[3] = {{}}; ::tsfg::ScopedShadowFrame sf(eng, tmp, 3u);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 5u, 2u); if (!o) {{ out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ out_slot = tmp[0]; return; }} tmp[1] = tsfg_val_array(a);\n    for (uint32_t i = 0u; i < {d}u; ++i) {{ ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendCppEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.data[i]", "tmp[2]");
            try out.appendSlice(allocator, " if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tmp[2]); } tsfgSetRefField(eng, tmp[0], 0u, tmp[1]);\n    if (tmp[0].payload != 0) { void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, 3u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 4u, src.len); } out_slot = tmp[0];\n}\n");
        },
        .bit_set => {
            try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* a = tsfg_rt_obj_get_ref(tsfg_val_as_ptr(v), 0u); if (a) {{ uint32_t n = tsfg_rt_array_len(a); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) out.words[i] = tsfg_val_as_u64(tsfg_rt_array_get(eng, a, i)); }} }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }}\n}}\n", .{ dc.name, dc.name, dc.word_count, dc.word_count });
            try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    alignas(8) TsfgVal tmp[2] = {{}}; ::tsfg::ScopedShadowFrame sf(eng, tmp, 2u);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 3u, 1u); if (!o) {{ out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ out_slot = tmp[0]; return; }} tmp[1] = tsfg_val_array(a);\n    for (uint32_t i = 0u; i < {d}u; ++i) if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tsfg_val_u64(src.words[i]));\n    tsfgSetRefField(eng, tmp[0], 0u, tmp[1]); out_slot = tmp[0];\n}}\n", .{ dc.name, dc.name, dc.word_count });
        },
        .fixed_map => {
            try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); void* a0 = tsfg_rt_obj_get_ref(o, 0u); if (a0) {{ uint32_t n = tsfg_rt_array_len(a0); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ const TsfgVal ev = tsfg_rt_array_get(eng, a0, i); ", .{ dc.name, dc.name, dc.tr.array_len, dc.tr.array_len });
            try appendCppDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.keys[i]");
            try out.print(allocator, " }} }} void* a1 = tsfg_rt_obj_get_ref(o, 1u); if (a1) {{ uint32_t n = tsfg_rt_array_len(a1); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ const TsfgVal ev = tsfg_rt_array_get(eng, a1, i); ", .{ dc.tr.array_len, dc.tr.array_len });
            try appendCppDecElemStmt(out, allocator, dc.tr.val.?.*, "eng", "ev", "out.vals[i]");
            try out.print(allocator, " }} }} void* a2 = tsfg_rt_obj_get_ref(o, 2u); if (a2) tsfg_rt_array_copy_u8(a2, out.states.data(), {d}u); out.size = static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 8u)); }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }}\n}}\n", .{dc.tr.array_len});
            try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    alignas(8) TsfgVal tmp[3] = {{}}; ::tsfg::ScopedShadowFrame sf(eng, tmp, 3u);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 9u, 4u); if (!o) {{ out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    for (uint32_t fi = 0u; fi < 3u; ++fi) {{ void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ out_slot = tmp[0]; return; }} tmp[1] = tsfg_val_array(a); for (uint32_t i = 0u; i < {d}u; ++i) {{ if (fi == 0u) {{ ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendCppEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.keys[i]", "tmp[2]");
            try out.appendSlice(allocator, " } else if (fi == 1u) { ");
            try appendCppEncElemStmt(out, allocator, dc.tr.val.?.*, "eng", "src.vals[i]", "tmp[2]");
            try out.appendSlice(allocator, " } else tmp[2] = tsfg_val_u32(src.states[i]); if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tmp[2]); } tsfgSetRefField(eng, tmp[0], fi, tmp[1]); }\n    if (tmp[0].payload != 0) { void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, 7u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 8u, src.size); } out_slot = tmp[0];\n}\n");
        },
        .fixed_set => {
            try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); void* a0 = tsfg_rt_obj_get_ref(o, 0u); if (a0) {{ uint32_t n = tsfg_rt_array_len(a0); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ const TsfgVal ev = tsfg_rt_array_get(eng, a0, i); ", .{ dc.name, dc.name, dc.tr.array_len, dc.tr.array_len });
            try appendCppDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.keys[i]");
            try out.print(allocator, " }} }} void* a1 = tsfg_rt_obj_get_ref(o, 1u); if (a1) tsfg_rt_array_copy_u8(a1, out.states.data(), {d}u); out.size = static_cast<uint32_t>(tsfg_rt_obj_get_scalar(o, 6u)); }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }}\n}}\n", .{dc.tr.array_len});
            try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    alignas(8) TsfgVal tmp[3] = {{}}; ::tsfg::ScopedShadowFrame sf(eng, tmp, 3u);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 7u, 3u); if (!o) {{ out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    for (uint32_t fi = 0u; fi < 2u; ++fi) {{ void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ out_slot = tmp[0]; return; }} tmp[1] = tsfg_val_array(a); for (uint32_t i = 0u; i < {d}u; ++i) {{ if (fi == 0u) {{ ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendCppEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.keys[i]", "tmp[2]");
            try out.appendSlice(allocator, " } else tmp[2] = tsfg_val_u32(src.states[i]); if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tmp[2]); } tsfgSetRefField(eng, tmp[0], fi, tmp[1]); }\n    if (tmp[0].payload != 0) { void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, 5u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 6u, src.size); } out_slot = tmp[0];\n}\n");
        },
    };
    for (spec.structs) |st| {
        const ms = st.maxSlotCount();
        try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    (void)eng; (void)v; (void)out;\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); (void)o;\n", .{ st.name, st.name });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal or fld.ty == .string) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try bg.appendSanitizedIdent(&fnb, allocator, fld.name);
            const dst = try allocator.print("out.{s}", .{fnb.items});
            defer allocator.free(dst);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            if (tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, "        {{ const uint16_t ct = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(o, {d}u)); void* cp = tsfg_rt_obj_get_ref(o, {d}u); TsfgVal fv = tsfg_val_undef(); fv.tag = cp ? (ct ? ct : {s}) : ct; fv.payload = cp ? static_cast<uint64_t>(reinterpret_cast<uintptr_t>(cp)) : tsfg_rt_obj_get_scalar(o, {d}u); ", .{ 1 + 2 * fld.slot_index, fld.slot_index, if (tr.ty == .fixed_array) "TSFG_TAG_ARRAY" else "TSFG_TAG_REF", 1 + 2 * fld.slot_index + 1 });
            } else try out.print(allocator, "        {{ TsfgVal fv = tsfg_val_undef(); fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(o, {d}u)); fv.payload = tsfg_rt_obj_get_scalar(o, {d}u); ", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
            try appendCppDecElemStmt(out, allocator, tr, "eng", "fv", dst);
            try out.appendSlice(allocator, " }\n");
        }
        if (!st.has_string_field) try out.appendSlice(allocator, "    } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }\n}\n") else try out.appendSlice(allocator, "    }\n}\n");
        try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    (void)eng; (void)src;\n    alignas(8) TsfgVal tmp[2] = {{}}; ::tsfg::ScopedShadowFrame sf(eng, tmp, 2u);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, {d}u, {d}u); if (!o) {{ out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n", .{ st.name, st.name, 1 + 2 * ms, ms });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try bg.appendSanitizedIdent(&fnb, allocator, fld.name);
            const se = try allocator.print("src.{s}", .{fnb.items});
            defer allocator.free(se);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            try out.appendSlice(allocator, "    ");
            try appendCppEncElemStmt(out, allocator, tr, "eng", se, "tmp[1]");
            if (tr.ty == .string or tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, " tsfgSetRefField(eng, tmp[0], {d}u, tmp[1]);\n", .{fld.slot_index});
            } else try out.print(allocator, " if (tmp[0].payload != 0) {{ void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, {d}u, static_cast<uint64_t>(tmp[1].tag)); tsfg_rt_obj_set_scalar(op, {d}u, tmp[1].payload); }}\n", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
        }
        try out.appendSlice(allocator, "    out_slot = tmp[0];\n}\n");
    }
    for (spec.tagged_unions) |*u| {
        var plan = try bg.buildTuPlanAlloc(allocator, spec, u);
        defer plan.deinit(allocator);
        try out.print(allocator, "inline void tsfgDec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}& out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); out.tag = static_cast<{s}>(tsfg_rt_obj_get_scalar(o, 2u)); switch (out.tag) {{\n", .{ u.name, u.name, if (plan.tag_is_u16) "uint16_t" else "uint8_t" });
        for (plan.variants) |vp| {
            const vtd = spec.findStruct(vp.struct_name) orelse continue;
            var mnb: std.ArrayList(u8) = .empty;
            defer mnb.deinit(allocator);
            try bg.appendSanitizedIdent(&mnb, allocator, vp.variant.member_name);
            try out.print(allocator, "        case {d}u: {{\n", .{vp.variant.tag_value});
            for (vp.leaves) |lf| {
                var fnb: std.ArrayList(u8) = .empty;
                defer fnb.deinit(allocator);
                try bg.appendSanitizedIdent(&fnb, allocator, vtd.fields[lf.field_idx].name);
                const raw = try allocator.print("tsfg_rt_obj_get_scalar(o, {d}u)", .{1 + 2 * lf.word_slot + 1});
                defer allocator.free(raw);
                try out.print(allocator, "            out.payload.{s}.{s}{s} = ", .{ mnb.items, fnb.items, lf.leaf_path });
                try appendCppTuUnpack(out, allocator, lf.leaf_ty, raw);
                try out.appendSlice(allocator, ";\n");
            }
            try out.appendSlice(allocator, "            break; }\n");
        }
        try out.appendSlice(allocator, "        default: break; } } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(out)) std::memcpy(&out, bp, sizeof(out)); }\n}\n");
        const nf = 1 + plan.word_count;
        try out.print(allocator, "inline void tsfgEnc_{s}(TsfgEngineHandle eng, const {s}& src, TsfgVal& out_slot) {{\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, {d}u, {d}u); if (!o) {{ out_slot = tsfg_val_undef(); return; }} out_slot = tsfg_val_ref(o);\n    tsfg_rt_obj_set_scalar(o, 1u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(o, 2u, static_cast<uint64_t>(src.tag));\n", .{ u.name, u.name, 1 + 2 * nf, nf });
        for (plan.word_is_u64, 0..) |is64, wi| try out.print(allocator, "    tsfg_rt_obj_set_scalar(o, {d}u, {s}); tsfg_rt_obj_set_scalar(o, {d}u, 0ULL);\n", .{ 1 + 2 * (1 + wi), if (is64) "TSFG_TAG_U64" else "TSFG_TAG_U32", 1 + 2 * (1 + wi) + 1 });
        try out.appendSlice(allocator, "    switch (src.tag) {\n");
        for (plan.variants) |vp| {
            const vtd = spec.findStruct(vp.struct_name) orelse continue;
            var mnb: std.ArrayList(u8) = .empty;
            defer mnb.deinit(allocator);
            try bg.appendSanitizedIdent(&mnb, allocator, vp.variant.member_name);
            try out.print(allocator, "        case {d}u:\n", .{vp.variant.tag_value});
            for (vp.leaves) |lf| {
                var fnb: std.ArrayList(u8) = .empty;
                defer fnb.deinit(allocator);
                try bg.appendSanitizedIdent(&fnb, allocator, vtd.fields[lf.field_idx].name);
                const expr = try allocator.print("src.payload.{s}.{s}{s}", .{ mnb.items, fnb.items, lf.leaf_path });
                defer allocator.free(expr);
                try out.print(allocator, "            tsfg_rt_obj_set_scalar(o, {d}u, ", .{1 + 2 * lf.word_slot + 1});
                try appendCppTuPack(out, allocator, lf.leaf_ty, expr);
                try out.appendSlice(allocator, ");\n");
            }
            try out.appendSlice(allocator, "            break;\n");
        }
        try out.appendSlice(allocator, "        default: break; }\n}\n");
    }
    try out.append(allocator, '\n');
}

fn emitCppTypesTopo(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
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
            try emitCppDerivedContainer(self.out, self.allocator, dc);
            self.states[node] = 2;
        }
        fn visitStruct(self: *const @This(), si: usize) anyerror!void {
            if (self.states[si] != 0) return;
            self.states[si] = 1;
            const st = &self.spec.structs[si];
            for (st.fields) |fld| if (!fld.is_discriminant_literal) try self.visitTypeRef(fld.type_ref orelse .{ .ty = fld.ty });
            try emitCppStruct(self.out, self.allocator, st);
            self.states[si] = 2;
        }
        fn visitUnion(self: *const @This(), ui: usize) anyerror!void {
            const node = self.spec.structs.len + ui;
            if (self.states[node] != 0) return;
            self.states[node] = 1;
            const u = &self.spec.tagged_unions[ui];
            for (u.variants) |v| if (self.findStructIdx(v.struct_name)) |si| try self.visitStruct(si);
            try emitCppTaggedUnion(self.out, self.allocator, u);
            self.states[node] = 2;
        }
    };
    const ctx = Ctx{ .out = out, .allocator = allocator, .spec = spec, .states = states };
    try out.appendSlice(allocator, "// Shared value structs, containers & unboxed tagged unions\n");
    for (0..spec.derived_containers.len) |ci| try ctx.visitContainer(ci);
    for (0..spec.structs.len) |si| try ctx.visitStruct(si);
    for (0..spec.tagged_unions.len) |ui| try ctx.visitUnion(ui);
}

fn emitCppStruct(out: *std.ArrayList(u8), allocator: std.mem.Allocator, st: *const StructDecl) !void {
    try out.print(allocator, "struct {s} {{\n", .{st.name});
    var emitted: usize = 0;
    for (st.fields) |fld| {
        if (fld.is_discriminant_literal) continue;
        try out.appendSlice(allocator, "    ");
        const tr: TypeRef = fld.type_ref orelse .{ .ty = fld.ty };
        try appendCppTypeRef(out, allocator, tr);
        try out.append(allocator, ' ');
        try bg.appendSanitizedIdent(out, allocator, fld.name);
        if (fld.ty == .string or fld.ty == .vec2f or fld.ty.isInlineContainer() or fld.ty.isMathValue() or fld.ty == .value_struct or fld.ty == .tagged_union) {
            try out.print(allocator, "{s};\n", .{cppFieldDefault(fld.ty)});
        } else {
            try out.print(allocator, " = {s};\n", .{cppFieldDefault(fld.ty)});
        }
        emitted += 1;
    }
    if (emitted == 0) try out.appendSlice(allocator, "    uint8_t _empty = 0u;\n");
    try out.appendSlice(allocator, "};\n");
    if (st.needsStaticAssert()) {
        try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ st.name, st.byte_size, st.name });
        try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ st.name, st.alignment, st.name });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var ident: std.ArrayList(u8) = .empty;
            defer ident.deinit(allocator);
            try bg.appendSanitizedIdent(&ident, allocator, fld.name);
            try out.print(allocator, "static_assert(offsetof({s}, {s}) == {d}u, \"{s}.{s} offset mismatch\");\n", .{ st.name, ident.items, fld.byte_offset, st.name, ident.items });
        }
    }
    try out.append(allocator, '\n');
}

fn emitCppTaggedUnion(out: *std.ArrayList(u8), allocator: std.mem.Allocator, u: *const TaggedUnionDecl) !void {
    const tag_ty: []const u8 = if (u.tag_width_bytes == 1) "uint8_t" else "uint16_t";
    try out.print(allocator, "enum class {s}Tag : {s} {{\n", .{ u.name, tag_ty });
    for (u.variants) |v| try out.print(allocator, "    {s} = {d}u,\n", .{ v.tag_name, v.tag_value });
    try out.appendSlice(allocator, "};\n\n");
    try out.print(allocator, "struct {s} {{\n    {s} tag = 0u;\n    union Payload {{\n", .{ u.name, tag_ty });
    if (u.variants.len == 0) {
        try out.appendSlice(allocator, "        uint8_t _empty;\n        Payload() noexcept : _empty(0u) {}\n    } payload{};\n};\n\n");
        return;
    }
    for (u.variants) |v| {
        try out.print(allocator, "        {s} ", .{v.struct_name});
        try bg.appendSanitizedIdent(out, allocator, v.member_name);
        try out.appendSlice(allocator, ";\n");
    }
    try out.appendSlice(allocator, "        Payload() noexcept : ");
    try bg.appendSanitizedIdent(out, allocator, u.variants[0].member_name);
    try out.appendSlice(allocator, "{} {}\n    } payload{};\n};\n");
    try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ u.name, u.byte_size, u.name });
    try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ u.name, u.alignment, u.name });
    try out.print(allocator, "static_assert(offsetof({s}, payload) == {d}u, \"{s} payload offset mismatch\");\n\n", .{ u.name, u.payload_offset, u.name });
}

fn appendCppParamType(out: *std.ArrayList(u8), allocator: std.mem.Allocator, p: bg.ParamDecl) !void {
    const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
    switch (p.ty) {
        .string => try out.appendSlice(allocator, "std::string_view "),
        .vec2f => try out.appendSlice(allocator, "Vec2f "),
        .value_struct, .tagged_union => try out.print(allocator, "const {s}& ", .{p.struct_name.?}),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const cn = try bg.containerNameAlloc(allocator, tr);
            defer allocator.free(cn);
            try out.print(allocator, "const {s}& ", .{cn});
        },
        .read_span, .mut_span, .read_scratch_span, .scratch_span => {
            try appendCppTypeRef(out, allocator, tr);
            try out.append(allocator, ' ');
        },
        else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
    }
}

pub fn generateCppHeaderAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, namespace: ?[]const u8, class_name: ?[]const u8) ![]u8 {
    return generateCppHeaderWithOptionsAlloc(allocator, spec, input_label, .{ .namespace = namespace, .class_name = class_name });
}

pub fn generateCppHeaderWithOptionsAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, opts: CppGenOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const cls = opts.class_name orelse "HostBindings";
    const exp_cls = opts.exports_class orelse "ScriptExports";

    try out.appendSlice(allocator, "// SPDX-License-Identifier: MIT\n");
    try out.print(allocator, "// Auto-generated by `tsfgc bindgen --lang cpp` from {s}. DO NOT EDIT.\n", .{input_label});
    try out.appendSlice(allocator, "#pragma once\n\n#include <array>\n#include <cstddef>\n#include <cstdint>\n#include <cstring>\n#include <string>\n#include <string_view>\n#include <vector>\n\n#include \"tsfg_runtime.h\"\n#include \"tsfg_val_helpers.h\"\n\n");
    if (bg.specUsesHandle(spec)) {
        try out.appendSlice(allocator,
            \\#ifndef TSFG_RUNTIME_H
            \\#ifndef TSFG_RESOURCE_HANDLE_DEFINED
            \\#define TSFG_RESOURCE_HANDLE_DEFINED
            \\typedef struct TsfgResourceHandle { uint32_t index; uint32_t generation; } TsfgResourceHandle;
            \\#endif
            \\#endif
            \\
            \\
        );
    }
    if (bg.specUsesMathExt(spec)) try emitCppMathTypes(&out, allocator);

    var ns_parts: std.ArrayList([]const u8) = .empty;
    defer ns_parts.deinit(allocator);
    if (opts.namespace) |ns_raw| {
        const trimmed = std.mem.trim(u8, ns_raw, " \t:");
        if (trimmed.len > 0) {
            var it = std.mem.splitSequence(u8, trimmed, "::");
            while (it.next()) |seg| if (seg.len > 0) { try ns_parts.append(allocator, seg); try out.print(allocator, "namespace {s} {{\n", .{seg}); };
            try out.append(allocator, '\n');
        }
    }

    if (spec.consts.len > 0) {
        try out.appendSlice(allocator, "// Shared constants\n");
        for (spec.consts) |c| {
            const ty = bg.inferConstType(c);
            try out.print(allocator, "constexpr {s} {s} = ", .{ ty.cTypeName(), c.name });
            try bg.appendConstLiteral(&out, allocator, c, ty);
            try out.appendSlice(allocator, ";\n");
        }
        try out.append(allocator, '\n');
    }

    if (spec.enums.len > 0) {
        try out.appendSlice(allocator, "// Shared enums\n");
        for (spec.enums) |e| {
            try out.print(allocator, "namespace {s} {{\n", .{e.name});
            for (e.members) |m| {
                if (m.raw_value) |rv| {
                    try out.print(allocator, "constexpr int32_t {s} = ", .{m.name});
                    try bg.appendCleanedNumeric(&out, allocator, rv);
                    try out.appendSlice(allocator, ";\n");
                } else try out.print(allocator, "constexpr int32_t {s} = {d};\n", .{ m.name, m.value });
            }
            try out.print(allocator, "}} // namespace {s}\n\n", .{e.name});
        }
    }

    try out.appendSlice(allocator, "using Vec2f = ::TsfgVec2f;\n\nstruct ByteSlice {\n    const uint8_t* data = nullptr;\n    uint32_t len = 0;\n};\n\n");
    if (bg.specUsesSpans(spec)) {
        try out.appendSlice(allocator, "template <typename T> struct ReadSpan { const T* data = nullptr; uint32_t len = 0; };\ntemplate <typename T> struct MutSpan { T* data = nullptr; uint32_t len = 0; };\n\n");
    }

    try emitCppTypesTopo(&out, allocator, spec);
    try emitCppMarshalHelpers(&out, allocator, spec);

    try out.print(allocator, "template <typename Host>\nstruct {s} {{\n    static constexpr uint32_t kFunctionCount = {d}u;\n\n", .{ cls, spec.functions.len });
    try out.appendSlice(allocator,
        \\    struct StringArg {
        \\        char stack_buf[256]; std::string heap_buf; std::string_view view;
        \\        void decodeObj(void* s) {
        \\            if (!s) { view = {}; return; }
        \\            const size_t need = tsfg_rt_string_copy_utf8_lossy(s, reinterpret_cast<uint8_t*>(stack_buf), sizeof(stack_buf));
        \\            if (need <= sizeof(stack_buf)) view = {stack_buf, need};
        \\            else { heap_buf.resize(need); tsfg_rt_string_copy_utf8_lossy(s, reinterpret_cast<uint8_t*>(heap_buf.data()), need); view = {heap_buf.data(), need}; }
        \\        }
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            if (!args || idx >= argc || args[idx].tag != TSFG_TAG_STRING || args[idx].payload == 0) { view = {}; return; }
        \\            decodeObj(tsfg_val_as_ptr(args[idx]));
        \\        }
        \\    };
        \\    struct ByteArrayArg {
        \\        uint8_t stack_buf[4096]; std::vector<uint8_t> heap_buf; ByteSlice slice{};
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            slice = {nullptr, 0u};
        \\            if (!args || idx >= argc || (args[idx].tag != TSFG_TAG_ARRAY && args[idx].tag != TSFG_TAG_SPAN) || args[idx].payload == 0) return;
        \\            void* arr = tsfg_val_as_ptr(args[idx]); if (!arr) return;
        \\            uint32_t dl = 0u; const uint8_t* direct = tsfg_rt_byte_array_data(arr, &dl);
        \\            if (direct) { slice = {direct, dl}; return; }
        \\            const size_t total = tsfg_rt_array_copy_u8(arr, stack_buf, sizeof(stack_buf));
        \\            if (total == 0) return;
        \\            if (total <= sizeof(stack_buf)) slice = {stack_buf, static_cast<uint32_t>(total)};
        \\            else { heap_buf.resize(total); tsfg_rt_array_copy_u8(arr, heap_buf.data(), total); slice = {heap_buf.data(), static_cast<uint32_t>(total)}; }
        \\        }
        \\    };
        \\    static ByteSlice decodeScratchSpan(TsfgEngineHandle eng, const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\        if (!args || idx >= argc || args[idx].tag != TSFG_TAG_SCRATCH_SPAN) return {nullptr, 0u};
        \\        uint32_t len = 0u; const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[idx].payload, &len);
        \\        return ptr ? ByteSlice{ptr, len} : ByteSlice{nullptr, 0u};
        \\    }
        \\
        \\
    );

    for (spec.functions) |f| try emitCppTrampoline(&out, allocator, spec, f);

    try out.appendSlice(allocator, "    static bool registerAll(TsfgEngineHandle eng) {\n        if (!eng) return false;\n");
    for (spec.functions) |f| {
        try out.print(allocator, "        if (tsfg_rt_register_host_fn(eng, \"{s}\", &trampoline_", .{f.name});
        try bg.appendSanitizedIdent(&out, allocator, f.name);
        try out.appendSlice(allocator, ") != 0) return false;\n");
    }
    try out.appendSlice(allocator, "        return true;\n    }\n};\n");

    const emit_comp = spec.shouldEmitCompartment(opts.emit_compartment);
    if (opts.emit_exports) try emitCppExports(&out, allocator, spec, exp_cls, opts.exports_prefix, false);
    if (emit_comp) {
        const comp_cls = try allocator.print("{s}Compartment", .{exp_cls});
        defer allocator.free(comp_cls);
        try emitCppExports(&out, allocator, spec, comp_cls, opts.exports_prefix, true);
    }

    if (ns_parts.items.len > 0) {
        try out.append(allocator, '\n');
        var idx = ns_parts.items.len;
        while (idx > 0) { idx -= 1; try out.print(allocator, "}} // namespace {s}\n", .{ns_parts.items[idx]}); }
    }
    return out.toOwnedSlice(allocator);
}

fn emitCppTrampoline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, f: bg.FnDecl) !void {
    try out.appendSlice(allocator, "    static int32_t trampoline_");
    try bg.appendSanitizedIdent(out, allocator, f.name);
    try out.appendSlice(allocator, "(TsfgEngineHandle eng, void* env_obj, const TsfgVal* args, uint32_t argc, TsfgVal* out_val) {\n        (void)env_obj; (void)args; (void)argc;\n        Host* host = static_cast<Host*>(tsfg_engine_get_user_data(eng));\n        if (!host) { if (out_val) *out_val = tsfg_val_undef(); tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE); return TSFG_TRAP_INVALID_HANDLE; }\n");

    var has_scratch = false;
    var span_count: usize = 0;
    for (f.params) |p| switch (p.ty) {
        .read_span, .mut_span, .read_scratch_span, .scratch_span => span_count += 1,
        else => {},
    };
    if (span_count > 0) {
        try out.print(allocator, "        alignas(8) TsfgVal tsfg__span_slots[{d}] = {{}};\n        ::tsfg::ScopedShadowFrame tsfg__span_sf(eng, tsfg__span_slots, {d}u);\n", .{ span_count, span_count });
    }
    var cur_span_slot: usize = 0;
    for (f.params, 0..) |p, idx| {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
        switch (p.ty) {
            .bool => try out.print(allocator, "        const bool p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_bool(args[{d}]) : false;\n", .{ idx, idx, idx }),
            .u8 => try out.print(allocator, "        const uint8_t p{d} = static_cast<uint8_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
            .i8 => try out.print(allocator, "        const int8_t p{d} = static_cast<int8_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
            .u16 => try out.print(allocator, "        const uint16_t p{d} = static_cast<uint16_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
            .i16 => try out.print(allocator, "        const int16_t p{d} = static_cast<int16_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
            .i32 => try out.print(allocator, "        const int32_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0;\n", .{ idx, idx, idx }),
            .u32 => try out.print(allocator, "        const uint32_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
            .i64 => try out.print(allocator, "        const int64_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_i64(args[{d}]) : 0;\n", .{ idx, idx, idx }),
            .u64, .handle => try out.print(allocator, "        const uint64_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_u64(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
            .fx32 => try out.print(allocator, "        const TsfgFx32 p{d}{{(args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0}};\n", .{ idx, idx, idx }),
            .fx64 => try out.print(allocator, "        const TsfgFx64 p{d}{{(args != nullptr && argc > {d}u) ? tsfg_val_as_i64(args[{d}]) : 0}};\n", .{ idx, idx, idx }),
            .f32 => try out.print(allocator, "        const float p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_f32(args[{d}]) : 0.0f;\n", .{ idx, idx, idx }),
            .f64 => try out.print(allocator, "        const double p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_f64(args[{d}]) : 0.0;\n", .{ idx, idx, idx }),
            .vec2f => try out.print(allocator, "        const Vec2f p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_vec2f(args[{d}]) : Vec2f{{0.0f, 0.0f}};\n", .{ idx, idx, idx }),
            .vec3f => try out.print(allocator, "        TsfgVec3f p{d}{{}}; if (args && argc > {d}u && args[{d}].tag == TSFG_TAG_VEC3F) {{ float xyzw[4] = {{}}; if (tsfg_rt_vec4_unpack(eng, TSFG_TAG_VEC3F, args[{d}].tag, args[{d}].payload, xyzw)) p{d} = {{xyzw[0], xyzw[1], xyzw[2], 0.0f}}; }}\n", .{ idx, idx, idx, idx, idx, idx }),
            .vec4f, .quatf => try out.print(allocator, "        {s} p{d}{{}}; if (args && argc > {d}u && args[{d}].tag == {s}) {{ float xyzw[4] = {{}}; if (tsfg_rt_vec4_unpack(eng, {s}, args[{d}].tag, args[{d}].payload, xyzw)) p{d} = {{xyzw[0], xyzw[1], xyzw[2], xyzw[3]}}; }}\n", .{ p.ty.cTypeName(), idx, idx, idx, p.ty.valTagName(), p.ty.valTagName(), idx, idx, idx }),
            .mat4f => try out.print(allocator, "        TsfgMat4f p{d}{{}}; if (args && argc > {d}u && args[{d}].tag == TSFG_TAG_MAT4F) {{ float m16[16]; if (tsfg_rt_mat4_unpack(eng, args[{d}].tag, args[{d}].payload, m16)) std::memcpy(&p{d}, m16, sizeof(m16)); }}\n", .{ idx, idx, idx, idx, idx, idx }),
            .vec2fx => try out.print(allocator, "        TsfgVec2fx p{d}{{}}; if (args && argc > {d}u) tsfgDec_TsfgVec2fx(eng, args[{d}], p{d});\n", .{ idx, idx, idx, idx }),
            .vec3fx => try out.print(allocator, "        TsfgVec3fx p{d}{{}}; if (args && argc > {d}u) tsfgDec_TsfgVec3fx(eng, args[{d}], p{d});\n", .{ idx, idx, idx, idx }),
            .string => try out.print(allocator, "        StringArg p{d}_buf; p{d}_buf.decode(args, argc, {d}u);\n", .{ idx, idx, idx }),
            .arr_u8 => try out.print(allocator, "        ByteArrayArg p{d}_buf; p{d}_buf.decode(args, argc, {d}u);\n", .{ idx, idx, idx }),
            .scratch_span_u8, .read_scratch_span_u8 => { has_scratch = true; try out.print(allocator, "        const ByteSlice p{d} = decodeScratchSpan(eng, args, argc, {d}u);\n", .{ idx, idx }); },
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                has_scratch = true;
                const ss = cur_span_slot;
                cur_span_slot += 1;
                const elem_tr = tr.elem.?.*;
                var et: std.ArrayList(u8) = .empty;
                defer et.deinit(allocator);
                try appendCppTypeRef(&et, allocator, elem_tr);
                const is_ro = p.ty == .read_span or p.ty == .read_scratch_span;
                const pin_decl = if (is_ro) try allocator.dupe(u8, "\n") else try allocator.print(" bool p{d}_pinned = false;\n", .{idx});
                defer allocator.free(pin_decl);
                const pin_set = if (is_ro) try allocator.dupe(u8, "") else try allocator.print(" p{d}_pinned = true;", .{idx});
                defer allocator.free(pin_set);
                try out.print(allocator,
                    "        {[st]s}<{[et]s}> p{[i]d}{{}}; std::vector<{[et]s}> p{[i]d}_vec;{[pin_decl]s}        if (args && argc > {[i]d}u && args[{[i]d}].tag == TSFG_TAG_SPAN && args[{[i]d}].payload != 0) {{\n            tsfg__span_slots[{[ss]d}] = args[{[i]d}];{[pin_set]s}\n            const uint32_t slen = tsfg_rt_span_len(eng, tsfg_val_as_ptr(tsfg__span_slots[{[ss]d}])); p{[i]d}_vec.resize(slen);\n            for (uint32_t si = 0u; si < slen; ++si) {{ const TsfgVal ev = tsfg_rt_span_get_unchecked(eng, tsfg_val_as_ptr(tsfg__span_slots[{[ss]d}]), si); ",
                    .{ .st = if (is_ro) "ReadSpan" else "MutSpan", .et = et.items, .i = idx, .ss = ss, .pin_decl = pin_decl, .pin_set = pin_set },
                );
                const vec_e = try allocator.print("p{d}_vec[si]", .{idx});
                defer allocator.free(vec_e);
                try appendCppDecElemStmt(out, allocator, elem_tr, "eng", "ev", vec_e);
                try out.print(allocator, " }}\n            p{d} = {{p{d}_vec.data(), slen}};\n        }} else if (args && argc > {d}u && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &bl); if (bp && (bl % sizeof({s})) == 0u && (reinterpret_cast<uintptr_t>(bp) % alignof({s})) == 0u) p{d} = {{reinterpret_cast<{s}{s}*>(const_cast<uint8_t*>(bp)), bl / static_cast<uint32_t>(sizeof({s}))}}; }}\n", .{ idx, idx, idx, idx, idx, et.items, et.items, idx, if (is_ro) "const " else "", et.items, et.items });
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.print(allocator, "        void* p{d} = (args && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : nullptr;\n", .{ idx, idx, idx, idx, idx }),
            .value_struct => {
                const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                try out.print(allocator, "        {s} p{d}{{}};\n", .{ st.name, idx });
                if (cppStructIsInlineFlatOrStr(st)) {
                    for (st.fields, 0..) |fld, fi| if (fld.ty == .string) try out.print(allocator, "        StringArg p{d}_f{d}_str;\n", .{ idx, fi });
                    try out.print(allocator, "        if (args && argc > {d}u && args[{d}].tag == TSFG_TAG_REF && args[{d}].payload != 0) {{\n            void* po = tsfg_val_as_ptr(args[{d}]);\n            if (po) {{\n", .{ idx, idx, idx, idx });
                    for (st.fields, 0..) |fld, fi| {
                        if (fld.is_discriminant_literal) continue;
                        if (fld.ty == .string) {
                            try out.print(allocator, "                p{d}_f{d}_str.decodeObj(tsfg_rt_obj_get_ref(po, {d}u)); p{d}.", .{ idx, fi, fld.slot_index, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.print(allocator, " = p{d}_f{d}_str.view;\n", .{ idx, fi });
                        } else if (fld.ty.isFlatFieldType()) {
                            try out.print(allocator, "                {{ TsfgVal fv = tsfg_val_undef(); fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(po, {d}u)); fv.payload = tsfg_rt_obj_get_scalar(po, {d}u); p{d}.", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.appendSlice(allocator, " = ");
                            try bg.appendValUnboxExpr(out, allocator, fld.ty, "fv", true);
                            try out.appendSlice(allocator, "; }\n");
                        }
                    }
                    try out.appendSlice(allocator, "            }\n        }\n");
                } else {
                    for (st.fields, 0..) |fld, fi| if (fld.ty == .string) {
                        try out.print(allocator, "        StringArg p{[i]d}_f{[f]d}_str; if (args && argc > {[i]d}u && args[{[i]d}].tag == TSFG_TAG_REF && args[{[i]d}].payload != 0) {{ p{[i]d}_f{[f]d}_str.decodeObj(tsfg_rt_obj_get_ref(tsfg_val_as_ptr(args[{[i]d}]), {[sl]d}u)); p{[i]d}.", .{ .i = idx, .f = fi, .sl = fld.slot_index });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, " = p{d}_f{d}_str.view; }}\n", .{ idx, fi });
                    };
                    try out.print(allocator, "        if (args && argc > {d}u) tsfgDec_{s}(eng, args[{d}], p{d});\n", .{ idx, st.name, idx, idx });
                }
            },
            .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                const tn = if (p.ty == .tagged_union) try allocator.dupe(u8, p.struct_name.?) else try bg.containerNameAlloc(allocator, tr);
                defer allocator.free(tn);
                try out.print(allocator, "        {s} p{d}{{}}; if (args && argc > {d}u) tsfgDec_{s}(eng, args[{d}], p{d});\n", .{ tn, idx, idx, tn, idx, idx });
            },
            .void => {},
        }
    }
    if (has_scratch) try out.appendSlice(allocator, "        if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) { if (out_val) *out_val = tsfg_val_undef(); return tsfg_rt_get_trap(eng); }\n");

    const call_pfx = switch (f.ret) {
        .void => "        ",
        .string => "        const std::string ret = ",
        .vec2f => "        const Vec2f ret = ",
        .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => "        void* ret = ",
        .scratch_span_u8, .read_scratch_span_u8, .read_span, .mut_span, .read_scratch_span, .scratch_span, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .tagged_union => "        const uint64_t ret = ",
        else => null,
    };
    if (call_pfx) |cp| try out.appendSlice(allocator, cp) else try out.print(allocator, "        const {s} ret = ", .{f.ret.cTypeName()});
    try out.appendSlice(allocator, "host->");
    try bg.appendSanitizedIdent(out, allocator, f.name);
    try out.append(allocator, '(');
    for (f.params, 0..) |p, idx| {
        if (idx > 0) try out.appendSlice(allocator, ", ");
        if (p.ty == .string) try out.print(allocator, "p{d}_buf.view", .{idx}) else if (p.ty == .arr_u8) try out.print(allocator, "p{d}_buf.slice", .{idx}) else try out.print(allocator, "p{d}", .{idx});
    }
    try out.appendSlice(allocator, ");\n");
    var wb_span_slot: usize = 0;
    for (f.params, 0..) |p, idx| switch (p.ty) {
        .read_span, .read_scratch_span => wb_span_slot += 1,
        .mut_span, .scratch_span => {
            const ss = wb_span_slot;
            wb_span_slot += 1;
            const tr = p.type_ref orelse TypeRef{ .ty = p.ty };
            try out.print(allocator, "        if (p{d}_pinned && tsfg__span_slots[{d}].payload != 0 && tsfg_rt_span_is_mutable(eng, tsfg_val_as_ptr(tsfg__span_slots[{d}])) != 0) {{\n            alignas(8) TsfgVal wb_slot[1] = {{}}; ::tsfg::ScopedShadowFrame wb_sf(eng, wb_slot, 1u);\n            for (uint32_t wi = 0u; wi < static_cast<uint32_t>(p{d}_vec.size()); ++wi) {{ ", .{ idx, ss, ss, idx });
            const wb_e = try allocator.print("p{d}_vec[wi]", .{idx});
            defer allocator.free(wb_e);
            try appendCppEncElemStmt(out, allocator, tr.elem.?.*, "eng", wb_e, "wb_slot[0]");
            try out.print(allocator, " if (tsfg__span_slots[{[ss]d}].payload != 0) tsfg_rt_span_set_unchecked(eng, tsfg_val_as_ptr(tsfg__span_slots[{[ss]d}]), wi, wb_slot[0]); }}\n        }}\n", .{ .ss = ss });
        },
        else => {},
    };

    switch (f.ret) {
        .void => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_undef();\n"),
        .bool => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_bool(ret);\n"),
        .u8, .u16 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(static_cast<uint32_t>(ret));\n"),
        .i8, .i16 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(static_cast<int32_t>(ret));\n"),
        .i32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(ret);\n"),
        .u32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(ret);\n"),
        .i64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i64(ret);\n"),
        .u64, .handle => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u64(ret);\n"),
        .fx32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(ret.raw);\n"),
        .fx64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i64(ret.raw);\n"),
        .f32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_f32(ret);\n"),
        .f64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_f64(ret);\n"),
        .vec2f => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_vec2f(ret.x, ret.y);\n"),
        .vec2fx => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u64(static_cast<uint64_t>(static_cast<uint32_t>(ret.x)) | (static_cast<uint64_t>(static_cast<uint32_t>(ret.y)) << 32));\n"),
        .vec3f => try out.appendSlice(allocator, "        if (out_val) { TsfgVal rv = tsfg_val_undef(); rv.tag = static_cast<uint16_t>(TSFG_TAG_VEC3F); rv.payload = tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, 0.0f); *out_val = rv; }\n"),
        .vec4f, .quatf => try out.print(allocator, "        if (out_val) {{ TsfgVal rv = tsfg_val_undef(); rv.tag = static_cast<uint16_t>({s}); rv.payload = tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, ret.w); *out_val = rv; }}\n", .{f.ret.valTagName()}),
        .mat4f => try out.appendSlice(allocator, "        if (out_val) { TsfgVal rv = tsfg_val_undef(); rv.tag = static_cast<uint16_t>(TSFG_TAG_MAT4F); rv.payload = tsfg_rt_mat4_pack(eng, &ret.c0.x); *out_val = rv; }\n"),
        .vec3fx => try out.appendSlice(allocator, "        if (out_val) { const uint64_t h = tsfg_rt_scratch_alloc_span_h(eng, 0u, static_cast<uint32_t>(sizeof(ret)), 1u); uint32_t bl = 0u; uint8_t* dst = const_cast<uint8_t*>(tsfg_rt_scratch_span_bytes(eng, h, &bl)); if (dst && bl >= sizeof(ret)) std::memcpy(dst, &ret, sizeof(ret)); *out_val = tsfg_val_scratch_span(h); }\n"),
        .string => try out.appendSlice(allocator, "        void* ret_str = tsfg_rt_alloc_string_utf8(eng, reinterpret_cast<const uint8_t*>(ret.data()), static_cast<uint32_t>(ret.size()));\n        if (out_val) *out_val = tsfg_val_string(ret_str);\n"),
        .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.appendSlice(allocator, "        if (out_val) *out_val = ret ? tsfg_val_array(ret) : tsfg_val_null();\n"),
        .value_struct => try out.appendSlice(allocator, "        if (out_val) *out_val = ret ? tsfg_val_ref(ret) : tsfg_val_null();\n"),
        else => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_scratch_span(ret);\n"),
    }
    try out.appendSlice(allocator, "        return tsfg_rt_get_trap(eng);\n    }\n\n");
}

fn emitCppExports(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, exp_cls: []const u8, exports_prefix: ?[]const u8, is_comp: bool) !void {
    var filtered: std.ArrayList(bg.FnDecl) = .empty;
    defer filtered.deinit(allocator);
    for (spec.exports) |ex| if (bg.matchesExportFilter(ex.name, exports_prefix)) try filtered.append(allocator, ex);

    try out.print(allocator, "\nstruct {s} {{\n    static constexpr uint32_t kExportCount = {d}u;\n    static constexpr uint32_t kInvalidFn = 0xFFFFFFFFu;\n\n", .{ exp_cls, filtered.items.len });
    if (is_comp) try out.appendSlice(allocator, "    TsfgCompartmentHandle comp = nullptr;\n");
    try out.appendSlice(allocator, "    TsfgEngineHandle eng = nullptr;\n    TsfgModuleHandle mod = nullptr;\n    uint32_t bound_count = 0u;\n    int32_t last_status = 0;\n");
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    uint32_t fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, " = kInvalidFn;\n");
    }
    if (is_comp) {
        try out.appendSlice(allocator, "\n    bool bind(TsfgCompartmentHandle c, TsfgEngineHandle e, TsfgModuleHandle m) noexcept {\n        this->comp = c; this->eng = e; this->mod = m; this->bound_count = 0u; this->last_status = 0;\n");
    } else {
        try out.appendSlice(allocator, "\n    bool bind(TsfgEngineHandle e, TsfgModuleHandle m) noexcept {\n        this->eng = e; this->mod = m; this->bound_count = 0u; this->last_status = 0;\n");
    }
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "        this->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, " = kInvalidFn;\n");
    }
    try out.print(allocator, "        if ({s}!m) return false;\n", .{if (is_comp) "!c || " else "!e || "});
    if (filtered.items.len > 0) {
        if (is_comp) {
            for (filtered.items, 0..) |ex, fi| {
                try out.appendSlice(allocator, "        this->fn_");
                try bg.appendSanitizedIdent(out, allocator, ex.name);
                try out.print(allocator, " = {d}u; ++this->bound_count;\n", .{fi});
            }
        } else {
            try out.appendSlice(allocator, "        uint32_t idx = 0u;\n");
            for (filtered.items) |ex| {
                try out.print(allocator, "        if (tsfg_module_find_export(m, \"{s}\", &idx) == 0) {{ this->fn_", .{ex.name});
                try bg.appendSanitizedIdent(out, allocator, ex.name);
                try out.appendSlice(allocator, " = idx; ++this->bound_count; }\n");
            }
        }
    }
    try out.appendSlice(allocator, "        return kExportCount == 0u || this->bound_count > 0u;\n    }\n");
    if (is_comp) {
        try out.appendSlice(allocator, "    bool bindAll(TsfgCompartmentHandle c, TsfgEngineHandle e, TsfgModuleHandle m) noexcept { return bind(c, e, m) && this->bound_count == kExportCount; }\n");
        try out.appendSlice(allocator, "    bool isTripped() const noexcept { return !this->comp || tsfg_compartment_is_tripped(this->comp) != 0; }\n");
        try out.appendSlice(allocator, "    void reset() noexcept { (void)bind(nullptr, nullptr, nullptr); }\n");
    } else {
        try out.appendSlice(allocator, "    bool bindAll(TsfgEngineHandle e, TsfgModuleHandle m) noexcept { return bind(e, m) && this->bound_count == kExportCount; }\n");
        try out.appendSlice(allocator, "    void reset() noexcept { (void)bind(nullptr, nullptr); }\n");
    }
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    bool has_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, "() const noexcept { return this->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, " != kInvalidFn; }\n");
    }

    var any_str = false;
    for (filtered.items) |ex| if (ex.ret == .string) { any_str = true; break; };
    if (any_str) {
        try out.appendSlice(allocator,
            \\    static std::string decodeReturnString(TsfgVal v) {
            \\        if (v.tag != TSFG_TAG_STRING || v.payload == 0) return {};
            \\        void* s = tsfg_val_as_ptr(v); if (!s) return {};
            \\        char sbuf[256]; const size_t need = tsfg_rt_string_copy_utf8_lossy(s, reinterpret_cast<uint8_t*>(sbuf), sizeof(sbuf));
            \\        if (need <= sizeof(sbuf)) return std::string(sbuf, need);
            \\        std::string res(need, '\0'); tsfg_rt_string_copy_utf8_lossy(s, reinterpret_cast<uint8_t*>(res.data()), need); return res;
            \\    }
            \\
        );
    }

    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "\n    ");
        switch (ex.ret) {
            .void => try out.appendSlice(allocator, "void "),
            .string => try out.appendSlice(allocator, "std::string "),
            .vec2f => try out.appendSlice(allocator, "Vec2f "),
            .value_struct, .tagged_union => try out.print(allocator, "{s} ", .{ex.ret_struct_name.?}),
            .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                const cn = try bg.containerNameAlloc(allocator, ex.ret_type_ref.?);
                defer allocator.free(cn);
                try out.print(allocator, "{s} ", .{cn});
            },
            else => try out.print(allocator, "{s} ", .{ex.ret.cTypeName()}),
        }
        try bg.appendSanitizedExportMethodName(out, allocator, ex.name);
        try out.append(allocator, '(');
        for (ex.params, 0..) |p, idx| { if (idx > 0) try out.appendSlice(allocator, ", "); try appendCppParamType(out, allocator, p); try bg.appendSanitizedIdent(out, allocator, p.name); }
        try out.appendSlice(allocator, ") {\n");

        const def_ret: []const u8 = switch (ex.ret) {
            .void => "return;",
            .bool => "return false;",
            .u8, .u16, .u32 => "return 0u;",
            .i8, .i16, .i32 => "return 0;",
            .i64 => "return 0LL;",
            .u64 => "return 0ULL;",
            .f32 => "return 0.0f;",
            .f64 => "return 0.0;",
            .vec2f => "return Vec2f{0.0f, 0.0f};",
            .string => "return std::string();",
            else => "return {};",
        };
        try out.print(allocator, "        if ({s}!this->mod || this->fn_", .{if (is_comp) "!this->comp || " else "!this->eng || "});
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.print(allocator, " == kInvalidFn) {{ this->last_status = -1; {s} }}\n", .{def_ret});
        if (is_comp) try out.print(allocator, "        if (tsfg_compartment_is_tripped(this->comp)) {{ this->last_status = TSFG_TRAP_CAPABILITY_DENIED; {s} }}\n", .{def_ret});

        if (!is_comp and ex.canUseFastEvalI32()) {
            try out.print(allocator, "        int32_t tsfg__i32_out = 0; this->last_status = {s}({s}this->mod, this->fn_", .{ if (is_comp) "tsfg_compartment_call_i32" else "tsfg_module_eval_i32", if (is_comp) "this->comp, " else "" });
            try bg.appendSanitizedIdent(out, allocator, ex.name);
            if (ex.params.len >= 1) { try out.appendSlice(allocator, ", static_cast<int32_t>("); try bg.appendSanitizedIdent(out, allocator, ex.params[0].name); try out.append(allocator, ')'); } else try out.appendSlice(allocator, ", 0");
            if (ex.params.len >= 2) { try out.appendSlice(allocator, ", static_cast<int32_t>("); try bg.appendSanitizedIdent(out, allocator, ex.params[1].name); try out.append(allocator, ')'); } else try out.appendSlice(allocator, ", 0");
            try out.appendSlice(allocator, ", &tsfg__i32_out);\n");
            if (ex.ret == .bool) try out.print(allocator, "        if (this->last_status != 0) {s}\n        return tsfg__i32_out != 0;\n    }}\n", .{def_ret}) else if (ex.ret == .u32) try out.print(allocator, "        if (this->last_status != 0) {s}\n        return static_cast<uint32_t>(tsfg__i32_out);\n    }}\n", .{def_ret}) else if (ex.ret != .void) try out.print(allocator, "        if (this->last_status != 0) {s}\n        return static_cast<{s}>(tsfg__i32_out);\n    }}\n", .{ def_ret, ex.ret.cTypeName() }) else try out.appendSlice(allocator, "    }\n");
            continue;
        }

        var has_managed = false;
        for (ex.params) |p| {
            if (p.ty == .string or p.ty == .value_struct or p.ty.isInlineContainer() or p.ty == .tagged_union or p.ty == .vec2fx or p.ty == .vec3fx) has_managed = true;
        }
        if (ex.params.len > 0) {
            try out.print(allocator, "        alignas(8) TsfgVal tsfg__args[{d}] = {{}};\n", .{ex.params.len});
            if (has_managed) try out.print(allocator, "        if (this->eng) tsfg_rt_clear_trap_if_idle(this->eng);\n        bool tsfg__alloc_err = false;\n        ::tsfg::ScopedShadowFrame tsfg__sf(this->eng, tsfg__args, {d}u);\n", .{ex.params.len});
            for (ex.params, 0..) |p, idx| {
                var pnb: std.ArrayList(u8) = .empty;
                defer pnb.deinit(allocator);
                try bg.appendSanitizedIdent(&pnb, allocator, p.name);
                const pn = pnb.items;
                const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
                switch (p.ty) {
                    .string => try out.print(allocator, "        {{ void* so = this->eng ? tsfg_rt_alloc_string_utf8(this->eng, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size())) : nullptr; if (!so) tsfg__alloc_err = true; tsfg__args[{d}] = tsfg_val_string(so); }}\n", .{ pn, pn, pn, idx }),
                    .vec3f => try out.print(allocator, "        if (this->eng) {{ tsfg__args[{d}].tag = static_cast<uint16_t>(TSFG_TAG_VEC3F); tsfg__args[{d}].payload = tsfg_rt_vec4_pack(this->eng, {s}.x, {s}.y, {s}.z, 0.0f); }}\n", .{ idx, idx, pn, pn, pn }),
                    .vec4f, .quatf => try out.print(allocator, "        if (this->eng) {{ tsfg__args[{d}].tag = static_cast<uint16_t>({s}); tsfg__args[{d}].payload = tsfg_rt_vec4_pack(this->eng, {s}.x, {s}.y, {s}.z, {s}.w); }}\n", .{ idx, p.ty.valTagName(), idx, pn, pn, pn, pn }),
                    .mat4f => try out.print(allocator, "        if (this->eng) {{ tsfg__args[{d}].tag = static_cast<uint16_t>(TSFG_TAG_MAT4F); tsfg__args[{d}].payload = tsfg_rt_mat4_pack(this->eng, &{s}.c0.x); }}\n", .{ idx, idx, pn }),
                    .value_struct => {
                        const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                        if (cppStructIsInlineFlatOrStr(st)) {
                            try out.print(allocator, "        if (this->eng) {{\n            void* tsfg__obj = tsfg_rt_alloc_obj(this->eng, 1ULL, {d}u, {d}u);\n            if (!tsfg__obj) tsfg__alloc_err = true;\n            tsfg__args[{d}] = tsfg_val_ref(tsfg__obj);\n            if (tsfg__obj) {{\n", .{ 1 + 2 * st.fields.len, st.fields.len, idx });
                            for (st.fields) |fld| {
                                var fnb: std.ArrayList(u8) = .empty;
                                defer fnb.deinit(allocator);
                                try bg.appendSanitizedIdent(&fnb, allocator, fld.name);
                                const fe = try allocator.print("{s}.{s}", .{ pn, fnb.items });
                                defer allocator.free(fe);
                                if (fld.ty == .string) {
                                    try out.print(allocator, "                {{ void* so = tsfg_rt_alloc_string_utf8(this->eng, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size())); if (!so) tsfg__alloc_err = true; tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]); tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(so ? TSFG_TAG_STRING : TSFG_TAG_NULL)); tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(reinterpret_cast<uintptr_t>(so))); tsfg_rt_obj_set_ref(this->eng, tsfg__obj, {d}u, so); }}\n", .{ fe, fe, fe, idx, 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1, fld.slot_index });
                                } else {
                                    try out.appendSlice(allocator, "                { const TsfgVal fv = ");
                                    try bg.appendValBoxExpr(out, allocator, fld.ty, fe, true);
                                    try out.print(allocator, "; tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]); tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(fv.tag)); tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, fv.payload); }}\n", .{ idx, 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
                                }
                            }
                            try out.appendSlice(allocator, "            }\n        }\n");
                        } else {
                            try out.print(allocator, "        if (this->eng) tsfgEnc_{s}(this->eng, {s}, tsfg__args[{d}]);\n", .{ st.name, pn, idx });
                        }
                    },
                    .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                        const tn = if (p.ty == .tagged_union) try allocator.dupe(u8, p.struct_name.?) else try bg.containerNameAlloc(allocator, tr);
                        defer allocator.free(tn);
                        try out.print(allocator, "        if (this->eng) tsfgEnc_{s}(this->eng, {s}, tsfg__args[{d}]);\n", .{ tn, pn, idx });
                    },
                    .vec2fx => try out.print(allocator, "        if (this->eng) tsfgEnc_TsfgVec2fx(this->eng, {s}, tsfg__args[{d}]);\n", .{ pn, idx }),
                    .vec3fx => try out.print(allocator, "        if (this->eng) tsfgEnc_TsfgVec3fx(this->eng, {s}, tsfg__args[{d}]);\n", .{ pn, idx }),
                    else => { try out.print(allocator, "        tsfg__args[{d}] = ", .{idx}); try bg.appendValBoxExpr(out, allocator, p.ty, pn, true); try out.appendSlice(allocator, ";\n"); },
                }
            }
            if (has_managed) try out.print(allocator, "        if (this->eng) {{ const int32_t tr = tsfg_rt_get_trap(this->eng); if (tsfg__alloc_err || tr != TSFG_TRAP_NONE) {{ this->last_status = (tr == TSFG_TRAP_OOM) ? 3 : 2; {s} }} }}\n", .{def_ret});
        }
        try out.appendSlice(allocator, "        TsfgVal tsfg__ret = tsfg_val_undef();\n");
        const call_args = if (ex.params.len > 0) "tsfg__args" else "nullptr";
        if (is_comp) {
            try out.print(allocator, "        this->last_status = tsfg_compartment_call(this->comp, this->mod, \"{s}\", {s}, {d}u, &tsfg__ret);\n", .{ ex.name, call_args, ex.params.len });
        } else {
            try out.print(allocator, "        this->last_status = tsfg_module_call_idx(this->mod, this->fn_", .{});
            try bg.appendSanitizedIdent(out, allocator, ex.name);
            try out.print(allocator, ", {s}, {d}u, &tsfg__ret);\n", .{ call_args, ex.params.len });
        }
        switch (ex.ret) {
            .void => {},
            .string => try out.appendSlice(allocator, "        if (this->last_status != 0) return {};\n        return decodeReturnString(tsfg__ret);\n"),
            .vec3f => try out.appendSlice(allocator, "        TsfgVec3f out_r{}; if (this->last_status == 0 && this->eng) { float xyzw[4] = {}; if (tsfg_rt_vec4_unpack(this->eng, TSFG_TAG_VEC3F, tsfg__ret.tag, tsfg__ret.payload, xyzw)) out_r = {xyzw[0], xyzw[1], xyzw[2], 0.0f}; }"),
            .vec4f, .quatf => try out.print(allocator, "        {s} out_r{{}}; if (this->last_status == 0 && this->eng) {{ float xyzw[4] = {{}}; if (tsfg_rt_vec4_unpack(this->eng, {s}, tsfg__ret.tag, tsfg__ret.payload, xyzw)) out_r = {{xyzw[0], xyzw[1], xyzw[2], xyzw[3]}}; }}", .{ ex.ret.cTypeName(), ex.ret.valTagName() }),
            .mat4f => try out.appendSlice(allocator, "        TsfgMat4f out_r{}; if (this->last_status == 0 && this->eng) { float m16[16]; if (tsfg_rt_mat4_unpack(this->eng, tsfg__ret.tag, tsfg__ret.payload, m16)) std::memcpy(&out_r, m16, sizeof(m16)); }"),
            .vec2fx => try out.appendSlice(allocator, "        TsfgVec2fx out_r{}; if (this->last_status == 0 && this->eng) tsfgDec_TsfgVec2fx(this->eng, tsfg__ret, out_r);\n"),
            .value_struct => {
                const st = spec.findStruct(ex.ret_struct_name.?) orelse unreachable;
                try out.print(allocator, "        {s} out_s{{}}; if (this->last_status == 0) {{\n", .{st.name});
                if (cppStructIsInlineFlatOrStr(st) and !st.has_string_field) {
                    try out.appendSlice(allocator, "            if (tsfg__ret.tag == TSFG_TAG_REF && tsfg__ret.payload != 0) { void* tsfg__ret_obj = tsfg_val_as_ptr(tsfg__ret); if (tsfg__ret_obj) {\n");
                    for (st.fields) |fld| {
                        try out.print(allocator, "                {{ TsfgVal fv = tsfg_val_undef(); fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u)); fv.payload = tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u); out_s.", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, " = ");
                        try bg.appendValUnboxExpr(out, allocator, fld.ty, "fv", true);
                        try out.appendSlice(allocator, "; }\n");
                    }
                    try out.appendSlice(allocator, "            } }\n");
                } else {
                    try out.print(allocator, "            if (this->eng) tsfgDec_{s}(this->eng, tsfg__ret, out_s);\n", .{st.name});
                }
                try out.appendSlice(allocator, "        }\n");
            },
            .tagged_union => try out.print(allocator, "        {s} out_s{{}}; if (this->last_status == 0 && this->eng) tsfgDec_{s}(this->eng, tsfg__ret, out_s);\n", .{ ex.ret_struct_name.?, ex.ret_struct_name.? }),
            .vec3fx => try out.appendSlice(allocator, "        TsfgVec3fx out_s{}; if (this->last_status == 0 && this->eng) tsfgDec_TsfgVec3fx(this->eng, tsfg__ret, out_s);\n"),
            .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                const cn = try bg.formatTypeRefIdentAlloc(allocator, ex.ret_type_ref.?);
                defer allocator.free(cn);
                try out.print(allocator, "        {s} out_s{{}}; if (this->last_status == 0 && this->eng) tsfgDec_{s}(this->eng, tsfg__ret, out_s);\n", .{ cn, cn });
            },
            else => {
                try out.print(allocator, "        if (this->last_status != 0) {{ {s} }}\n", .{def_ret});
            },
        }
        switch (ex.ret) {
            .void, .string => {},
            .vec3f, .vec4f, .quatf, .mat4f, .vec2fx => try out.appendSlice(allocator, "        return out_r;\n"),
            .value_struct, .tagged_union, .vec3fx, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => try out.appendSlice(allocator, "        return out_s;\n"),
            else => { try out.appendSlice(allocator, "        return "); try bg.appendValUnboxExpr(out, allocator, ex.ret, "tsfg__ret", true); try out.appendSlice(allocator, ";\n"); },
        }
        try out.appendSlice(allocator, "    }\n");
    }
    try out.appendSlice(allocator, "};\n");
}

test "bindgen-cpp emits std::array, tagged union payload, and static_assert snapshot" {
    const alloc = std.testing.allocator;
    const src =
        \\@value
        \\export class VecBag { weights: FixedArray<f32, 4>; grid: FixedArray<FixedArray<u8, 2>, 3>; }
        \\@value
        \\export class Circle { readonly kind: "circle"; radius: f32; }
        \\@value
        \\export class Box { readonly kind: "box"; w: f32; h: f32; }
        \\export type Shape = Circle | Box;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const cpp = try generateCppHeaderAlloc(alloc, &spec, "shapes.ts", "game::geom", "GeomHost");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "#include <array>") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "std::array<float, 4> weights{};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "std::array<std::array<uint8_t, 2>, 3> grid{};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(VecBag) == 24u, \"VecBag size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(alignof(VecBag) == 4u, \"VecBag align mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "enum class ShapeTag : uint8_t {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(Shape) == 12u, \"Shape size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(offsetof(Shape, payload) == 4u, \"Shape payload offset mismatch\");") != null);
}

test "bindgen-parser parses FixedArray<T, N>, @value class, and inline tagged unions" {
    const alloc = std.testing.allocator;
    const src =
        \\@value export class Circle { readonly kind: "circle"; radius: f32 = 1.0; }
        \\@value export class Box { readonly kind: "box"; half: FixedArray<f32, 2>; flags: FixedArray<FixedArray<u8, 4>, 2>; }
        \\export type Shape = Circle | Box;
        \\export type InlineEvt = | { kind: "hit"; target: Handle<Entity>; damage: i32; } | { kind: "miss"; };
        \\export type BadUnion = { a: i32 } | null;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    try std.testing.expectEqual(@as(usize, 2), spec.tagged_unions.len);
    const shape = spec.findTaggedUnion("Shape").?;
    try std.testing.expectEqual(@as(usize, 20), shape.byte_size);
    const evt = spec.findTaggedUnion("InlineEvt").?;
    try std.testing.expectEqual(@as(usize, 16), evt.byte_size);
}

test "bindgen handles definite-assignment fields and nominal interface discriminated unions" {
    const alloc = std.testing.allocator;
    const src =
        \\export interface HitCircle { readonly kind: "circle"; readonly radius: f32; }
        \\export interface HitBox { readonly kind: "box"; readonly weights!: FixedArray<f32, 8>; }
        \\export type HitShape = HitCircle | HitBox;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const cpp = try generateCppHeaderAlloc(alloc, &spec, "abi_value_types.ts", "hit", "HitHost");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(HitBox) == 32u, \"HitBox size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(HitShape) == 36u, \"HitShape size mismatch\");") != null);
    const c_hdr = try bg.generateCHeaderAlloc(alloc, &spec, "abi_value_types.ts", "hit");
    defer alloc.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(HitBox) == 32u, \"HitBox size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(HitShape) == 36u, \"HitShape size mismatch\");") != null);
}

test "bindgen emits TsfgResourceHandle 16B/4B layout, nested tagged union DFS order, and numeric tag discriminants" {
    const alloc = std.testing.allocator;
    const src =
        \\@value export class HandleEvt { readonly tag: 0; target: Handle<Entity>; damage: i32; }
        \\@value export class EmptyEvt { readonly tag: 1; }
        \\export type InnerEvt = HandleEvt | EmptyEvt;
        \\@value export class WrappedA { readonly tag: 10; inner: InnerEvt; }
        \\@value export class WrappedB { readonly tag: 11; code: u32; }
        \\export type OuterEvt = WrappedA | WrappedB;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const inner = spec.findTaggedUnion("InnerEvt").?;
    try std.testing.expectEqual(@as(usize, 16), inner.byte_size);
    const cpp = try generateCppHeaderAlloc(alloc, &spec, "nested.ts", "evt", "EvtHost");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "TsfgResourceHandle target = {0u, 0u};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "struct InnerEvt {").? < std.mem.indexOf(u8, cpp, "struct WrappedA {").?);
    const c_hdr = try bg.generateCHeaderAlloc(alloc, &spec, "nested.ts", "evt");
    defer alloc.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "TsfgResourceHandle target;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "typedef struct InnerEvt {") != null and std.mem.indexOf(u8, c_hdr, "typedef struct InnerEvt {").? < std.mem.indexOf(u8, c_hdr, "typedef struct WrappedA {").?);
}

test "bindgen-cpp guards empty tagged union and uses RAII ScopedShadowFrame for span params" {
    const alloc = std.testing.allocator;
    const src =
        \\declare function touch_spans(a: ReadSpan<f32>, b: Span<i32>): void;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const cpp = try generateCppHeaderAlloc(alloc, &spec, "spans.ts", "sp", "SpHost");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "::tsfg::ScopedShadowFrame tsfg__span_sf(eng, tsfg__span_slots, 2u);") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_pop_shadow_frame(eng, &p0_sf)") == null);
    var empty_u = bg.TaggedUnionDecl{ .name = "EmptyU", .variants = &.{}, .tag_width_bytes = 1, .payload_offset = 1, .payload_size = 1, .payload_align = 1, .byte_size = 2, .alignment = 1 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try emitCppTaggedUnion(&buf, alloc, &empty_u);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "Payload() noexcept : _empty(0u) {}") != null);
}
