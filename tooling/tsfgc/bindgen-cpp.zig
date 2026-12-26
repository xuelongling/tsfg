// SPDX-License-Identifier: MIT
//! C++20/17 header emitter for `tsfgc bindgen --lang cpp`.
//! Emits constants, enums, flat structs, `@value` structs with `FixedArray<T, N>` (`std::array`),
//! unboxed `@value` tagged unions with `static_assert` size/align checks, host trampolines, and
//! optional bidirectional `ScriptExports` wrappers.
const std = @import("std");
const bg = @import("bindgen.zig");

const HostType = bg.HostType;
const TypeRef = bg.TypeRef;
const StructDecl = bg.StructDecl;
const TaggedUnionDecl = bg.TaggedUnionDecl;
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
        .string => "{}",
        .vec2f => "{0.0f, 0.0f}",
        .fixed_array, .value_struct, .tagged_union => "{}",
        else => "0",
    };
}

fn appendCppTypeRef(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, tr: TypeRef) !void {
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
        else => try out.appendSlice(allocator, tr.ty.cTypeName()),
    }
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

fn emitCppTypesTopo(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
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
            try emitCppStruct(self.out, self.allocator, st);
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
            try emitCppTaggedUnion(self.out, self.allocator, u);
            self.states[node] = 2;
        }
    };

    const ctx = Ctx{
        .out = out,
        .allocator = allocator,
        .spec = spec,
        .states = states,
    };
    try out.appendSlice(allocator, "// Shared value structs & unboxed tagged unions\n");
    for (0..spec.structs.len) |si| try ctx.visitStruct(si);
    for (0..spec.tagged_unions.len) |ui| try ctx.visitUnion(ui);
}

fn emitCppStruct(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, st: *const StructDecl) !void {
    try out.print(allocator, "struct {s} {{\n", .{st.name});
    var emitted: usize = 0;
    for (st.fields) |fld| {
        if (fld.is_discriminant_literal) continue;
        try out.appendSlice(allocator, "    ");
        const tr: TypeRef = fld.type_ref orelse .{ .ty = fld.ty };
        try appendCppTypeRef(out, allocator, tr);
        try out.append(allocator, ' ');
        try bg.appendSanitizedIdent(out, allocator, fld.name);
        if (fld.ty == .string or fld.ty == .vec2f or fld.ty == .fixed_array or
            fld.ty == .value_struct or fld.ty == .tagged_union)
        {
            try out.print(allocator, "{s};\n", .{cppFieldDefault(fld.ty)});
        } else {
            try out.print(allocator, " = {s};\n", .{cppFieldDefault(fld.ty)});
        }
        emitted += 1;
    }
    if (emitted == 0) {
        try out.appendSlice(allocator, "    uint8_t _empty = 0u;\n");
    }
    try out.appendSlice(allocator, "};\n");
    if (st.needsStaticAssert()) {
        try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ st.name, st.byte_size, st.name });
        try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ st.name, st.alignment, st.name });
    }
    try out.append(allocator, '\n');
}

fn emitCppTaggedUnion(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, u: *const TaggedUnionDecl) !void {
    const tag_ty: []const u8 = if (u.tag_width_bytes == 1) "uint8_t" else "uint16_t";
    try out.print(allocator, "enum class {s}Tag : {s} {{\n", .{ u.name, tag_ty });
    for (u.variants) |v| {
        try out.print(allocator, "    {s} = {d}u,\n", .{ v.tag_name, v.tag_value });
    }
    try out.appendSlice(allocator, "};\n\n");

    try out.print(allocator, "struct {s} {{\n", .{u.name});
    try out.print(allocator, "    {s} tag = 0u;\n", .{tag_ty});
    try out.appendSlice(allocator, "    union Payload {\n");
    for (u.variants) |v| {
        try out.print(allocator, "        {s} ", .{v.struct_name});
        try bg.appendSanitizedIdent(out, allocator, v.member_name);
        try out.appendSlice(allocator, ";\n");
    }
    try out.appendSlice(allocator, "        Payload() noexcept : ");
    try bg.appendSanitizedIdent(out, allocator, u.variants[0].member_name);
    try out.appendSlice(allocator, "{} {}\n");
    try out.appendSlice(allocator, "    } payload{};\n");
    try out.appendSlice(allocator, "};\n");
    try out.print(allocator, "static_assert(sizeof({s}) == {d}u, \"{s} size mismatch\");\n", .{ u.name, u.byte_size, u.name });
    try out.print(allocator, "static_assert(alignof({s}) == {d}u, \"{s} align mismatch\");\n", .{ u.name, u.alignment, u.name });
    try out.print(allocator, "static_assert(offsetof({s}, payload) == {d}u, \"{s} payload offset mismatch\");\n\n", .{ u.name, u.payload_offset, u.name });
}

/// Generate a self-contained C++20/17 header for `tsfgc bindgen --lang cpp`.
pub fn generateCppHeaderAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    namespace: ?[]const u8,
    class_name: ?[]const u8,
) ![]u8 {
    return generateCppHeaderWithOptionsAlloc(allocator, spec, input_label, .{
        .namespace = namespace,
        .class_name = class_name,
    });
}

