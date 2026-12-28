// SPDX-License-Identifier: MIT
//! Rust 1.100 (`--edition 2021`) source emitter for `tsfgc bindgen --lang rust`.
//! Generates `#[repr(C)]` structs/unions with compile-time `size_of`/`align_of`/`offset_of!`
//! assertions, lifetime-bounded `ReadSpan<'a, T>` / `MutSpan<'a, T>` wrappers, full
//! `TSFG_TAG_REF`/`TSFG_TAG_ARRAY`/`TSFG_TAG_SPAN` marshaling with RAII `ScopedShadowFrame`
//! GC rooting, `--exports`, and `--compartment` wrappers.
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
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false",
        "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
        "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while",
        "abstract", "become", "box", "do", "final", "macro", "override", "priv", "try", "typeof", "unsized", "virtual", "yield",
    };
    for (kws) |kw| if (std.mem.eql(u8, name, kw)) return true;
    return false;
}

fn appendRustIdent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (isRustKeyword(name)) { try out.print(allocator, "r#{s}", .{name}); return; }
    for (name) |c| try out.append(allocator, if (c == '$') '_' else c);
}

fn rustScalarTypeName(ty: HostType) []const u8 {
    return switch (ty) {
        .void => "()", .bool => "bool", .u8 => "u8", .i8 => "i8", .u16 => "u16", .i16 => "i16",
        .i32 => "i32", .u32 => "u32", .i64 => "i64", .u64 => "u64", .f32 => "f32", .f64 => "f64",
        .vec2f => "TsfgVec2f", .vec3f => "TsfgVec3f", .vec4f => "TsfgVec4f", .quatf => "TsfgQuatf",
        .mat4f => "TsfgMat4f", .fx32 => "TsfgFx32", .fx64 => "TsfgFx64", .vec2fx => "TsfgVec2fx",
        .vec3fx => "TsfgVec3fx", .handle => "TsfgResourceHandle", .string => "StrView",
        .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => "ReadSpan<'a, u8>",
        else => "*mut core::ffi::c_void",
    };
}

fn appendRustTypeRef(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, with_lifetime: bool) !void {
    switch (tr.ty) {
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => { try out.append(allocator, '['); try appendRustTypeRef(out, allocator, tr.elem.?.*, with_lifetime); try out.print(allocator, "; {d}]", .{tr.array_len}); },
        .small_vec, .bit_set, .fixed_map, .fixed_set => { const cn = try bg.containerNameAlloc(allocator, tr); defer allocator.free(cn); try out.appendSlice(allocator, cn); },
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
    return f.ret.isSpan() or f.ret == .arr_u8;
}

fn emitRustDerivedContainer(out: *std.ArrayList(u8), allocator: std.mem.Allocator, dc: *const DerivedContainer) !void {
    try out.print(allocator, "#[repr(C)]\n#[derive(Copy, Clone)]\npub struct {s} {{\n", .{dc.name});
    switch (dc.kind) {
        .small_vec => { try out.appendSlice(allocator, "    pub data: ["); try appendRustTypeRef(out, allocator, dc.tr.elem.?.*, false); try out.print(allocator, "; {d}],\n    pub len: u32,\n", .{dc.tr.array_len}); },
        .bit_set => try out.print(allocator, "    pub words: [u64; {d}],\n", .{dc.word_count}),
        .fixed_map => {
            try out.appendSlice(allocator, "    pub keys: ["); try appendRustTypeRef(out, allocator, dc.tr.elem.?.*, false);
            try out.print(allocator, "; {d}],\n    pub vals: [", .{dc.tr.array_len}); try appendRustTypeRef(out, allocator, dc.tr.val.?.*, false);
            try out.print(allocator, "; {d}],\n    pub states: [u8; {d}],\n    pub size: u32,\n", .{ dc.tr.array_len, dc.tr.array_len });
        },
        .fixed_set => { try out.appendSlice(allocator, "    pub keys: ["); try appendRustTypeRef(out, allocator, dc.tr.elem.?.*, false); try out.print(allocator, "; {d}],\n    pub states: [u8; {d}],\n    pub size: u32,\n", .{ dc.tr.array_len, dc.tr.array_len }); },
    }
    try out.print(allocator, "}}\nimpl Default for {s} {{ fn default() -> Self {{ unsafe {{ core::mem::zeroed() }} }} }}\nconst _: () = {{\n    assert!(core::mem::size_of::<{s}>() == {d}); assert!(core::mem::align_of::<{s}>() == {d});\n", .{ dc.name, dc.name, dc.byte_size, dc.name, dc.alignment });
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
    try out.print(allocator, "}}\nimpl Default for {s} {{ fn default() -> Self {{ unsafe {{ core::mem::zeroed() }} }} }}\n", .{st.name});
    if (st.needsStaticAssert()) {
        try out.print(allocator, "const _: () = {{\n    assert!(core::mem::size_of::<{s}>() == {d}); assert!(core::mem::align_of::<{s}>() == {d});\n", .{ st.name, st.byte_size, st.name, st.alignment });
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
    for (u.variants) |v| { try out.appendSlice(allocator, "    "); try appendRustIdent(out, allocator, v.tag_name); try out.print(allocator, " = {d},\n", .{v.tag_value}); }
    try out.print(allocator, "}}\n#[repr(C)]\n#[derive(Copy, Clone)]\npub union {s}Payload {{\n", .{u.name});
    for (u.variants) |v| { try out.appendSlice(allocator, "    pub "); try appendRustIdent(out, allocator, v.member_name); try out.print(allocator, ": {s},\n", .{v.struct_name}); }
    try out.print(allocator, "}}\n#[repr(C)]\n#[derive(Copy, Clone)]\npub struct {s} {{ pub tag: {s}, pub payload: {s}Payload }}\nimpl Default for {s} {{ fn default() -> Self {{ unsafe {{ core::mem::zeroed() }} }} }}\nconst _: () = {{\n    assert!(core::mem::size_of::<{s}>() == {d}); assert!(core::mem::align_of::<{s}>() == {d}); assert!(core::mem::offset_of!({s}, payload) == {d});\n}};\n\n", .{ u.name, tag_ty, u.name, u.name, u.name, u.byte_size, u.name, u.alignment, u.name, u.payload_offset });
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
        else => try out.appendSlice(allocator, "Default::default()"),
    }
}

fn appendRustDecElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, eng_e: []const u8, val_e: []const u8, dst_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
            try out.print(allocator, "{s} = ", .{dst_e});
            try appendRustUnboxExpr(out, allocator, tr.ty, val_e);
            try out.appendSlice(allocator, ";");
        },
        .vec3f => try out.print(allocator, "if {s}.tag == TSFG_TAG_VEC3F {{ let mut v = [0.0f32; 4]; if tsfg_rt_vec4_unpack({s}, TSFG_TAG_VEC3F as u32, {s}.tag as u32, {s}.payload, v.as_mut_ptr()) != 0 {{ {s} = TsfgVec3f {{ x: v[0], y: v[1], z: v[2], _pad: 0.0 }}; }} }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec4f, .quatf => try out.print(allocator, "if {s}.tag == {s} {{ let mut v = [0.0f32; 4]; if tsfg_rt_vec4_unpack({s}, {s} as u32, {s}.tag as u32, {s}.payload, v.as_mut_ptr()) != 0 {{ {s} = {s} {{ x: v[0], y: v[1], z: v[2], w: v[3] }}; }} }}", .{ val_e, tr.ty.valTagName(), eng_e, tr.ty.valTagName(), val_e, val_e, dst_e, rustScalarTypeName(tr.ty) }),
        .mat4f => try out.print(allocator, "if {s}.tag == TSFG_TAG_MAT4F {{ let mut m = [0.0f32; 16]; if tsfg_rt_mat4_unpack({s}, {s}.tag as u32, {s}.payload, m.as_mut_ptr()) != 0 {{ core::ptr::copy_nonoverlapping(m.as_ptr(), &mut {s}.c0.x as *mut f32, 16); }} }}", .{ val_e, eng_e, val_e, val_e, dst_e }),
        .vec2fx => try out.print(allocator, "tsfg_dec_TsfgVec2fx({s}, {s}, &mut {s});", .{ eng_e, val_e, dst_e }),
        .vec3fx => try out.print(allocator, "tsfg_dec_TsfgVec3fx({s}, {s}, &mut {s});", .{ eng_e, val_e, dst_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "tsfg_dec_{s}({s}, {s}, &mut {s});", .{ nm, eng_e, val_e, dst_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "tsfg_dec_{s}({s}, {s}, &mut {s});", .{ tr.type_name.?, eng_e, val_e, dst_e }),
        else => {},
    }
}

fn appendRustEncElemStmt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tr: TypeRef, eng_e: []const u8, src_e: []const u8, out_slot_e: []const u8) !void {
    switch (tr.ty) {
        .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
            try out.print(allocator, "*{s} = ", .{out_slot_e});
            try appendRustBoxExpr(out, allocator, tr.ty, src_e);
            try out.appendSlice(allocator, ";");
        },
        .vec3f => try out.print(allocator, "*{s} = TsfgVal {{ tag: TSFG_TAG_VEC3F, flags: 0, aux: 0, payload: tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, 0.0) }};", .{ out_slot_e, eng_e, src_e, src_e, src_e }),
        .vec4f, .quatf => try out.print(allocator, "*{s} = TsfgVal {{ tag: {s}, flags: 0, aux: 0, payload: tsfg_rt_vec4_pack({s}, {s}.x, {s}.y, {s}.z, {s}.w) }};", .{ out_slot_e, tr.ty.valTagName(), eng_e, src_e, src_e, src_e, src_e }),
        .mat4f => try out.print(allocator, "*{s} = TsfgVal {{ tag: TSFG_TAG_MAT4F, flags: 0, aux: 0, payload: tsfg_rt_mat4_pack({s}, &{s}.c0.x as *const f32) }};", .{ out_slot_e, eng_e, src_e }),
        .string => try out.print(allocator, "let so = tsfg_rt_alloc_string_utf8({s}, {s}.data, {s}.len); *{s} = TsfgVal {{ tag: if so.is_null() {{ TSFG_TAG_NULL }} else {{ TSFG_TAG_STRING }}, flags: 0, aux: 0, payload: so as usize as u64 }};", .{ eng_e, src_e, src_e, out_slot_e }),
        .vec2fx => try out.print(allocator, "tsfg_enc_TsfgVec2fx({s}, &{s}, {s});", .{ eng_e, src_e, out_slot_e }),
        .vec3fx => try out.print(allocator, "tsfg_enc_TsfgVec3fx({s}, &{s}, {s});", .{ eng_e, src_e, out_slot_e }),
        .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
            const nm = try bg.formatTypeRefIdentAlloc(allocator, tr);
            defer allocator.free(nm);
            try out.print(allocator, "tsfg_enc_{s}({s}, &{s}, {s});", .{ nm, eng_e, src_e, out_slot_e });
        },
        .value_struct, .tagged_union => try out.print(allocator, "tsfg_enc_{s}({s}, &{s}, {s});", .{ tr.type_name.?, eng_e, src_e, out_slot_e }),
        else => try out.print(allocator, "*{s} = TsfgVal::undef();", .{out_slot_e}),
    }
}

