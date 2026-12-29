// SPDX-License-Identifier: MIT
//! C11/C99 header emitter for `tsfgc bindgen --lang c`.
//! Covers full value-plane math/fixed-point (`Vec2f..Mat4f`, `Fx32..Vec3fx`), `FixedArray`,
//! `SmallVec`, `BitSet`, `FixedMap`, `FixedSet`, unboxed `@value` tagged unions with
//! `_Static_assert` size/align/offsetof checks, `Handle<T>`, `ReadSpan`/`Span`, host vtable,
//! `--exports`, and `--compartment` sandboxed wrappers.
const std = @import("std");
const bg = @import("bindgen.zig");

const TypeRef = bg.TypeRef;
const StructDecl = bg.StructDecl;
const TaggedUnionDecl = bg.TaggedUnionDecl;
const DerivedContainer = bg.DerivedContainer;
const ParsedSpec = bg.ParsedSpec;
const CGenOpts = bg.CGenOpts;

fn cStructIsInlineFlatOrStr(st: *const StructDecl) bool {
    for (st.fields) |f| {
        if (f.is_discriminant_literal) continue;
        if (!f.ty.isFlatFieldType() or f.ty == .handle) return false;
    }
    return true;
}

fn appendCDecElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, snake: []const u8, tr: TypeRef, eng_e: []const u8, val_e: []const u8, dst_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f => {
            try out.print(allocator, "{s} = ", .{dst_e});
            try bg.appendValUnboxExpr(out, allocator, tr.ty, val_e, false);
            try out.appendSlice(allocator, ";");
        },
        .handle => try out.print(allocator, "{{ uint64_t th = tsfg_val_as_u64({s}); {s}.index = (uint32_t)(th & 0xFFFFFFFFULL); {s}.generation = (uint32_t)(th >> 32); }}", .{ val_e, dst_e, dst_e }),
        .vec3f => try out.print(allocator, "if ({s}.tag == TSFG_TAG_VEC3F) {{ float tv[4] = {{0}}; if (tsfg_rt_vec4_unpack({s}, TSFG_TAG_VEC3F, {s}.tag, {s}.payload, tv)) {{ {s}.x = tv[0]; {s}.y = tv[1]; {s}.z = tv[2]; }} }}", .{ val_e, eng_e, val_e, val_e, dst_e, dst_e, dst_e }),
        .vec4f, .quatf => try out.print(allocator, "if ({s}.tag == {s}) {{ float tv[4] = {{0}}; if (tsfg_rt_vec4_unpack({s}, {s}, {s}.tag, {s}.payload, tv)) {{ {s}.x = tv[0]; {s}.y = tv[1]; {s}.z = tv[2]; {s}.w = tv[3]; }} }}", .{ val_e, tr.ty.valTagName(), eng_e, tr.ty.valTagName(), val_e, val_e, dst_e, dst_e, dst_e, dst_e }),
        .mat4f => try out.print(allocator, "if ({s}.tag == TSFG_TAG_MAT4F) {{ float tm[16]; if (tsfg_rt_mat4_unpack({s}, {s}.tag, {s}.payload, tm)) memcpy(&{s}, tm, sizeof(tm)); }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec2fx => try out.print(allocator, "{s}_dec_TsfgVec2fx({s}, {s}, &{s});", .{ snake, eng_e, val_e, dst_e }),
        .vec3fx => try out.print(allocator, "{s}_dec_TsfgVec3fx({s}, {s}, &{s});", .{ snake, eng_e, val_e, dst_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "{s}_dec_{s}({s}, {s}, &{s});", .{ snake, nm, eng_e, val_e, dst_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "{s}_dec_{s}({s}, {s}, &{s});", .{ snake, tr.type_name.?, eng_e, val_e, dst_e }),
        else => {},
    }
}

fn appendCEncElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, snake: []const u8, tr: TypeRef, eng_e: []const u8, src_e: []const u8, out_slot_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f => {
            try out.print(allocator, "*{s} = ", .{out_slot_e});
            try bg.appendValBoxExpr(out, allocator, tr.ty, src_e, false);
            try out.appendSlice(allocator, ";");
        },
        .handle => try out.print(allocator, "*({s}) = tsfg_val_u64((uint64_t){s}.index | ((uint64_t){s}.generation << 32));", .{ out_slot_e, src_e, src_e }),
        .vec3f => try out.print(allocator, "{{ TsfgVal tv = tsfg_val_undef(); tv.tag = (uint16_t)TSFG_TAG_VEC3F; tv.payload = tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, 0.0f); *{s} = tv; }}", .{ eng_e, src_e, src_e, src_e, out_slot_e }),
        .vec4f, .quatf => try out.print(allocator, "{{ TsfgVal tv = tsfg_val_undef(); tv.tag = (uint16_t){s}; tv.payload = tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, {s}.w); *{s} = tv; }}", .{ tr.ty.valTagName(), eng_e, src_e, src_e, src_e, src_e, out_slot_e }),
        .mat4f => try out.print(allocator, "{{ TsfgVal tv = tsfg_val_undef(); tv.tag = (uint16_t)TSFG_TAG_MAT4F; tv.payload = tsfg_rt_mat4_pack({s}, &{s}.c0.x); *{s} = tv; }}", .{ eng_e, src_e, out_slot_e }),
        .string => try out.print(allocator, "{{ void* so = tsfg_rt_alloc_string_utf8({s}, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len); *{s} = tsfg_val_string(so); }}", .{ eng_e, src_e, src_e, src_e, out_slot_e }),
        .vec2fx => try out.print(allocator, "{s}_enc_TsfgVec2fx({s}, &{s}, {s});", .{ snake, eng_e, src_e, out_slot_e }),
        .vec3fx => try out.print(allocator, "{s}_enc_TsfgVec3fx({s}, &{s}, {s});", .{ snake, eng_e, src_e, out_slot_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "{s}_enc_{s}({s}, &{s}, {s});", .{ snake, nm, eng_e, src_e, out_slot_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "{s}_enc_{s}({s}, &{s}, {s});", .{ snake, tr.type_name.?, eng_e, src_e, out_slot_e }),
        else => try out.print(allocator, "*{s} = tsfg_val_undef();", .{out_slot_e}),
    }
}

fn appendCTuUnpack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: bg.HostType, raw: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "({s} != 0ULL)", .{raw}),
        .u8 => try out.print(allocator, "(uint8_t)({s})", .{raw}),
        .i8 => try out.print(allocator, "(int8_t)(uint8_t)({s})", .{raw}),
        .u16 => try out.print(allocator, "(uint16_t)({s})", .{raw}),
        .i16 => try out.print(allocator, "(int16_t)(uint16_t)({s})", .{raw}),
        .i32 => try out.print(allocator, "(int32_t)(uint32_t)({s})", .{raw}),
        .u32 => try out.print(allocator, "(uint32_t)({s})", .{raw}),
        .f32 => try out.print(allocator, "tsfg_detail_bits_to_f32((uint32_t)({s}))", .{raw}),
        .fx32 => try out.print(allocator, "((TsfgFx32){{ (int32_t)(uint32_t)({s}) }})", .{raw}),
        .i64 => try out.print(allocator, "(int64_t)({s})", .{raw}),
        .u64 => try out.print(allocator, "({s})", .{raw}),
        .handle => try out.print(allocator, "((TsfgResourceHandle){{ (uint32_t)(({s}) & 0xFFFFFFFFULL), (uint32_t)(({s}) >> 32) }})", .{ raw, raw }),
        .f64 => try out.print(allocator, "tsfg_detail_bits_to_f64({s})", .{raw}),
        .fx64 => try out.print(allocator, "((TsfgFx64){{ (int64_t)({s}) }})", .{raw}),
        else => try out.appendSlice(allocator, "0"),
    }
}

fn appendCTuPack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: bg.HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "({s} ? 1ULL : 0ULL)", .{expr}),
        .u8, .u16, .u32 => try out.print(allocator, "(uint64_t)({s})", .{expr}),
        .i8, .i16, .i32 => try out.print(allocator, "(uint64_t)(uint32_t)(int32_t)({s})", .{expr}),
        .f32 => try out.print(allocator, "(uint64_t)tsfg_detail_canon_f32_bits({s})", .{expr}),
        .fx32 => try out.print(allocator, "(uint64_t)(uint32_t)({s}.raw)", .{expr}),
        .i64 => try out.print(allocator, "(uint64_t)({s})", .{expr}),
        .u64 => try out.print(allocator, "({s})", .{expr}),
        .handle => try out.print(allocator, "((uint64_t){s}.index | ((uint64_t){s}.generation << 32))", .{ expr, expr }),
        .f64 => try out.print(allocator, "tsfg_detail_canon_f64_bits({s})", .{expr}),
        .fx64 => try out.print(allocator, "(uint64_t)({s}.raw)", .{expr}),
        else => try out.appendSlice(allocator, "0ULL"),
    }
}

