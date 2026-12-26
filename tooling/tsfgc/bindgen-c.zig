// SPDX-License-Identifier: MIT
//! C11 header emitter for `tsfgc bindgen --lang c`.
//! Emits constants, enums, flat structs, `@value` structs with `FixedArray<T, N>` (`T field[N]`),
//! unboxed `@value` tagged unions with `_Static_assert` size/align checks, typed host vtable,
//! trampolines, and optional bidirectional `<Prefix>ScriptExports` wrappers.
const std = @import("std");
const bg = @import("bindgen.zig");

const TypeRef = bg.TypeRef;
const StructDecl = bg.StructDecl;
const TaggedUnionDecl = bg.TaggedUnionDecl;
const ParsedSpec = bg.ParsedSpec;
const CGenOpts = bg.CGenOpts;

fn appendCFieldBaseType(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, tr: TypeRef, pascal_pfx: []const u8) !void {
    switch (tr.ty) {
        .string => try out.print(allocator, "{s}StrView", .{pascal_pfx}),
        .vec2f => try out.appendSlice(allocator, "TsfgVec2f"),
        .handle => try out.appendSlice(allocator, "TsfgResourceHandle"),
        .value_struct, .tagged_union => try out.appendSlice(allocator, tr.type_name.?),
        .fixed_array => try appendCFieldBaseType(out, allocator, tr.elem.?.*, pascal_pfx),
        else => try out.appendSlice(allocator, tr.ty.cTypeName()),
    }
}

fn appendCArrayDims(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
    if (tr.ty != .fixed_array) return;
    try out.print(allocator, "[{d}]", .{tr.array_len});
    try appendCArrayDims(out, allocator, tr.elem.?.*);
}

fn emitCStaticAssertSizeAlign(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8, size: usize, alignment: usize, payload_offset: ?usize) !void {
    try out.appendSlice(allocator, "#if defined(__cplusplus)\n");
    try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ name, size, name });
    try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ name, alignment, name });
    if (payload_offset) |off| {
        try out.print(allocator, "static_assert(offsetof({s}, payload) == {d}u, \"{s} payload offset mismatch\");\n", .{ name, off, name });
    }
    try out.appendSlice(allocator, "#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L\n");
    try out.print(allocator, "_Static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ name, size, name });
    try out.print(allocator, "_Static_assert(_Alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ name, alignment, name });
    if (payload_offset) |off| {
        try out.print(allocator, "_Static_assert(offsetof({s}, payload) == {d}u, \"{s} payload offset mismatch\");\n", .{ name, off, name });
    }
    try out.appendSlice(allocator, "#endif\n");
}

fn specHasHandle(spec: *const ParsedSpec) bool {
    for (spec.structs) |st| {
        for (st.fields) |f| {
            var cur: ?TypeRef = f.type_ref orelse TypeRef{ .ty = f.ty };
            while (cur) |tr| {
                if (tr.ty == .handle) return true;
                cur = if (tr.elem) |e| e.* else null;
            }
        }
    }
    return false;
}

fn emitCTypesTopo(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    pascal_pfx: []const u8,
) !void {
    const total = spec.structs.len + spec.tagged_unions.len;
    if (total == 0) return;
    const states = try allocator.alloc(u8, total);
    defer allocator.free(states);
    @memset(states, 0);

    const Ctx = struct {
        out: *std.ArrayListUnmanaged(u8),
        allocator: std.mem.Allocator,
        spec: *const ParsedSpec,
        pascal_pfx: []const u8,
        states: []u8,

        fn findStructIdx(self: *const @This(), name: []const u8) ?usize {
            for (self.spec.structs, 0..) |s, i| {
                if (std.mem.eql(u8, s.name, name)) return i;
            }
            return null;
        }
        fn findUnionIdx(self: *const @This(), name: []const u8) ?usize {
            for (self.spec.tagged_unions, 0..) |u, i| {
                if (std.mem.eql(u8, u.name, name)) return i;
            }
            return null;
        }
        fn visitTypeRef(self: *const @This(), tr: TypeRef) anyerror!void {
            switch (tr.ty) {
                .fixed_array => if (tr.elem) |e| try self.visitTypeRef(e.*),
                .value_struct => if (tr.type_name) |nm| {
                    if (self.findStructIdx(nm)) |si| try self.visitStruct(si);
                },
                .tagged_union => if (tr.type_name) |nm| {
                    if (self.findUnionIdx(nm)) |ui| try self.visitUnion(ui);
                },
                else => {},
            }
        }
        fn visitStruct(self: *const @This(), si: usize) anyerror!void {
            if (self.states[si] != 0) return;
            self.states[si] = 1;
            const st = &self.spec.structs[si];
            for (st.fields) |fld| {
                if (fld.is_discriminant_literal) continue;
                const tr: TypeRef = fld.type_ref orelse .{ .ty = fld.ty };
                try self.visitTypeRef(tr);
            }
            try emitCStruct(self.out, self.allocator, st, self.pascal_pfx);
            self.states[si] = 2;
        }
        fn visitUnion(self: *const @This(), ui: usize) anyerror!void {
            const node = self.spec.structs.len + ui;
            if (self.states[node] != 0) return;
            self.states[node] = 1;
            const u = &self.spec.tagged_unions[ui];
            for (u.variants) |v| {
                if (self.findStructIdx(v.struct_name)) |si| try self.visitStruct(si);
            }
            try emitCTaggedUnion(self.out, self.allocator, u);
            self.states[node] = 2;
        }
    };

    const ctx = Ctx{
        .out = out,
        .allocator = allocator,
        .spec = spec,
        .pascal_pfx = pascal_pfx,
        .states = states,
    };
    try out.appendSlice(allocator, "/* Shared value structs & unboxed tagged unions */\n");
    for (0..spec.structs.len) |si| try ctx.visitStruct(si);
    for (0..spec.tagged_unions.len) |ui| try ctx.visitUnion(ui);
}

fn emitCStruct(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, st: *const StructDecl, pascal_pfx: []const u8) !void {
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
    }
    try out.append(allocator, '\n');
}