fn appendRustTuUnpack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, raw: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "{s} != 0", .{raw}),
        .u8 => try out.print(allocator, "{s} as u8", .{raw}),
        .i8 => try out.print(allocator, "{s} as u8 as i8", .{raw}),
        .u16 => try out.print(allocator, "{s} as u16", .{raw}),
        .i16 => try out.print(allocator, "{s} as u16 as i16", .{raw}),
        .i32 => try out.print(allocator, "{s} as u32 as i32", .{raw}),
        .u32 => try out.print(allocator, "{s} as u32", .{raw}),
        .f32 => try out.print(allocator, "f32::from_bits({s} as u32)", .{raw}),
        .fx32 => try out.print(allocator, "TsfgFx32 {{ raw: {s} as u32 as i32 }}", .{raw}),
        .i64 => try out.print(allocator, "{s} as i64", .{raw}),
        .u64 => try out.print(allocator, "{s}", .{raw}),
        .f64 => try out.print(allocator, "f64::from_bits({s})", .{raw}),
        .fx64 => try out.print(allocator, "TsfgFx64 {{ raw: {s} as i64 }}", .{raw}),
        .handle => try out.print(allocator, "TsfgResourceHandle::from_u64({s})", .{raw}),
        else => try out.appendSlice(allocator, "Default::default()"),
    }
}

fn appendRustTuPack(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ty: HostType, expr: []const u8) !void {
    switch (ty) {
        .bool => try out.print(allocator, "if {s} {{ 1u64 }} else {{ 0u64 }}", .{expr}),
        .u8, .u16, .u32 => try out.print(allocator, "{s} as u64", .{expr}),
        .i8, .i16, .i32 => try out.print(allocator, "{s} as i32 as u32 as u64", .{expr}),
        .f32 => try out.print(allocator, "{s}.to_bits() as u64", .{expr}),
        .fx32 => try out.print(allocator, "{s}.raw as u32 as u64", .{expr}),
        .i64 => try out.print(allocator, "{s} as u64", .{expr}),
        .u64 => try out.print(allocator, "{s}", .{expr}),
        .f64 => try out.print(allocator, "{s}.to_bits()", .{expr}),
        .fx64 => try out.print(allocator, "{s}.raw as u64", .{expr}),
        .handle => try out.print(allocator, "{s}.to_u64()", .{expr}),
        else => try out.appendSlice(allocator, "0u64"),
    }
}