fn emitCMarshalHelpers(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, snake: []const u8, pascal: []const u8) !void {
    try out.print(allocator, "static inline void {s}_set_ref_field(TsfgEngineHandle eng, const TsfgVal* pslot, uint32_t fi, const TsfgVal* cslot) {{\n    void* o = tsfg_val_as_ptr(*pslot); if (!o) return;\n    tsfg_rt_obj_set_scalar(o, 1u + 2u * fi, (uint64_t)cslot->tag);\n    tsfg_rt_obj_set_scalar(o, 1u + 2u * fi + 1u, 0ULL);\n    tsfg_rt_obj_set_ref(eng, o, fi, tsfg_val_as_ptr(*cslot));\n}}\n", .{snake});
    if (bg.specUsesVecFx(spec, .vec2fx)) {
        try out.print(allocator, "static inline void {s}_dec_TsfgVec2fx(TsfgEngineHandle eng, TsfgVal v, TsfgVec2fx* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); out->x = (int32_t)(uint32_t)tsfg_rt_obj_get_scalar(o, 2u); out->y = (int32_t)(uint32_t)tsfg_rt_obj_get_scalar(o, 4u); }} else if (v.tag == TSFG_TAG_U64) {{ out->x = (int32_t)(v.payload & 0xffffffffULL); out->y = (int32_t)(v.payload >> 32); }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }}\n}}\nstatic inline void {s}_enc_TsfgVec2fx(TsfgEngineHandle eng, const TsfgVec2fx* src, TsfgVal* out_slot) {{\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 5u, 2u); if (!o) {{ *out_slot = tsfg_val_undef(); return; }}\n    *out_slot = tsfg_val_ref(o); tsfg_rt_obj_set_scalar(o, 1u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 2u, (uint64_t)(uint32_t)src->x); tsfg_rt_obj_set_scalar(o, 3u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 4u, (uint64_t)(uint32_t)src->y);\n}}\n", .{ snake, snake });
    }
    if (bg.specUsesVecFx(spec, .vec3fx)) {
        try out.print(allocator, "static inline void {s}_dec_TsfgVec3fx(TsfgEngineHandle eng, TsfgVal v, TsfgVec3fx* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); out->x = (int32_t)(uint32_t)tsfg_rt_obj_get_scalar(o, 2u); out->y = (int32_t)(uint32_t)tsfg_rt_obj_get_scalar(o, 4u); out->z = (int32_t)(uint32_t)tsfg_rt_obj_get_scalar(o, 6u); }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }}\n}}\nstatic inline void {s}_enc_TsfgVec3fx(TsfgEngineHandle eng, const TsfgVec3fx* src, TsfgVal* out_slot) {{\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 7u, 3u); if (!o) {{ *out_slot = tsfg_val_undef(); return; }}\n    *out_slot = tsfg_val_ref(o); tsfg_rt_obj_set_scalar(o, 1u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 2u, (uint64_t)(uint32_t)src->x); tsfg_rt_obj_set_scalar(o, 3u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 4u, (uint64_t)(uint32_t)src->y); tsfg_rt_obj_set_scalar(o, 5u, TSFG_TAG_I32); tsfg_rt_obj_set_scalar(o, 6u, (uint64_t)(uint32_t)src->z);\n}}\n", .{ snake, snake });
    }
    var fa_arena = std.heap.ArenaAllocator.init(allocator);
    defer fa_arena.deinit();
    const fas = try bg.collectFixedArraysAlloc(allocator, fa_arena.allocator(), spec);
    defer allocator.free(fas);
    for (fas) |fa| {
        var eb: std.ArrayList(u8) = .empty;
        defer eb.deinit(allocator);
        try appendCFieldBaseType(&eb, allocator, fa.tr.elem.?.*, pascal);
        var dims: std.ArrayList(u8) = .empty;
        defer dims.deinit(allocator);
        try appendCArrayDims(&dims, allocator, fa.tr.elem.?.*);
        try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s} (*out)[{d}]{s}) {{\n    if ((v.tag == TSFG_TAG_ARRAY || v.tag == TSFG_TAG_SPAN) && v.payload != 0) {{ void* a = tsfg_val_as_ptr(v); uint32_t n = tsfg_rt_array_len(a); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ TsfgVal ev = tsfg_rt_array_get(eng, a, i); ", .{ snake, fa.name, eb.items, fa.tr.array_len, dims.items, fa.tr.array_len, fa.tr.array_len });
        try appendCDecElemStmt(out, allocator, snake, fa.tr.elem.?.*, "eng", "ev", "(*out)[i]");
        try out.appendSlice(allocator, " } } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }\n}\n");
        try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s} (*src)[{d}]{s}, TsfgVal* out_slot) {{\n    TsfgVal tmp[2] = {{ tsfg_val_undef(), tsfg_val_undef() }}; TsfgAotShadowFrame sf = {{ 0u, 0u, 0u, (uint8_t*)tmp, sizeof(tmp), NULL }}; tsfg_rt_push_shadow_frame(eng, &sf);\n    void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ tsfg_rt_pop_shadow_frame(eng, &sf); *out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_array(a);\n    for (uint32_t i = 0u; i < {d}u; ++i) {{ ", .{ snake, fa.name, eb.items, fa.tr.array_len, dims.items, fa.tr.array_len });
        try appendCEncElemStmt(out, allocator, snake, fa.tr.elem.?.*, "eng", "(*src)[i]", "&tmp[1]");
        try out.appendSlice(allocator, " if (tmp[0].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[0]), tmp[1]); }\n    *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf);\n}\n");
    }
    for (spec.derived_containers) |dc| switch (dc.kind) {
        .small_vec => {
            try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); void* a = tsfg_rt_obj_get_ref(o, 0u); if (a) {{ uint32_t n = tsfg_rt_array_len(a); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ TsfgVal ev = tsfg_rt_array_get(eng, a, i); ", .{ snake, dc.name, dc.name, dc.tr.array_len, dc.tr.array_len });
            try appendCDecElemStmt(out, allocator, snake, dc.tr.elem.?.*, "eng", "ev", "out->data[i]");
            try out.print(allocator, " }} }} out->len = (uint32_t)tsfg_rt_obj_get_scalar(o, 4u); if (out->len > {d}u) out->len = {d}u; }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }}\n}}\n", .{ dc.tr.array_len, dc.tr.array_len });
            try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s}* src, TsfgVal* out_slot) {{\n    TsfgVal tmp[3] = {{ tsfg_val_undef(), tsfg_val_undef(), tsfg_val_undef() }}; TsfgAotShadowFrame sf = {{ 0u, 0u, 0u, (uint8_t*)tmp, sizeof(tmp), NULL }}; tsfg_rt_push_shadow_frame(eng, &sf);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 5u, 2u); if (!o) {{ tsfg_rt_pop_shadow_frame(eng, &sf); *out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf); return; }} tmp[1] = tsfg_val_array(a);\n    for (uint32_t i = 0u; i < {d}u; ++i) {{ ", .{ snake, dc.name, dc.name, dc.tr.array_len });
            try appendCEncElemStmt(out, allocator, snake, dc.tr.elem.?.*, "eng", "src->data[i]", "&tmp[2]");
            try out.print(allocator, " if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tmp[2]); }} {s}_set_ref_field(eng, &tmp[0], 0u, &tmp[1]);\n    if (tmp[0].payload != 0) {{ void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, 3u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 4u, src->len); }} *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf);\n}}\n", .{snake});
        },
        .bit_set => {
            try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* a = tsfg_rt_obj_get_ref(tsfg_val_as_ptr(v), 0u); if (a) {{ uint32_t n = tsfg_rt_array_len(a); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) out->words[i] = tsfg_val_as_u64(tsfg_rt_array_get(eng, a, i)); }} }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }}\n}}\n", .{ snake, dc.name, dc.name, dc.word_count, dc.word_count });
            try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s}* src, TsfgVal* out_slot) {{\n    TsfgVal tmp[2] = {{ tsfg_val_undef(), tsfg_val_undef() }}; TsfgAotShadowFrame sf = {{ 0u, 0u, 0u, (uint8_t*)tmp, sizeof(tmp), NULL }}; tsfg_rt_push_shadow_frame(eng, &sf);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 3u, 1u); if (!o) {{ tsfg_rt_pop_shadow_frame(eng, &sf); *out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf); return; }} tmp[1] = tsfg_val_array(a);\n    for (uint32_t i = 0u; i < {d}u; ++i) if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tsfg_val_u64(src->words[i]));\n    {s}_set_ref_field(eng, &tmp[0], 0u, &tmp[1]); *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf);\n}}\n", .{ snake, dc.name, dc.name, dc.word_count, snake });
        },
        .fixed_map => {
            try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); void* a0 = tsfg_rt_obj_get_ref(o, 0u); if (a0) {{ uint32_t n = tsfg_rt_array_len(a0); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ TsfgVal ev = tsfg_rt_array_get(eng, a0, i); ", .{ snake, dc.name, dc.name, dc.tr.array_len, dc.tr.array_len });
            try appendCDecElemStmt(out, allocator, snake, dc.tr.elem.?.*, "eng", "ev", "out->keys[i]");
            try out.print(allocator, " }} }} void* a1 = tsfg_rt_obj_get_ref(o, 1u); if (a1) {{ uint32_t n = tsfg_rt_array_len(a1); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ TsfgVal ev = tsfg_rt_array_get(eng, a1, i); ", .{ dc.tr.array_len, dc.tr.array_len });
            try appendCDecElemStmt(out, allocator, snake, dc.tr.val.?.*, "eng", "ev", "out->vals[i]");
            try out.print(allocator, " }} }} void* a2 = tsfg_rt_obj_get_ref(o, 2u); if (a2) tsfg_rt_array_copy_u8(a2, out->states, {d}u); out->size = (uint32_t)tsfg_rt_obj_get_scalar(o, 8u); }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }}\n}}\n", .{dc.tr.array_len});
            try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s}* src, TsfgVal* out_slot) {{\n    TsfgVal tmp[3] = {{ tsfg_val_undef(), tsfg_val_undef(), tsfg_val_undef() }}; TsfgAotShadowFrame sf = {{ 0u, 0u, 0u, (uint8_t*)tmp, sizeof(tmp), NULL }}; tsfg_rt_push_shadow_frame(eng, &sf);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 9u, 4u); if (!o) {{ tsfg_rt_pop_shadow_frame(eng, &sf); *out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    for (uint32_t fi = 0u; fi < 3u; ++fi) {{ void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf); return; }} tmp[1] = tsfg_val_array(a); for (uint32_t i = 0u; i < {d}u; ++i) {{ if (fi == 0u) {{ ", .{ snake, dc.name, dc.name, dc.tr.array_len });
            try appendCEncElemStmt(out, allocator, snake, dc.tr.elem.?.*, "eng", "src->keys[i]", "&tmp[2]");
            try out.appendSlice(allocator, " } else if (fi == 1u) { ");
            try appendCEncElemStmt(out, allocator, snake, dc.tr.val.?.*, "eng", "src->vals[i]", "&tmp[2]");
            try out.print(allocator, " }} else tmp[2] = tsfg_val_u32(src->states[i]); if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tmp[2]); }} {s}_set_ref_field(eng, &tmp[0], fi, &tmp[1]); }}\n    if (tmp[0].payload != 0) {{ void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, 7u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 8u, src->size); }} *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf);\n}}\n", .{snake});
        },
        .fixed_set => {
            try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); void* a0 = tsfg_rt_obj_get_ref(o, 0u); if (a0) {{ uint32_t n = tsfg_rt_array_len(a0); if (n > {d}u) n = {d}u; for (uint32_t i = 0u; i < n; ++i) {{ TsfgVal ev = tsfg_rt_array_get(eng, a0, i); ", .{ snake, dc.name, dc.name, dc.tr.array_len, dc.tr.array_len });
            try appendCDecElemStmt(out, allocator, snake, dc.tr.elem.?.*, "eng", "ev", "out->keys[i]");
            try out.print(allocator, " }} }} void* a1 = tsfg_rt_obj_get_ref(o, 1u); if (a1) tsfg_rt_array_copy_u8(a1, out->states, {d}u); out->size = (uint32_t)tsfg_rt_obj_get_scalar(o, 6u); }} else if (v.tag == TSFG_TAG_SCRATCH_SPAN) {{ uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }}\n}}\n", .{dc.tr.array_len});
            try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s}* src, TsfgVal* out_slot) {{\n    TsfgVal tmp[3] = {{ tsfg_val_undef(), tsfg_val_undef(), tsfg_val_undef() }}; TsfgAotShadowFrame sf = {{ 0u, 0u, 0u, (uint8_t*)tmp, sizeof(tmp), NULL }}; tsfg_rt_push_shadow_frame(eng, &sf);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, 7u, 3u); if (!o) {{ tsfg_rt_pop_shadow_frame(eng, &sf); *out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n    for (uint32_t fi = 0u; fi < 2u; ++fi) {{ void* a = tsfg_rt_alloc_array(eng, 0u); if (!a) {{ *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf); return; }} tmp[1] = tsfg_val_array(a); for (uint32_t i = 0u; i < {d}u; ++i) {{ if (fi == 0u) {{ ", .{ snake, dc.name, dc.name, dc.tr.array_len });
            try appendCEncElemStmt(out, allocator, snake, dc.tr.elem.?.*, "eng", "src->keys[i]", "&tmp[2]");
            try out.print(allocator, " }} else tmp[2] = tsfg_val_u32(src->states[i]); if (tmp[1].payload != 0) tsfg_rt_array_push(eng, tsfg_val_as_ptr(tmp[1]), tmp[2]); }} {s}_set_ref_field(eng, &tmp[0], fi, &tmp[1]); }}\n    if (tmp[0].payload != 0) {{ void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, 5u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(op, 6u, src->size); }} *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf);\n}}\n", .{snake});
        },
    };
    for (spec.structs) |st| {
        const ms = st.maxSlotCount();
        try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}* out) {{\n    (void)eng; (void)v; (void)out;\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); (void)o;\n", .{ snake, st.name, st.name });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal or fld.ty == .string) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try bg.appendSanitizedIdent(&fnb, allocator, fld.name);
            const dst = try allocator.print("out->{s}", .{fnb.items});
            defer allocator.free(dst);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            if (tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, "        {{ uint16_t ct = (uint16_t)tsfg_rt_obj_get_scalar(o, {d}u); void* cp = tsfg_rt_obj_get_ref(o, {d}u); TsfgVal fv = tsfg_val_undef(); fv.tag = cp ? (ct ? ct : {s}) : ct; fv.payload = cp ? (uint64_t)(uintptr_t)cp : tsfg_rt_obj_get_scalar(o, {d}u); ", .{ 1 + 2 * fld.slot_index, fld.slot_index, if (tr.ty == .fixed_array) "TSFG_TAG_ARRAY" else "TSFG_TAG_REF", 1 + 2 * fld.slot_index + 1 });
            } else try out.print(allocator, "        {{ TsfgVal fv = tsfg_val_undef(); fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(o, {d}u); fv.payload = tsfg_rt_obj_get_scalar(o, {d}u); ", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
            try appendCDecElemStmt(out, allocator, snake, tr, "eng", "fv", dst);
            try out.appendSlice(allocator, " }\n");
        }
        if (!st.has_string_field) try out.appendSlice(allocator, "    } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }\n}\n") else try out.appendSlice(allocator, "    }\n}\n");
        try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s}* src, TsfgVal* out_slot) {{\n    (void)eng; (void)src;\n    TsfgVal tmp[2] = {{ tsfg_val_undef(), tsfg_val_undef() }}; TsfgAotShadowFrame sf = {{ 0u, 0u, 0u, (uint8_t*)tmp, sizeof(tmp), NULL }}; tsfg_rt_push_shadow_frame(eng, &sf);\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, {d}u, {d}u); if (!o) {{ tsfg_rt_pop_shadow_frame(eng, &sf); *out_slot = tsfg_val_undef(); return; }} tmp[0] = tsfg_val_ref(o);\n", .{ snake, st.name, st.name, 1 + 2 * ms, ms });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try bg.appendSanitizedIdent(&fnb, allocator, fld.name);
            const se = try allocator.print("src->{s}", .{fnb.items});
            defer allocator.free(se);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            try out.appendSlice(allocator, "    ");
            try appendCEncElemStmt(out, allocator, snake, tr, "eng", se, "&tmp[1]");
            if (tr.ty == .string or tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, " {s}_set_ref_field(eng, &tmp[0], {d}u, &tmp[1]);\n", .{ snake, fld.slot_index });
            } else try out.print(allocator, " if (tmp[0].payload != 0) {{ void* op = tsfg_val_as_ptr(tmp[0]); tsfg_rt_obj_set_scalar(op, {d}u, (uint64_t)tmp[1].tag); tsfg_rt_obj_set_scalar(op, {d}u, tmp[1].payload); }}\n", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
        }
        try out.appendSlice(allocator, "    *out_slot = tmp[0]; tsfg_rt_pop_shadow_frame(eng, &sf);\n}\n");
    }
    for (spec.tagged_unions) |*u| {
        var plan = try bg.buildTuPlanAlloc(allocator, spec, u);
        defer plan.deinit(allocator);
        try out.print(allocator, "static inline void {s}_dec_{s}(TsfgEngineHandle eng, TsfgVal v, {s}* out) {{\n    if (v.tag == TSFG_TAG_REF && v.payload != 0) {{ void* o = tsfg_val_as_ptr(v); out->tag = ({s})tsfg_rt_obj_get_scalar(o, 2u); switch (out->tag) {{\n", .{ snake, u.name, u.name, if (plan.tag_is_u16) "uint16_t" else "uint8_t" });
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
                try out.print(allocator, "            out->payload.{s}.{s}{s} = ", .{ mnb.items, fnb.items, lf.leaf_path });
                try appendCTuUnpack(out, allocator, lf.leaf_ty, raw);
                try out.appendSlice(allocator, ";\n");
            }
            try out.appendSlice(allocator, "            break; }\n");
        }
        try out.appendSlice(allocator, "        default: break; } } else if (v.tag == TSFG_TAG_SCRATCH_SPAN) { uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &bl); if (bp && bl >= sizeof(*out)) memcpy(out, bp, sizeof(*out)); }\n}\n");
        const nf = 1 + plan.word_count;
        try out.print(allocator, "static inline void {s}_enc_{s}(TsfgEngineHandle eng, const {s}* src, TsfgVal* out_slot) {{\n    void* o = tsfg_rt_alloc_obj(eng, 1ULL, {d}u, {d}u); if (!o) {{ *out_slot = tsfg_val_undef(); return; }} *out_slot = tsfg_val_ref(o);\n    tsfg_rt_obj_set_scalar(o, 1u, TSFG_TAG_U32); tsfg_rt_obj_set_scalar(o, 2u, (uint64_t)src->tag);\n", .{ snake, u.name, u.name, 1 + 2 * nf, nf });
        for (plan.word_is_u64, 0..) |is64, wi| try out.print(allocator, "    tsfg_rt_obj_set_scalar(o, {d}u, {s}); tsfg_rt_obj_set_scalar(o, {d}u, 0ULL);\n", .{ 1 + 2 * (1 + wi), if (is64) "TSFG_TAG_U64" else "TSFG_TAG_U32", 1 + 2 * (1 + wi) + 1 });
        try out.appendSlice(allocator, "    switch (src->tag) {\n");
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
                const expr = try allocator.print("src->payload.{s}.{s}{s}", .{ mnb.items, fnb.items, lf.leaf_path });
                defer allocator.free(expr);
                try out.print(allocator, "            tsfg_rt_obj_set_scalar(o, {d}u, ", .{1 + 2 * lf.word_slot + 1});
                try appendCTuPack(out, allocator, lf.leaf_ty, expr);
                try out.appendSlice(allocator, ");\n");
            }
            try out.appendSlice(allocator, "            break;\n");
        }
        try out.appendSlice(allocator, "        default: break; }\n}\n");
    }
    try out.append(allocator, '\n');
}

fn emitCStaticAssertSizeAlign(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8, size: usize, alignment: usize, payload_offset: ?usize) !void {
    try out.appendSlice(allocator, "#if defined(__cplusplus)\n");
    try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ name, size, name });
    try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ name, alignment, name });
    if (payload_offset) |off| try out.print(allocator, "static_assert(offsetof({s}, payload) == {d}u, \"{s} payload offset mismatch\");\n", .{ name, off, name });
    try out.appendSlice(allocator, "#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L\n");
    try out.print(allocator, "_Static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ name, size, name });
    try out.print(allocator, "_Static_assert(_Alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ name, alignment, name });
    if (payload_offset) |off| try out.print(allocator, "_Static_assert(offsetof({s}, payload) == {d}u, \"{s} payload offset mismatch\");\n", .{ name, off, name });
    try out.appendSlice(allocator, "#endif\n");
}

fn emitCStaticAssertFieldOff(out: *std.ArrayList(u8), allocator: std.mem.Allocator, struct_name: []const u8, field_name: []const u8, off: usize) !void {
    var ident: std.ArrayList(u8) = .empty;
    defer ident.deinit(allocator);
    try bg.appendSanitizedIdent(&ident, allocator, field_name);
    try out.print(allocator, "#if defined(__cplusplus)\nstatic_assert(offsetof({s}, {s}) == {d}u, \"{s}.{s} offset mismatch\");\n", .{ struct_name, ident.items, off, struct_name, ident.items });
    try out.print(allocator, "#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L\n_Static_assert(offsetof({s}, {s}) == {d}u, \"{s}.{s} offset mismatch\");\n#endif\n", .{ struct_name, ident.items, off, struct_name, ident.items });
}

fn appendCFieldBaseType(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, pascal_pfx: []const u8) !void {
    switch (tr.ty) {
        .string => try out.print(allocator, "{s}StrView", .{pascal_pfx}),
        .vec2f => try out.appendSlice(allocator, "TsfgVec2f"),
        .handle => try out.appendSlice(allocator, "TsfgResourceHandle"),
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => try appendCFieldBaseType(out, allocator, tr.elem.?.*, pascal_pfx),
        .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const cn = try bg.containerNameAlloc(allocator, tr);
            defer allocator.free(cn);
            try out.appendSlice(allocator, cn);
        },
        else => try out.appendSlice(allocator, tr.ty.cTypeName()),
    }
}

fn appendCArrayDims(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
    if (tr.ty != .fixed_array) return;
    try out.print(allocator, "[{d}]", .{tr.array_len});
    try appendCArrayDims(out, allocator, tr.elem.?.*);
}

fn spanTypeNameAlloc(allocator: std.mem.Allocator, pascal_pfx: []const u8, tr: TypeRef) ![]u8 {
    const is_read = tr.ty == .read_span or tr.ty == .read_scratch_span;
    const elem_id = if (tr.elem) |e| try bg.formatTypeRefIdentAlloc(allocator, e.*) else try allocator.dupe(u8, "u8");
    defer allocator.free(elem_id);
    return allocator.print("{s}{s}_{s}", .{ pascal_pfx, if (is_read) "ReadSpan" else "Span", elem_id });
}

fn emitCSpanTypedefs(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, pascal_pfx: []const u8) !void {
    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        seen.deinit();
    }
    const emitOne = struct {
        fn run(o: *std.ArrayList(u8), a: std.mem.Allocator, s: *std.StringHashMap(void), pfx: []const u8, tr: TypeRef) !void {
            if (tr.ty != .read_span and tr.ty != .mut_span and tr.ty != .read_scratch_span and tr.ty != .scratch_span) return;
            const sn = try spanTypeNameAlloc(a, pfx, tr);
            if (s.contains(sn)) { a.free(sn); return; }
            try s.put(sn, {});
            const is_read = tr.ty == .read_span or tr.ty == .read_scratch_span;
            try o.print(a, "typedef struct {s} {{\n    {s}", .{ sn, if (is_read) "const " else "" });
            try appendCFieldBaseType(o, a, tr.elem.?.*, pfx);
            try o.print(a, "* data;\n    uint32_t len;\n}} {s};\n\n", .{sn});
        }
    }.run;
    for (spec.functions) |f| {
        for (f.params) |p| if (p.type_ref) |tr| try emitOne(out, allocator, &seen, pascal_pfx, tr);
        if (f.ret_type_ref) |tr| try emitOne(out, allocator, &seen, pascal_pfx, tr);
    }
    for (spec.exports) |f| {
        for (f.params) |p| if (p.type_ref) |tr| try emitOne(out, allocator, &seen, pascal_pfx, tr);
        if (f.ret_type_ref) |tr| try emitOne(out, allocator, &seen, pascal_pfx, tr);
    }
}