/// Generate a self-contained C++20/17 header with optional bidirectional ScriptExports (`--exports`).
pub fn generateCppHeaderWithOptionsAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    opts: CppGenOpts,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const cls = opts.class_name orelse "HostBindings";
    const exp_cls = opts.exports_class orelse "ScriptExports";

    try out.appendSlice(allocator, "// SPDX-License-Identifier: MIT\n");
    try out.print(allocator, "// Auto-generated by `tsfgc bindgen --lang cpp` from {s}. DO NOT EDIT.\n", .{input_label});
    try out.appendSlice(allocator, "#pragma once\n\n");
    try out.appendSlice(allocator, "#include <array>\n");
    try out.appendSlice(allocator, "#include <cstddef>\n");
    try out.appendSlice(allocator, "#include <cstdint>\n");
    try out.appendSlice(allocator, "#include <cstring>\n");
    try out.appendSlice(allocator, "#include <string>\n");
    try out.appendSlice(allocator, "#include <string_view>\n");
    try out.appendSlice(allocator, "#include <vector>\n\n");
    try out.appendSlice(allocator, "#include \"tsfg_runtime.h\"\n");
    try out.appendSlice(allocator, "#include \"tsfg_val_helpers.h\"\n\n");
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

    var ns_parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer ns_parts.deinit(allocator);
    if (opts.namespace) |ns_raw| {
        const trimmed = std.mem.trim(u8, ns_raw, " \t:");
        if (trimmed.len > 0) {
            var it = std.mem.splitSequence(u8, trimmed, "::");
            while (it.next()) |seg| {
                if (seg.len > 0) {
                    try ns_parts.append(allocator, seg);
                    try out.print(allocator, "namespace {s} {{\n", .{seg});
                }
            }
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
                } else {
                    try out.print(allocator, "constexpr int32_t {s} = {d};\n", .{ m.name, m.value });
                }
            }
            try out.print(allocator, "}} // namespace {s}\n\n", .{e.name});
        }
    }

    try out.appendSlice(allocator, "using Vec2f = ::TsfgVec2f;\n\n");
    try out.appendSlice(allocator, "struct ByteSlice {\n    const uint8_t* data = nullptr;\n    uint32_t len = 0;\n};\n\n");

    try emitCppTypesTopo(&out, allocator, spec);

    try out.print(allocator, "template <typename Host>\nstruct {s} {{\n", .{cls});
    try out.print(allocator, "    static constexpr uint32_t kFunctionCount = {d}u;\n\n", .{spec.functions.len});
    try out.appendSlice(allocator,
        \\    struct StringArg {
        \\        char stack_buf[256];
        \\        std::string heap_buf;
        \\        std::string_view view;
        \\
        \\        void decodeObj(void* s) {
        \\            if (!s) {
        \\                view = std::string_view();
        \\                return;
        \\            }
        \\            const size_t need = tsfg_rt_string_copy_utf8_lossy(
        \\                s, reinterpret_cast<uint8_t*>(stack_buf), sizeof(stack_buf));
        \\            if (need <= sizeof(stack_buf)) {
        \\                view = std::string_view(stack_buf, need);
        \\            } else {
        \\                heap_buf.resize(need);
        \\                tsfg_rt_string_copy_utf8_lossy(
        \\                    s, reinterpret_cast<uint8_t*>(heap_buf.data()), need);
        \\                view = std::string_view(heap_buf.data(), need);
        \\            }
        \\        }
        \\
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            if (args == nullptr || idx >= argc || args[idx].tag != TSFG_TAG_STRING || args[idx].payload == 0) {
        \\                view = std::string_view();
        \\                return;
        \\            }
        \\            decodeObj(tsfg_val_as_ptr(args[idx]));
        \\        }
        \\    };
        \\
        \\    struct ByteArrayArg {
        \\        uint8_t stack_buf[4096];
        \\        std::vector<uint8_t> heap_buf;
        \\        ByteSlice slice;
        \\
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            slice = ByteSlice{nullptr, 0u};
        \\            if (args == nullptr || idx >= argc || (args[idx].tag != TSFG_TAG_ARRAY && args[idx].tag != TSFG_TAG_SPAN) || args[idx].payload == 0) {
        \\                return;
        \\            }
        \\            void* arr = tsfg_val_as_ptr(args[idx]);
        \\            if (!arr) return;
        \\            uint32_t direct_len = 0u;
        \\            const uint8_t* direct = tsfg_rt_byte_array_data(arr, &direct_len);
        \\            if (direct != nullptr) {
        \\                slice = ByteSlice{direct, direct_len};
        \\                return;
        \\            }
        \\            const size_t total = tsfg_rt_array_copy_u8(arr, stack_buf, sizeof(stack_buf));
        \\            if (total == 0) return;
        \\            if (total <= sizeof(stack_buf)) {
        \\                slice = ByteSlice{stack_buf, static_cast<uint32_t>(total)};
        \\            } else {
        \\                heap_buf.resize(total);
        \\                tsfg_rt_array_copy_u8(arr, heap_buf.data(), total);
        \\                slice = ByteSlice{heap_buf.data(), static_cast<uint32_t>(total)};
        \\            }
        \\        }
        \\    };
        \\
        \\    static ByteSlice decodeScratchSpan(TsfgEngineHandle eng, const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\        if (args == nullptr || idx >= argc || args[idx].tag != TSFG_TAG_SCRATCH_SPAN) {
        \\            return ByteSlice{nullptr, 0u};
        \\        }
        \\        uint32_t len = 0u;
        \\        const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[idx].payload, &len);
        \\        if (!ptr) {
        \\            return ByteSlice{nullptr, 0u};
        \\        }
        \\        return ByteSlice{ptr, len};
        \\    }
        \\
        \\
    );

    for (spec.functions) |f| {
        try out.appendSlice(allocator, "    static int32_t trampoline_");
        try bg.appendSanitizedIdent(&out, allocator, f.name);
        try out.appendSlice(
            allocator,
            "(\n" ++
                "        TsfgEngineHandle eng,\n" ++
                "        void* env_obj,\n" ++
                "        const TsfgVal* args,\n" ++
                "        uint32_t argc,\n" ++
                "        TsfgVal* out_val) {\n" ++
                "        (void)env_obj;\n" ++
                "        (void)args;\n" ++
                "        (void)argc;\n" ++
                "        Host* host = static_cast<Host*>(tsfg_engine_get_user_data(eng));\n" ++
                "        if (!host) {\n" ++
                "            if (out_val) *out_val = tsfg_val_undef();\n" ++
                "            tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n" ++
                "            return TSFG_TRAP_INVALID_HANDLE;\n" ++
                "        }\n",
        );

        var has_scratch_param = false;
        for (f.params, 0..) |p, idx| {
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
                .f32 => try out.print(allocator, "        const float p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_f32(args[{d}]) : 0.0f;\n", .{ idx, idx, idx }),
                .f64 => try out.print(allocator, "        const double p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_f64(args[{d}]) : 0.0;\n", .{ idx, idx, idx }),
                .vec2f => try out.print(allocator, "        const Vec2f p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_vec2f(args[{d}]) : Vec2f{{0.0f, 0.0f}};\n", .{ idx, idx, idx }),
                .string => try out.print(allocator, "        StringArg p{d}_buf;\n        p{d}_buf.decode(args, argc, {d}u);\n", .{ idx, idx, idx }),
                .arr_u8 => try out.print(allocator, "        ByteArrayArg p{d}_buf;\n        p{d}_buf.decode(args, argc, {d}u);\n", .{ idx, idx, idx }),
                .scratch_span_u8, .read_scratch_span_u8 => {
                    has_scratch_param = true;
                    try out.print(allocator, "        const ByteSlice p{d} = decodeScratchSpan(eng, args, argc, {d}u);\n", .{ idx, idx });
                },
                .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                    try out.print(allocator, "        void* p{d} = (args != nullptr && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : nullptr;\n", .{ idx, idx, idx, idx, idx });
                },
                .value_struct => {
                    const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                    try out.print(allocator, "        {s} p{d}{{}};\n", .{ st.name, idx });
                    for (st.fields, 0..) |fld, fi| {
                        if (fld.ty == .string) try out.print(allocator, "        StringArg p{d}_f{d}_str;\n", .{ idx, fi });
                    }
                    try out.print(allocator, "        if (args != nullptr && argc > {d}u && args[{d}].tag == TSFG_TAG_REF && args[{d}].payload != 0) {{\n", .{ idx, idx, idx });
                    try out.print(allocator, "            void* p{d}_obj = tsfg_val_as_ptr(args[{d}]);\n", .{ idx, idx });
                    try out.print(allocator, "            if (p{d}_obj != nullptr) {{\n", .{idx});
                    for (st.fields, 0..) |fld, fi| {
                        if (fld.is_discriminant_literal) continue;
                        const slot = fld.slot_index;
                        if (fld.ty == .string) {
                            try out.print(allocator, "                p{d}_f{d}_str.decodeObj(tsfg_rt_obj_get_ref(p{d}_obj, {d}u));\n", .{ idx, fi, idx, slot });
                            try out.print(allocator, "                p{d}.", .{idx});
                            try bg.appendSanitizedIdent(&out, allocator, fld.name);
                            try out.print(allocator, " = p{d}_f{d}_str.view;\n", .{ idx, fi });
                        } else if (fld.ty.isFlatFieldType()) {
                            try out.print(allocator, "                {{\n                    TsfgVal fv = tsfg_val_undef();\n                    fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(p{d}_obj, {d}u));\n                    fv.payload = tsfg_rt_obj_get_scalar(p{d}_obj, {d}u);\n                    p{d}.", .{ idx, 1 + 2 * slot, idx, 1 + 2 * slot + 1, idx });
                            try bg.appendSanitizedIdent(&out, allocator, fld.name);
                            try out.appendSlice(allocator, " = ");
                            try bg.appendValUnboxExpr(&out, allocator, fld.ty, "fv", true);
                            try out.appendSlice(allocator, ";\n                }\n");
                        }
                    }
                    try out.appendSlice(allocator, "            }\n        }\n");
                },
                .void, .fixed_array, .tagged_union => {},
            }
        }
        if (has_scratch_param) {
            try out.appendSlice(allocator,
                "        if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) {\n" ++
                    "            if (out_val) *out_val = tsfg_val_undef();\n" ++
                    "            return tsfg_rt_get_trap(eng);\n" ++
                    "        }\n",
            );
        }

        const call_prefix = switch (f.ret) {
            .void => "        ",
            .bool => "        const bool ret = ",
            .u8 => "        const uint8_t ret = ",
            .i8 => "        const int8_t ret = ",
            .u16 => "        const uint16_t ret = ",
            .i16 => "        const int16_t ret = ",
            .i32 => "        const int32_t ret = ",
            .u32 => "        const uint32_t ret = ",
            .i64 => "        const int64_t ret = ",
            .u64, .handle => "        const uint64_t ret = ",
            .f32 => "        const float ret = ",
            .f64 => "        const double ret = ",
            .vec2f => "        const Vec2f ret = ",
            .string => "        const std::string ret = ",
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => "        void* ret = ",
            .scratch_span_u8, .read_scratch_span_u8, .fixed_array, .tagged_union => "        const uint64_t ret = ",
        };
        try out.print(allocator, "{s}host->", .{call_prefix});
        try bg.appendSanitizedIdent(&out, allocator, f.name);
        try out.append(allocator, '(');
        for (f.params, 0..) |p, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            switch (p.ty) {
                .string => try out.print(allocator, "p{d}_buf.view", .{idx}),
                .arr_u8 => try out.print(allocator, "p{d}_buf.slice", .{idx}),
                else => try out.print(allocator, "p{d}", .{idx}),
            }
        }
        try out.appendSlice(allocator, ");\n");

        switch (f.ret) {
            .void => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_undef();\n"),
            .bool => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_bool(ret);\n"),
            .u8, .u16 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(static_cast<uint32_t>(ret));\n"),
            .i8, .i16 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(static_cast<int32_t>(ret));\n"),
            .i32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(ret);\n"),
            .u32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(ret);\n"),
            .i64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i64(ret);\n"),
            .u64, .handle => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u64(ret);\n"),
            .f32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_f32(ret);\n"),
            .f64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_f64(ret);\n"),
            .vec2f => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_vec2f(ret.x, ret.y);\n"),
            .string => try out.appendSlice(allocator,
                "        void* ret_str = tsfg_rt_alloc_string_utf8(\n" ++
                    "            eng,\n" ++
                    "            reinterpret_cast<const uint8_t*>(ret.data()),\n" ++
                    "            static_cast<uint32_t>(ret.size()));\n" ++
                    "        if (out_val) *out_val = tsfg_val_string(ret_str);\n",
            ),
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                try out.appendSlice(allocator, "        if (out_val) *out_val = ret ? tsfg_val_array(ret) : tsfg_val_null();\n");
            },
            .value_struct => try out.appendSlice(allocator, "        if (out_val) *out_val = ret ? tsfg_val_ref(ret) : tsfg_val_null();\n"),
            .scratch_span_u8, .read_scratch_span_u8, .fixed_array, .tagged_union => {
                try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_scratch_span(ret);\n");
            },
        }
        try out.appendSlice(allocator, "        return tsfg_rt_get_trap(eng);\n    }\n\n");
    }

    try out.appendSlice(allocator, "    static bool registerAll(TsfgEngineHandle eng) {\n        if (!eng) return false;\n");
    for (spec.functions) |f| {
        try out.print(allocator, "        if (tsfg_rt_register_host_fn(eng, \"{s}\", &trampoline_", .{f.name});
        try bg.appendSanitizedIdent(&out, allocator, f.name);
        try out.appendSlice(allocator, ") != 0) return false;\n");
    }
    try out.appendSlice(allocator, "        return true;\n    }\n};\n");

    if (opts.emit_exports) {
        try emitCppExports(&out, allocator, spec, exp_cls, opts.exports_prefix);
    }

    if (ns_parts.items.len > 0) {
        try out.append(allocator, '\n');
        var idx = ns_parts.items.len;
        while (idx > 0) {
            idx -= 1;
            try out.print(allocator, "}} // namespace {s}\n", .{ns_parts.items[idx]});
        }
    }
    return out.toOwnedSlice(allocator);
}