fn emitRustMarshalHelpers(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
    try out.appendSlice(allocator,
        \\struct ScopedShadowFrame { eng: TsfgEngineHandle, frame: ::std::boxed::Box<TsfgAotShadowFrame> }
        \\impl ScopedShadowFrame {
        \\    unsafe fn push(eng: TsfgEngineHandle, slots: &mut [TsfgVal]) -> Self {
        \\        let mut frame = ::std::boxed::Box::new(TsfgAotShadowFrame { code_id: 0, pc_offset: 0, reserved: 0, frame_mem: slots.as_mut_ptr() as *mut u8, frame_len: slots.len() * core::mem::size_of::<TsfgVal>(), prev: core::ptr::null_mut() });
        \\        if !eng.is_null() { tsfg_rt_push_shadow_frame(eng, &mut *frame); }
        \\        Self { eng, frame }
        \\    }
        \\}
        \\impl Drop for ScopedShadowFrame { fn drop(&mut self) { if !self.eng.is_null() { unsafe { tsfg_rt_pop_shadow_frame(self.eng, &mut *self.frame); } } } }
        \\unsafe fn tsfg_set_ref_field(eng: TsfgEngineHandle, parent_slot: *const TsfgVal, fi: u32, child_slot: *const TsfgVal) {
        \\    let op = (*parent_slot).payload as usize as *mut core::ffi::c_void;
        \\    if op.is_null() { return; }
        \\    tsfg_rt_obj_set_scalar(op, 1 + 2 * fi, (*child_slot).tag as u64);
        \\    tsfg_rt_obj_set_scalar(op, 1 + 2 * fi + 1, 0);
        \\    tsfg_rt_obj_set_ref(eng, op, fi, (*child_slot).payload as usize as *mut core::ffi::c_void);
        \\}
        \\unsafe fn tsfg_dec_TsfgVec2fx(eng: TsfgEngineHandle, v: TsfgVal, out: &mut TsfgVec2fx) {
        \\    if v.tag == TSFG_TAG_REF && v.payload != 0 {
        \\        let o = v.payload as usize as *mut core::ffi::c_void;
        \\        out.x = val_as_i32(TsfgVal { tag: tsfg_rt_obj_get_scalar(o, 1) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 2) });
        \\        out.y = val_as_i32(TsfgVal { tag: tsfg_rt_obj_get_scalar(o, 3) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 4) });
        \\    } else if v.tag == TSFG_TAG_U64 {
        \\        out.x = v.payload as u32 as i32; out.y = (v.payload >> 32) as u32 as i32;
        \\    } else if v.tag == TSFG_TAG_SCRATCH_SPAN {
        \\        let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl);
        \\        if !bp.is_null() && (bl as usize) >= core::mem::size_of::<TsfgVec2fx>() { core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<TsfgVec2fx>()); }
        \\    }
        \\}
        \\unsafe fn tsfg_enc_TsfgVec2fx(eng: TsfgEngineHandle, src: &TsfgVec2fx, out_slot: *mut TsfgVal) {
        \\    let o = tsfg_rt_alloc_obj(eng, 1, 5, 2);
        \\    if o.is_null() { *out_slot = TsfgVal::undef(); return; }
        \\    *out_slot = TsfgVal { tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 };
        \\    tsfg_rt_obj_set_scalar(o, 1, TSFG_TAG_I32 as u64); tsfg_rt_obj_set_scalar(o, 2, src.x as u32 as u64);
        \\    tsfg_rt_obj_set_scalar(o, 3, TSFG_TAG_I32 as u64); tsfg_rt_obj_set_scalar(o, 4, src.y as u32 as u64);
        \\}
        \\unsafe fn tsfg_dec_TsfgVec3fx(eng: TsfgEngineHandle, v: TsfgVal, out: &mut TsfgVec3fx) {
        \\    if v.tag == TSFG_TAG_REF && v.payload != 0 {
        \\        let o = v.payload as usize as *mut core::ffi::c_void;
        \\        out.x = val_as_i32(TsfgVal { tag: tsfg_rt_obj_get_scalar(o, 1) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 2) });
        \\        out.y = val_as_i32(TsfgVal { tag: tsfg_rt_obj_get_scalar(o, 3) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 4) });
        \\        out.z = val_as_i32(TsfgVal { tag: tsfg_rt_obj_get_scalar(o, 5) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 6) });
        \\    } else if v.tag == TSFG_TAG_SCRATCH_SPAN {
        \\        let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl);
        \\        if !bp.is_null() && (bl as usize) >= core::mem::size_of::<TsfgVec3fx>() { core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<TsfgVec3fx>()); }
        \\    }
        \\}
        \\unsafe fn tsfg_enc_TsfgVec3fx(eng: TsfgEngineHandle, src: &TsfgVec3fx, out_slot: *mut TsfgVal) {
        \\    let o = tsfg_rt_alloc_obj(eng, 1, 7, 3);
        \\    if o.is_null() { *out_slot = TsfgVal::undef(); return; }
        \\    *out_slot = TsfgVal { tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 };
        \\    tsfg_rt_obj_set_scalar(o, 1, TSFG_TAG_I32 as u64); tsfg_rt_obj_set_scalar(o, 2, src.x as u32 as u64);
        \\    tsfg_rt_obj_set_scalar(o, 3, TSFG_TAG_I32 as u64); tsfg_rt_obj_set_scalar(o, 4, src.y as u32 as u64);
        \\    tsfg_rt_obj_set_scalar(o, 5, TSFG_TAG_I32 as u64); tsfg_rt_obj_set_scalar(o, 6, src.z as u32 as u64);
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
        try appendRustTypeRef(&ty_s, allocator, fa.tr, false);
        try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    if (v.tag == TSFG_TAG_ARRAY || v.tag == TSFG_TAG_SPAN) && v.payload != 0 {{\n        let a = v.payload as usize as *mut core::ffi::c_void; let n = tsfg_rt_array_len(a).min({d});\n        for i in 0..n {{ let ev = tsfg_rt_array_get(eng, a, i); ", .{ fa.name, ty_s.items, fa.tr.array_len });
        try appendRustDecElemStmt(out, allocator, fa.tr.elem.?.*, "eng", "ev", "out[i as usize]");
        try out.print(allocator, " }}\n    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n}}\n", .{ ty_s.items, ty_s.items });
        try out.print(allocator, "unsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let mut tmp = [TsfgVal::undef(); 2]; let _sf = ScopedShadowFrame::push(eng, &mut tmp);\n    let a = tsfg_rt_alloc_array(eng, 0); if a.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    tmp[0] = TsfgVal {{ tag: TSFG_TAG_ARRAY, flags: 0, aux: 0, payload: a as usize as u64 }};\n    for i in 0..{d} {{ ", .{ fa.name, ty_s.items, fa.tr.array_len });
        try appendRustEncElemStmt(out, allocator, fa.tr.elem.?.*, "eng", "src[i]", "&mut tmp[1]");
        try out.appendSlice(allocator, " if tmp[0].payload != 0 { let _ = tsfg_rt_array_push(eng, tmp[0].payload as usize as *mut core::ffi::c_void, tmp[1]); } }\n    *out_slot = tmp[0];\n}\n");
    }

    for (spec.derived_containers) |dc| switch (dc.kind) {
        .small_vec => {
            try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    if v.tag == TSFG_TAG_REF && v.payload != 0 {{\n        let o = v.payload as usize as *mut core::ffi::c_void; let a = tsfg_rt_obj_get_ref(o, 0);\n        if !a.is_null() {{ let n = tsfg_rt_array_len(a).min({d}); for i in 0..n {{ let ev = tsfg_rt_array_get(eng, a, i); ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendRustDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.data[i as usize]");
            try out.print(allocator, " }} }}\n        out.len = val_as_u32(TsfgVal {{ tag: tsfg_rt_obj_get_scalar(o, 3) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 4) }}).min({d});\n    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n}}\n", .{ dc.tr.array_len, dc.name, dc.name });
            try out.print(allocator, "unsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let mut tmp = [TsfgVal::undef(); 3]; let _sf = ScopedShadowFrame::push(eng, &mut tmp);\n    let o = tsfg_rt_alloc_obj(eng, 1, 5, 2); if o.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    tmp[0] = TsfgVal {{ tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 }};\n    let a = tsfg_rt_alloc_array(eng, 0); if a.is_null() {{ *out_slot = tmp[0]; return; }}\n    tmp[1] = TsfgVal {{ tag: TSFG_TAG_ARRAY, flags: 0, aux: 0, payload: a as usize as u64 }};\n    for i in 0..{d} {{ ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendRustEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.data[i]", "&mut tmp[2]");
            try out.appendSlice(allocator, " if tmp[1].payload != 0 { let _ = tsfg_rt_array_push(eng, tmp[1].payload as usize as *mut core::ffi::c_void, tmp[2]); } }\n    tsfg_set_ref_field(eng, &tmp[0], 0, &tmp[1]);\n    if tmp[0].payload != 0 { let op = tmp[0].payload as usize as *mut core::ffi::c_void; tsfg_rt_obj_set_scalar(op, 3, TSFG_TAG_U32 as u64); tsfg_rt_obj_set_scalar(op, 4, src.len as u64); }\n    *out_slot = tmp[0];\n}\n");
        },
        .bit_set => {
            try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    if v.tag == TSFG_TAG_REF && v.payload != 0 {{\n        let a = tsfg_rt_obj_get_ref(v.payload as usize as *mut core::ffi::c_void, 0);\n        if !a.is_null() {{ let n = tsfg_rt_array_len(a).min({d}); for i in 0..n {{ out.words[i as usize] = val_as_u64(tsfg_rt_array_get(eng, a, i)); }} }}\n    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n}}\n", .{ dc.name, dc.name, dc.word_count, dc.name, dc.name });
            try out.print(allocator, "unsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let mut tmp = [TsfgVal::undef(); 2]; let _sf = ScopedShadowFrame::push(eng, &mut tmp);\n    let o = tsfg_rt_alloc_obj(eng, 1, 3, 1); if o.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    tmp[0] = TsfgVal {{ tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 }};\n    let a = tsfg_rt_alloc_array(eng, 0); if a.is_null() {{ *out_slot = tmp[0]; return; }}\n    tmp[1] = TsfgVal {{ tag: TSFG_TAG_ARRAY, flags: 0, aux: 0, payload: a as usize as u64 }};\n    for i in 0..{d} {{ if tmp[1].payload != 0 {{ let _ = tsfg_rt_array_push(eng, tmp[1].payload as usize as *mut core::ffi::c_void, val_u64(src.words[i])); }} }}\n    tsfg_set_ref_field(eng, &tmp[0], 0, &tmp[1]); *out_slot = tmp[0];\n}}\n", .{ dc.name, dc.name, dc.word_count });
        },
        .fixed_map => {
            try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    if v.tag == TSFG_TAG_REF && v.payload != 0 {{\n        let o = v.payload as usize as *mut core::ffi::c_void;\n        let a0 = tsfg_rt_obj_get_ref(o, 0); if !a0.is_null() {{ let n = tsfg_rt_array_len(a0).min({d}); for i in 0..n {{ let ev = tsfg_rt_array_get(eng, a0, i); ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendRustDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.keys[i as usize]");
            try out.print(allocator, " }} }}\n        let a1 = tsfg_rt_obj_get_ref(o, 1); if !a1.is_null() {{ let n = tsfg_rt_array_len(a1).min({d}); for i in 0..n {{ let ev = tsfg_rt_array_get(eng, a1, i); ", .{dc.tr.array_len});
            try appendRustDecElemStmt(out, allocator, dc.tr.val.?.*, "eng", "ev", "out.vals[i as usize]");
            try out.print(allocator, " }} }}\n        let a2 = tsfg_rt_obj_get_ref(o, 2); if !a2.is_null() {{ let _ = tsfg_rt_array_copy_u8(a2, out.states.as_mut_ptr(), {d}); }}\n        out.size = val_as_u32(TsfgVal {{ tag: tsfg_rt_obj_get_scalar(o, 7) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 8) }});\n    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n}}\n", .{ dc.tr.array_len, dc.name, dc.name });
            try out.print(allocator, "unsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let mut tmp = [TsfgVal::undef(); 3]; let _sf = ScopedShadowFrame::push(eng, &mut tmp);\n    let o = tsfg_rt_alloc_obj(eng, 1, 9, 4); if o.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    tmp[0] = TsfgVal {{ tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 }};\n    for fi in 0u32..3u32 {{\n        let a = tsfg_rt_alloc_array(eng, 0); if a.is_null() {{ *out_slot = tmp[0]; return; }} tmp[1] = TsfgVal {{ tag: TSFG_TAG_ARRAY, flags: 0, aux: 0, payload: a as usize as u64 }};\n        for i in 0..{d} {{ if fi == 0 {{ ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendRustEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.keys[i]", "&mut tmp[2]");
            try out.appendSlice(allocator, " } else if fi == 1 { ");
            try appendRustEncElemStmt(out, allocator, dc.tr.val.?.*, "eng", "src.vals[i]", "&mut tmp[2]");
            try out.appendSlice(allocator, " } else { tmp[2] = val_u32(src.states[i] as u32); } if tmp[1].payload != 0 { let _ = tsfg_rt_array_push(eng, tmp[1].payload as usize as *mut core::ffi::c_void, tmp[2]); } }\n        tsfg_set_ref_field(eng, &tmp[0], fi, &tmp[1]);\n    }\n    if tmp[0].payload != 0 { let op = tmp[0].payload as usize as *mut core::ffi::c_void; tsfg_rt_obj_set_scalar(op, 7, TSFG_TAG_U32 as u64); tsfg_rt_obj_set_scalar(op, 8, src.size as u64); }\n    *out_slot = tmp[0];\n}\n");
        },
        .fixed_set => {
            try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    if v.tag == TSFG_TAG_REF && v.payload != 0 {{\n        let o = v.payload as usize as *mut core::ffi::c_void;\n        let a0 = tsfg_rt_obj_get_ref(o, 0); if !a0.is_null() {{ let n = tsfg_rt_array_len(a0).min({d}); for i in 0..n {{ let ev = tsfg_rt_array_get(eng, a0, i); ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendRustDecElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "ev", "out.keys[i as usize]");
            try out.print(allocator, " }} }}\n        let a1 = tsfg_rt_obj_get_ref(o, 1); if !a1.is_null() {{ let _ = tsfg_rt_array_copy_u8(a1, out.states.as_mut_ptr(), {d}); }}\n        out.size = val_as_u32(TsfgVal {{ tag: tsfg_rt_obj_get_scalar(o, 5) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, 6) }});\n    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n}}\n", .{ dc.tr.array_len, dc.name, dc.name });
            try out.print(allocator, "unsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let mut tmp = [TsfgVal::undef(); 3]; let _sf = ScopedShadowFrame::push(eng, &mut tmp);\n    let o = tsfg_rt_alloc_obj(eng, 1, 7, 3); if o.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    tmp[0] = TsfgVal {{ tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 }};\n    for fi in 0u32..2u32 {{\n        let a = tsfg_rt_alloc_array(eng, 0); if a.is_null() {{ *out_slot = tmp[0]; return; }} tmp[1] = TsfgVal {{ tag: TSFG_TAG_ARRAY, flags: 0, aux: 0, payload: a as usize as u64 }};\n        for i in 0..{d} {{ if fi == 0 {{ ", .{ dc.name, dc.name, dc.tr.array_len });
            try appendRustEncElemStmt(out, allocator, dc.tr.elem.?.*, "eng", "src.keys[i]", "&mut tmp[2]");
            try out.appendSlice(allocator, " } else { tmp[2] = val_u32(src.states[i] as u32); } if tmp[1].payload != 0 { let _ = tsfg_rt_array_push(eng, tmp[1].payload as usize as *mut core::ffi::c_void, tmp[2]); } }\n        tsfg_set_ref_field(eng, &tmp[0], fi, &tmp[1]);\n    }\n    if tmp[0].payload != 0 { let op = tmp[0].payload as usize as *mut core::ffi::c_void; tsfg_rt_obj_set_scalar(op, 5, TSFG_TAG_U32 as u64); tsfg_rt_obj_set_scalar(op, 6, src.size as u64); }\n    *out_slot = tmp[0];\n}\n");
        },
    };

    for (spec.structs) |st| {
        const ms = st.maxSlotCount();
        try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    let _ = (eng, v, &out);\n    if v.tag == TSFG_TAG_REF && v.payload != 0 {{\n        let o = v.payload as usize as *mut core::ffi::c_void; let _ = o;\n", .{ st.name, st.name });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal or fld.ty == .string) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try appendRustIdent(&fnb, allocator, fld.name);
            const dst = try allocator.print("out.{s}", .{fnb.items});
            defer allocator.free(dst);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            if (tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, "        {{ let ct = tsfg_rt_obj_get_scalar(o, {d}) as u16; let cp = tsfg_rt_obj_get_ref(o, {d}); let fv = if !cp.is_null() {{ TsfgVal {{ tag: if ct != 0 {{ ct }} else {{ {s} }}, flags: 0, aux: 0, payload: cp as usize as u64 }} }} else {{ TsfgVal {{ tag: ct, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, {d}) }} }}; ", .{ 1 + 2 * fld.slot_index, fld.slot_index, if (tr.ty == .fixed_array) "TSFG_TAG_ARRAY" else "TSFG_TAG_REF", 1 + 2 * fld.slot_index + 1 });
                try appendRustDecElemStmt(out, allocator, tr, "eng", "fv", dst);
                try out.appendSlice(allocator, " }\n");
            } else {
                try out.print(allocator, "        {{ let fv = TsfgVal {{ tag: tsfg_rt_obj_get_scalar(o, {d}) as u16, flags: 0, aux: 0, payload: tsfg_rt_obj_get_scalar(o, {d}) }}; ", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
                try appendRustDecElemStmt(out, allocator, tr, "eng", "fv", dst);
                try out.appendSlice(allocator, " }\n");
            }
        }
        if (!st.has_string_field) try out.print(allocator, "    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n", .{ st.name, st.name }) else try out.appendSlice(allocator, "    }\n");
        try out.print(allocator, "}}\nunsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let _ = (eng, src);\n    let mut tmp = [TsfgVal::undef(); 2]; let _sf = ScopedShadowFrame::push(eng, &mut tmp);\n    let o = tsfg_rt_alloc_obj(eng, 1, {d}, {d}); if o.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    tmp[0] = TsfgVal {{ tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 }};\n", .{ st.name, st.name, 1 + 2 * ms, ms });
        for (st.fields) |fld| {
            if (fld.is_discriminant_literal) continue;
            var fnb: std.ArrayList(u8) = .empty;
            defer fnb.deinit(allocator);
            try appendRustIdent(&fnb, allocator, fld.name);
            const src_e = try allocator.print("src.{s}", .{fnb.items});
            defer allocator.free(src_e);
            const tr = fld.type_ref orelse TypeRef{ .ty = fld.ty };
            try out.appendSlice(allocator, "    ");
            try appendRustEncElemStmt(out, allocator, tr, "eng", src_e, "&mut tmp[1]");
            if (tr.ty == .string or tr.ty.isInlineContainer() or tr.ty == .value_struct or tr.ty == .tagged_union or tr.ty == .vec2fx or tr.ty == .vec3fx) {
                try out.print(allocator, " tsfg_set_ref_field(eng, &tmp[0], {d}, &tmp[1]);\n", .{fld.slot_index});
            } else {
                try out.print(allocator, " if tmp[0].payload != 0 {{ let op = tmp[0].payload as usize as *mut core::ffi::c_void; tsfg_rt_obj_set_scalar(op, {d}, tmp[1].tag as u64); tsfg_rt_obj_set_scalar(op, {d}, tmp[1].payload); }}\n", .{ 1 + 2 * fld.slot_index, 1 + 2 * fld.slot_index + 1 });
            }
        }
        try out.appendSlice(allocator, "    *out_slot = tmp[0];\n}\n");
    }

    for (spec.tagged_unions) |*u| {
        var plan = try bg.buildTuPlanAlloc(allocator, spec, u);
        defer plan.deinit(allocator);
        try out.print(allocator, "unsafe fn tsfg_dec_{s}(eng: TsfgEngineHandle, v: TsfgVal, out: &mut {s}) {{\n    if v.tag == TSFG_TAG_REF && v.payload != 0 {{\n        let o = v.payload as usize as *mut core::ffi::c_void; let tv = tsfg_rt_obj_get_scalar(o, 2) as {s};\n        out.tag = tv;\n        match tv {{\n", .{ u.name, u.name, if (plan.tag_is_u16) "u16" else "u8" });
        for (plan.variants) |vp| {
            const vtd = spec.findStruct(vp.struct_name) orelse continue;
            var mnb: std.ArrayList(u8) = .empty;
            defer mnb.deinit(allocator);
            try appendRustIdent(&mnb, allocator, vp.variant.member_name);
            try out.print(allocator, "            {d} => {{ let {s}pl = {s}::default();\n", .{ vp.variant.tag_value, if (vp.leaves.len > 0) "mut " else "", vp.struct_name });
            for (vp.leaves) |lf| {
                var fnb: std.ArrayList(u8) = .empty;
                defer fnb.deinit(allocator);
                try appendRustIdent(&fnb, allocator, vtd.fields[lf.field_idx].name);
                const raw = try allocator.print("tsfg_rt_obj_get_scalar(o, {d})", .{1 + 2 * lf.word_slot + 1});
                defer allocator.free(raw);
                try out.print(allocator, "                pl.{s}{s} = ", .{ fnb.items, lf.leaf_path });
                try appendRustTuUnpack(out, allocator, lf.leaf_ty, raw);
                try out.appendSlice(allocator, ";\n");
            }
            try out.print(allocator, "                out.payload.{s} = pl; }}\n", .{mnb.items});
        }
        try out.print(allocator, "            _ => {{}}\n        }}\n    }} else if v.tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, v.payload, &mut bl); if !bp.is_null() && (bl as usize) >= core::mem::size_of::<{s}>() {{ core::ptr::copy_nonoverlapping(bp, out as *mut _ as *mut u8, core::mem::size_of::<{s}>()); }} }}\n}}\n", .{ u.name, u.name });
        const nf = 1 + plan.word_count;
        try out.print(allocator, "unsafe fn tsfg_enc_{s}(eng: TsfgEngineHandle, src: &{s}, out_slot: *mut TsfgVal) {{\n    let o = tsfg_rt_alloc_obj(eng, 1, {d}, {d}); if o.is_null() {{ *out_slot = TsfgVal::undef(); return; }}\n    *out_slot = TsfgVal {{ tag: TSFG_TAG_REF, flags: 0, aux: 0, payload: o as usize as u64 }};\n    tsfg_rt_obj_set_scalar(o, 1, TSFG_TAG_U32 as u64); tsfg_rt_obj_set_scalar(o, 2, src.tag as u64);\n", .{ u.name, u.name, 1 + 2 * nf, nf });
        for (plan.word_is_u64, 0..) |is64, wi| try out.print(allocator, "    tsfg_rt_obj_set_scalar(o, {d}, {s} as u64); tsfg_rt_obj_set_scalar(o, {d}, 0);\n", .{ 1 + 2 * (1 + wi), if (is64) "TSFG_TAG_U64" else "TSFG_TAG_U32", 1 + 2 * (1 + wi) + 1 });
        try out.appendSlice(allocator, "    match src.tag {\n");
        for (plan.variants) |vp| {
            const vtd = spec.findStruct(vp.struct_name) orelse continue;
            var mnb: std.ArrayList(u8) = .empty;
            defer mnb.deinit(allocator);
            try appendRustIdent(&mnb, allocator, vp.variant.member_name);
            try out.print(allocator, "        {d} => {{\n", .{vp.variant.tag_value});
            for (vp.leaves) |lf| {
                var fnb: std.ArrayList(u8) = .empty;
                defer fnb.deinit(allocator);
                try appendRustIdent(&fnb, allocator, vtd.fields[lf.field_idx].name);
                const expr = try allocator.print("src.payload.{s}.{s}{s}", .{ mnb.items, fnb.items, lf.leaf_path });
                defer allocator.free(expr);
                try out.print(allocator, "            tsfg_rt_obj_set_scalar(o, {d}, ", .{1 + 2 * lf.word_slot + 1});
                try appendRustTuPack(out, allocator, lf.leaf_ty, expr);
                try out.appendSlice(allocator, ");\n");
            }
            try out.appendSlice(allocator, "        }\n");
        }
        try out.appendSlice(allocator, "        _ => {}\n    }\n}\n");
    }
    try out.append(allocator, '\n');
}

fn emitRustTypesTopo(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec) !void {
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

pub fn generateRustWithOptionsAlloc(allocator: std.mem.Allocator, spec: *const ParsedSpec, input_label: []const u8, opts: RustGenOpts) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "// SPDX-License-Identifier: MIT\n//! Auto-generated by `tsfgc bindgen --lang rust` from {s}. DO NOT EDIT.\n#![allow(non_camel_case_types, non_snake_case, dead_code)]\n\n", .{input_label});
    try out.appendSlice(allocator,
        \\pub type TsfgEngineHandle = *mut core::ffi::c_void;
        \\pub type TsfgModuleHandle = *mut core::ffi::c_void;
        \\pub type TsfgCompartmentHandle = *mut core::ffi::c_void;
        \\pub const TSFG_TAG_UNDEFINED: u16 = 0; pub const TSFG_TAG_NULL: u16 = 1; pub const TSFG_TAG_BOOL: u16 = 2;
        \\pub const TSFG_TAG_I32: u16 = 3; pub const TSFG_TAG_F64: u16 = 4; pub const TSFG_TAG_REF: u16 = 5;
        \\pub const TSFG_TAG_ARRAY: u16 = 7; pub const TSFG_TAG_SPAN: u16 = 8; pub const TSFG_TAG_STRING: u16 = 9;
        \\pub const TSFG_TAG_I64: u16 = 10; pub const TSFG_TAG_U32: u16 = 11; pub const TSFG_TAG_U64: u16 = 12;
        \\pub const TSFG_TAG_F32: u16 = 13; pub const TSFG_TAG_SCRATCH_SPAN: u16 = 16; pub const TSFG_TAG_VEC2F: u16 = 17;
        \\pub const TSFG_TAG_VEC3F: u16 = 18; pub const TSFG_TAG_VEC4F: u16 = 19; pub const TSFG_TAG_QUATF: u16 = 20; pub const TSFG_TAG_MAT4F: u16 = 21;
        \\pub const TSFG_TRAP_NONE: i32 = 0; pub const TSFG_TRAP_OOM: i32 = 12; pub const TSFG_TRAP_INVALID_HANDLE: i32 = 13; pub const TSFG_TRAP_CAPABILITY_DENIED: i32 = 17;
        \\
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug)]
        \\pub struct TsfgVal { pub tag: u16, pub flags: u16, pub aux: u32, pub payload: u64 }
        \\impl TsfgVal { #[inline] pub const fn undef() -> Self { Self { tag: 0, flags: 0, aux: 0, payload: 0 } } }
        \\#[repr(C)]
        \\pub struct TsfgAotShadowFrame { pub code_id: u64, pub pc_offset: u32, pub reserved: u32, pub frame_mem: *mut u8, pub frame_len: usize, pub prev: *mut TsfgAotShadowFrame }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug, PartialEq, Eq)]
        \\pub struct TsfgResourceHandle { pub index: u32, pub generation: u32 }
        \\impl TsfgResourceHandle {
        \\    #[inline] pub const fn to_u64(self) -> u64 { (self.index as u64) | ((self.generation as u64) << 32) }
        \\    #[inline] pub const fn from_u64(raw: u64) -> Self { Self { index: raw as u32, generation: (raw >> 32) as u32 } }
        \\}
        \\const _: () = {
        \\    assert!(core::mem::size_of::<TsfgVal>() == 16 && core::mem::align_of::<TsfgVal>() == 8);
        \\    assert!(core::mem::size_of::<TsfgAotShadowFrame>() == 40 && core::mem::offset_of!(TsfgAotShadowFrame, pc_offset) == 8 && core::mem::offset_of!(TsfgAotShadowFrame, prev) == 32);
        \\    assert!(core::mem::size_of::<TsfgResourceHandle>() == 8 && core::mem::align_of::<TsfgResourceHandle>() == 4 && core::mem::offset_of!(TsfgResourceHandle, generation) == 4);
        \\};
        \\
        \\#[repr(transparent)] #[derive(Copy, Clone, Debug)] pub struct ReadSpan<'a, T>(pub &'a [T]);
        \\impl<'a, T> ReadSpan<'a, T> {
        \\    #[inline] pub fn as_slice(&self) -> &'a [T] { self.0 }
        \\    #[inline] pub fn len(&self) -> usize { self.0.len() }
        \\    #[inline] pub fn is_empty(&self) -> bool { self.0.is_empty() }
        \\    #[inline] pub fn from_slice(s: &'a [T]) -> Self { Self(s) }
        \\}
        \\impl<'a, T> core::ops::Deref for ReadSpan<'a, T> { type Target = [T]; #[inline] fn deref(&self) -> &[T] { self.0 } }
        \\#[repr(transparent)] #[derive(Debug)] pub struct MutSpan<'a, T>(pub &'a mut [T]);
        \\impl<'a, T> MutSpan<'a, T> {
        \\    #[inline] pub fn as_slice(&self) -> &[T] { self.0 }
        \\    #[inline] pub fn as_mut_slice(&mut self) -> &mut [T] { self.0 }
        \\    #[inline] pub fn len(&self) -> usize { self.0.len() }
        \\    #[inline] pub fn is_empty(&self) -> bool { self.0.is_empty() }
        \\    #[inline] pub fn from_slice_mut(s: &'a mut [T]) -> Self { Self(s) }
        \\}
        \\impl<'a, T> core::ops::Deref for MutSpan<'a, T> { type Target = [T]; #[inline] fn deref(&self) -> &[T] { self.0 } }
        \\impl<'a, T> core::ops::DerefMut for MutSpan<'a, T> { #[inline] fn deref_mut(&mut self) -> &mut [T] { self.0 } }
        \\
        \\#[repr(C)] #[derive(Copy, Clone, Debug)] pub struct StrView { pub data: *const u8, pub len: u32 }
        \\impl Default for StrView { fn default() -> Self { Self { data: core::ptr::null(), len: 0 } } }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug)] pub struct TsfgVec2f { pub x: f32, pub y: f32 }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug)] pub struct TsfgVec3f { pub x: f32, pub y: f32, pub z: f32, pub _pad: f32 }
        \\#[repr(C, align(16))] #[derive(Copy, Clone, Default, Debug)] pub struct TsfgVec4f { pub x: f32, pub y: f32, pub z: f32, pub w: f32 }
        \\#[repr(C, align(16))] #[derive(Copy, Clone, Default, Debug)] pub struct TsfgQuatf { pub x: f32, pub y: f32, pub z: f32, pub w: f32 }
        \\#[repr(C, align(16))] #[derive(Copy, Clone, Default, Debug)] pub struct TsfgMat4f { pub c0: TsfgVec4f, pub c1: TsfgVec4f, pub c2: TsfgVec4f, pub c3: TsfgVec4f }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug, PartialEq, Eq)] pub struct TsfgFx32 { pub raw: i32 }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug, PartialEq, Eq)] pub struct TsfgFx64 { pub raw: i64 }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug, PartialEq, Eq)] pub struct TsfgVec2fx { pub x: i32, pub y: i32 }
        \\#[repr(C)] #[derive(Copy, Clone, Default, Debug, PartialEq, Eq)] pub struct TsfgVec3fx { pub x: i32, pub y: i32, pub z: i32 }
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
        \\    pub fn tsfg_engine_get_user_data(eng: TsfgEngineHandle) -> *mut core::ffi::c_void;
        \\    pub fn tsfg_engine_set_user_data(eng: TsfgEngineHandle, user_data: *mut core::ffi::c_void);
        \\    pub fn tsfg_rt_set_gc_stress(eng: TsfgEngineHandle, enabled: i32);
        \\    pub fn tsfg_rt_clear_trap_if_idle(eng: TsfgEngineHandle);
        \\    pub fn tsfg_rt_push_shadow_frame(eng: TsfgEngineHandle, frame: *mut TsfgAotShadowFrame);
        \\    pub fn tsfg_rt_pop_shadow_frame(eng: TsfgEngineHandle, frame: *mut TsfgAotShadowFrame);
        \\    pub fn tsfg_rt_register_host_fn(eng: TsfgEngineHandle, name: *const core::ffi::c_char, fn_ptr: TsfgHotNativeFn) -> i32;
        \\    pub fn tsfg_rt_set_trap(eng: TsfgEngineHandle, trap_code: i32);
        \\    pub fn tsfg_rt_get_trap(eng: TsfgEngineHandle) -> i32;
        \\    pub fn tsfg_rt_alloc_obj(eng: TsfgEngineHandle, type_id: u64, scalar_fields: u32, ref_fields: u32) -> *mut core::ffi::c_void;
        \\    pub fn tsfg_rt_obj_get_scalar(obj: *mut core::ffi::c_void, idx: u32) -> u64;
        \\    pub fn tsfg_rt_obj_set_scalar(obj: *mut core::ffi::c_void, idx: u32, val: u64);
        \\    pub fn tsfg_rt_obj_get_ref(obj: *mut core::ffi::c_void, idx: u32) -> *mut core::ffi::c_void;
        \\    pub fn tsfg_rt_obj_set_ref(eng: TsfgEngineHandle, obj: *mut core::ffi::c_void, idx: u32, child: *mut core::ffi::c_void);
        \\    pub fn tsfg_rt_alloc_array(eng: TsfgEngineHandle, initial_len: u32) -> *mut core::ffi::c_void;
        \\    pub fn tsfg_rt_array_len(arr: *mut core::ffi::c_void) -> u32;
        \\    pub fn tsfg_rt_array_get(eng: TsfgEngineHandle, arr: *mut core::ffi::c_void, idx: u32) -> TsfgVal;
        \\    pub fn tsfg_rt_array_set(eng: TsfgEngineHandle, arr: *mut core::ffi::c_void, idx: u32, val: TsfgVal);
        \\    pub fn tsfg_rt_array_push(eng: TsfgEngineHandle, arr: *mut core::ffi::c_void, val: TsfgVal) -> u32;
        \\    pub fn tsfg_rt_byte_array_data(arr_obj: *mut core::ffi::c_void, out_len: *mut u32) -> *const u8;
        \\    pub fn tsfg_rt_array_copy_u8(arr_obj: *mut core::ffi::c_void, out_buf: *mut u8, out_cap: usize) -> usize;
        \\    pub fn tsfg_rt_span_len(eng: TsfgEngineHandle, span_obj: *mut core::ffi::c_void) -> u32;
        \\    pub fn tsfg_rt_span_is_mutable(eng: TsfgEngineHandle, span_obj: *mut core::ffi::c_void) -> i32;
        \\    pub fn tsfg_rt_span_get_unchecked(eng: TsfgEngineHandle, span_obj: *mut core::ffi::c_void, idx: u32) -> TsfgVal;
        \\    pub fn tsfg_rt_span_set_unchecked(eng: TsfgEngineHandle, span_obj: *mut core::ffi::c_void, idx: u32, val: TsfgVal);
        \\    pub fn tsfg_rt_scratch_mark_gen(eng: TsfgEngineHandle) -> u64;
        \\    pub fn tsfg_rt_scratch_rewind_gen(eng: TsfgEngineHandle, mark_gen: u64) -> i32;
        \\    pub fn tsfg_rt_scratch_alloc_span_h(eng: TsfgEngineHandle, elem_kind: u32, len: u32, is_mut: u32) -> u64;
        \\    pub fn tsfg_rt_scratch_span_bytes(eng: TsfgEngineHandle, handle: u64, out_len: *mut u32) -> *const u8;
        \\    pub fn tsfg_rt_vec4_pack(eng: TsfgEngineHandle, x: f32, y: f32, z: f32, w: f32) -> u64;
        \\    pub fn tsfg_rt_vec4_unpack(eng: TsfgEngineHandle, expected_tag: u32, actual_tag: u32, payload: u64, out_xyzw: *mut f32) -> i32;
        \\    pub fn tsfg_rt_mat4_pack(eng: TsfgEngineHandle, cols_f32x16: *const f32) -> u64;
        \\    pub fn tsfg_rt_mat4_unpack(eng: TsfgEngineHandle, actual_tag: u32, payload: u64, out_f32x16: *mut f32) -> i32;
        \\    pub fn tsfg_rt_alloc_string_utf8(eng: TsfgEngineHandle, utf8: *const u8, byte_len: u32) -> *mut core::ffi::c_void;
        \\    pub fn tsfg_rt_string_copy_utf8_lossy(str_obj: *mut core::ffi::c_void, out_buf: *mut u8, out_cap: usize) -> usize;
        \\    pub fn tsfg_module_find_export(mod_h: TsfgModuleHandle, export_name: *const core::ffi::c_char, out_fn_idx: *mut u32) -> i32;
        \\    pub fn tsfg_module_eval_i32(mod_h: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *mut i32) -> i32;
        \\    pub fn tsfg_module_call_idx(mod_h: TsfgModuleHandle, fn_idx: u32, args: *const TsfgVal, argc: u32, out_val: *mut TsfgVal) -> i32;
        \\    pub fn tsfg_compartment_register_host_fn(comp: TsfgCompartmentHandle, name: *const core::ffi::c_char, fn_ptr: TsfgHotNativeFn) -> i32;
        \\    pub fn tsfg_compartment_is_tripped(comp: TsfgCompartmentHandle) -> i32;
        \\    pub fn tsfg_compartment_call_i32(comp: TsfgCompartmentHandle, mod_h: TsfgModuleHandle, fn_idx: u32, arg0: i32, arg1: i32, out_val: *mut i32) -> i32;
        \\    pub fn tsfg_compartment_call(comp: TsfgCompartmentHandle, mod_h: TsfgModuleHandle, export_name: *const core::ffi::c_char, args: *const TsfgVal, argc: u32, out_val: *mut TsfgVal) -> i32;
        \\    pub fn tsfg_compartment_get_last_error(comp: TsfgCompartmentHandle, out_buf: *mut u8, out_cap: usize) -> usize;
        \\}
        \\
        \\#[inline] pub fn val_bool(b: bool) -> TsfgVal { TsfgVal { tag: TSFG_TAG_BOOL, flags: 0, aux: 0, payload: if b { 1 } else { 0 } } }
        \\#[inline] pub fn val_i32(x: i32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_I32, flags: 0, aux: 0, payload: x as u32 as u64 } }
        \\#[inline] pub fn val_u32(x: u32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_U32, flags: 0, aux: 0, payload: x as u64 } }
        \\#[inline] pub fn val_i64(x: i64) -> TsfgVal { TsfgVal { tag: TSFG_TAG_I64, flags: 0, aux: 0, payload: x as u64 } }
        \\#[inline] pub fn val_u64(x: u64) -> TsfgVal { TsfgVal { tag: TSFG_TAG_U64, flags: 0, aux: 0, payload: x } }
        \\#[inline] pub fn val_f32(x: f32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_F32, flags: 0, aux: 0, payload: if x.is_nan() { 0x7fc00000 } else { x.to_bits() as u64 } } }
        \\#[inline] pub fn val_f64(x: f64) -> TsfgVal { TsfgVal { tag: TSFG_TAG_F64, flags: 0, aux: 0, payload: if x.is_nan() { 0x7ff8000000000000 } else { x.to_bits() } } }
        \\#[inline] pub fn val_vec2f(x: f32, y: f32) -> TsfgVal { TsfgVal { tag: TSFG_TAG_VEC2F, flags: 0, aux: 0, payload: (if x.is_nan() { 0x7fc00000u64 } else { x.to_bits() as u64 }) | ((if y.is_nan() { 0x7fc00000u64 } else { y.to_bits() as u64 }) << 32) } }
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
                if ((ty == .f32 or ty == .f64) and !c.is_float) try out.appendSlice(allocator, ".0");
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
                if (m.raw_value) |rv| { try out.appendSlice(allocator, " = "); try bg.appendCleanedNumeric(&out, allocator, rv); try out.appendSlice(allocator, ",\n"); } else try out.print(allocator, " = {d},\n", .{m.value});
            }
            try out.appendSlice(allocator, "}\n\n");
        }
    }

    try emitRustTypesTopo(&out, allocator, spec);
    try emitRustMarshalHelpers(&out, allocator, spec);

    try out.appendSlice(allocator, "pub trait HostApi {\n");
    for (spec.functions) |f| {
        var fid: std.ArrayList(u8) = .empty;
        defer fid.deinit(allocator);
        try appendRustIdent(&fid, allocator, f.name);
        try out.print(allocator, "    fn {s}{s}({s}self", .{ fid.items, if (fnNeedsLifetime(f)) "<'a>" else "", if (f.ret.isSpan() or f.ret == .arr_u8) "&'a mut " else "&mut " });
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

    for (spec.functions) |f| try emitRustTrampoline(&out, allocator, spec, f);

    try out.appendSlice(allocator, "/// # Safety\n/// `eng` must stay valid and `tsfg_engine_get_user_data(eng)` must point to a live `H`.\npub unsafe fn register_all_host_fns<H: HostApi>(eng: TsfgEngineHandle) -> bool {\n    if eng.is_null() { return false; }\n");
    for (spec.functions) |f| {
        var fid: std.ArrayList(u8) = .empty;
        defer fid.deinit(allocator);
        try appendRustIdent(&fid, allocator, f.name);
        try out.print(allocator, "    if tsfg_rt_register_host_fn(eng, b\"{s}\\0\".as_ptr() as *const core::ffi::c_char, Some(trampoline_{s}::<H>)) != 0 {{ return false; }}\n", .{ f.name, fid.items });
    }
    try out.appendSlice(allocator, "    true\n}\n");

    if (opts.emit_exports) try emitRustExports(&out, allocator, spec, opts.exports_prefix, false);
    if (spec.shouldEmitCompartment(opts.emit_compartment)) try emitRustExports(&out, allocator, spec, opts.exports_prefix, true);
    return out.toOwnedSlice(allocator);
}

fn emitRustTrampoline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, spec: *const ParsedSpec, f: bg.FnDecl) !void {
    var fid: std.ArrayList(u8) = .empty;
    defer fid.deinit(allocator);
    try appendRustIdent(&fid, allocator, f.name);
    try out.print(allocator, "unsafe extern \"C\" fn trampoline_{s}<H: HostApi>(eng: TsfgEngineHandle, _env: *mut core::ffi::c_void, args_ptr: *const TsfgVal, argc: u32, out_val: *mut TsfgVal) -> i32 {{\n    let raw = tsfg_engine_get_user_data(eng);\n    if raw.is_null() {{ if !out_val.is_null() {{ *out_val = TsfgVal::undef(); }} tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE); return TSFG_TRAP_INVALID_HANDLE; }}\n    let host = &mut *(raw as *mut H);\n    let {s}: &[TsfgVal] = if !args_ptr.is_null() && argc > 0 {{ core::slice::from_raw_parts(args_ptr, argc as usize) }} else {{ &[] }};\n", .{ fid.items, if (f.params.len > 0) "args" else "_args" });

    for (f.params, 0..) |p, idx| {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty, .type_name = p.struct_name };
        switch (p.ty) {
            .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
                const expr = try allocator.print("args[{d}]", .{idx});
                defer allocator.free(expr);
                try out.print(allocator, "    let p{d}: {s} = if args.len() > {d} {{ ", .{ idx, rustScalarTypeName(p.ty), idx });
                try appendRustUnboxExpr(out, allocator, p.ty, expr);
                try out.appendSlice(allocator, " } else { Default::default() };\n");
            },
            .vec3f, .vec4f, .quatf, .mat4f, .vec2fx, .vec3fx, .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set => {
                var ty_buf: std.ArrayList(u8) = .empty;
                defer ty_buf.deinit(allocator);
                try appendRustTypeRef(&ty_buf, allocator, tr, false);
                try out.print(allocator, "    let mut p{d}: {s} = Default::default();\n", .{ idx, ty_buf.items });
                if (p.ty == .value_struct) if (spec.findStruct(p.struct_name.?)) |st| {
                    for (st.fields, 0..) |fld, fi| if (fld.ty == .string) {
                        var fnb: std.ArrayList(u8) = .empty;
                        defer fnb.deinit(allocator);
                        try appendRustIdent(&fnb, allocator, fld.name);
                        try out.print(allocator, "    let mut p{[i]d}_f{[f]d}_sbuf = [0u8; 256]; let mut p{[i]d}_f{[f]d}_hbuf: Vec<u8> = Vec::new();\n    if args.len() > {[i]d} && args[{[i]d}].tag == TSFG_TAG_REF && args[{[i]d}].payload != 0 {{ let so = tsfg_rt_obj_get_ref(args[{[i]d}].payload as usize as *mut core::ffi::c_void, {[sl]d}); if !so.is_null() {{ let need = tsfg_rt_string_copy_utf8_lossy(so, p{[i]d}_f{[f]d}_sbuf.as_mut_ptr(), p{[i]d}_f{[f]d}_sbuf.len()); if need <= p{[i]d}_f{[f]d}_sbuf.len() {{ p{[i]d}.{[fnm]s} = StrView {{ data: p{[i]d}_f{[f]d}_sbuf.as_ptr(), len: need as u32 }}; }} else {{ p{[i]d}_f{[f]d}_hbuf.resize(need, 0); tsfg_rt_string_copy_utf8_lossy(so, p{[i]d}_f{[f]d}_hbuf.as_mut_ptr(), need); p{[i]d}.{[fnm]s} = StrView {{ data: p{[i]d}_f{[f]d}_hbuf.as_ptr(), len: need as u32 }}; }} }} }}\n", .{ .i = idx, .f = fi, .sl = fld.slot_index, .fnm = fnb.items });
                    };
                };
                try out.print(allocator, "    if args.len() > {d} {{ ", .{idx});
                const arg_e = try allocator.print("args[{d}]", .{idx});
                defer allocator.free(arg_e);
                const dst_e = try allocator.print("p{d}", .{idx});
                defer allocator.free(dst_e);
                try appendRustDecElemStmt(out, allocator, tr, "eng", arg_e, dst_e);
                try out.appendSlice(allocator, " }\n");
            },
            .string => try out.print(allocator, "    let mut p{[i]d}_sbuf = [0u8; 256]; let mut p{[i]d}_hbuf: Vec<u8> = Vec::new(); let mut p{[i]d} = StrView::default();\n    if args.len() > {[i]d} && args[{[i]d}].tag == TSFG_TAG_STRING && args[{[i]d}].payload != 0 {{ let so = args[{[i]d}].payload as usize as *mut core::ffi::c_void; let need = tsfg_rt_string_copy_utf8_lossy(so, p{[i]d}_sbuf.as_mut_ptr(), p{[i]d}_sbuf.len()); if need <= p{[i]d}_sbuf.len() {{ p{[i]d} = StrView {{ data: p{[i]d}_sbuf.as_ptr(), len: need as u32 }}; }} else {{ p{[i]d}_hbuf.resize(need, 0); tsfg_rt_string_copy_utf8_lossy(so, p{[i]d}_hbuf.as_mut_ptr(), need); p{[i]d} = StrView {{ data: p{[i]d}_hbuf.as_ptr(), len: need as u32 }}; }} }}\n", .{ .i = idx }),
            .arr_u8 => try out.print(allocator, "    let mut p{[i]d}_sbuf = [0u8; 4096]; let mut p{[i]d}_hbuf: Vec<u8> = Vec::new();\n    let p{[i]d}_slice: &[u8] = if args.len() > {[i]d} && (args[{[i]d}].tag == TSFG_TAG_ARRAY || args[{[i]d}].tag == TSFG_TAG_SPAN) && args[{[i]d}].payload != 0 {{\n        let ao = args[{[i]d}].payload as usize as *mut core::ffi::c_void; let mut dl = 0u32; let dp = tsfg_rt_byte_array_data(ao, &mut dl);\n        if !dp.is_null() {{ if dl > 0 {{ core::slice::from_raw_parts(dp, dl as usize) }} else {{ &[] }} }} else {{\n            let total = tsfg_rt_array_copy_u8(ao, p{[i]d}_sbuf.as_mut_ptr(), p{[i]d}_sbuf.len());\n            if total <= p{[i]d}_sbuf.len() {{ &p{[i]d}_sbuf[..total] }} else {{ p{[i]d}_hbuf.resize(total, 0); tsfg_rt_array_copy_u8(ao, p{[i]d}_hbuf.as_mut_ptr(), total); p{[i]d}_hbuf.as_slice() }}\n        }}\n    }} else if args.len() > {[i]d} && args[{[i]d}].tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, args[{[i]d}].payload, &mut bl); if !bp.is_null() && bl > 0 {{ core::slice::from_raw_parts(bp, bl as usize) }} else {{ &[] }} }} else {{ &[] }};\n    let p{[i]d} = ReadSpan(p{[i]d}_slice);\n", .{ .i = idx }),
            .scratch_span_u8, .read_scratch_span_u8 => try out.print(allocator, "    let p{d}_slice: &[u8] = if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl); if !bp.is_null() && bl > 0 {{ core::slice::from_raw_parts(bp, bl as usize) }} else {{ &[] }} }} else {{ &[] }};\n    let p{d} = ReadSpan(p{d}_slice);\n", .{ idx, idx, idx, idx, idx, idx }),
            .read_span, .mut_span, .read_scratch_span, .scratch_span => {
                const is_ro = p.ty == .read_span or p.ty == .read_scratch_span;
                const elem_tr = tr.elem.?.*;
                var et: std.ArrayList(u8) = .empty;
                defer et.deinit(allocator);
                try appendRustTypeRef(&et, allocator, elem_tr, false);
                try out.print(allocator, "    let mut p{[i]d}_vec: Vec<{[et]s}> = Vec::new(); let mut p{[i]d}_sp_slot = [TsfgVal::undef(); 1]; let mut p{[i]d}_sf: Option<ScopedShadowFrame> = None; let mut p{[i]d}_use_vec = false;\n    if args.len() > {[i]d} && args[{[i]d}].tag == TSFG_TAG_SPAN && args[{[i]d}].payload != 0 {{\n        p{[i]d}_sp_slot[0] = args[{[i]d}]; p{[i]d}_sf = Some(ScopedShadowFrame::push(eng, &mut p{[i]d}_sp_slot));\n        let slen = tsfg_rt_span_len(eng, p{[i]d}_sp_slot[0].payload as usize as *mut core::ffi::c_void);\n        p{[i]d}_vec.resize(slen as usize, Default::default()); p{[i]d}_use_vec = true;\n        for si in 0..slen {{ let ev = tsfg_rt_span_get_unchecked(eng, p{[i]d}_sp_slot[0].payload as usize as *mut core::ffi::c_void, si); ", .{ .i = idx, .et = et.items });
                const vec_e = try allocator.print("p{d}_vec[si as usize]", .{idx});
                defer allocator.free(vec_e);
                try appendRustDecElemStmt(out, allocator, elem_tr, "eng", "ev", vec_e);
                if (is_ro) {
                    try out.print(allocator, " }}\n    }}\n    let p{d}_slice: &[{s}] = if p{d}_use_vec {{ p{d}_vec.as_slice() }} else if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl); let esz = core::mem::size_of::<{s}>(); if !bp.is_null() && bl > 0 && (bl as usize) % esz == 0 && (bp as usize) % core::mem::align_of::<{s}>() == 0 {{ core::slice::from_raw_parts(bp as *const {s}, (bl as usize) / esz) }} else {{ &[] }} }} else {{ &[] }};\n    let p{d} = ReadSpan(p{d}_slice);\n", .{ idx, et.items, idx, idx, idx, idx, idx, et.items, et.items, et.items, idx, idx });
                } else {
                    try out.print(allocator, " }}\n    }}\n    let p{d}_slice: &mut [{s}] = if p{d}_use_vec {{ p{d}_vec.as_mut_slice() }} else if args.len() > {d} && args[{d}].tag == TSFG_TAG_SCRATCH_SPAN {{ let mut bl = 0u32; let bp = tsfg_rt_scratch_span_bytes(eng, args[{d}].payload, &mut bl); let esz = core::mem::size_of::<{s}>(); if !bp.is_null() && bl > 0 && (bl as usize) % esz == 0 && (bp as usize) % core::mem::align_of::<{s}>() == 0 {{ core::slice::from_raw_parts_mut(bp as *mut {s}, (bl as usize) / esz) }} else {{ &mut [] }} }} else {{ &mut [] }};\n    let p{d} = MutSpan(p{d}_slice);\n", .{ idx, et.items, idx, idx, idx, idx, idx, et.items, et.items, et.items, idx, idx });
                }
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.print(allocator, "    let p{d}: *mut core::ffi::c_void = if args.len() > {d} {{ args[{d}].payload as usize as *mut core::ffi::c_void }} else {{ core::ptr::null_mut() }};\n", .{ idx, idx, idx }),
            .void => {},
        }
    }

    try out.print(allocator, "    let ret = host.{s}(", .{fid.items});
    for (f.params, 0..) |_, idx| { if (idx > 0) try out.appendSlice(allocator, ", "); try out.print(allocator, "p{d}", .{idx}); }
    try out.appendSlice(allocator, ");\n");
    for (f.params, 0..) |p, idx| if (p.ty == .mut_span or p.ty == .scratch_span) {
        const tr = p.type_ref orelse TypeRef{ .ty = p.ty };
        try out.print(allocator, "    if p{d}_sf.is_some() && p{d}_sp_slot[0].payload != 0 && tsfg_rt_span_is_mutable(eng, p{d}_sp_slot[0].payload as usize as *mut core::ffi::c_void) != 0 {{\n        let mut wb = [TsfgVal::undef(); 1]; let _wbsf = ScopedShadowFrame::push(eng, &mut wb);\n        for (wi, wb_item) in p{d}_vec.iter().enumerate() {{ ", .{ idx, idx, idx, idx });
        try appendRustEncElemStmt(out, allocator, tr.elem.?.*, "eng", "*wb_item", "&mut wb[0]");
        try out.print(allocator, " if p{d}_sp_slot[0].payload != 0 {{ tsfg_rt_span_set_unchecked(eng, p{d}_sp_slot[0].payload as usize as *mut core::ffi::c_void, wi as u32, wb[0]); }} }}\n    }}\n    drop(p{d}_sf);\n", .{ idx, idx, idx });
    } else if (p.ty == .read_span or p.ty == .read_scratch_span) {
        try out.print(allocator, "    drop(p{d}_sf);\n", .{idx});
    };

    switch (f.ret) {
        .void => try out.appendSlice(allocator, "    let _ = ret;\n    if !out_val.is_null() { *out_val = TsfgVal::undef(); }\n"),
        .string, .vec3f, .vec4f, .quatf, .mat4f, .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => {
            try out.appendSlice(allocator, "    if !out_val.is_null() { ");
            try appendRustEncElemStmt(out, allocator, f.ret_type_ref orelse .{ .ty = f.ret }, "eng", "ret", "out_val");
            try out.appendSlice(allocator, " }\n");
        },
        .value_struct, .tagged_union, .fixed_array, .small_vec, .bit_set, .fixed_map, .fixed_set, .vec2fx, .vec3fx => {
            try out.appendSlice(allocator, "    if !out_val.is_null() { let mut rslot = [TsfgVal::undef(); 1]; let _rsf = ScopedShadowFrame::push(eng, &mut rslot); ");
            try appendRustEncElemStmt(out, allocator, f.ret_type_ref orelse .{ .ty = f.ret, .type_name = f.ret_struct_name }, "eng", "ret", "&mut rslot[0]");
            try out.appendSlice(allocator, " *out_val = rslot[0]; }\n");
        },
        .arr_u8 => try out.appendSlice(allocator,
            \\    if !out_val.is_null() {
            \\        let bytes = ret.as_slice();
            \\        let mut rslot = [TsfgVal::undef(); 1];
            \\        let _rsf = ScopedShadowFrame::push(eng, &mut rslot);
            \\        let arr = tsfg_rt_alloc_array(eng, 0);
            \\        if arr.is_null() {
            \\            tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);
            \\            *out_val = TsfgVal::undef();
            \\        } else {
            \\            rslot[0] = TsfgVal { tag: TSFG_TAG_ARRAY, flags: 0, aux: 0, payload: arr as usize as u64 };
            \\            for &b in bytes {
            \\                if rslot[0].payload != 0 {
            \\                    tsfg_rt_array_push(eng, rslot[0].payload as usize as *mut core::ffi::c_void, val_u32(b as u32));
            \\                }
            \\            }
            \\            *out_val = rslot[0];
            \\        }
            \\    }
            \\
        ),
        .scratch_span_u8, .read_scratch_span_u8, .read_span, .mut_span, .read_scratch_span, .scratch_span => {
            const is_mut: u32 = if (f.ret == .mut_span or f.ret == .scratch_span or f.ret == .scratch_span_u8) 1 else 0;
            const elem_expr = if (f.ret == .scratch_span_u8 or f.ret == .read_scratch_span_u8) "u8" else blk: {
                var et_buf: std.ArrayList(u8) = .empty;
                errdefer et_buf.deinit(allocator);
                const ret_tr = f.ret_type_ref orelse TypeRef{ .ty = f.ret };
                if (ret_tr.elem) |e| try appendRustTypeRef(&et_buf, allocator, e.*, false) else try et_buf.appendSlice(allocator, "u8");
                break :blk try et_buf.toOwnedSlice(allocator);
            };
            defer if (f.ret != .scratch_span_u8 and f.ret != .read_scratch_span_u8) allocator.free(elem_expr);
            try out.print(allocator,
                \\    if !out_val.is_null() {{
                \\        let slice = ret.as_slice();
                \\        match slice.len().checked_mul(core::mem::size_of::<{s}>()) {{
                \\            Some(byte_len) if byte_len <= u32::MAX as usize => {{
                \\                let h = tsfg_rt_scratch_alloc_span_h(eng, 0u32, byte_len as u32, {d}u32);
                \\                if h == 0 && byte_len > 0 {{
                \\                    tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);
                \\                    *out_val = TsfgVal::undef();
                \\                }} else {{
                \\                    if byte_len > 0 {{
                \\                        let mut bl = 0u32;
                \\                        let dst = tsfg_rt_scratch_span_bytes(eng, h, &mut bl) as *mut u8;
                \\                        if !dst.is_null() && (bl as usize) >= byte_len {{
                \\                            core::ptr::copy_nonoverlapping(slice.as_ptr() as *const u8, dst, byte_len);
                \\                        }} else {{
                \\                            tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);
                \\                        }}
                \\                    }}
                \\                    *out_val = TsfgVal {{ tag: TSFG_TAG_SCRATCH_SPAN, flags: 0, aux: 0, payload: h }};
                \\                }}
                \\            }}
                \\            _ => {{
                \\                tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);
                \\                *out_val = TsfgVal::undef();
                \\            }}
                \\        }}
                \\    }}
                \\
            , .{ elem_expr, is_mut });
        },
        else => try out.appendSlice(allocator, "    if !out_val.is_null() { *out_val = TsfgVal::undef(); }\n"),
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
    for (filtered.items) |ex| { var id: std.ArrayList(u8) = .empty; defer id.deinit(allocator); try appendRustIdent(&id, allocator, ex.name); try out.print(allocator, "    pub fn_{s}: u32,\n", .{id.items}); }
    try out.print(allocator, "}}\nimpl {s} {{\n    pub const EXPORT_COUNT: u32 = {d};\n    pub const INVALID_FN: u32 = 0xFFFF_FFFF;\n", .{ s_name, filtered.items.len });
    if (is_comp) try out.appendSlice(allocator, "    pub fn bind(comp: TsfgCompartmentHandle, eng: TsfgEngineHandle, mod_h: TsfgModuleHandle) -> Self {\n        let mut s = Self { comp, eng, mod_h, bound_count: 0, last_status: 0, ") else try out.appendSlice(allocator, "    pub fn bind(eng: TsfgEngineHandle, mod_h: TsfgModuleHandle) -> Self {\n        let mut s = Self { eng, mod_h, bound_count: 0, last_status: 0, ");
    for (filtered.items) |ex| { var id: std.ArrayList(u8) = .empty; defer id.deinit(allocator); try appendRustIdent(&id, allocator, ex.name); try out.print(allocator, "fn_{s}: Self::INVALID_FN, ", .{id.items}); }
    try out.print(allocator, "}};\n        if {s}mod_h.is_null() {{ return s; }}\n", .{if (is_comp) "comp.is_null() || " else "eng.is_null() || "});
    if (filtered.items.len > 0) {
        if (is_comp) {
            for (filtered.items, 0..) |ex, fi| { var id: std.ArrayList(u8) = .empty; defer id.deinit(allocator); try appendRustIdent(&id, allocator, ex.name); try out.print(allocator, "        s.fn_{s} = {d}; s.bound_count += 1;\n", .{ id.items, fi }); }
        } else {
            try out.appendSlice(allocator, "        unsafe { let mut idx = 0u32;\n");
            for (filtered.items) |ex| { var id: std.ArrayList(u8) = .empty; defer id.deinit(allocator); try appendRustIdent(&id, allocator, ex.name); try out.print(allocator, "            if tsfg_module_find_export(mod_h, b\"{s}\\0\".as_ptr() as *const core::ffi::c_char, &mut idx) == 0 {{ s.fn_{s} = idx; s.bound_count += 1; }}\n", .{ ex.name, id.items }); }
            try out.appendSlice(allocator, "        }\n");
        }
    }
    try out.appendSlice(allocator, "        s\n    }\n");
    if (is_comp) {
        try out.appendSlice(allocator, "    pub fn is_tripped(&self) -> bool { self.comp.is_null() || unsafe { tsfg_compartment_is_tripped(self.comp) != 0 } }\n    pub fn last_error(&self, buf: &mut [u8]) -> usize { if self.comp.is_null() { return 0; } unsafe { tsfg_compartment_get_last_error(self.comp, buf.as_mut_ptr(), buf.len()) } }\n");
    }
    for (filtered.items) |ex| {
        var id: std.ArrayList(u8) = .empty;
        defer id.deinit(allocator);
        try appendRustIdent(&id, allocator, ex.name);
        try out.print(allocator, "    pub fn {s}(&mut self", .{id.items});
        for (ex.params) |p| { try out.appendSlice(allocator, ", "); try appendRustIdent(out, allocator, p.name); try out.appendSlice(allocator, ": "); try appendRustTypeRef(out, allocator, p.type_ref orelse .{ .ty = p.ty, .type_name = p.struct_name }, false); }
        try out.appendSlice(allocator, ") -> Result<");
        if (ex.ret == .string) try out.appendSlice(allocator, "()") else try appendRustTypeRef(out, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name }, false);
        try out.appendSlice(allocator, ", i32> {\n");
        if (is_comp) try out.appendSlice(allocator, "        if self.is_tripped() { self.last_status = TSFG_TRAP_CAPABILITY_DENIED; return Err(self.last_status); }\n");
        try out.print(allocator, "        if self.mod_h.is_null() || self.fn_{s} == Self::INVALID_FN {{ self.last_status = -1; return Err(-1); }}\n", .{id.items});
        if (!is_comp and ex.canUseFastEvalI32()) {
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
        var has_managed = false;
        for (ex.params) |p| if (p.ty == .string or p.ty.isInlineContainer() or p.ty == .tagged_union or p.ty == .value_struct or p.ty == .vec2fx or p.ty == .vec3fx) { has_managed = true; };
        try out.print(allocator, "        unsafe {{\n            let mut args = [TsfgVal::undef(); {d}];\n", .{@max(ex.params.len, 1)});
        if (has_managed) try out.appendSlice(allocator, "            if !self.eng.is_null() { tsfg_rt_clear_trap_if_idle(self.eng); }\n            let _sf = ScopedShadowFrame::push(self.eng, &mut args);\n");
        for (ex.params, 0..) |p, idx| {
            var pnm: std.ArrayList(u8) = .empty;
            defer pnm.deinit(allocator);
            try appendRustIdent(&pnm, allocator, p.name);
            try out.appendSlice(allocator, "            ");
            const slot_e = try allocator.print("&mut args[{d}]", .{idx});
            defer allocator.free(slot_e);
            try appendRustEncElemStmt(out, allocator, p.type_ref orelse .{ .ty = p.ty, .type_name = p.struct_name }, "self.eng", pnm.items, slot_e);
            try out.append(allocator, '\n');
        }
        if (has_managed) try out.appendSlice(allocator, "            if !self.eng.is_null() && tsfg_rt_get_trap(self.eng) != TSFG_TRAP_NONE { self.last_status = tsfg_rt_get_trap(self.eng); return Err(self.last_status); }\n");
        try out.appendSlice(allocator, "            let mut ret_v = TsfgVal::undef();\n");
        if (is_comp) {
            try out.print(allocator, "            self.last_status = tsfg_compartment_call(self.comp, self.mod_h, b\"{s}\\0\".as_ptr() as *const core::ffi::c_char, {s}, {d}, &mut ret_v);\n", .{ ex.name, if (ex.params.len > 0) "args.as_ptr()" else "core::ptr::null()", ex.params.len });
        } else {
            try out.print(allocator, "            self.last_status = tsfg_module_call_idx(self.mod_h, self.fn_{s}, {s}, {d}, &mut ret_v);\n", .{ id.items, if (ex.params.len > 0) "args.as_ptr()" else "core::ptr::null()", ex.params.len });
        }
        try out.appendSlice(allocator, "            if self.last_status != 0 { return Err(self.last_status); }\n");
        switch (ex.ret) {
            .void, .string => try out.appendSlice(allocator, "            Ok(())\n"),
            else => {
                var rty: std.ArrayList(u8) = .empty;
                defer rty.deinit(allocator);
                try appendRustTypeRef(&rty, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name }, false);
                const needs_init = switch (ex.ret) {
                    .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .fx32, .fx64, .vec2f, .handle => false,
                    else => true,
                };
                if (needs_init) {
                    try out.print(allocator, "            let mut out_r: {s} = Default::default();\n            ", .{rty.items});
                } else {
                    try out.print(allocator, "            let out_r: {s};\n            ", .{rty.items});
                }
                try appendRustDecElemStmt(out, allocator, ex.ret_type_ref orelse .{ .ty = ex.ret, .type_name = ex.ret_struct_name }, "self.eng", "ret_v", "out_r");
                try out.appendSlice(allocator, "\n            Ok(out_r)\n");
            },
        }
        try out.appendSlice(allocator, "        }\n    }\n");
    }
    try out.appendSlice(allocator, "}\n");
}

test "bindgen-rust emits repr(C), offset_of!, TSFG_TAG_REF/SPAN/ARRAY marshaling, ScopedShadowFrame, and compartment wrappers" {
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
    const rs = try generateRustWithOptionsAlloc(alloc, &spec, "full.ts", .{ .emit_exports = true, .emit_compartment = true });
    defer alloc.free(rs);
    try std.testing.expect(std.mem.indexOf(u8, rs, "pub struct ReadSpan<'a, T>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "struct ScopedShadowFrame") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "tsfg_rt_push_shadow_frame") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "tsfg_rt_span_get_unchecked") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "tsfg_rt_byte_array_data") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "unsafe fn tsfg_dec_PhysicsItem(") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "unsafe fn tsfg_enc_Evt(") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "pub struct CompartmentExports") != null);
}

test "bindgen-rust wires ReadSpan/MutSpan/u8[] return values in HostApi and emitRustTrampoline" {
    const alloc = std.testing.allocator;
    const src =
        \\declare function get_ro(): ReadSpan<f32>;
        \\declare function get_rw(s: ReadSpan<i32>): Span<i32>;
        \\declare function get_bytes(): u8[];
    ;
    var spec = (try bg.parseHostSourceAlloc(alloc, src)).ok;
    defer spec.deinit();
    const rs = try generateRustWithOptionsAlloc(alloc, &spec, "ret_span.ts", .{});
    defer alloc.free(rs);
    try std.testing.expect(std.mem.indexOf(u8, rs, "fn get_ro<'a>(&'a mut self) -> ReadSpan<'a, f32>;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "fn get_rw<'a>(&'a mut self, s: ReadSpan<'a, i32>) -> MutSpan<'a, i32>;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "fn get_bytes<'a>(&'a mut self) -> ReadSpan<'a, u8>;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "tsfg_rt_scratch_alloc_span_h(eng, 0u32, byte_len as u32, 0u32)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "tsfg_rt_scratch_alloc_span_h(eng, 0u32, byte_len as u32, 1u32)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "tsfg_rt_alloc_array(eng, 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "*out_val = TsfgVal::undef(); }\n    tsfg_rt_get_trap") == null);
}