fn emitCMathTypes(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try out.appendSlice(allocator,
        \\#ifndef TSFG_MATH_TYPES_DEFINED
        \\#define TSFG_MATH_TYPES_DEFINED
        \\#if defined(__cplusplus)
        \\#  define TSFG_ALIGNAS(N) alignas(N)
        \\#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
        \\#  define TSFG_ALIGNAS(N) _Alignas(N)
        \\#else
        \\#  define TSFG_ALIGNAS(N)
        \\#endif
        \\typedef struct TsfgVec3f { float x; float y; float z; float _pad; } TsfgVec3f;
        \\typedef struct TsfgVec4f { TSFG_ALIGNAS(16) float x; float y; float z; float w; } TsfgVec4f;
        \\typedef struct TsfgQuatf { TSFG_ALIGNAS(16) float x; float y; float z; float w; } TsfgQuatf;
        \\typedef struct TsfgMat4f { TsfgVec4f c0; TsfgVec4f c1; TsfgVec4f c2; TsfgVec4f c3; } TsfgMat4f;
        \\typedef struct TsfgFx32 { int32_t raw; } TsfgFx32;
        \\typedef struct TsfgFx64 { int64_t raw; } TsfgFx64;
        \\typedef struct TsfgVec2fx { int32_t x; int32_t y; } TsfgVec2fx;
        \\typedef struct TsfgVec3fx { int32_t x; int32_t y; int32_t z; } TsfgVec3fx;
        \\
    );
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgVec3f", 16, 4, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgVec4f", 16, 16, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgQuatf", 16, 16, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgMat4f", 64, 16, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgFx32", 4, 4, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgFx64", 8, 8, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgVec2fx", 8, 4, null);
    try emitCStaticAssertSizeAlign(out, allocator, "TsfgVec3fx", 12, 4, null);
    try out.appendSlice(allocator, "#endif /* TSFG_MATH_TYPES_DEFINED */\n\n");
}