fn emitCTaggedUnion(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, u: *const TaggedUnionDecl) !void {
    const tag_ty: []const u8 = if (u.tag_width_bytes == 1) "uint8_t" else "uint16_t";
    try out.print(allocator, "typedef enum {s}Tag {{\n", .{u.name});
    for (u.variants, 0..) |v, idx| {
        const comma = if (idx + 1 < u.variants.len) "," else "";
        try out.print(allocator, "    {s}Tag_{s} = {d}{s}\n", .{ u.name, v.tag_name, v.tag_value, comma });
    }
    try out.print(allocator, "}} {s}Tag;\n\n", .{u.name});

    try out.print(allocator, "typedef struct {s} {{\n", .{u.name});
    try out.print(allocator, "    {s} tag;\n", .{tag_ty});
    try out.appendSlice(allocator, "    union {\n");
    for (u.variants) |v| {
        try out.print(allocator, "        {s} ", .{v.struct_name});
        try bg.appendSanitizedIdent(out, allocator, v.member_name);
        try out.appendSlice(allocator, ";\n");
    }
    try out.appendSlice(allocator, "    } payload;\n");
    try out.print(allocator, "}} {s};\n", .{u.name});
    try emitCStaticAssertSizeAlign(out, allocator, u.name, u.byte_size, u.alignment, u.payload_offset);
    try out.append(allocator, '\n');
}

/// Generate a clean C11 header with typed vtable and registration helper (`--lang c`).
pub fn generateCHeaderAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    prefix: ?[]const u8,
) ![]u8 {
    return generateCHeaderWithOptionsAlloc(allocator, spec, input_label, .{ .prefix = prefix });
}