fn emitCppExports(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    exp_cls: []const u8,
    exports_prefix: ?[]const u8,
) !void {
    var filtered: std.ArrayListUnmanaged(bg.FnDecl) = .empty;
    defer filtered.deinit(allocator);
    for (spec.exports) |ex| {
        if (bg.matchesExportFilter(ex.name, exports_prefix)) try filtered.append(allocator, ex);
    }

    try out.print(allocator, "\nstruct {s} {{\n", .{exp_cls});
    try out.print(allocator, "    static constexpr uint32_t kExportCount = {d}u;\n", .{filtered.items.len});
    try out.appendSlice(allocator, "    static constexpr uint32_t kInvalidFn = 0xFFFFFFFFu;\n\n");
    try out.appendSlice(allocator, "    TsfgEngineHandle eng = nullptr;\n    TsfgModuleHandle mod = nullptr;\n    uint32_t bound_count = 0u;\n    int32_t last_status = 0;\n");
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    uint32_t fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, " = kInvalidFn;\n");
    }
    try out.appendSlice(allocator, "\n    bool bind(TsfgEngineHandle e, TsfgModuleHandle m) noexcept {\n        this->eng = e;\n        this->mod = m;\n        this->bound_count = 0u;\n        this->last_status = 0;\n");
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "        this->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, " = kInvalidFn;\n");
    }
    try out.appendSlice(allocator, "        if (!e || !m) return false;\n");
    if (filtered.items.len > 0) {
        try out.appendSlice(allocator, "        uint32_t idx = 0u;\n");
        for (filtered.items) |ex| {
            try out.print(allocator, "        if (tsfg_module_find_export(m, \"{s}\", &idx) == 0) {{ this->fn_", .{ex.name});
            try bg.appendSanitizedIdent(out, allocator, ex.name);
            try out.appendSlice(allocator, " = idx; ++this->bound_count; }\n");
        }
    }
    try out.appendSlice(allocator, "        return kExportCount == 0u || this->bound_count > 0u;\n    }\n\n");
    try out.appendSlice(allocator, "    bool bindAll(TsfgEngineHandle e, TsfgModuleHandle m) noexcept {\n        return bind(e, m) && this->bound_count == kExportCount;\n    }\n\n");
    try out.appendSlice(allocator, "    void reset() noexcept {\n        (void)bind(nullptr, nullptr);\n    }\n\n");
    for (filtered.items) |ex| {
        try out.appendSlice(allocator, "    bool has_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, "() const noexcept { return this->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.appendSlice(allocator, " != kInvalidFn; }\n");
    }

    var any_str_ret = false;
    for (filtered.items) |ex| {
        if (ex.ret == .string) {
            any_str_ret = true;
            break;
        }
    }
    if (any_str_ret) {
        try out.appendSlice(allocator,
            \\
            \\    static std::string decodeReturnString(TsfgVal v) {
            \\        if (v.tag != TSFG_TAG_STRING || v.payload == 0) return {};
            \\        void* s = tsfg_val_as_ptr(v);
            \\        if (!s) return {};
            \\        char sbuf[256];
            \\        const size_t need = tsfg_rt_string_copy_utf8_lossy(
            \\            s, reinterpret_cast<uint8_t*>(sbuf), sizeof(sbuf));
            \\        if (need <= sizeof(sbuf)) return std::string(sbuf, need);
            \\        std::string res(need, '\0');
            \\        tsfg_rt_string_copy_utf8_lossy(s, reinterpret_cast<uint8_t*>(res.data()), need);
            \\        return res;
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
            .value_struct => try out.print(allocator, "{s} ", .{ex.ret_struct_name.?}),
            else => try out.print(allocator, "{s} ", .{ex.ret.cTypeName()}),
        }
        try bg.appendSanitizedExportMethodName(out, allocator, ex.name);
        try out.append(allocator, '(');
        for (ex.params, 0..) |p, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            switch (p.ty) {
                .string => try out.appendSlice(allocator, "std::string_view "),
                .vec2f => try out.appendSlice(allocator, "Vec2f "),
                .value_struct => try out.print(allocator, "const {s}& ", .{p.struct_name.?}),
                else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
            }
            try bg.appendSanitizedIdent(out, allocator, p.name);
        }
        try out.appendSlice(allocator, ") {\n");

        const default_ret_stmt: []const u8 = switch (ex.ret) {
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
            .value_struct => "return {};",
            else => "return 0;",
        };

        try out.appendSlice(allocator, "        if (!this->eng || !this->mod || this->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        try out.print(allocator, " == kInvalidFn) {{\n            this->last_status = -1;\n            {s}\n        }}\n", .{default_ret_stmt});

        if (ex.canUseFastEvalI32()) {
            try out.appendSlice(allocator, "        int32_t tsfg__i32_out = 0;\n        this->last_status = tsfg_module_eval_i32(this->mod, this->fn_");
            try bg.appendSanitizedIdent(out, allocator, ex.name);
            if (ex.params.len >= 1) {
                try out.appendSlice(allocator, ", static_cast<int32_t>(");
                try bg.appendSanitizedIdent(out, allocator, ex.params[0].name);
                try out.append(allocator, ')');
            } else try out.appendSlice(allocator, ", 0");
            if (ex.params.len >= 2) {
                try out.appendSlice(allocator, ", static_cast<int32_t>(");
                try bg.appendSanitizedIdent(out, allocator, ex.params[1].name);
                try out.append(allocator, ')');
            } else try out.appendSlice(allocator, ", 0");
            try out.appendSlice(allocator, ", &tsfg__i32_out);\n");
            switch (ex.ret) {
                .void => {},
                .bool => try out.print(allocator, "        if (this->last_status != 0) {s}\n        return tsfg__i32_out != 0;\n", .{default_ret_stmt}),
                .u32 => try out.print(allocator, "        if (this->last_status != 0) {s}\n        return static_cast<uint32_t>(tsfg__i32_out);\n", .{default_ret_stmt}),
                else => try out.print(allocator, "        if (this->last_status != 0) {s}\n        return static_cast<{s}>(tsfg__i32_out);\n", .{ default_ret_stmt, ex.ret.cTypeName() }),
            }
            try out.appendSlice(allocator, "    }\n");
            continue;
        }

        var has_managed_arg = false;
        for (ex.params) |p| {
            if (p.ty == .string or p.ty == .value_struct) has_managed_arg = true;
        }
        if (ex.params.len > 0) {
            try out.print(allocator, "        alignas(8) TsfgVal tsfg__args[{d}] = {{}};\n", .{ex.params.len});
            if (has_managed_arg) {
                try out.print(
                    allocator,
                    "        tsfg_rt_clear_trap_if_idle(this->eng);\n        bool tsfg__alloc_err = false;\n        ::tsfg::ScopedShadowFrame tsfg__sf(this->eng, tsfg__args, {d}u);\n",
                    .{ex.params.len},
                );
            }
            for (ex.params, 0..) |p, idx| {
                var pname_buf: std.ArrayListUnmanaged(u8) = .empty;
                defer pname_buf.deinit(allocator);
                try bg.appendSanitizedIdent(&pname_buf, allocator, p.name);
                const pname = pname_buf.items;
                switch (p.ty) {
                    .string => try out.print(
                        allocator,
                        "        {{\n            void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n                this->eng, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size()));\n            if (!tsfg__sobj) tsfg__alloc_err = true;\n            tsfg__args[{d}] = tsfg_val_string(tsfg__sobj);\n        }}\n",
                        .{ pname, pname, pname, idx },
                    ),
                    .value_struct => {
                        const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                        try out.print(allocator, "        {{\n            void* tsfg__obj = tsfg_rt_alloc_obj(this->eng, 1ULL, {d}u, {d}u);\n            if (!tsfg__obj) tsfg__alloc_err = true;\n            tsfg__args[{d}] = tsfg_val_ref(tsfg__obj);\n            if (tsfg__obj != nullptr) {{\n", .{ 1 + 2 * st.fields.len, st.fields.len, idx });
                        for (st.fields) |fld| {
                            const slot = fld.slot_index;
                            var fname_buf: std.ArrayListUnmanaged(u8) = .empty;
                            defer fname_buf.deinit(allocator);
                            try bg.appendSanitizedIdent(&fname_buf, allocator, fld.name);
                            const fexpr = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ pname, fname_buf.items });
                            defer allocator.free(fexpr);
                            if (fld.ty == .string) {
                                try out.print(
                                    allocator,
                                    "                {{\n                    void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n                        this->eng, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size()));\n                    if (!tsfg__sobj) tsfg__alloc_err = true;\n                    tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(tsfg__sobj ? TSFG_TAG_STRING : TSFG_TAG_NULL));\n                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(reinterpret_cast<uintptr_t>(tsfg__sobj)));\n                    tsfg_rt_obj_set_ref(this->eng, tsfg__obj, {d}u, tsfg__sobj);\n                }}\n",
                                    .{ fexpr, fexpr, fexpr, idx, 1 + 2 * slot, 1 + 2 * slot + 1, slot },
                                );
                            } else {
                                try out.appendSlice(allocator, "                {\n                    const TsfgVal tsfg__fv = ");
                                try bg.appendValBoxExpr(out, allocator, fld.ty, fexpr, true);
                                try out.print(allocator, ";\n                    tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(tsfg__fv.tag));\n                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, tsfg__fv.payload);\n                }}\n", .{ idx, 1 + 2 * slot, 1 + 2 * slot + 1 });
                            }
                        }
                        try out.appendSlice(allocator, "            }\n        }\n");
                    },
                    else => {
                        try out.print(allocator, "        tsfg__args[{d}] = ", .{idx});
                        try bg.appendValBoxExpr(out, allocator, p.ty, pname, true);
                        try out.appendSlice(allocator, ";\n");
                    },
                }
            }
            if (has_managed_arg) {
                try out.print(
                    allocator,
                    "        const int32_t tsfg__trap_after = tsfg_rt_get_trap(this->eng);\n        if (tsfg__alloc_err || tsfg__trap_after != TSFG_TRAP_NONE) {{\n            this->last_status = (tsfg__trap_after == TSFG_TRAP_OOM) ? 3 : 2;\n            {s}\n        }}\n",
                    .{default_ret_stmt},
                );
            }
        }

        try out.appendSlice(allocator, "        TsfgVal tsfg__ret = tsfg_val_undef();\n        this->last_status = tsfg_module_call_idx(this->mod, this->fn_");
        try bg.appendSanitizedIdent(out, allocator, ex.name);
        if (ex.params.len > 0) try out.print(allocator, ", tsfg__args, {d}u, &tsfg__ret);\n", .{ex.params.len}) else try out.appendSlice(allocator, ", nullptr, 0u, &tsfg__ret);\n");

        switch (ex.ret) {
            .void => {},
            .string => try out.appendSlice(allocator, "        if (this->last_status != 0) return {};\n        return decodeReturnString(tsfg__ret);\n"),
            .value_struct => {
                const st = spec.findStruct(ex.ret_struct_name.?) orelse unreachable;
                try out.print(allocator, "        {s} tsfg__out_s{{}};\n        if (this->last_status != 0 || tsfg__ret.tag != TSFG_TAG_REF || tsfg__ret.payload == 0) return tsfg__out_s;\n        void* tsfg__ret_obj = tsfg_val_as_ptr(tsfg__ret);\n        if (!tsfg__ret_obj) return tsfg__out_s;\n", .{st.name});
                for (st.fields) |fld| {
                    const slot = fld.slot_index;
                    try out.print(allocator, "        {{\n            TsfgVal tsfg__fv = tsfg_val_undef();\n            tsfg__fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u));\n            tsfg__fv.payload = tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u);\n            tsfg__out_s.", .{ 1 + 2 * slot, 1 + 2 * slot + 1 });
                    try bg.appendSanitizedIdent(out, allocator, fld.name);
                    try out.appendSlice(allocator, " = ");
                    try bg.appendValUnboxExpr(out, allocator, fld.ty, "tsfg__fv", true);
                    try out.appendSlice(allocator, ";\n        }\n");
                }
                try out.appendSlice(allocator, "        return tsfg__out_s;\n");
            },
            else => {
                try out.print(allocator, "        if (this->last_status != 0) {s}\n        return ", .{default_ret_stmt});
                try bg.appendValUnboxExpr(out, allocator, ex.ret, "tsfg__ret", true);
                try out.appendSlice(allocator, ";\n");
            },
        }
        try out.appendSlice(allocator, "    }\n");
    }
    try out.appendSlice(allocator, "};\n");
}