fn emitCDerivedContainer(out: *std.ArrayList(u8), allocator: std.mem.Allocator, dc: *const DerivedContainer, pascal_pfx: []const u8) !void {
    try out.print(allocator, "typedef struct {s} {{\n", .{dc.name});
    switch (dc.kind) {
        .small_vec => {
            try out.appendSlice(allocator, "    ");
            try appendCFieldBaseType(out, allocator, dc.tr.elem.?.*, pascal_pfx);
            try out.print(allocator, " data[{d}]", .{dc.tr.array_len});
            try appendCArrayDims(out, allocator, dc.tr.elem.?.*);
            try out.appendSlice(allocator, ";\n    uint32_t len;\n");
        },
        .bit_set => try out.print(allocator, "    uint64_t words[{d}];\n", .{dc.word_count}),
        .fixed_map => {
            try out.appendSlice(allocator, "    ");
            try appendCFieldBaseType(out, allocator, dc.tr.elem.?.*, pascal_pfx);
            try out.print(allocator, " keys[{d}];\n    ", .{dc.tr.array_len});
            try appendCFieldBaseType(out, allocator, dc.tr.val.?.*, pascal_pfx);
            try out.print(allocator, " vals[{d}];\n    uint8_t states[{d}];\n    uint32_t size;\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
        .fixed_set => {
            try out.appendSlice(allocator, "    ");
            try appendCFieldBaseType(out, allocator, dc.tr.elem.?.*, pascal_pfx);
            try out.print(allocator, " keys[{d}];\n    uint8_t states[{d}];\n    uint32_t size;\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
    }
    try out.print(allocator, "}} {s};\n", .{dc.name});
    try emitCStaticAssertSizeAlign(out, allocator, dc.name, dc.byte_size, dc.alignment, null);
    if (dc.kind == .small_vec) try emitCStaticAssertFieldOff(out, allocator, dc.name, "len", dc.len_or_vals_offset);
    if (dc.kind == .fixed_map) try emitCStaticAssertFieldOff(out, allocator, dc.name, "size", dc.extra_offset2);
    if (dc.kind == .fixed_set) try emitCStaticAssertFieldOff(out, allocator, dc.name, "size", dc.extra_offset);
    try out.append(allocator, '\n');
}

fn emitCTypesTopo(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, pascal_pfx: []const u8) !void {
    if (spec.structs.len == 0 and spec.tagged_unions.len == 0 and spec.derived_containers.len == 0) return;
    const total = spec.structs.len + spec.tagged_unions.len + spec.derived_containers.len;
    const states = try allocator.alloc(u8, total);
    defer allocator.free(states);
    @memset(states, 0);

    const Ctx = struct {
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        spec: *const ParsedSpec,
        pascal_pfx: []const u8,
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
            try emitCDerivedContainer(self.out, self.allocator, dc, self.pascal_pfx);
            self.states[node] = 2;
        }
        fn visitStruct(self: *const @This(), si: usize) anyerror!void {
            if (self.states[si] != 0) return;
            self.states[si] = 1;
            const st = &self.spec.structs[si];
            for (st.fields) |fld| {
                if (fld.is_discriminant_literal) continue;
                try self.visitTypeRef(fld.type_ref orelse .{ .ty = fld.ty });
            }
            try emitCStruct(self.out, self.allocator, st, self.pascal_pfx);
            self.states[si] = 2;
        }
        fn visitUnion(self: *const @This(), ui: usize) anyerror!void {
            const node = self.spec.structs.len + ui;
            if (self.states[node] != 0) return;
            self.states[node] = 1;
            const u = &self.spec.tagged_unions[ui];
            for (u.variants) |v| if (self.findStructIdx(v.struct_name)) |si| try self.visitStruct(si);
            try emitCTaggedUnion(self.out, self.allocator, u);
            self.states[node] = 2;
        }
    };
    const ctx = Ctx{ .out = out, .allocator = allocator, .spec = spec, .pascal_pfx = pascal_pfx, .states = states };
    try out.appendSlice(allocator, "/* Shared value structs, containers & unboxed tagged unions */\n");
    for (0..spec.derived_containers.len) |ci| try ctx.visitContainer(ci);
    for (0..spec.structs.len) |si| try ctx.visitStruct(si);
    for (0..spec.tagged_unions.len) |ui| try ctx.visitUnion(ui);
}

fn emitCStruct(out: *std.ArrayList(u8), allocator: std.mem.Allocator, st: *const StructDecl, pascal_pfx: []const u8) !void {
    try out.print(allocator, "typedef struct {s} {{\n", .{st.name});
    var emitted: usize = 0;
    for (st.fields) |fld| {
        if (fld.is_discriminant_literal) continue;
        const tr: TypeRef = fld.type_ref orelse .{ .ty = fld.ty };
        try out.appendSlice(allocator, "    ");
        try appendCFieldBaseType(out, allocator, tr, pascal_pfx);
        try out.append(allocator, ' ');
        try bg.appendSanitizedIdent(out, allocator, fld.name);
        try appendCArrayDims(out, allocator, tr);
        try out.appendSlice(allocator, ";\n");
        emitted += 1;
    }
    if (emitted == 0) try out.appendSlice(allocator, "    uint8_t _empty;\n");
    try out.print(allocator, "}} {s};\n", .{st.name});
    if (st.needsStaticAssert()) {
        try emitCStaticAssertSizeAlign(out, allocator, st.name, st.byte_size, st.alignment, null);
        for (st.fields) |fld| if (!fld.is_discriminant_literal) try emitCStaticAssertFieldOff(out, allocator, st.name, fld.name, fld.byte_offset);
    }
    try out.append(allocator, '\n');
}

fn emitCTaggedUnion(out: *std.ArrayList(u8), allocator: std.mem.Allocator, u: *const TaggedUnionDecl) !void {
    const tag_ty: []const u8 = if (u.tag_width_bytes == 1) "uint8_t" else "uint16_t";
    try out.print(allocator, "typedef enum {s}Tag {{\n", .{u.name});
    for (u.variants, 0..) |v, idx| {
        try out.print(allocator, "    {s}Tag_{s} = {d}{s}\n", .{ u.name, v.tag_name, v.tag_value, if (idx + 1 < u.variants.len) "," else "" });
    }
    try out.print(allocator, "}} {s}Tag;\n\n", .{u.name});
    try out.print(allocator, "typedef struct {s} {{\n    {s} tag;\n    union {{\n", .{ u.name, tag_ty });
    for (u.variants) |v| {
        try out.print(allocator, "        {s} ", .{v.struct_name});
        try bg.appendSanitizedIdent(out, allocator, v.member_name);
        try out.appendSlice(allocator, ";\n");
    }
    try out.print(allocator, "    }} payload;\n}} {s};\n", .{u.name});
    try emitCStaticAssertSizeAlign(out, allocator, u.name, u.byte_size, u.alignment, u.payload_offset);
    try out.append(allocator, '\n');
}

fn appendCParamType(out: *std.ArrayList(u8), allocator: std.mem.Allocator, p: bg.ParamDecl, pascal_pfx: []const u8) !void {
    const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
    switch (p.ty) {
        .string => try out.print(allocator, "{s}StrView ", .{pascal_pfx}),
        .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => try out.print(allocator, "{s}ByteSlice ", .{pascal_pfx}),
        .read_span, .mut_span, .read_scratch_span, .scratch_span => {
            const sn = try spanTypeNameAlloc(allocator, pascal_pfx, tr);
            defer allocator.free(sn);
            try out.print(allocator, "{s} ", .{sn});
        },
        .value_struct, .tagged_union => try out.print(allocator, "const {s}* ", .{p.struct_name.?}),
        .small_vec, .bit_set, .fixed_map, .fixed_set, .fixed_array => {
            const cn = try bg.containerNameAlloc(allocator, tr);
            defer allocator.free(cn);
            try out.print(allocator, "const {s}* ", .{cn});
        },
        else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
    }
}

pub fn generateCHeaderAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, prefix: ?[]const u8) ![]u8 {
    return generateCHeaderWithOptionsAlloc(allocator, spec, input_label, .{ .prefix = prefix });
}

pub fn generateCHeaderWithOptionsAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, opts: CGenOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const pfx = try bg.appendPrefixVariants(allocator, opts.prefix);
    defer allocator.free(pfx.snake);
    defer allocator.free(pfx.pascal);
    defer allocator.free(pfx.upper);

    try out.appendSlice(allocator, "/* SPDX-License-Identifier: MIT */\n");
    try out.print(allocator, "/* Auto-generated by `tsfgc bindgen --lang c` from {s}. DO NOT EDIT. */\n", .{input_label});
    try out.print(allocator, "#ifndef TSFG_BINDGEN_{s}_H\n#define TSFG_BINDGEN_{s}_H\n\n", .{ pfx.upper, pfx.upper });
    try out.appendSlice(allocator, "#include <stdbool.h>\n#include <stddef.h>\n#include <stdint.h>\n#include <stdlib.h>\n#include <string.h>\n\n");
    try out.appendSlice(allocator, "#include \"tsfg_runtime.h\"\n#include \"tsfg_val_helpers.h\"\n\n");
    try out.appendSlice(allocator, "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n");

    if (spec.consts.len > 0) {
        try out.appendSlice(allocator, "/* Shared constants */\n");
        for (spec.consts) |c| {
            const ty = bg.inferConstType(c);
            if (ty == .bool) try out.print(allocator, "#define {s} {s}\n", .{ c.name, c.raw_value }) else {
                try out.print(allocator, "#define {s} (({s})(", .{ c.name, ty.cTypeName() });
                try bg.appendConstLiteral(&out, allocator, c, ty);
                try out.appendSlice(allocator, "))\n");
            }
        }
        try out.append(allocator, '\n');
    }

    if (spec.enums.len > 0) {
        try out.appendSlice(allocator, "/* Shared enums */\n");
        for (spec.enums) |e| {
            try out.print(allocator, "enum {s} {{\n", .{e.name});
            for (e.members, 0..) |m, idx| {
                const comma = if (idx + 1 < e.members.len) "," else "";
                if (m.raw_value) |rv| {
                    try out.print(allocator, "    {s}_{s} = ", .{ e.name, m.name });
                    try bg.appendCleanedNumeric(&out, allocator, rv);
                    try out.print(allocator, "{s}\n", .{comma});
                } else try out.print(allocator, "    {s}_{s} = {d}{s}\n", .{ e.name, m.name, m.value, comma });
            }
            try out.appendSlice(allocator, "};\n\n");
        }
    }

    try out.print(allocator, "#define {s}_HOST_FN_COUNT {d}u\n\n", .{ pfx.upper, spec.functions.len });
    try out.print(
        allocator,
        "typedef struct {s}StrView {{\n    const char* data;\n    uint32_t len;\n}} {s}StrView;\n\n" ++
            "typedef struct {s}ByteSlice {{\n    const uint8_t* data;\n    uint32_t len;\n}} {s}ByteSlice;\n\n",
        .{ pfx.pascal, pfx.pascal, pfx.pascal, pfx.pascal },
    );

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
    if (bg.specUsesMathExt(spec)) try emitCMathTypes(&out, allocator);
    try emitCTypesTopo(&out, allocator, spec, pfx.pascal);
    if (bg.specUsesSpans(spec)) try emitCSpanTypedefs(&out, allocator, spec, pfx.pascal);

    try out.print(allocator, "typedef struct {s}HostVtable {{\n", .{pfx.pascal});
    if (spec.functions.len == 0) {
        try out.appendSlice(allocator, "    int _unused;\n");
    } else {
        for (spec.functions) |f| {
            try out.appendSlice(allocator, "    ");
            switch (f.ret) {
                .string => try out.print(allocator, "{s}StrView", .{pfx.pascal}),
                .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => try out.appendSlice(allocator, "void*"),
                .scratch_span_u8, .read_scratch_span_u8, .read_span, .mut_span, .read_scratch_span, .scratch_span, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => try out.appendSlice(allocator, "uint64_t"),
                else => try out.appendSlice(allocator, f.ret.cTypeName()),
            }
            try out.appendSlice(allocator, " (*");
            try bg.appendSanitizedIdent(&out, allocator, f.name);
            try out.appendSlice(allocator, ")(void* tsfg__user_data");
            for (f.params) |p| {
                try out.appendSlice(allocator, ", ");
                try appendCParamType(&out, allocator, p, pfx.pascal);
                try bg.appendSanitizedIdent(&out, allocator, p.name);
            }
            try out.appendSlice(allocator, ");\n");
        }
    }
    try out.print(allocator, "}} {s}HostVtable;\n\ntypedef struct {s}HostContext {{\n    const {s}HostVtable* vtable;\n    void* user_data;\n}} {s}HostContext;\n\n", .{ pfx.pascal, pfx.pascal, pfx.pascal, pfx.pascal });
    try out.print(allocator, "static inline {s}ByteSlice {s}_decode_scratch_span(TsfgEngineHandle eng, const TsfgVal* args, uint32_t argc, uint32_t idx) {{\n    {s}ByteSlice s = {{ NULL, 0u }};\n    if (args != NULL && idx < argc && args[idx].tag == TSFG_TAG_SCRATCH_SPAN) {{\n        uint32_t len = 0u;\n        const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[idx].payload, &len);\n        if (ptr) {{ s.data = ptr; s.len = len; }}\n    }}\n    return s;\n}}\n\n", .{ pfx.pascal, pfx.snake, pfx.pascal });
    try emitCMarshalHelpers(&out, allocator, spec, pfx.snake, pfx.pascal);

    for (spec.functions) |f| try emitCTrampoline(&out, allocator, spec, f, pfx.snake, pfx.pascal);

    try out.print(allocator, "static inline int32_t {s}_register_host_vtable(TsfgEngineHandle eng, {s}HostContext* ctx) {{\n    if (!eng || !ctx || !ctx->vtable) return -1;\n    tsfg_engine_set_user_data(eng, ctx);\n", .{ pfx.snake, pfx.pascal });
    for (spec.functions) |f| {
        var f_id: std.ArrayList(u8) = .empty;
        defer f_id.deinit(allocator);
        try bg.appendSanitizedIdent(&f_id, allocator, f.name);
        try out.print(allocator, "    if (ctx->vtable->{s}) {{\n        if (tsfg_rt_register_host_fn(eng, \"{s}\", {s}_trampoline_{s}) != 0) return -1;\n    }}\n", .{ f_id.items, f.name, pfx.snake, f_id.items });
    }
    try out.appendSlice(allocator, "    return 0;\n}\n\n");

    const emit_comp = spec.shouldEmitCompartment(opts.emit_compartment);
    if (opts.emit_exports) try emitCExports(&out, allocator, spec, pfx.snake, pfx.pascal, pfx.upper, opts.exports_prefix, false);
    if (emit_comp) try emitCExports(&out, allocator, spec, pfx.snake, pfx.pascal, pfx.upper, opts.exports_prefix, true);

    try out.appendSlice(allocator, "#ifdef __cplusplus\n}\n#endif\n\n");
    try out.print(allocator, "#endif /* TSFG_BINDGEN_{s}_H */\n", .{pfx.upper});
    return out.toOwnedSlice(allocator);
}

fn emitCTrampoline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, f: bg.FnDecl, snake: []const u8, pascal: []const u8) !void {
    var f_id: std.ArrayList(u8) = .empty;
    defer f_id.deinit(allocator);
    try bg.appendSanitizedIdent(&f_id, allocator, f.name);
    const fi_name = f_id.items;

    try out.print(allocator, "static int32_t {s}_trampoline_{s}(\n    TsfgEngineHandle eng, void* env_obj, const TsfgVal* args, uint32_t argc, TsfgVal* out_val) {{\n    (void)env_obj; (void)args; (void)argc;\n    const {s}HostContext* ctx = (const {s}HostContext*)tsfg_engine_get_user_data(eng);\n    if (!ctx || !ctx->vtable || !ctx->vtable->{s}) {{\n        if (out_val) *out_val = tsfg_val_undef();\n        tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n        return TSFG_TRAP_INVALID_HANDLE;\n    }}\n    void* user_data = ctx->user_data;\n", .{ snake, fi_name, pascal, pascal, fi_name });

    var has_scratch = false;
    var emitted_goto = false;
    var heap_bufs: std.ArrayList([]u8) = .empty;
    defer { for (heap_bufs.items) |bn| allocator.free(bn); heap_bufs.deinit(allocator); }
    var span_idxs: std.ArrayList(usize) = .empty;
    defer span_idxs.deinit(allocator);

    try out.appendSlice(allocator, "    int32_t tsfg__rc = TSFG_TRAP_NONE;\n");
    for (f.params, 0..) |p, idx| {
        switch (p.ty) {
            .string => try out.print(allocator, "    char* p{d}_hbuf = NULL;\n", .{idx}),
            .arr_u8 => try out.print(allocator, "    uint8_t* p{d}_hbuf = NULL;\n", .{idx}),
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                const tr_sp = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
                var et_pre: std.ArrayList(u8) = .empty;
                defer et_pre.deinit(allocator);
                try appendCFieldBaseType(&et_pre, allocator, tr_sp.elem.?.*, pascal);
                try out.print(allocator, "    {[et]s}* p{[i]d}_hbuf = NULL; TsfgVal p{[i]d}_sp_slot[1]; p{[i]d}_sp_slot[0] = tsfg_val_undef(); TsfgAotShadowFrame p{[i]d}_sf = {{ 0u, 0u, 0u, (uint8_t*)p{[i]d}_sp_slot, sizeof(p{[i]d}_sp_slot), NULL }}; bool p{[i]d}_pinned = false;\n", .{ .et = et_pre.items, .i = idx });
                try span_idxs.append(allocator, idx);
            },
            .value_struct => {
                const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                for (st.fields, 0..) |fld, fi| if (fld.ty == .string) {
                    try out.print(allocator, "    char* p{d}_f{d}_hbuf = NULL;\n", .{ idx, fi });
                };
            },
            else => {},
        }
    }

    for (f.params, 0..) |p, idx| {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
        switch (p.ty) {
            .bool => try out.print(allocator, "    bool p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_bool(args[{d}]) : false;\n", .{ idx, idx, idx }),
            .u8 => try out.print(allocator, "    uint8_t p{d} = (uint8_t)((args != NULL && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
            .i8 => try out.print(allocator, "    int8_t p{d} = (int8_t)((args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
            .u16 => try out.print(allocator, "    uint16_t p{d} = (uint16_t)((args != NULL && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
            .i16 => try out.print(allocator, "    int16_t p{d} = (int16_t)((args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
            .i32 => try out.print(allocator, "    int32_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0;\n", .{ idx, idx, idx }),
            .u32 => try out.print(allocator, "    uint32_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
            .i64 => try out.print(allocator, "    int64_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_i64(args[{d}]) : 0;\n", .{ idx, idx, idx }),
            .u64, .handle => try out.print(allocator, "    uint64_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_u64(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
            .fx32 => try out.print(allocator, "    TsfgFx32 p{d} = {{ (args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0 }};\n", .{ idx, idx, idx }),
            .fx64 => try out.print(allocator, "    TsfgFx64 p{d} = {{ (args != NULL && argc > {d}u) ? tsfg_val_as_i64(args[{d}]) : 0 }};\n", .{ idx, idx, idx }),
            .f32 => try out.print(allocator, "    float p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_f32(args[{d}]) : 0.0f;\n", .{ idx, idx, idx }),
            .f64 => try out.print(allocator, "    double p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_f64(args[{d}]) : 0.0;\n", .{ idx, idx, idx }),
            .vec2f => try out.print(allocator, "    TsfgVec2f p{d} = {{ 0.0f, 0.0f }};\n    if (args != NULL && argc > {d}u) p{d} = tsfg_val_as_vec2f(args[{d}]);\n", .{ idx, idx, idx, idx }),
            .vec3f, .vec4f, .quatf => {
                try out.print(allocator, "    {s} p{d}; memset(&p{d}, 0, sizeof(p{d}));\n    if (args != NULL && argc > {d}u && args[{d}].tag == {s}) {{\n        float xyzw[4] = {{ 0.0f, 0.0f, 0.0f, 0.0f }};\n        if (tsfg_rt_vec4_unpack(eng, {s}, args[{d}].tag, args[{d}].payload, xyzw)) {{\n            p{d}.x = xyzw[0]; p{d}.y = xyzw[1]; p{d}.z = xyzw[2];{s}\n        }}\n    }}\n", .{ p.ty.cTypeName(), idx, idx, idx, idx, idx, p.ty.valTagName(), p.ty.valTagName(), idx, idx, idx, idx, idx, if (p.ty == .vec3f) "" else " p0_w_fix;" });
                if (p.ty != .vec3f) {
                    const needle = " p0_w_fix;";
                    const repl = try allocator.print(" p{d}.w = xyzw[3];", .{idx});
                    defer allocator.free(repl);
                    const pos = std.mem.lastIndexOf(u8, out.items, needle).?;
                    try out.replaceRange(allocator, pos, needle.len, repl);
                }
            },
            .mat4f => try out.print(allocator, "    TsfgMat4f p{d}; memset(&p{d}, 0, sizeof(p{d}));\n    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_MAT4F) {{\n        float m16[16];\n        if (tsfg_rt_mat4_unpack(eng, args[{d}].tag, args[{d}].payload, m16)) memcpy(&p{d}, m16, sizeof(m16));\n    }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx }),
            .vec2fx => try out.print(allocator, "    TsfgVec2fx p{d} = {{ 0, 0 }};\n    if (args != NULL && argc > {d}u) {s}_dec_TsfgVec2fx(eng, args[{d}], &p{d});\n", .{ idx, idx, snake, idx, idx }),
            .vec3fx => try out.print(allocator, "    TsfgVec3fx p{d} = {{ 0, 0, 0 }};\n    if (args != NULL && argc > {d}u) {s}_dec_TsfgVec3fx(eng, args[{d}], &p{d});\n", .{ idx, idx, snake, idx, idx }),
            .string => {
                emitted_goto = true;
                try out.print(allocator, "    char p{d}_sbuf[256]; {s}StrView p{d} = {{ \"\", 0u }};\n", .{ idx, pascal, idx });
                try out.print(allocator, "    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_STRING && args[{d}].payload != 0) {{\n        void* s_obj = tsfg_val_as_ptr(args[{d}]);\n        if (s_obj) {{\n            size_t need = tsfg_rt_string_copy_utf8_lossy(s_obj, (uint8_t*)p{d}_sbuf, sizeof(p{d}_sbuf));\n            if (need <= sizeof(p{d}_sbuf)) {{ p{d}.data = p{d}_sbuf; p{d}.len = (uint32_t)need; }} else {{\n                p{d}_hbuf = (char*)malloc(need);\n                if (!p{d}_hbuf) {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); tsfg__rc = TSFG_TRAP_OOM; goto tsfg__cleanup; }}\n                tsfg_rt_string_copy_utf8_lossy(s_obj, (uint8_t*)p{d}_hbuf, need);\n                p{d}.data = p{d}_hbuf; p{d}.len = (uint32_t)need;\n            }}\n        }}\n    }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx });
                try heap_bufs.append(allocator, try allocator.print("p{d}_hbuf", .{idx}));
            },
            .arr_u8 => {
                emitted_goto = true;
                try out.print(allocator, "    uint8_t p{d}_sbuf[4096]; {s}ByteSlice p{d} = {{ NULL, 0u }};\n", .{ idx, pascal, idx });
                try out.print(allocator, "    if (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN) && args[{d}].payload != 0) {{\n        void* arr_obj = tsfg_val_as_ptr(args[{d}]);\n        if (arr_obj) {{\n            uint32_t dlen = 0u; const uint8_t* direct = tsfg_rt_byte_array_data(arr_obj, &dlen);\n            if (direct) {{ p{d}.data = direct; p{d}.len = dlen; }} else {{\n                size_t total = tsfg_rt_array_copy_u8(arr_obj, p{d}_sbuf, sizeof(p{d}_sbuf));\n                if (total > 0 && total <= sizeof(p{d}_sbuf)) {{ p{d}.data = p{d}_sbuf; p{d}.len = (uint32_t)total; }} else if (total > sizeof(p{d}_sbuf)) {{\n                    p{d}_hbuf = (uint8_t*)malloc(total);\n                    if (!p{d}_hbuf) {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); tsfg__rc = TSFG_TRAP_OOM; goto tsfg__cleanup; }}\n                    tsfg_rt_array_copy_u8(arr_obj, p{d}_hbuf, total);\n                    p{d}.data = p{d}_hbuf; p{d}.len = (uint32_t)total;\n                }}\n            }}\n        }}\n    }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx });
                try heap_bufs.append(allocator, try allocator.print("p{d}_hbuf", .{idx}));
            },
            .scratch_span_u8, .read_scratch_span_u8 => {
                has_scratch = true;
                try out.print(allocator, "    {s}ByteSlice p{d} = {s}_decode_scratch_span(eng, args, argc, {d}u);\n", .{ pascal, idx, snake, idx });
            },
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                has_scratch = true;
                emitted_goto = true;
                const sn = try spanTypeNameAlloc(allocator, pascal, tr);
                defer allocator.free(sn);
                const elem_tr = tr.elem.?.*;
                var et_buf: std.ArrayList(u8) = .empty;
                defer et_buf.deinit(allocator);
                try appendCFieldBaseType(&et_buf, allocator, elem_tr, pascal);
                try out.print(allocator,
                    "    {[sn]s} p{[i]d} = {{ NULL, 0u }}; {[et]s} p{[i]d}_sbuf[64]; uint32_t p{[i]d}_slen = 0u;\n    if (args != NULL && argc > {[i]d}u && args[{[i]d}].tag == TSFG_TAG_SPAN && args[{[i]d}].payload != 0) {{\n        p{[i]d}_sp_slot[0] = args[{[i]d}]; tsfg_rt_push_shadow_frame(eng, &p{[i]d}_sf); p{[i]d}_pinned = true;\n        p{[i]d}_slen = tsfg_rt_span_len(eng, tsfg_val_as_ptr(p{[i]d}_sp_slot[0]));\n        {[et]s}* buf = p{[i]d}_sbuf;\n        if (p{[i]d}_slen > 64u) {{ p{[i]d}_hbuf = ({[et]s}*)calloc(p{[i]d}_slen, sizeof({[et]s})); if (!p{[i]d}_hbuf) {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); tsfg__rc = TSFG_TRAP_OOM; goto tsfg__cleanup; }} buf = p{[i]d}_hbuf; }} else if (p{[i]d}_slen > 0u) memset(p{[i]d}_sbuf, 0, p{[i]d}_slen * sizeof({[et]s}));\n        for (uint32_t si = 0u; si < p{[i]d}_slen; ++si) {{ TsfgVal ev = tsfg_rt_span_get_unchecked(eng, tsfg_val_as_ptr(p{[i]d}_sp_slot[0]), si); ",
                    .{ .sn = sn, .i = idx, .et = et_buf.items },
                );
                try appendCDecElemStmt(out, allocator, snake, elem_tr, "eng", "ev", "buf[si]");
                try out.print(allocator, " }}\n        p{[i]d}.data = buf; p{[i]d}.len = p{[i]d}_slen;\n    }} else if (args != NULL && argc > {[i]d}u && args[{[i]d}].tag == TSFG_TAG_SCRATCH_SPAN) {{\n        uint32_t bl = 0u; const uint8_t* bp = tsfg_rt_scratch_span_bytes(eng, args[{[i]d}].payload, &bl);\n        if (bp && (bl % sizeof({[et]s})) == 0u && (((uintptr_t)bp) % _Alignof({[et]s})) == 0u) {{\n            p{[i]d}.data = ({[c]s}{[et]s}*)(uintptr_t)bp; p{[i]d}.len = bl / (uint32_t)sizeof({[et]s});\n        }}\n    }}\n", .{ .i = idx, .et = et_buf.items, .c = if (p.ty == .read_span or p.ty == .read_scratch_span) "const " else "" });
                try heap_bufs.append(allocator, try allocator.print("p{d}_hbuf", .{idx}));
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.print(allocator, "    void* p{d} = (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : NULL;\n", .{ idx, idx, idx, idx, idx }),
            .value_struct => {
                const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                try out.print(allocator, "    {s} p{d}; memset(&p{d}, 0, sizeof(p{d}));\n", .{ st.name, idx, idx, idx });
                if (cStructIsInlineFlatOrStr(st)) {
                    for (st.fields, 0..) |fld, fi| if (fld.ty == .string) {
                        try out.print(allocator, "    char p{d}_f{d}_sbuf[256]; p{d}.", .{ idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, ".data = \"\";\n");
                    };
                    try out.print(allocator, "    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_REF && args[{d}].payload != 0) {{\n        void* p{d}_obj = tsfg_val_as_ptr(args[{d}]);\n        if (p{d}_obj != NULL) {{\n", .{ idx, idx, idx, idx, idx, idx });
                    for (st.fields, 0..) |fld, fi| {
                        if (fld.is_discriminant_literal) continue;
                        if (fld.ty == .string) {
                            emitted_goto = true;
                            try out.print(allocator, "            void* s_f{d} = tsfg_rt_obj_get_ref(p{d}_obj, {d}u);\n            if (s_f{d}) {{\n                size_t need = tsfg_rt_string_copy_utf8_lossy(s_f{d}, (uint8_t*)p{d}_f{d}_sbuf, sizeof(p{d}_f{d}_sbuf));\n                if (need <= sizeof(p{d}_f{d}_sbuf)) {{ p{d}.", .{ fi, idx, fld.slot_index, fi, fi, idx, fi, idx, fi, idx, fi, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.print(allocator, ".data = p{d}_f{d}_sbuf; p{d}.", .{ idx, fi, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.print(allocator, ".len = (uint32_t)need; }} else {{\n                    p{d}_f{d}_hbuf = (char*)malloc(need);\n                    if (!p{d}_f{d}_hbuf) {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); tsfg__rc = TSFG_TRAP_OOM; goto tsfg__cleanup; }}\n                    tsfg_rt_string_copy_utf8_lossy(s_f{d}, (uint8_t*)p{d}_f{d}_hbuf, need);\n                    p{d}.", .{ idx, fi, idx, fi, fi, idx, fi, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.print(allocator, ".data = p{d}_f{d}_hbuf; p{d}.", .{ idx, fi, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.appendSlice(allocator, ".len = (uint32_t)need;\n                }\n            }\n");
                            try heap_bufs.append(allocator, try allocator.print("p{d}_f{d}_hbuf", .{ idx, fi }));
                        } else if (fld.ty.isFlatFieldType()) {
                            try out.print(allocator, "            {{ TsfgVal fv = tsfg_val_undef(); fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(p{d}_obj, {d}u); fv.payload = tsfg_rt_obj_get_scalar(p{d}_obj, {d}u); p{d}.", .{ idx, 1 + 2 * fld.slot_index, idx, 1 + 2 * fld.slot_index + 1, idx });
                            try bg.appendSanitizedIdent(out, allocator, fld.name);
                            try out.appendSlice(allocator, " = ");
                            try bg.appendValUnboxExpr(out, allocator, fld.ty, "fv", false);
                            try out.appendSlice(allocator, "; }\n");
                        }
                    }
                    try out.appendSlice(allocator, "        }\n    }\n");
                } else {
                    for (st.fields, 0..) |fld, fi| if (fld.ty == .string) {
                        emitted_goto = true;
                        try out.print(allocator, "    char p{[i]d}_f{[f]d}_sbuf[256]; if (args != NULL && argc > {[i]d}u && args[{[i]d}].tag == TSFG_TAG_REF && args[{[i]d}].payload != 0) {{ void* p{[i]d}_so = tsfg_val_as_ptr(args[{[i]d}]); void* s_f{[f]d} = p{[i]d}_so ? tsfg_rt_obj_get_ref(p{[i]d}_so, {[sl]d}u) : NULL; if (s_f{[f]d}) {{ size_t need = tsfg_rt_string_copy_utf8_lossy(s_f{[f]d}, (uint8_t*)p{[i]d}_f{[f]d}_sbuf, 256u); if (need <= 256u) {{ p{[i]d}.", .{ .i = idx, .f = fi, .sl = fld.slot_index });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, ".data = p{[i]d}_f{[f]d}_sbuf; p{[i]d}.", .{ .i = idx, .f = fi });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, ".len = (uint32_t)need; }} else {{ p{[i]d}_f{[f]d}_hbuf = (char*)malloc(need); if (!p{[i]d}_f{[f]d}_hbuf) {{ tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); tsfg__rc = TSFG_TRAP_OOM; goto tsfg__cleanup; }} tsfg_rt_string_copy_utf8_lossy(s_f{[f]d}, (uint8_t*)p{[i]d}_f{[f]d}_hbuf, need); p{[i]d}.", .{ .i = idx, .f = fi });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, ".data = p{d}_f{d}_hbuf; p{d}.", .{ idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, ".len = (uint32_t)need; } } }\n");
                        try heap_bufs.append(allocator, try allocator.print("p{d}_f{d}_hbuf", .{ idx, fi }));
                    };
                    try out.print(allocator, "    if (args != NULL && argc > {d}u) {s}_dec_{s}(eng, args[{d}], &p{d});\n", .{ idx, snake, st.name, idx, idx });
                }
            },
            .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                const tn = if (p.ty == .tagged_union) try allocator.dupe(u8, p.struct_name.?) else try bg.containerNameAlloc(allocator, tr);
                defer allocator.free(tn);
                try out.print(allocator, "    {s} p{d}; memset(&p{d}, 0, sizeof(p{d}));\n    if (args != NULL && argc > {d}u) {s}_dec_{s}(eng, args[{d}], &p{d});\n", .{ tn, idx, idx, idx, idx, snake, tn, idx, idx });
            },
            .void => {},
        }
    }

    if (has_scratch) {
        emitted_goto = true;
        try out.appendSlice(allocator, "    if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) { tsfg__rc = tsfg_rt_get_trap(eng); goto tsfg__cleanup; }\n");
    }

    try out.appendSlice(allocator, "    ");
    switch (f.ret) {
        .void => {},
        .string => try out.print(allocator, "{s}StrView ret = ", .{pascal}),
        .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => try out.appendSlice(allocator, "void* ret = "),
        .scratch_span_u8, .read_scratch_span_u8, .read_span, .mut_span, .read_scratch_span, .scratch_span, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .tagged_union => try out.appendSlice(allocator, "uint64_t ret = "),
        else => try out.print(allocator, "{s} ret = ", .{f.ret.cTypeName()}),
    }
    try out.print(allocator, "ctx->vtable->{s}(user_data", .{fi_name});
    for (f.params, 0..) |p, idx| {
        if (p.ty == .value_struct or p.ty == .tagged_union or p.ty.isInlineContainer()) try out.print(allocator, ", &p{d}", .{idx}) else try out.print(allocator, ", p{d}", .{idx});
    }
    try out.appendSlice(allocator, ");\n");
    try emitCBoxReturn(out, allocator, f.ret);
    for (f.params, 0..) |p, idx| if (p.ty == .mut_span or p.ty == .scratch_span) {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty };
        try out.print(allocator, "    if (p{d}_pinned && p{d}_sp_slot[0].payload != 0 && tsfg_rt_span_is_mutable(eng, tsfg_val_as_ptr(p{d}_sp_slot[0])) != 0) {{\n        TsfgVal wb_slot[1]; wb_slot[0] = tsfg_val_undef(); TsfgAotShadowFrame wb_sf = {{ 0u, 0u, 0u, (uint8_t*)wb_slot, sizeof(wb_slot), NULL }}; tsfg_rt_push_shadow_frame(eng, &wb_sf);\n        for (uint32_t wi = 0u; wi < p{d}_slen; ++wi) {{ ", .{ idx, idx, idx, idx });
        try appendCEncElemStmt(out, allocator, snake, tr.elem.?.*, "eng", "p_wb_item", "&wb_slot[0]");
        const wb_repl = try allocator.print("p{d}.data[wi]", .{idx});
        defer allocator.free(wb_repl);
        const pos = std.mem.lastIndexOf(u8, out.items, "p_wb_item").?;
        try out.replaceRange(allocator, pos, "p_wb_item".len, wb_repl);
        try out.print(allocator, " if (p{d}_sp_slot[0].payload != 0) tsfg_rt_span_set_unchecked(eng, tsfg_val_as_ptr(p{d}_sp_slot[0]), wi, wb_slot[0]); }}\n        tsfg_rt_pop_shadow_frame(eng, &wb_sf);\n    }}\n", .{ idx, idx });
    };
    try out.appendSlice(allocator, "    tsfg__rc = tsfg_rt_get_trap(eng);\n");
    if (emitted_goto) try out.appendSlice(allocator, "tsfg__cleanup:\n    if (tsfg__rc != TSFG_TRAP_NONE && out_val) *out_val = tsfg_val_undef();\n");
    var rev_i = span_idxs.items.len;
    while (rev_i > 0) {
        rev_i -= 1;
        const si = span_idxs.items[rev_i];
        try out.print(allocator, "    if (p{d}_pinned) tsfg_rt_pop_shadow_frame(eng, &p{d}_sf);\n", .{ si, si });
    }
    for (heap_bufs.items) |bn| try out.print(allocator, "    if ({s}) free({s});\n", .{ bn, bn });
    try out.appendSlice(allocator, "    return tsfg__rc;\n}\n\n");
}

fn emitCBoxReturn(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ret: bg.HostType) !void {
    switch (ret) {
        .void => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_undef();\n"),
        .bool => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_bool(ret);\n"),
        .u8, .u16 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32((uint32_t)ret);\n"),
        .i8, .i16 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32((int32_t)ret);\n"),
        .i32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32(ret);\n"),
        .u32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32(ret);\n"),
        .i64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i64(ret);\n"),
        .u64, .handle => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u64(ret);\n"),
        .fx32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32(ret.raw);\n"),
        .fx64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i64(ret.raw);\n"),
        .f32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_f32(ret);\n"),
        .f64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_f64(ret);\n"),
        .vec2f => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_vec2f(ret.x, ret.y);\n"),
        .vec2fx => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u64((uint64_t)(uint32_t)ret.x | ((uint64_t)(uint32_t)ret.y << 32));\n"),
        .vec3f => try out.appendSlice(allocator, "    if (out_val) { TsfgVal rv = tsfg_val_undef(); rv.tag = (uint16_t)TSFG_TAG_VEC3F; rv.payload = tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, 0.0f); *out_val = rv; }\n"),
        .vec4f, .quatf => try out.print(allocator, "    if (out_val) {{ TsfgVal rv = tsfg_val_undef(); rv.tag = (uint16_t){s}; rv.payload = tsfg_rt_vec4_pack(eng, ret.x, ret.y, ret.z, ret.w); *out_val = rv; }}\n", .{ret.valTagName()}),
        .mat4f => try out.appendSlice(allocator, "    if (out_val) { TsfgVal rv = tsfg_val_undef(); rv.tag = (uint16_t)TSFG_TAG_MAT4F; rv.payload = tsfg_rt_mat4_pack(eng, &ret.c0.x); *out_val = rv; }\n"),
        .vec3fx => try out.appendSlice(allocator, "    if (out_val) { uint64_t h = tsfg_rt_scratch_alloc_span_h(eng, 0u, (uint32_t)sizeof(ret), 1u); uint32_t bl = 0u; uint8_t* dst = (uint8_t*)tsfg_rt_scratch_span_bytes(eng, h, &bl); if (dst && bl >= sizeof(ret)) memcpy(dst, &ret, sizeof(ret)); *out_val = tsfg_val_scratch_span(h); }\n"),
        .string => try out.appendSlice(allocator, "    void* ret_str = tsfg_rt_alloc_string_utf8(eng, (const uint8_t*)(ret.data ? ret.data : \"\"), ret.len);\n    if (out_val) *out_val = tsfg_val_string(ret_str);\n"),
        .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.appendSlice(allocator, "    if (out_val) *out_val = ret ? tsfg_val_array(ret) : tsfg_val_null();\n"),
        .value_struct => try out.appendSlice(allocator, "    if (out_val) *out_val = ret ? tsfg_val_ref(ret) : tsfg_val_null();\n"),
        else => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_scratch_span(ret);\n"),
    }
}

fn emitCExports(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    snake: []const u8,
    pascal: []const u8,
    upper: []const u8,
    exports_prefix: ?[]const u8,
    is_comp: bool,
) !void {
    var filtered: std.ArrayList(bg.FnDecl) = .empty;
    defer filtered.deinit(allocator);
    for (spec.exports) |ex| if (bg.matchesExportFilter(ex.name, exports_prefix)) try filtered.append(allocator, ex);

    const s_tag = if (is_comp) "CompartmentExports" else "ScriptExports";
    const c_pfx = if (is_comp) "compartment_" else "";
    if (!is_comp) {
        try out.print(allocator, "#define {s}_EXPORT_FN_COUNT {d}u\n#define {s}_INVALID_FN_IDX 0xFFFFFFFFu\n\n", .{ upper, filtered.items.len, upper });
    }
    try out.print(allocator, "typedef struct {s}{s} {{\n", .{ pascal, s_tag });
    if (is_comp) try out.appendSlice(allocator, "    TsfgCompartmentHandle comp;\n");
    try out.appendSlice(allocator, "    TsfgEngineHandle eng;\n    TsfgModuleHandle mod;\n    uint32_t bound_count;\n");
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    uint32_t fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, ";\n");
    }
    try out.print(allocator, "}} {s}{s};\n\n", .{ pascal, s_tag });

    if (is_comp) {
        try out.print(allocator, "static inline int32_t {s}_bind_compartment_exports(TsfgCompartmentHandle comp, TsfgEngineHandle eng, TsfgModuleHandle mod, {s}{s}* out) {{\n    if (!out) return -1;\n    out->comp = comp; out->eng = eng; out->mod = mod; out->bound_count = 0u;\n", .{ snake, pascal, s_tag });
    } else {
        try out.print(allocator, "static inline int32_t {s}_bind_exports(TsfgEngineHandle eng, TsfgModuleHandle mod, {s}{s}* out) {{\n    if (!out) return -1;\n    out->eng = eng; out->mod = mod; out->bound_count = 0u;\n", .{ snake, pascal, s_tag });
    }
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    out->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.print(allocator, " = {s}_INVALID_FN_IDX;\n", .{upper});
    }
    try out.print(allocator, "    if ({s}!mod) return -1;\n", .{if (is_comp) "!comp || " else "!eng || "});
    if (filtered.items.len > 0) {
        if (is_comp) {
            for (filtered.items, 0..) |ex, fi| {
                try out.appendSlice(allocator, "    out->fn_");
                try bg.appendSanitizedIdent(out, allocator, ex.name);
                try out.print(allocator, " = {d}u; out->bound_count += 1u;\n", .{fi});
            }
        } else {
            try out.appendSlice(allocator, "    uint32_t idx = 0u;\n");
            for (filtered.items) |ex| {
                try out.print(allocator, "    if (tsfg_module_find_export(mod, \"{s}\", &idx) == 0) {{ out->fn_", .{ex.name});
                try bg.appendSanitizedIdent(out, allocator, ex.name);
                try out.appendSlice(allocator, " = idx; out->bound_count += 1u; }\n");
            }
        }
    }
    try out.appendSlice(allocator, "    return 0;\n}\n\n");

    if (is_comp) {
        try out.print(allocator, "static inline int32_t {s}_compartment_register_host_vtable(TsfgCompartmentHandle comp, {s}HostContext* ctx) {{\n    if (!comp || !ctx || !ctx->vtable) return -1;\n", .{ snake, pascal });
        for (spec.functions) |f| {
            var fid: std.ArrayList(u8) = .empty;
            defer fid.deinit(allocator);
            try bg.appendSanitizedIdent(&fid, allocator, f.name);
            try out.print(allocator, "    if (ctx->vtable->{s} && tsfg_compartment_register_host_fn(comp, \"{s}\", {s}_trampoline_{s}) != 0) return -1;\n", .{ fid.items, f.name, snake, fid.items });
        }
        try out.appendSlice(allocator, "    return 0;\n}\n\n");
    }

    for (filtered.items) |ex| {
        var ex_id: std.ArrayList(u8) = .empty;
        defer ex_id.deinit(allocator);
        try bg.appendSanitizedIdent(&ex_id, allocator, ex.name);
        const en = ex_id.items;

        try out.print(allocator, "static inline int32_t {s}_{s}call_{s}(const {s}{s}* tsfg__exp", .{ snake, c_pfx, en, pascal, s_tag });
        for (ex.params) |p| {
            try out.appendSlice(allocator, ", ");
            try appendCParamType(out, allocator, p, pascal);
            try bg.appendSanitizedIdent(out, allocator, p.name);
        }
        switch (ex.ret) {
            .void => {},
            .string => try out.appendSlice(allocator, ", char* tsfg__out_buf, size_t tsfg__out_cap, size_t* tsfg__out_len"),
            .value_struct, .tagged_union => try out.print(allocator, ", {s}* tsfg__out_ret", .{ex.ret_struct_name.?}),
            .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                const cn = try bg.containerNameAlloc(allocator, ex.ret_type_ref.?);
                defer allocator.free(cn);
                try out.print(allocator, ", {s}* tsfg__out_ret", .{cn});
            },
            else => try out.print(allocator, ", {s}* tsfg__out_ret", .{ex.ret.cTypeName()}),
        }
        try out.appendSlice(allocator, ") {\n");
        try out.print(allocator, "    if (!tsfg__exp || {s}!tsfg__exp->mod || tsfg__exp->fn_{s} == {s}_INVALID_FN_IDX) return -1;\n", .{ if (is_comp) "!tsfg__exp->comp || " else "!tsfg__exp->eng || ", en, upper });
        if (is_comp) try out.appendSlice(allocator, "    if (tsfg_compartment_is_tripped(tsfg__exp->comp)) return TSFG_TRAP_CAPABILITY_DENIED;\n");

        if (!is_comp and ex.canUseFastEvalI32()) {
            try out.print(allocator, "    int32_t tsfg__i32_out = 0;\n    int32_t tsfg__rc = {s}({s}tsfg__exp->mod, tsfg__exp->fn_{s}", .{ if (is_comp) "tsfg_compartment_call_i32" else "tsfg_module_eval_i32", if (is_comp) "tsfg__exp->comp, " else "", en });
            if (ex.params.len >= 1) { try out.appendSlice(allocator, ", (int32_t)"); try bg.appendSanitizedIdent(out, allocator, ex.params[0].name); } else try out.appendSlice(allocator, ", 0");
            if (ex.params.len >= 2) { try out.appendSlice(allocator, ", (int32_t)"); try bg.appendSanitizedIdent(out, allocator, ex.params[1].name); } else try out.appendSlice(allocator, ", 0");
            try out.appendSlice(allocator, ", &tsfg__i32_out);\n");
            if (ex.ret == .bool) try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = (tsfg__i32_out != 0);\n") else if (ex.ret == .u32) try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = (uint32_t)tsfg__i32_out;\n") else if (ex.ret != .void) try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = ({s})tsfg__i32_out;\n", .{ex.ret.cTypeName()});
            try out.appendSlice(allocator, "    return tsfg__rc;\n}\n\n");
            continue;
        }

        var has_managed = false;
        for (ex.params) |p| {
            if (p.ty == .string or p.ty == .value_struct or p.ty.isInlineContainer() or p.ty == .tagged_union or p.ty == .vec2fx or p.ty == .vec3fx) has_managed = true;
        }
        if (ex.params.len > 0) {
            try out.print(allocator, "    TsfgVal tsfg__args[{d}]; memset(tsfg__args, 0, sizeof(tsfg__args));\n", .{ex.params.len});
            if (has_managed) try out.appendSlice(allocator, "    if (tsfg__exp->eng) tsfg_rt_clear_trap_if_idle(tsfg__exp->eng);\n    bool tsfg__alloc_err = false;\n    TsfgAotShadowFrame tsfg__sf = { 0u, 0u, 0u, (uint8_t*)tsfg__args, sizeof(tsfg__args), NULL };\n    if (tsfg__exp->eng) tsfg_rt_push_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n");
            for (ex.params, 0..) |p, idx| {
                var pnm_buf: std.ArrayList(u8) = .empty;
                defer pnm_buf.deinit(allocator);
                try bg.appendSanitizedIdent(&pnm_buf, allocator, p.name);
                const pn = pnm_buf.items;
                const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
                switch (p.ty) {
                    .string => try out.print(allocator, "    {{ void* so = tsfg__exp->eng ? tsfg_rt_alloc_string_utf8(tsfg__exp->eng, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len) : NULL; if (!so) tsfg__alloc_err = true; tsfg__args[{d}] = tsfg_val_string(so); }}\n", .{ pn, pn, pn, idx }),
                    .vec3f => try out.print(allocator, "    if (tsfg__exp->eng) {{ tsfg__args[{d}].tag = (uint16_t)TSFG_TAG_VEC3F; tsfg__args[{d}].payload = tsfg_rt_vec4_pack(tsfg__exp->eng, {s}.x, {s}.y, {s}.z, 0.0f); }}\n", .{ idx, idx, pn, pn, pn }),
                    .vec4f, .quatf => try out.print(allocator, "    if (tsfg__exp->eng) {{ tsfg__args[{d}].tag = (uint16_t){s}; tsfg__args[{d}].payload = tsfg_rt_vec4_pack(tsfg__exp->eng, {s}.x, {s}.y, {s}.z, {s}.w); }}\n", .{ idx, p.ty.valTagName(), idx, pn, pn, pn, pn }),
                    .mat4f => try out.print(allocator, "    if (tsfg__exp->eng) {{ tsfg__args[{d}].tag = (uint16_t)TSFG_TAG_MAT4F; tsfg__args[{d}].payload = tsfg_rt_mat4_pack(tsfg__exp->eng, &{s}.c0.x); }}\n", .{ idx, idx, pn }),
                    .value_struct => {
                        const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                        if (cStructIsInlineFlatOrStr(st)) {
                            try out.print(allocator, "    if ({s} != NULL && tsfg__exp->eng) {{\n        void* o = tsfg_rt_alloc_obj(tsfg__exp->eng, 1ULL, {d}u, {d}u);\n        if (!o) tsfg__alloc_err = true;\n        tsfg__args[{d}] = tsfg_val_ref(o);\n        if (o != NULL) {{\n", .{ pn, 1 + 2 * st.fields.len, st.fields.len, idx });
                            for (st.fields) |fld| {
                                var fnb: std.ArrayList(u8) = .empty;
                                defer fnb.deinit(allocator);
                                try bg.appendSanitizedIdent(&fnb, allocator, fld.name);
                                const fe = try allocator.print("{s}->{s}", .{ pn, fnb.items });
                                defer allocator.free(fe);
                                if (fld.ty == .string) {
                                    try out.print(allocator, "            {{ void* so = tsfg_rt_alloc_string_utf8(tsfg__exp->eng, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len); if (!so) tsfg__alloc_err = true; o = tsfg_val_as_ptr(tsfg__args[{d}]); tsfg_rt_obj_set_scalar(o, {d}u, (uint64_t)(so ? TSFG_TAG_STRING : TSFG_TAG_NULL)); tsfg_rt_obj_set_scalar(o, {d}u, (uint64_t)(uintptr_t)so); tsfg_rt_obj_set_ref(tsfg__exp->eng, o, {d}u, so); }}\n", .{ fe, fe, fe, idx, 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1, fld.slot_index });
                                } else {
                                    try out.appendSlice(allocator, "            { TsfgVal fv = ");
                                    try bg.appendValBoxExpr(out, allocator, fld.ty, fe, false);
                                    try out.print(allocator, "; o = tsfg_val_as_ptr(tsfg__args[{d}]); tsfg_rt_obj_set_scalar(o, {d}u, (uint64_t)fv.tag); tsfg_rt_obj_set_scalar(o, {d}u, fv.payload); }}\n", .{ idx, 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
                                }
                            }
                            try out.print(allocator, "        }}\n    }} else {{ tsfg__args[{d}] = tsfg_val_null(); }}\n", .{idx});
                        } else {
                            try out.print(allocator, "    if ({s} != NULL && tsfg__exp->eng) {s}_enc_{s}(tsfg__exp->eng, {s}, &tsfg__args[{d}]); else tsfg__args[{d}] = tsfg_val_null();\n", .{ pn, snake, st.name, pn, idx, idx });
                        }
                    },
                    .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                        const tn = if (p.ty == .tagged_union) try allocator.dupe(u8, p.struct_name.?) else try bg.containerNameAlloc(allocator, tr);
                        defer allocator.free(tn);
                        try out.print(allocator, "    if ({s} != NULL && tsfg__exp->eng) {s}_enc_{s}(tsfg__exp->eng, {s}, &tsfg__args[{d}]); else tsfg__args[{d}] = tsfg_val_null();\n", .{ pn, snake, tn, pn, idx, idx });
                    },
                    .vec2fx => try out.print(allocator, "    if (tsfg__exp->eng) {s}_enc_TsfgVec2fx(tsfg__exp->eng, &{s}, &tsfg__args[{d}]);\n", .{ snake, pn, idx }),
                    .vec3fx => try out.print(allocator, "    if (tsfg__exp->eng) {s}_enc_TsfgVec3fx(tsfg__exp->eng, &{s}, &tsfg__args[{d}]);\n", .{ snake, pn, idx }),
                    else => { try out.print(allocator, "    tsfg__args[{d}] = ", .{idx}); try bg.appendValBoxExpr(out, allocator, p.ty, pn, false); try out.appendSlice(allocator, ";\n"); },
                }
            }
            if (has_managed) try out.appendSlice(allocator, "    if (tsfg__exp->eng) { int32_t tr = tsfg_rt_get_trap(tsfg__exp->eng); if (tsfg__alloc_err || tr != TSFG_TRAP_NONE) { tsfg_rt_pop_shadow_frame(tsfg__exp->eng, &tsfg__sf); return (tr == TSFG_TRAP_OOM) ? 3 : 2; } }\n");
        }
        try out.appendSlice(allocator, "    TsfgVal tsfg__ret = tsfg_val_undef();\n");
        const call_args = if (ex.params.len > 0) "tsfg__args" else "NULL";
        if (is_comp) {
            try out.print(allocator, "    int32_t tsfg__rc = tsfg_compartment_call(tsfg__exp->comp, tsfg__exp->mod, \"{s}\", {s}, {d}u, &tsfg__ret);\n", .{ ex.name, call_args, ex.params.len });
        } else {
            try out.print(allocator, "    int32_t tsfg__rc = tsfg_module_call_idx(tsfg__exp->mod, tsfg__exp->fn_{s}, {s}, {d}u, &tsfg__ret);\n", .{ en, call_args, ex.params.len });
        }
        switch (ex.ret) {
            .void => {},
            .string => try out.appendSlice(allocator, "    if (tsfg__rc == 0) { size_t need = 0u; if (tsfg__ret.tag == TSFG_TAG_STRING && tsfg__ret.payload != 0) { void* so = tsfg_val_as_ptr(tsfg__ret); if (so) { size_t cap = (tsfg__out_buf && tsfg__out_cap > 0u) ? (tsfg__out_cap - 1u) : 0u; need = tsfg_rt_string_copy_utf8_lossy(so, (uint8_t*)tsfg__out_buf, cap); if (tsfg__out_buf && tsfg__out_cap > 0u) tsfg__out_buf[need < tsfg__out_cap ? need : (tsfg__out_cap - 1u)] = '\\0'; } } else if (tsfg__out_buf && tsfg__out_cap > 0u) tsfg__out_buf[0] = '\\0'; if (tsfg__out_len) *tsfg__out_len = need; }\n"),
            .vec3f => try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL && tsfg__exp->eng) { float xyzw[4] = {0}; memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); if (tsfg_rt_vec4_unpack(tsfg__exp->eng, TSFG_TAG_VEC3F, tsfg__ret.tag, tsfg__ret.payload, xyzw)) { tsfg__out_ret->x = xyzw[0]; tsfg__out_ret->y = xyzw[1]; tsfg__out_ret->z = xyzw[2]; } }\n"),
            .vec4f, .quatf => try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL && tsfg__exp->eng) {{ float xyzw[4] = {{0}}; memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); if (tsfg_rt_vec4_unpack(tsfg__exp->eng, {s}, tsfg__ret.tag, tsfg__ret.payload, xyzw)) {{ tsfg__out_ret->x = xyzw[0]; tsfg__out_ret->y = xyzw[1]; tsfg__out_ret->z = xyzw[2]; tsfg__out_ret->w = xyzw[3]; }} }}\n", .{ex.ret.valTagName()}),
            .mat4f => try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL && tsfg__exp->eng) { float m16[16]; memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); if (tsfg_rt_mat4_unpack(tsfg__exp->eng, tsfg__ret.tag, tsfg__ret.payload, m16)) memcpy(tsfg__out_ret, m16, sizeof(m16)); }\n"),
            .vec2fx => try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {{ memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); {s}_dec_TsfgVec2fx(tsfg__exp->eng, tsfg__ret, tsfg__out_ret); }}\n", .{snake}),
            .value_struct => {
                const st = spec.findStruct(ex.ret_struct_name.?) orelse unreachable;
                if (cStructIsInlineFlatOrStr(st) and !st.has_string_field) {
                    try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) { memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); if (tsfg__ret.tag == TSFG_TAG_REF && tsfg__ret.payload != 0) { void* ro = tsfg_val_as_ptr(tsfg__ret); if (ro) {\n");
                    for (st.fields) |fld| {
                        try out.print(allocator, "        {{ TsfgVal fv = tsfg_val_undef(); fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(ro, {d}u); fv.payload = tsfg_rt_obj_get_scalar(ro, {d}u); tsfg__out_ret->", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, " = ");
                        try bg.appendValUnboxExpr(out, allocator, fld.ty, "fv", false);
                        try out.appendSlice(allocator, "; }\n");
                    }
                    try out.appendSlice(allocator, "    } } }\n");
                } else {
                    try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {{ memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); {s}_dec_{s}(tsfg__exp->eng, tsfg__ret, tsfg__out_ret); }}\n", .{ snake, st.name });
                }
            },
            .tagged_union => try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {{ memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); {s}_dec_{s}(tsfg__exp->eng, tsfg__ret, tsfg__out_ret); }}\n", .{ snake, ex.ret_struct_name.? }),
            .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                const cn = try bg.formatTypeRefIdentAlloc(allocator, ex.ret_type_ref.?);
                defer allocator.free(cn);
                try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {{ memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); {s}_dec_{s}(tsfg__exp->eng, tsfg__ret, tsfg__out_ret); }}\n", .{ snake, cn });
            },
            .vec3fx => try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {{ memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret)); {s}_dec_TsfgVec3fx(tsfg__exp->eng, tsfg__ret, tsfg__out_ret); }}\n", .{snake}),
            else => {
                try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = ");
                try bg.appendValUnboxExpr(out, allocator, ex.ret, "tsfg__ret", false);
                try out.appendSlice(allocator, ";\n");
            },
        }
        if (ex.params.len > 0 and has_managed) try out.appendSlice(allocator, "    if (tsfg__exp->eng) tsfg_rt_pop_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n");
        try out.appendSlice(allocator, "    return tsfg__rc;\n}\n\n");
    }
}