/// Generate a clean C11 header with optional bidirectional `<Prefix>ScriptExports` (`--exports`).
pub fn generateCHeaderWithOptionsAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    opts: CGenOpts,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const pfx = try bg.appendPrefixVariants(allocator, opts.prefix);
    defer allocator.free(pfx.snake);
    defer allocator.free(pfx.pascal);
    defer allocator.free(pfx.upper);

    try out.appendSlice(allocator, "/* SPDX-License-Identifier: MIT */\n");
    try out.print(allocator, "/* Auto-generated by `tsfgc bindgen --lang c` from {s}. DO NOT EDIT. */\n", .{input_label});
    try out.print(allocator, "#ifndef TSFG_BINDGEN_{s}_H\n#define TSFG_BINDGEN_{s}_H\n\n", .{ pfx.upper, pfx.upper });
    try out.appendSlice(allocator, "#include <stdbool.h>\n#include <stddef.h>\n#include <stdint.h>\n#include <stdlib.h>\n\n");
    try out.appendSlice(allocator, "#include \"tsfg_runtime.h\"\n#include \"tsfg_val_helpers.h\"\n\n");
    try out.appendSlice(allocator, "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n");

    if (spec.consts.len > 0) {
        try out.appendSlice(allocator, "/* Shared constants */\n");
        for (spec.consts) |c| {
            const ty = bg.inferConstType(c);
            if (ty == .bool) {
                try out.print(allocator, "#define {s} {s}\n", .{ c.name, c.raw_value });
            } else {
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
                } else {
                    try out.print(allocator, "    {s}_{s} = {d}{s}\n", .{ e.name, m.name, m.value, comma });
                }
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

    if (specHasHandle(spec)) {
        try out.appendSlice(allocator,
            \\#ifndef TSFG_RUNTIME_H
            \\#ifndef TSFG_RESOURCE_HANDLE_DEFINED
            \\#define TSFG_RESOURCE_HANDLE_DEFINED
            \\typedef struct TsfgResourceHandle {
            \\    uint32_t index;
            \\    uint32_t generation;
            \\} TsfgResourceHandle;
            \\#endif
            \\#endif
            \\
            \\
        );
    }

    try emitCTypesTopo(&out, allocator, spec, pfx.pascal);

    try out.print(allocator, "typedef struct {s}HostVtable {{\n", .{pfx.pascal});
    if (spec.functions.len == 0) {
        try out.appendSlice(allocator, "    int _unused;\n");
    } else {
        for (spec.functions) |f| {
            try out.appendSlice(allocator, "    ");
            switch (f.ret) {
                .string => try out.print(allocator, "{s}StrView", .{pfx.pascal}),
                .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => try out.appendSlice(allocator, "void*"),
                .scratch_span_u8, .read_scratch_span_u8 => try out.appendSlice(allocator, "uint64_t"),
                else => try out.appendSlice(allocator, f.ret.cTypeName()),
            }
            try out.appendSlice(allocator, " (*");
            try bg.appendSanitizedIdent(&out, allocator, f.name);
            try out.appendSlice(allocator, ")(void* tsfg__user_data");
            for (f.params) |p| {
                try out.appendSlice(allocator, ", ");
                switch (p.ty) {
                    .string => try out.print(allocator, "{s}StrView ", .{pfx.pascal}),
                    .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => try out.print(allocator, "{s}ByteSlice ", .{pfx.pascal}),
                    .value_struct => try out.print(allocator, "const {s}* ", .{p.struct_name.?}),
                    else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
                }
                try bg.appendSanitizedIdent(&out, allocator, p.name);
            }
            try out.appendSlice(allocator, ");\n");
        }
    }
    try out.print(
        allocator,
        "}} {s}HostVtable;\n\ntypedef struct {s}HostContext {{\n    const {s}HostVtable* vtable;\n    void* user_data;\n}} {s}HostContext;\n\n",
        .{ pfx.pascal, pfx.pascal, pfx.pascal, pfx.pascal },
    );

    try out.print(
        allocator,
        "static inline {s}ByteSlice {s}_decode_scratch_span(TsfgEngineHandle eng, const TsfgVal* args, uint32_t argc, uint32_t idx) {{\n    {s}ByteSlice s = {{ NULL, 0u }};\n    if (args != NULL && idx < argc && args[idx].tag == TSFG_TAG_SCRATCH_SPAN) {{\n        uint32_t len = 0u;\n        const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[idx].payload, &len);\n        if (ptr) {{ s.data = ptr; s.len = len; }}\n    }}\n    return s;\n}}\n\n",
        .{ pfx.pascal, pfx.snake, pfx.pascal },
    );

    for (spec.functions) |f| try emitCTrampoline(&out, allocator, spec, f, pfx.snake, pfx.pascal);

    try out.print(
        allocator,
        "static inline int32_t {s}_register_host_vtable(TsfgEngineHandle eng, {s}HostContext* ctx) {{\n    if (!eng || !ctx || !ctx->vtable) return -1;\n    tsfg_engine_set_user_data(eng, ctx);\n",
        .{ pfx.snake, pfx.pascal },
    );
    for (spec.functions) |f| {
        var f_ident_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer f_ident_buf.deinit(allocator);
        try bg.appendSanitizedIdent(&f_ident_buf, allocator, f.name);
        try out.print(
            allocator,
            "    if (ctx->vtable->{s}) {{\n        if (tsfg_rt_register_host_fn(eng, \"{s}\", {s}_trampoline_{s}) != 0) return -1;\n    }}\n",
            .{ f_ident_buf.items, f.name, pfx.snake, f_ident_buf.items },
        );
    }
    try out.appendSlice(allocator, "    return 0;\n}\n\n");

    if (opts.emit_exports) {
        try emitCExports(&out, allocator, spec, pfx.snake, pfx.pascal, pfx.upper, opts.exports_prefix);
    }

    try out.appendSlice(allocator, "#ifdef __cplusplus\n}\n#endif\n\n");
    try out.print(allocator, "#endif /* TSFG_BINDGEN_{s}_H */\n", .{pfx.upper});
    return out.toOwnedSlice(allocator);
}

fn emitCTrampoline(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    f: bg.FnDecl,
    snake: []const u8,
    pascal: []const u8,
) !void {
    var f_ident_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer f_ident_buf.deinit(allocator);
    try bg.appendSanitizedIdent(&f_ident_buf, allocator, f.name);
    const f_ident = f_ident_buf.items;

    try out.print(
        allocator,
        "static int32_t {s}_trampoline_{s}(\n    TsfgEngineHandle eng,\n    void* env_obj,\n    const TsfgVal* args,\n    uint32_t argc,\n    TsfgVal* out_val) {{\n    (void)env_obj;\n    (void)args;\n    (void)argc;\n    const {s}HostContext* ctx = (const {s}HostContext*)tsfg_engine_get_user_data(eng);\n    if (!ctx || !ctx->vtable || !ctx->vtable->{s}) {{\n        if (out_val) *out_val = tsfg_val_undef();\n        tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n        return TSFG_TRAP_INVALID_HANDLE;\n    }}\n    void* user_data = ctx->user_data;\n",
        .{ snake, f_ident, pascal, pascal, f_ident },
    );

    var has_scratch_param = false;
    var heap_buf_names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (heap_buf_names.items) |bn| allocator.free(bn);
        heap_buf_names.deinit(allocator);
    }

    for (f.params, 0..) |p, idx| {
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
            .f32 => try out.print(allocator, "    float p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_f32(args[{d}]) : 0.0f;\n", .{ idx, idx, idx }),
            .f64 => try out.print(allocator, "    double p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_f64(args[{d}]) : 0.0;\n", .{ idx, idx, idx }),
            .vec2f => try out.print(allocator, "    TsfgVec2f p{d} = {{ 0.0f, 0.0f }};\n    if (args != NULL && argc > {d}u) p{d} = tsfg_val_as_vec2f(args[{d}]);\n", .{ idx, idx, idx, idx }),
            .string => {
                try out.print(allocator, "    char p{d}_sbuf[256];\n    char* p{d}_hbuf = NULL;\n    {s}StrView p{d} = {{ \"\", 0u }};\n", .{ idx, idx, pascal, idx });
                try out.print(allocator, "    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_STRING && args[{d}].payload != 0) {{\n        void* s_obj = tsfg_val_as_ptr(args[{d}]);\n        if (s_obj) {{\n            size_t need = tsfg_rt_string_copy_utf8_lossy(s_obj, (uint8_t*)p{d}_sbuf, sizeof(p{d}_sbuf));\n            if (need <= sizeof(p{d}_sbuf)) {{\n                p{d}.data = p{d}_sbuf; p{d}.len = (uint32_t)need;\n            }} else {{\n                p{d}_hbuf = (char*)malloc(need);\n                if (!p{d}_hbuf) {{\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx });
                for (heap_buf_names.items) |bn| try out.print(allocator, "                    if ({s}) free({s});\n", .{ bn, bn });
                try out.appendSlice(allocator, "                    if (out_val) *out_val = tsfg_val_undef();\n                    tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);\n                    return TSFG_TRAP_OOM;\n                }\n");
                try out.print(allocator, "                tsfg_rt_string_copy_utf8_lossy(s_obj, (uint8_t*)p{d}_hbuf, need);\n                p{d}.data = p{d}_hbuf; p{d}.len = (uint32_t)need;\n            }}\n        }}\n    }}\n", .{ idx, idx, idx, idx });
                try heap_buf_names.append(allocator, try std.fmt.allocPrint(allocator, "p{d}_hbuf", .{idx}));
            },
            .arr_u8 => {
                try out.print(allocator, "    uint8_t p{d}_sbuf[4096];\n    uint8_t* p{d}_hbuf = NULL;\n    {s}ByteSlice p{d} = {{ NULL, 0u }};\n", .{ idx, idx, pascal, idx });
                try out.print(allocator, "    if (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN) && args[{d}].payload != 0) {{\n        void* arr_obj = tsfg_val_as_ptr(args[{d}]);\n        if (arr_obj) {{\n            uint32_t dlen = 0u;\n            const uint8_t* direct = tsfg_rt_byte_array_data(arr_obj, &dlen);\n            if (direct) {{\n                p{d}.data = direct; p{d}.len = dlen;\n            }} else {{\n                size_t total = tsfg_rt_array_copy_u8(arr_obj, p{d}_sbuf, sizeof(p{d}_sbuf));\n                if (total > 0 && total <= sizeof(p{d}_sbuf)) {{\n                    p{d}.data = p{d}_sbuf; p{d}.len = (uint32_t)total;\n                }} else if (total > sizeof(p{d}_sbuf)) {{\n                    p{d}_hbuf = (uint8_t*)malloc(total);\n                    if (!p{d}_hbuf) {{\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx, idx });
                for (heap_buf_names.items) |bn| try out.print(allocator, "                        if ({s}) free({s});\n", .{ bn, bn });
                try out.appendSlice(allocator, "                        if (out_val) *out_val = tsfg_val_undef();\n                        tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);\n                        return TSFG_TRAP_OOM;\n                    }\n");
                try out.print(allocator, "                    tsfg_rt_array_copy_u8(arr_obj, p{d}_hbuf, total);\n                    p{d}.data = p{d}_hbuf; p{d}.len = (uint32_t)total;\n                }}\n            }}\n        }}\n    }}\n", .{ idx, idx, idx, idx });
                try heap_buf_names.append(allocator, try std.fmt.allocPrint(allocator, "p{d}_hbuf", .{idx}));
            },
            .scratch_span_u8, .read_scratch_span_u8 => {
                has_scratch_param = true;
                try out.print(allocator, "    {s}ByteSlice p{d} = {s}_decode_scratch_span(eng, args, argc, {d}u);\n", .{ pascal, idx, snake, idx });
            },
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                try out.print(allocator, "    void* p{d} = (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : NULL;\n", .{ idx, idx, idx, idx, idx });
            },
            .value_struct => {
                const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                try out.print(allocator, "    {s} p{d};\n    memset(&p{d}, 0, sizeof(p{d}));\n", .{ st.name, idx, idx, idx });
                for (st.fields, 0..) |fld, fi| {
                    if (fld.ty == .string) {
                        try out.print(allocator, "    char p{d}_f{d}_sbuf[256];\n    char* p{d}_f{d}_hbuf = NULL;\n    p{d}.", .{ idx, fi, idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, ".data = \"\";\n");
                    }
                }
                try out.print(allocator, "    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_REF && args[{d}].payload != 0) {{\n        void* p{d}_obj = tsfg_val_as_ptr(args[{d}]);\n        if (p{d}_obj != NULL) {{\n", .{ idx, idx, idx, idx, idx, idx });
                for (st.fields, 0..) |fld, fi| {
                    if (fld.is_discriminant_literal) continue;
                    const slot = fld.slot_index;
                    if (fld.ty == .string) {
                        try out.print(allocator, "            void* s_f{d} = tsfg_rt_obj_get_ref(p{d}_obj, {d}u);\n            if (s_f{d}) {{\n                size_t need = tsfg_rt_string_copy_utf8_lossy(s_f{d}, (uint8_t*)p{d}_f{d}_sbuf, sizeof(p{d}_f{d}_sbuf));\n                if (need <= sizeof(p{d}_f{d}_sbuf)) {{\n                    p{d}.", .{ fi, idx, slot, fi, fi, idx, fi, idx, fi, idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, ".data = p{d}_f{d}_sbuf;\n                    p{d}.", .{ idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, ".len = (uint32_t)need;\n                }} else {{\n                    p{d}_f{d}_hbuf = (char*)malloc(need);\n                    if (!p{d}_f{d}_hbuf) {{\n", .{ idx, fi, idx, fi });
                        for (heap_buf_names.items) |bn| try out.print(allocator, "                        if ({s}) free({s});\n", .{ bn, bn });
                        try out.appendSlice(allocator, "                        if (out_val) *out_val = tsfg_val_undef();\n                        tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);\n                        return TSFG_TRAP_OOM;\n                    }\n");
                        try out.print(allocator, "                    tsfg_rt_string_copy_utf8_lossy(s_f{d}, (uint8_t*)p{d}_f{d}_hbuf, need);\n                    p{d}.", .{ fi, idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.print(allocator, ".data = p{d}_f{d}_hbuf;\n                    p{d}.", .{ idx, fi, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, ".len = (uint32_t)need;\n                }\n            }\n");
                        try heap_buf_names.append(allocator, try std.fmt.allocPrint(allocator, "p{d}_f{d}_hbuf", .{ idx, fi }));
                    } else if (fld.ty.isFlatFieldType()) {
                        try out.print(allocator, "            {{\n                TsfgVal fv = tsfg_val_undef();\n                fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(p{d}_obj, {d}u);\n                fv.payload = tsfg_rt_obj_get_scalar(p{d}_obj, {d}u);\n                p{d}.", .{ idx, 1 + 2 * slot, idx, 1 + 2 * slot + 1, idx });
                        try bg.appendSanitizedIdent(out, allocator, fld.name);
                        try out.appendSlice(allocator, " = ");
                        try bg.appendValUnboxExpr(out, allocator, fld.ty, "fv", false);
                        try out.appendSlice(allocator, ";\n            }\n");
                    }
                }
                try out.appendSlice(allocator, "        }\n    }\n");
            },
            .void, .fixed_array, .tagged_union => {},
        }
    }

    if (has_scratch_param) {
        try out.appendSlice(allocator, "    if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) {\n");
        for (heap_buf_names.items) |bn| try out.print(allocator, "        if ({s}) free({s});\n", .{ bn, bn });
        try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_undef();\n        return tsfg_rt_get_trap(eng);\n    }\n");
    }

    try out.appendSlice(allocator, "    ");
    switch (f.ret) {
        .void => {},
        .string => try out.print(allocator, "{s}StrView ret = ", .{pascal}),
        .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => try out.appendSlice(allocator, "void* ret = "),
        .scratch_span_u8, .read_scratch_span_u8, .fixed_array, .tagged_union => try out.appendSlice(allocator, "uint64_t ret = "),
        else => try out.print(allocator, "{s} ret = ", .{f.ret.cTypeName()}),
    }
    try out.print(allocator, "ctx->vtable->{s}(user_data", .{f_ident});
    for (f.params, 0..) |p, idx| {
        if (p.ty == .value_struct) try out.print(allocator, ", &p{d}", .{idx}) else try out.print(allocator, ", p{d}", .{idx});
    }
    try out.appendSlice(allocator, ");\n");

    switch (f.ret) {
        .void => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_undef();\n"),
        .bool => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_bool(ret);\n"),
        .u8, .u16 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32((uint32_t)ret);\n"),
        .i8, .i16 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32((int32_t)ret);\n"),
        .i32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32(ret);\n"),
        .u32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32(ret);\n"),
        .i64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i64(ret);\n"),
        .u64, .handle => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u64(ret);\n"),
        .f32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_f32(ret);\n"),
        .f64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_f64(ret);\n"),
        .vec2f => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_vec2f(ret.x, ret.y);\n"),
        .string => try out.appendSlice(allocator, "    void* ret_str = tsfg_rt_alloc_string_utf8(eng, (const uint8_t*)(ret.data ? ret.data : \"\"), ret.len);\n    if (out_val) *out_val = tsfg_val_string(ret_str);\n"),
        .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.appendSlice(allocator, "    if (out_val) *out_val = ret ? tsfg_val_array(ret) : tsfg_val_null();\n"),
        .value_struct => try out.appendSlice(allocator, "    if (out_val) *out_val = ret ? tsfg_val_ref(ret) : tsfg_val_null();\n"),
        .scratch_span_u8, .read_scratch_span_u8, .fixed_array, .tagged_union => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_scratch_span(ret);\n"),
    }
    for (heap_buf_names.items) |bn| try out.print(allocator, "    if ({s}) free({s});\n", .{ bn, bn });
    try out.appendSlice(allocator, "    return tsfg_rt_get_trap(eng);\n}\n\n");
}

fn emitCExports(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    snake: []const u8,
    pascal: []const u8,
    upper: []const u8,
    exports_prefix: ?[]const u8,
) !void {
    var filtered: std.ArrayListUnmanaged(bg.FnDecl) = .empty;
    defer filtered.deinit(allocator);
    for (spec.exports) |ex| {
        if (bg.matchesExportFilter(ex.name, exports_prefix)) try filtered.append(allocator, ex);
    }

    try out.print(allocator, "#define {s}_EXPORT_FN_COUNT {d}u\n#define {s}_INVALID_FN_IDX 0xFFFFFFFFu\n\n", .{ upper, filtered.items.len, upper });
    try out.print(allocator, "typedef struct {s}ScriptExports {{\n    TsfgEngineHandle eng;\n    TsfgModuleHandle mod;\n    uint32_t bound_count;\n", .{pascal});
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    uint32_t fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, ";\n");
    }
    try out.print(allocator, "}} {s}ScriptExports;\n\n", .{pascal});
    try out.print(allocator, "static inline int32_t {s}_bind_exports(TsfgEngineHandle eng, TsfgModuleHandle mod, {s}ScriptExports* out) {{\n    if (!out) return -1;\n    out->eng = eng;\n    out->mod = mod;\n    out->bound_count = 0u;\n", .{ snake, pascal });
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    out->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.print(allocator, " = {s}_INVALID_FN_IDX;\n", .{upper});
    }
    try out.appendSlice(allocator, "    if (!eng || !mod) return -1;\n");
    if (filtered.items.len > 0) {
        try out.appendSlice(allocator, "    uint32_t idx = 0u;\n");
        for (filtered.items) |ex| {
            try out.print(allocator, "    if (tsfg_module_find_export(mod, \"{s}\", &idx) == 0) {{ out->fn_", .{ex.name});
            try bg.appendSanitizedIdent(out, allocator, ex.name);
            try out.appendSlice(allocator, " = idx; out->bound_count += 1u; }\n");
        }
    }
    try out.appendSlice(allocator, "    return 0;\n}\n\n");

    for (filtered.items) |ex| {
        var ex_ident_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer ex_ident_buf.deinit(allocator);
        try bg.appendSanitizedIdent(&ex_ident_buf, allocator, ex.name);
        const ex_ident = ex_ident_buf.items;

        try out.print(allocator, "static inline int32_t {s}_call_{s}(const {s}ScriptExports* tsfg__exp", .{ snake, ex_ident, pascal });
        for (ex.params) |p| {
            try out.appendSlice(allocator, ", ");
            switch (p.ty) {
                .string => try out.print(allocator, "{s}StrView ", .{pascal}),
                .value_struct => try out.print(allocator, "const {s}* ", .{p.struct_name.?}),
                else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
            }
            try bg.appendSanitizedIdent(out, allocator, p.name);
        }
        switch (ex.ret) {
            .void => {},
            .string => try out.appendSlice(allocator, ", char* tsfg__out_buf, size_t tsfg__out_cap, size_t* tsfg__out_len"),
            .value_struct => try out.print(allocator, ", {s}* tsfg__out_ret", .{ex.ret_struct_name.?}),
            else => try out.print(allocator, ", {s}* tsfg__out_ret", .{ex.ret.cTypeName()}),
        }
        try out.appendSlice(allocator, ") {\n");
        try out.print(allocator, "    if (!tsfg__exp || !tsfg__exp->eng || !tsfg__exp->mod || tsfg__exp->fn_{s} == {s}_INVALID_FN_IDX) return -1;\n", .{ ex_ident, upper });

        if (ex.canUseFastEvalI32()) {
            try out.print(allocator, "    int32_t tsfg__i32_out = 0;\n    int32_t tsfg__rc = tsfg_module_eval_i32(tsfg__exp->mod, tsfg__exp->fn_{s}", .{ex_ident});
            if (ex.params.len >= 1) {
                try out.appendSlice(allocator, ", (int32_t)");
                try bg.appendSanitizedIdent(out, allocator, ex.params[0].name);
            } else try out.appendSlice(allocator, ", 0");
            if (ex.params.len >= 2) {
                try out.appendSlice(allocator, ", (int32_t)");
                try bg.appendSanitizedIdent(out, allocator, ex.params[1].name);
            } else try out.appendSlice(allocator, ", 0");
            try out.appendSlice(allocator, ", &tsfg__i32_out);\n");
            switch (ex.ret) {
                .void => {},
                .bool => try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = (tsfg__i32_out != 0);\n"),
                .u32 => try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = (uint32_t)tsfg__i32_out;\n"),
                else => try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = ({s})tsfg__i32_out;\n", .{ex.ret.cTypeName()}),
            }
            try out.appendSlice(allocator, "    return tsfg__rc;\n}\n\n");
            continue;
        }

        var has_managed_arg = false;
        for (ex.params) |p| {
            if (p.ty == .string or p.ty == .value_struct) has_managed_arg = true;
        }
        if (ex.params.len > 0) {
            try out.print(allocator, "    TsfgVal tsfg__args[{d}];\n    memset(tsfg__args, 0, sizeof(tsfg__args));\n", .{ex.params.len});
            if (has_managed_arg) {
                try out.appendSlice(allocator, "    tsfg_rt_clear_trap_if_idle(tsfg__exp->eng);\n    bool tsfg__alloc_err = false;\n    TsfgAotShadowFrame tsfg__sf;\n    tsfg__sf.code_id = 0u;\n    tsfg__sf.pc_offset = 0u;\n    tsfg__sf.reserved = 0u;\n    tsfg__sf.frame_mem = (uint8_t*)tsfg__args;\n    tsfg__sf.frame_len = sizeof(tsfg__args);\n    tsfg__sf.prev = NULL;\n    tsfg_rt_push_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n");
            }
            for (ex.params, 0..) |p, idx| {
                var pname_buf: std.ArrayListUnmanaged(u8) = .empty;
                defer pname_buf.deinit(allocator);
                try bg.appendSanitizedIdent(&pname_buf, allocator, p.name);
                const pname = pname_buf.items;
                switch (p.ty) {
                    .string => try out.print(allocator, "    {{\n        void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n            tsfg__exp->eng, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len);\n        if (!tsfg__sobj) tsfg__alloc_err = true;\n        tsfg__args[{d}] = tsfg_val_string(tsfg__sobj);\n    }}\n", .{ pname, pname, pname, idx }),
                    .value_struct => {
                        const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                        try out.print(allocator, "    if ({s} != NULL) {{\n        void* tsfg__obj = tsfg_rt_alloc_obj(tsfg__exp->eng, 1ULL, {d}u, {d}u);\n        if (!tsfg__obj) tsfg__alloc_err = true;\n        tsfg__args[{d}] = tsfg_val_ref(tsfg__obj);\n        if (tsfg__obj != NULL) {{\n", .{ pname, 1 + 2 * st.fields.len, st.fields.len, idx });
                        for (st.fields) |fld| {
                            const slot = fld.slot_index;
                            var fname_buf: std.ArrayListUnmanaged(u8) = .empty;
                            defer fname_buf.deinit(allocator);
                            try bg.appendSanitizedIdent(&fname_buf, allocator, fld.name);
                            const fexpr = try std.fmt.allocPrint(allocator, "{s}->{s}", .{ pname, fname_buf.items });
                            defer allocator.free(fexpr);
                            if (fld.ty == .string) {
                                try out.print(allocator, "            {{\n                void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n                    tsfg__exp->eng, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len);\n                if (!tsfg__sobj) tsfg__alloc_err = true;\n                tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, (uint64_t)(tsfg__sobj ? TSFG_TAG_STRING : TSFG_TAG_NULL));\n                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, (uint64_t)(uintptr_t)tsfg__sobj);\n                tsfg_rt_obj_set_ref(tsfg__exp->eng, tsfg__obj, {d}u, tsfg__sobj);\n            }}\n", .{ fexpr, fexpr, fexpr, idx, 1 + 2 * slot, 1 + 2 * slot + 1, slot });
                            } else {
                                try out.appendSlice(allocator, "            {\n                TsfgVal tsfg__fv = ");
                                try bg.appendValBoxExpr(out, allocator, fld.ty, fexpr, false);
                                try out.print(allocator, ";\n                tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, (uint64_t)tsfg__fv.tag);\n                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, tsfg__fv.payload);\n            }}\n", .{ idx, 1 + 2 * slot, 1 + 2 * slot + 1 });
                            }
                        }
                        try out.print(allocator, "        }}\n    }} else {{\n        tsfg__args[{d}] = tsfg_val_null();\n    }}\n", .{idx});
                    },
                    else => {
                        try out.print(allocator, "    tsfg__args[{d}] = ", .{idx});
                        try bg.appendValBoxExpr(out, allocator, p.ty, pname, false);
                        try out.appendSlice(allocator, ";\n");
                    },
                }
            }
            if (has_managed_arg) {
                try out.appendSlice(allocator, "    int32_t tsfg__trap_after = tsfg_rt_get_trap(tsfg__exp->eng);\n    if (tsfg__alloc_err || tsfg__trap_after != TSFG_TRAP_NONE) {\n        tsfg_rt_pop_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n        return (tsfg__trap_after == TSFG_TRAP_OOM) ? 3 : 2;\n    }\n");
            }
        }

        try out.appendSlice(allocator, "    TsfgVal tsfg__ret = tsfg_val_undef();\n");
        if (ex.params.len > 0) {
            try out.print(allocator, "    int32_t tsfg__rc = tsfg_module_call_idx(tsfg__exp->mod, tsfg__exp->fn_{s}, tsfg__args, {d}u, &tsfg__ret);\n", .{ ex_ident, ex.params.len });
        } else {
            try out.print(allocator, "    int32_t tsfg__rc = tsfg_module_call_idx(tsfg__exp->mod, tsfg__exp->fn_{s}, NULL, 0u, &tsfg__ret);\n", .{ex_ident});
        }
        switch (ex.ret) {
            .void => {},
            .string => try out.appendSlice(allocator, "    if (tsfg__rc == 0) {\n        size_t tsfg__need = 0u;\n        if (tsfg__ret.tag == TSFG_TAG_STRING && tsfg__ret.payload != 0) {\n            void* tsfg__s_obj = tsfg_val_as_ptr(tsfg__ret);\n            if (tsfg__s_obj) {\n                size_t tsfg__copy_cap = (tsfg__out_buf != NULL && tsfg__out_cap > 0u) ? (tsfg__out_cap - 1u) : 0u;\n                tsfg__need = tsfg_rt_string_copy_utf8_lossy(tsfg__s_obj, (uint8_t*)tsfg__out_buf, tsfg__copy_cap);\n                if (tsfg__out_buf != NULL && tsfg__out_cap > 0u) tsfg__out_buf[tsfg__need < tsfg__out_cap ? tsfg__need : (tsfg__out_cap - 1u)] = '\\0';\n            }\n        } else if (tsfg__out_buf != NULL && tsfg__out_cap > 0u) tsfg__out_buf[0] = '\\0';\n        if (tsfg__out_len != NULL) *tsfg__out_len = tsfg__need;\n    }\n"),
            .value_struct => {
                const st = spec.findStruct(ex.ret_struct_name.?) orelse unreachable;
                try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {\n        memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret));\n        if (tsfg__ret.tag == TSFG_TAG_REF && tsfg__ret.payload != 0) {\n            void* tsfg__ret_obj = tsfg_val_as_ptr(tsfg__ret);\n            if (tsfg__ret_obj != NULL) {\n");
                for (st.fields) |fld| {
                    const slot = fld.slot_index;
                    try out.print(allocator, "                {{\n                    TsfgVal tsfg__fv = tsfg_val_undef();\n                    tsfg__fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u);\n                    tsfg__fv.payload = tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u);\n                    tsfg__out_ret->", .{ 1 + 2 * slot, 1 + 2 * slot + 1 });
                    try bg.appendSanitizedIdent(out, allocator, fld.name);
                    try out.appendSlice(allocator, " = ");
                    try bg.appendValUnboxExpr(out, allocator, fld.ty, "tsfg__fv", false);
                    try out.appendSlice(allocator, ";\n                }\n");
                }
                try out.appendSlice(allocator, "            }\n        }\n    }\n");
            },
            else => {
                try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {\n        *tsfg__out_ret = ");
                try bg.appendValUnboxExpr(out, allocator, ex.ret, "tsfg__ret", false);
                try out.appendSlice(allocator, ";\n    }\n");
            },
        }
        if (ex.params.len > 0 and has_managed_arg) try out.appendSlice(allocator, "    tsfg_rt_pop_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n");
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
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "ShapeTag_Circle = 0,") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "ShapeTag_Box = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "uint8_t tag;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "union {") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "Circle circle;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "Box box;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(Shape) == 12u, \"Shape size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(_Alignof(Shape) == 4u, \"Shape align mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(offsetof(Shape, payload) == 4u, \"Shape payload offset mismatch\");") != null);

    // >256 variants widen discriminant tag from uint8_t to uint16_t
    var big_src: std.ArrayListUnmanaged(u8) = .empty;
    defer big_src.deinit(alloc);
    for (0..257) |i| {
        try big_src.print(alloc, "@value class V{d} {{ x: u32; }}\n", .{i});
    }
    try big_src.appendSlice(alloc, "export type BigU = V0");
    for (1..257) |i| {
        try big_src.print(alloc, " | V{d}", .{i});
    }
    try big_src.appendSlice(alloc, ";\n");
    var big_spec = (try bg.parseHostSourceAlloc(alloc, big_src.items)).ok;
    defer big_spec.deinit();
    const big_c = try generateCHeaderAlloc(alloc, &big_spec, "big.ts", "big");
    defer alloc.free(big_c);
    try std.testing.expect(std.mem.indexOf(u8, big_c, "typedef struct BigU {\n    uint16_t tag;") != null);
    try std.testing.expect(std.mem.indexOf(u8, big_c, "_Static_assert(sizeof(BigU) == 8u, \"BigU size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, big_c, "_Static_assert(offsetof(BigU, payload) == 4u, \"BigU payload offset mismatch\");") != null);
}