test "bindgen-cpp emits std::array, tagged union payload, and static_assert snapshot" {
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
    const cpp = try generateCppHeaderAlloc(alloc, &spec, "shapes.ts", "game::geom", "GeomHost");
    defer alloc.free(cpp);

    try std.testing.expect(std.mem.indexOf(u8, cpp, "#include <array>") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "std::array<float, 4> weights{};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "std::array<std::array<uint8_t, 2>, 3> grid{};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(VecBag) == 24u, \"VecBag size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(alignof(VecBag) == 4u, \"VecBag align mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "enum class ShapeTag : uint8_t {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "uint8_t tag = 0u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "union Payload {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "Circle circle;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "Box box;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(Shape) == 12u, \"Shape size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(alignof(Shape) == 4u, \"Shape align mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(offsetof(Shape, payload) == 4u, \"Shape payload offset mismatch\");") != null);
}

test "bindgen-parser parses FixedArray<T, N>, @value class, and inline tagged unions" {
    const alloc = std.testing.allocator;
    const src =
        \\@value
        \\export class Circle {
        \\  readonly kind: "circle";
        \\  radius: f32 = 1.0;
        \\}
        \\@value
        \\export class Box {
        \\  readonly kind: "box";
        \\  half: FixedArray<f32, 2>;
        \\  flags: FixedArray<FixedArray<u8, 4>, 2>;
        \\}
        \\export type Shape = Circle | Box;
        \\export type InlineEvt =
        \\  | { kind: "hit"; target: Handle<Entity>; damage: i32; }
        \\  | { kind: "miss"; };
        \\export type BadUnion = { a: i32 } | null;
    ;
    var spec = switch (try bg.parseHostSourceAlloc(alloc, src)) {
        .ok => |s| s,
        .err => |m| {
            defer alloc.free(m);
            return error.TestUnexpectedResult;
        },
    };
    defer spec.deinit();

    try std.testing.expectEqual(@as(usize, 2), spec.tagged_unions.len);
    const shape = spec.findTaggedUnion("Shape").?;
    try std.testing.expectEqual(@as(u8, 1), shape.tag_width_bytes);
    try std.testing.expectEqual(@as(usize, 4), shape.payload_offset);
    try std.testing.expectEqual(@as(usize, 16), shape.payload_size);
    try std.testing.expectEqual(@as(usize, 20), shape.byte_size);
    try std.testing.expectEqual(@as(usize, 4), shape.alignment);

    const evt = spec.findTaggedUnion("InlineEvt").?;
    try std.testing.expectEqual(@as(u8, 1), evt.tag_width_bytes);
    try std.testing.expectEqual(@as(usize, 4), evt.payload_offset);
    try std.testing.expectEqual(@as(usize, 12), evt.payload_size);
    try std.testing.expectEqual(@as(usize, 16), evt.byte_size);
    try std.testing.expectEqual(@as(usize, 4), evt.alignment);
}

test "bindgen handles definite-assignment fields and nominal interface discriminated unions" {
    const alloc = std.testing.allocator;
    const src =
        \\export interface HitCircle {
        \\  readonly kind: "circle";
        \\  readonly radius: f32;
        \\}
        \\export interface HitBox {
        \\  readonly kind: "box";
        \\  readonly weights!: FixedArray<f32, 8>;
        \\}
        \\export type HitShape = HitCircle | HitBox;
    ;
    var spec = switch (try bg.parseHostSourceAlloc(alloc, src)) {
        .ok => |s| s,
        .err => |m| {
            defer alloc.free(m);
            return error.TestUnexpectedResult;
        },
    };
    defer spec.deinit();

    try std.testing.expectEqual(@as(usize, 2), spec.structs.len);
    try std.testing.expectEqual(@as(usize, 1), spec.tagged_unions.len);

    const cpp = try generateCppHeaderAlloc(alloc, &spec, "abi_value_types.ts", "hit", "HitHost");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "std::array<float, 8> weights{};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(HitBox) == 32u, \"HitBox size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(sizeof(HitShape) == 36u, \"HitShape size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "static_assert(offsetof(HitShape, payload) == 4u, \"HitShape payload offset mismatch\");") != null);

    const c_hdr = try bg.generateCHeaderAlloc(alloc, &spec, "abi_value_types.ts", "hit");
    defer alloc.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "float weights[8];") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(HitBox) == 32u, \"HitBox size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(sizeof(HitShape) == 36u, \"HitShape size mismatch\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_Static_assert(offsetof(HitShape, payload) == 4u, \"HitShape payload offset mismatch\");") != null);
}