test "bindgen-c emits fixed C arrays, tagged union payload, and _Static_assert snapshot" {
    const alloc = std.testing.allocator;
    const src =
        \\@value
        \\export class VecBag {
        \\  weights: FixedArray<f32, 4>;
        \\  grid: FixedArray<FixedArray<u8, 2>, 3>;
        \\}
        \\@value
        \\export class Circle {
        \\  readonly kind: "circle";
        \\  radius: f32;
        \\}
        \\@value
        \\export class Box {
        \\  readonly kind: "box";
        \\  w: f32;
        \\  h: f32;
        \\}
        \\export type Shape = Circle | Box;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const c_hdr = try generateCHeaderAlloc(alloc, &spec, "shapes.ts", "geom");
    defer alloc.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "float weights[4];") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "uint8_t grid[3][2];") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(VecBag) == 24u, \"VecBag size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(_Alignof(VecBag) == 4u, \"VecBag align mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "typedef enum ShapeTag {") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "ShapeTag_Box = 0,") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "ShapeTag_Circle = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(Shape) == 12u, \"Shape size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(offsetof(Shape, payload) == 4u, \"Shape payload offset mismatch\");") != null);

    // Numeric discriminants preserve literal tag values without alphabetical renumbering.
    const num_src =
        \\@value export class AltA { readonly kind: 10; x: f32; }
        \\@value export class AltB { readonly kind: 2; y: f32; }
        \\export type NumU = AltA | AltB;
    ;
    var num_spec = (try bg.parseHostSourceAlloc(alloc, num_src)).ok;
    defer num_spec.deinit();
    const num_c = try generateCHeaderAlloc(alloc, &num_spec, "num.ts", "num");
    defer alloc.free(num_c);
    try std.testing.expect(std.mem.indexOf(u8, num_c, "NumUTag_AltA = 10,") != null);
    try std.testing.expect(std.mem.indexOf(u8, num_c, "NumUTag_AltB = 2") != null);

    var big_src: std.ArrayList(u8) = .empty;
    defer big_src.deinit(alloc);
    for (0..257) |i| try big_src.print(alloc, "@value class V{d} {{ x: u32; }}\n", .{i});
    try big_src.appendSlice(alloc, "export type BigU = V0");
    for (1..257) |i| try big_src.print(alloc, " | V{d}", .{i});
    try big_src.appendSlice(alloc, ";\n");
    var big_spec = (try bg.parseHostSourceAlloc(alloc, big_src.items)).ok;
    defer big_spec.deinit();
    const big_c = try generateCHeaderAlloc(alloc, &big_spec, "big.ts", "big");
    defer alloc.free(big_c);
    try std.testing.expect(std.mem.indexOf(u8, big_c, "typedef struct BigU {\n    uint16_t tag;") != null);
    try std.testing.expect(std.mem.indexOf(u8, big_c, "_Static_assert(sizeof(BigU) == 8u, \"BigU size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, big_c, "_Static_assert(offsetof(BigU, payload) == 4u, \"BigU payload offset mismatch\");") != null);
}

test "bindgen-c trampoline routes OOM and scratch traps through reverse-order goto cleanup" {
    const alloc = std.testing.allocator;
    const src =
        \\@value export class NonFlatMsg { label: string; pos: Vec3f; }
        \\declare function take_all(s: string, raw: u8[], a: ReadSpan<f32>, b: Span<i32>, m: NonFlatMsg): void;
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const hdr = try generateCHeaderAlloc(alloc, &spec, "cleanup.ts", "cln");
    defer alloc.free(hdr);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "goto tsfg__cleanup;") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "tsfg__cleanup:") != null);
    const pop_b = std.mem.indexOf(u8, hdr, "if (p3_pinned) tsfg_rt_pop_shadow_frame(eng, &p3_sf);").?;
    const pop_a = std.mem.indexOf(u8, hdr, "if (p2_pinned) tsfg_rt_pop_shadow_frame(eng, &p2_sf);").?;
    try std.testing.expect(pop_b < pop_a);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "if (!p4_f0_hbuf) { tsfg_rt_set_trap(eng, TSFG_TRAP_OOM); tsfg__rc = TSFG_TRAP_OOM; goto tsfg__cleanup; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "return TSFG_TRAP_OOM;") == null);
}