test "bindgen emits TsfgResourceHandle 16B/4B layout, nested tagged union DFS order, and numeric tag discriminants" {
    const alloc = std.testing.allocator;
    const src =
        \\@value
        \\export class HandleEvt {
        \\  readonly tag: 0;
        \\  target: Handle<Entity>;
        \\  damage: i32;
        \\}
        \\@value
        \\export class EmptyEvt {
        \\  readonly tag: 1;
        \\}
        \\export type InnerEvt = HandleEvt | EmptyEvt;
        \\@value
        \\export class WrappedA {
        \\  readonly tag: 10;
        \\  inner: InnerEvt;
        \\}
        \\@value
        \\export class WrappedB {
        \\  readonly tag: 11;
        \\  code: u32;
        \\}
        \\export type OuterEvt = WrappedA | WrappedB;
    ;
    var spec = switch (try bg.parseHostSourceAlloc(alloc, src)) {
        .ok => |s| s,
        .err => |m| {
            defer alloc.free(m);
            return error.TestUnexpectedResult;
        },
    };
    defer spec.deinit();

    const inner = spec.findTaggedUnion("InnerEvt").?;
    try std.testing.expectEqual(@as(usize, 16), inner.byte_size);
    try std.testing.expectEqual(@as(usize, 4), inner.alignment);
    try std.testing.expectEqual(@as(usize, 4), inner.payload_offset);
    try std.testing.expectEqual(@as(u16, 0), inner.variants[0].tag_value);
    try std.testing.expectEqual(@as(u16, 1), inner.variants[1].tag_value);

    const cpp = try generateCppHeaderAlloc(alloc, &spec, "nested.ts", "evt", "EvtHost");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "#ifndef TSFG_RUNTIME_H") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "TsfgResourceHandle target = {0u, 0u};") != null);
    const pos_inner_cpp = std.mem.indexOf(u8, cpp, "struct InnerEvt {").?;
    const pos_wrapped_cpp = std.mem.indexOf(u8, cpp, "struct WrappedA {").?;
    const pos_outer_cpp = std.mem.indexOf(u8, cpp, "struct OuterEvt {").?;
    try std.testing.expect(pos_inner_cpp < pos_wrapped_cpp);
    try std.testing.expect(pos_wrapped_cpp < pos_outer_cpp);

    const c_hdr = try bg.generateCHeaderAlloc(alloc, &spec, "nested.ts", "evt");
    defer alloc.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "#ifndef TSFG_RUNTIME_H") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "TsfgResourceHandle target;") != null);
    const pos_inner_c = std.mem.indexOf(u8, c_hdr, "typedef struct InnerEvt {").?;
    const pos_wrapped_c = std.mem.indexOf(u8, c_hdr, "typedef struct WrappedA {").?;
    const pos_outer_c = std.mem.indexOf(u8, c_hdr, "typedef struct OuterEvt {").?;
    try std.testing.expect(pos_inner_c < pos_wrapped_c);
    try std.testing.expect(pos_wrapped_c < pos_outer_c);
}
