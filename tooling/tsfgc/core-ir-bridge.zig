// SPDX-License-Identifier: MIT
//! Zero-copy C-ABI bridge to `libtsfg_core_ir` (`include/tsfg_core_ir.h`) with runtime dynamic
//! loading via `runtime.platform.openLibrary` (plus optional compile-time link and subprocess fallback).
const std = @import("std");
const build_opts = @import("build_options");
const rt = @import("tsfg_runtime");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");

pub const ABI_VERSION: u32 = 1;

pub const Status = enum(i32) {
    ok = 0,
    err_invalid_arg = 1,
    err_parse = 2,
    err_verify = 3,
    err_emit = 4,
};

pub const EmitFlags = struct {
    pub const BYTECODE: u32 = 1 << 0;
    pub const TMETA: u32 = 1 << 1;
    pub const AOT_OBJ: u32 = 1 << 2;
    pub const AOT_ENTRY_OBJ: u32 = 1 << 3;
    pub const SPIRV: u32 = 1 << 4;
    pub const DIRECT_CALLS: u32 = 1 << 5;
    pub const RELEASE_O2: u32 = 1 << 6;
    pub const ISA_AVX2: u32 = 1 << 7;
    pub const AOT_ENTRY_HOT: u32 = 1 << 8;
    pub const AOT_ENTRY_DLL: u32 = 1 << 9;
    pub const WASM_PIC: u32 = 1 << 13;
    pub const WASM_ATOMICS: u32 = 1 << 14;
    pub const STATIC_MODULE: u32 = 1 << 15;
};

pub const TsfgCoreIrContext = opaque {};
pub const TsfgCoreIrResult = opaque {};

pub const CompileOptionsC = extern struct {
    abi_version: u32 = ABI_VERSION,
    emit_flags: u32 = 0,
    bytecode_version: u32 = 3,
    code_version: u32 = 1,
    target_triple: ?[*:0]const u8 = null,
    module_id: ?[*:0]const u8 = null,
    entry_export_name: ?[*:0]const u8 = null,
    emit_only_fn_ids: ?[*:0]const u8 = null,
};

pub const ByteSliceC = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub fn asSlice(self: ByteSliceC) []const u8 {
        if (self.ptr == null or self.len == 0) return &.{};
        return self.ptr.?[0..self.len];
    }
};

comptime {
    if (@sizeOf(ByteSliceC) != 2 * @sizeOf(usize)) {
        @compileError("TsfgCoreIrByteSlice layout mismatch");
    }
    if (@offsetOf(CompileOptionsC, "abi_version") != 0) {
        @compileError("TsfgCoreIrCompileOptions.abi_version offset mismatch");
    }
    if (@offsetOf(CompileOptionsC, "target_triple") != 16) {
        @compileError("TsfgCoreIrCompileOptions.target_triple offset mismatch");
    }
}

const AbiVersionFn = *const fn () callconv(.c) u32;
const ContextCreateFn = *const fn () callconv(.c) ?*TsfgCoreIrContext;
const ContextDestroyFn = *const fn (?*TsfgCoreIrContext) callconv(.c) void;
const CompileHirFn = *const fn (?*TsfgCoreIrContext, ?[*]const u8, usize, *const CompileOptionsC, *?*TsfgCoreIrResult) callconv(.c) i32;
const ResultSliceFn = *const fn (?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
const ResultDestroyFn = *const fn (?*TsfgCoreIrResult) callconv(.c) void;

const CoreIrVTable = struct {
    abi_version: ?AbiVersionFn = null,
    context_create: ContextCreateFn,
    context_destroy: ContextDestroyFn,
    compile_hir_bin: CompileHirFn,
    compile_hir_json: CompileHirFn,
    result_bytecode: ResultSliceFn,
    result_tmeta: ResultSliceFn,
    result_aot_obj: ResultSliceFn,
    result_aot_entry_obj: ResultSliceFn,
    result_aot_meta: ?ResultSliceFn = null,
    result_spirv: ResultSliceFn,
    result_error_utf8: ResultSliceFn,
    result_destroy: ResultDestroyFn,
};

const DirectExterns = if (build_opts.direct_link_core_ir) struct {
    extern "c" fn tsfg_core_ir_abi_version() callconv(.c) u32;
    extern "c" fn tsfg_core_ir_context_create() callconv(.c) ?*TsfgCoreIrContext;
    extern "c" fn tsfg_core_ir_context_destroy(?*TsfgCoreIrContext) callconv(.c) void;
    extern "c" fn tsfg_core_ir_compile_hir_bin(?*TsfgCoreIrContext, ?[*]const u8, usize, *const CompileOptionsC, *?*TsfgCoreIrResult) callconv(.c) i32;
    extern "c" fn tsfg_core_ir_compile_hir_json(?*TsfgCoreIrContext, ?[*]const u8, usize, *const CompileOptionsC, *?*TsfgCoreIrResult) callconv(.c) i32;
    extern "c" fn tsfg_core_ir_result_bytecode(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_tmeta(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_aot_obj(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_aot_entry_obj(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_aot_meta(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_spirv(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_error_utf8(?*const TsfgCoreIrResult) callconv(.c) ByteSliceC;
    extern "c" fn tsfg_core_ir_result_destroy(?*TsfgCoreIrResult) callconv(.c) void;
} else struct {};

pub const CompileRequest = struct {
    emit_flags: u32 = EmitFlags.BYTECODE | EmitFlags.TMETA,
    bytecode_version: u32 = 3,
    code_version: u32 = 1,
    target_triple: []const u8 = rt.platform.TARGET_TRIPLE,
    module_id: ?[]const u8 = null,
    entry_export_name: ?[]const u8 = null,
    emit_only_fn_ids: ?[]const u8 = null,
    abi_hash: ?[]const u8 = null,
    static_schema_hash: ?[]const u8 = null,
    gpu_targets: ?[]const u8 = null,
};

pub const CompileOutput = struct {
    allocator: std.mem.Allocator,
    status: i32 = 0,
    bytecode: []u8 = &.{},
    tmeta: []u8 = &.{},
    aot_obj: []u8 = &.{},
    aot_entry_obj: []u8 = &.{},
    aot_meta: []u8 = &.{},
    spirv: []u8 = &.{},
    error_utf8: []u8 = &.{},

    pub fn deinit(self: *CompileOutput) void {
        if (self.bytecode.len > 0) self.allocator.free(self.bytecode);
        if (self.tmeta.len > 0) self.allocator.free(self.tmeta);
        if (self.aot_obj.len > 0) self.allocator.free(self.aot_obj);
        if (self.aot_entry_obj.len > 0) self.allocator.free(self.aot_entry_obj);
        if (self.aot_meta.len > 0) self.allocator.free(self.aot_meta);
        if (self.spirv.len > 0) self.allocator.free(self.spirv);
        if (self.error_utf8.len > 0) self.allocator.free(self.error_utf8);
        self.* = undefined;
    }
};

pub const CoreIrBridge = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    lib_handle: ?rt.platform.DynLibHandle = null,
    vtable: ?CoreIrVTable = null,
    ctx: ?*TsfgCoreIrContext = null,
    fallback_exe: ?[]u8 = null,
    override_lib: ?[]const u8 = null,
    override_exe: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths) CoreIrBridge {
        return .{ .allocator = allocator, .io = io, .sdk = sdk };
    }

    pub fn deinit(self: *CoreIrBridge) void {
        if (self.ctx) |c| {
            if (self.vtable) |vt| vt.context_destroy(c);
            self.ctx = null;
        }
        if (self.lib_handle) |h| {
            rt.platform.closeLibrary(h);
            self.lib_handle = null;
        }
        if (self.fallback_exe) |p| {
            self.sdk.allocator.free(p);
            self.fallback_exe = null;
        }
        self.vtable = null;
    }

    pub fn hasInProcessLibrary(self: *CoreIrBridge) !bool {
        if (self.ctx != null and self.vtable != null) return true;
        try self.ensureLoaded();
        return self.ctx != null and self.vtable != null;
    }

    /// Preload `libtsfg_core_ir` and create its reusable `TsfgCoreIrContext` (safe to run on a
    /// worker thread concurrently with `tsfg-frontend` startup before joining for `compileHir`).
    pub fn preload(self: *CoreIrBridge) void {
        self.ensureLoaded() catch {};
    }

    fn ensureLoaded(self: *CoreIrBridge) !void {
        if (self.ctx != null and self.vtable != null) return;
        if (comptime build_opts.direct_link_core_ir) {
            const vt = CoreIrVTable{
                .abi_version = &DirectExterns.tsfg_core_ir_abi_version,
                .context_create = &DirectExterns.tsfg_core_ir_context_create,
                .context_destroy = &DirectExterns.tsfg_core_ir_context_destroy,
                .compile_hir_bin = &DirectExterns.tsfg_core_ir_compile_hir_bin,
                .compile_hir_json = &DirectExterns.tsfg_core_ir_compile_hir_json,
                .result_bytecode = &DirectExterns.tsfg_core_ir_result_bytecode,
                .result_tmeta = &DirectExterns.tsfg_core_ir_result_tmeta,
                .result_aot_obj = &DirectExterns.tsfg_core_ir_result_aot_obj,
                .result_aot_entry_obj = &DirectExterns.tsfg_core_ir_result_aot_entry_obj,
                .result_aot_meta = &DirectExterns.tsfg_core_ir_result_aot_meta,
                .result_spirv = &DirectExterns.tsfg_core_ir_result_spirv,
                .result_error_utf8 = &DirectExterns.tsfg_core_ir_result_error_utf8,
                .result_destroy = &DirectExterns.tsfg_core_ir_result_destroy,
            };
            const c = vt.context_create() orelse return error.CoreIrContextCreateFailed;
            self.vtable = vt;
            self.ctx = c;
            return;
        }

        if (try self.sdk.resolveCoreIrLibAlloc(self.override_lib)) |lib_path| {
            defer self.sdk.allocator.free(lib_path);
            if (rt.platform.openLibrary(self.allocator, lib_path)) |handle| {
                if (loadVTable(handle)) |vt| {
                    if (vt.abi_version) |ver_fn| {
                        if (ver_fn() != ABI_VERSION) {
                            rt.platform.closeLibrary(handle);
                            return error.CoreIrAbiVersionMismatch;
                        }
                    }
                    if (vt.context_create()) |c| {
                        self.lib_handle = handle;
                        self.vtable = vt;
                        self.ctx = c;
                        return;
                    }
                }
                rt.platform.closeLibrary(handle);
            }
        }

        if (self.fallback_exe == null) {
            self.fallback_exe = try self.sdk.resolveCoreIrExeAlloc(self.override_exe);
        }
    }

    pub fn compileHir(
        self: *CoreIrBridge,
        hir_bytes: []const u8,
        is_binary_hir2: bool,
        req: CompileRequest,
    ) !CompileOutput {
        try self.ensureLoaded();
        const detect_bin = is_binary_hir2 or (hir_bytes.len >= 8 and std.mem.eql(u8, hir_bytes[0..8], "TSFGHIR2"));

        if (self.vtable) |vt| {
            return self.compileInProcess(vt, self.ctx.?, hir_bytes, detect_bin, req);
        }
        if (self.fallback_exe) |exe| {
            return self.compileViaSubprocess(exe, hir_bytes, detect_bin, req);
        }
        return error.CoreIrBackendNotFound;
    }

    fn compileInProcess(
        self: *CoreIrBridge,
        vt: CoreIrVTable,
        ctx: *TsfgCoreIrContext,
        hir_bytes: []const u8,
        is_bin: bool,
        req: CompileRequest,
    ) !CompileOutput {
        const target_z = try self.allocator.dupeSentinel(u8, req.target_triple, 0);
        defer self.allocator.free(target_z);
        const mod_z = if (req.module_id) |m| try self.allocator.dupeSentinel(u8, m, 0) else null;
        defer if (mod_z) |m| self.allocator.free(m);
        const entry_z = if (req.entry_export_name) |e| try self.allocator.dupeSentinel(u8, e, 0) else null;
        defer if (entry_z) |e| self.allocator.free(e);
        const only_z = if (req.emit_only_fn_ids) |o| try self.allocator.dupeSentinel(u8, o, 0) else null;
        defer if (only_z) |o| self.allocator.free(o);

        const c_opts = CompileOptionsC{
            .abi_version = ABI_VERSION,
            .emit_flags = req.emit_flags,
            .bytecode_version = req.bytecode_version,
            .code_version = req.code_version,
            .target_triple = target_z.ptr,
            .module_id = if (mod_z) |m| m.ptr else null,
            .entry_export_name = if (entry_z) |e| e.ptr else null,
            .emit_only_fn_ids = if (only_z) |o| o.ptr else null,
        };

        var raw_res: ?*TsfgCoreIrResult = null;
        const rc = if (is_bin)
            vt.compile_hir_bin(ctx, hir_bytes.ptr, hir_bytes.len, &c_opts, &raw_res)
        else
            vt.compile_hir_json(ctx, hir_bytes.ptr, hir_bytes.len, &c_opts, &raw_res);

        defer if (raw_res) |r| vt.result_destroy(r);

        var out = CompileOutput{ .allocator = self.allocator, .status = rc };
        errdefer out.deinit();

        if (raw_res) |r| {
            const err_s = vt.result_error_utf8(r).asSlice();
            if (err_s.len > 0) out.error_utf8 = try self.allocator.dupe(u8, err_s);
            if (rc == 0) {
                const bc_s = vt.result_bytecode(r).asSlice();
                if (bc_s.len > 0) out.bytecode = try self.allocator.dupe(u8, bc_s);
                const tm_s = vt.result_tmeta(r).asSlice();
                if (tm_s.len > 0) out.tmeta = try self.allocator.dupe(u8, tm_s);
                const obj_s = vt.result_aot_obj(r).asSlice();
                if (obj_s.len > 0) out.aot_obj = try self.allocator.dupe(u8, obj_s);
                const ent_s = vt.result_aot_entry_obj(r).asSlice();
                if (ent_s.len > 0) out.aot_entry_obj = try self.allocator.dupe(u8, ent_s);
                if (vt.result_aot_meta) |am_fn| {
                    const am_s = am_fn(r).asSlice();
                    if (am_s.len > 0) out.aot_meta = try self.allocator.dupe(u8, am_s);
                }
                const spv_s = vt.result_spirv(r).asSlice();
                if (spv_s.len > 0) out.spirv = try self.allocator.dupe(u8, spv_s);
            }
        }
        return out;
    }

    fn compileViaSubprocess(
        self: *CoreIrBridge,
        exe_path: []const u8,
        hir_bytes: []const u8,
        is_bin: bool,
        req: CompileRequest,
    ) !CompileOutput {
        var out = CompileOutput{ .allocator = self.allocator, .status = 0 };
        errdefer out.deinit();

        const temp_base = try self.sdk.tempDirAlloc("tsfgc-core-ir");
        defer self.allocator.free(temp_base);
        std.Io.Dir.cwd().createDirPath(self.io, temp_base) catch {};
        const pid = rt.platform.currentProcessId();
        const ticks: u64 = @bitCast(rt.platform.monotonicTicks());

        if ((req.emit_flags & EmitFlags.BYTECODE) != 0) {
            const meta_path = try self.allocator.print("{s}/tmeta_{d}_{x}.json", .{ temp_base, pid, ticks });
            defer self.allocator.free(meta_path);
            defer std.Io.Dir.cwd().deleteFile(self.io, meta_path) catch {};

            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(self.allocator);
            var owned_args: std.ArrayList([]u8) = .empty;
            defer {
                for (owned_args.items) |s| self.allocator.free(s);
                owned_args.deinit(self.allocator);
            }

            try argv.appendSlice(self.allocator, &.{ exe_path, "--tsfg-unified-v1", "--emit=bytecode" });
            if (is_bin) try argv.append(self.allocator, "--hir-format=bin");
            const ver_arg = try self.allocator.print("--bytecode-version={d}", .{req.bytecode_version});
            try owned_args.append(self.allocator, ver_arg);
            try argv.append(self.allocator, ver_arg);
            const meta_arg = try self.allocator.print("--out-meta={s}", .{meta_path});
            try owned_args.append(self.allocator, meta_arg);
            try argv.append(self.allocator, meta_arg);
            if (req.code_version > 0) {
                const cv_arg = try self.allocator.print("--code-version={d}", .{req.code_version});
                try owned_args.append(self.allocator, cv_arg);
                try argv.append(self.allocator, cv_arg);
            }
            if (req.module_id) |m| {
                const m_arg = try self.allocator.print("--module-id={s}", .{m});
                try owned_args.append(self.allocator, m_arg);
                try argv.append(self.allocator, m_arg);
            }
            if (req.abi_hash) |ah| {
                const a_arg = try self.allocator.print("--abi-hash={s}", .{ah});
                try owned_args.append(self.allocator, a_arg);
                try argv.append(self.allocator, a_arg);
            }
            if (req.static_schema_hash) |sh| {
                const s_arg = try self.allocator.print("--static-schema-hash={s}", .{sh});
                try owned_args.append(self.allocator, s_arg);
                try argv.append(self.allocator, s_arg);
            }
            if ((req.emit_flags & EmitFlags.DIRECT_CALLS) != 0) {
                try argv.append(self.allocator, "--direct-calls");
            }

            var cap = try ju.runProcessCapture(self.allocator, self.io, argv.items, hir_bytes, null);
            defer cap.deinit(self.allocator);
            if (cap.exit_code != 0) {
                out.status = @intFromEnum(Status.err_emit);
                out.error_utf8 = try self.allocator.dupe(u8, if (cap.stderr.len > 0) cap.stderr else "tsfg-core-ir bytecode emit failed");
                return out;
            }
            out.bytecode = try self.allocator.dupe(u8, cap.stdout);
            if (ju.fileExists(self.io, meta_path)) {
                out.tmeta = try ju.readFileAlloc(self.allocator, self.io, meta_path, 16 * 1024 * 1024);
            }
        }

        if ((req.emit_flags & EmitFlags.AOT_OBJ) != 0) {
            const obj_path = try self.allocator.print("{s}/obj_{d}_{x}.obj", .{ temp_base, pid, ticks });
            defer self.allocator.free(obj_path);
            defer std.Io.Dir.cwd().deleteFile(self.io, obj_path) catch {};
            const meta_path = try self.allocator.print("{s}/aotmeta_{d}_{x}.json", .{ temp_base, pid, ticks });
            defer self.allocator.free(meta_path);
            defer std.Io.Dir.cwd().deleteFile(self.io, meta_path) catch {};

            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(self.allocator);
            var owned_args: std.ArrayList([]u8) = .empty;
            defer {
                for (owned_args.items) |s| self.allocator.free(s);
                owned_args.deinit(self.allocator);
            }
            try argv.appendSlice(self.allocator, &.{ exe_path, "--tsfg-unified-v1", "--emit=obj", "--runtime-abi=tsfg_rt" });
            if (is_bin) try argv.append(self.allocator, "--hir-format=bin");
            if ((req.emit_flags & (1 << 10)) != 0) {
                const raw_prof = (req.emit_flags & (3 << 11)) >> 11;
                const prof_arg: []const u8 = switch (raw_prof) {
                    1 => "--profile=release-patchable",
                    2 => "--profile=release-lto",
                    else => "--profile=dev-hotreload",
                };
                try argv.append(self.allocator, prof_arg);
            } else {
                try argv.append(self.allocator, if ((req.emit_flags & EmitFlags.RELEASE_O2) != 0) "--opt=O2" else "--opt=O0");
            }
            if ((req.emit_flags & EmitFlags.ISA_AVX2) != 0) try argv.append(self.allocator, "--isa=avx2");
            if ((req.emit_flags & EmitFlags.WASM_PIC) != 0) try argv.append(self.allocator, "--pic");
            if ((req.emit_flags & EmitFlags.WASM_ATOMICS) != 0) try argv.append(self.allocator, "--wasm-atomics");
            if ((req.emit_flags & EmitFlags.STATIC_MODULE) != 0) {
                const slug = req.entry_export_name orelse req.module_id orelse "module";
                const sm_arg = try self.allocator.print("--static-module={s}", .{slug});
                try owned_args.append(self.allocator, sm_arg);
                try argv.append(self.allocator, sm_arg);
            }
            const t_arg = try self.allocator.print("--target={s}", .{req.target_triple});
            try owned_args.append(self.allocator, t_arg);
            try argv.append(self.allocator, t_arg);
            const o_arg = try self.allocator.print("--out={s}", .{obj_path});
            try owned_args.append(self.allocator, o_arg);
            try argv.append(self.allocator, o_arg);
            const m_arg = try self.allocator.print("--out-meta={s}", .{meta_path});
            try owned_args.append(self.allocator, m_arg);
            try argv.append(self.allocator, m_arg);
            if (req.emit_only_fn_ids) |only| {
                const only_arg = try self.allocator.print("--emit-only-fn-ids={s}", .{only});
                try owned_args.append(self.allocator, only_arg);
                try argv.append(self.allocator, only_arg);
            }

            var cap = try ju.runProcessCapture(self.allocator, self.io, argv.items, hir_bytes, null);
            defer cap.deinit(self.allocator);
            if (cap.exit_code != 0) {
                out.status = @intFromEnum(Status.err_emit);
                out.error_utf8 = try self.allocator.dupe(u8, if (cap.stderr.len > 0) cap.stderr else "tsfg-core-ir obj emit failed");
                return out;
            }
            out.aot_obj = try ju.readFileAlloc(self.allocator, self.io, obj_path, 64 * 1024 * 1024);
            if (ju.fileExists(self.io, meta_path)) {
                out.aot_meta = try ju.readFileAlloc(self.allocator, self.io, meta_path, 16 * 1024 * 1024);
            }
        }

        if ((req.emit_flags & EmitFlags.SPIRV) != 0) {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(self.allocator);
            var owned_args: std.ArrayList([]u8) = .empty;
            defer {
                for (owned_args.items) |s| self.allocator.free(s);
                owned_args.deinit(self.allocator);
            }
            try argv.appendSlice(self.allocator, &.{ exe_path, "--tsfg-unified-v1", "--emit=spirv" });
            if (is_bin) try argv.append(self.allocator, "--hir-format=bin");
            if (req.entry_export_name) |kn| {
                const k_arg = try self.allocator.print("--kernel={s}", .{kn});
                try owned_args.append(self.allocator, k_arg);
                try argv.append(self.allocator, k_arg);
            }
            if (req.gpu_targets) |gt| {
                const gt_arg = try self.allocator.print("--gpu-targets={s}", .{gt});
                try owned_args.append(self.allocator, gt_arg);
                try argv.append(self.allocator, gt_arg);
            }
            var cap = try ju.runProcessCapture(self.allocator, self.io, argv.items, hir_bytes, null);
            defer cap.deinit(self.allocator);
            if (cap.exit_code == 0) {
                out.spirv = try self.allocator.dupe(u8, cap.stdout);
            }
        }

        return out;
    }
};

fn loadVTable(handle: rt.platform.DynLibHandle) ?CoreIrVTable {
    const create_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_context_create") orelse return null;
    const destroy_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_context_destroy") orelse return null;
    const bin_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_compile_hir_bin") orelse return null;
    const json_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_compile_hir_json") orelse return null;
    const bc_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_bytecode") orelse return null;
    const tmeta_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_tmeta") orelse return null;
    const obj_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_aot_obj") orelse return null;
    const ent_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_aot_entry_obj") orelse return null;
    const spv_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_spirv") orelse return null;
    const err_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_error_utf8") orelse return null;
    const res_destroy_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_destroy") orelse return null;

    const abi_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_abi_version");
    const aot_meta_ptr = rt.platform.lookupSymbol(handle, "tsfg_core_ir_result_aot_meta");

    return .{
        .abi_version = if (abi_ptr) |p| @ptrCast(@alignCast(p)) else null,
        .context_create = @ptrCast(@alignCast(create_ptr)),
        .context_destroy = @ptrCast(@alignCast(destroy_ptr)),
        .compile_hir_bin = @ptrCast(@alignCast(bin_ptr)),
        .compile_hir_json = @ptrCast(@alignCast(json_ptr)),
        .result_bytecode = @ptrCast(@alignCast(bc_ptr)),
        .result_tmeta = @ptrCast(@alignCast(tmeta_ptr)),
        .result_aot_obj = @ptrCast(@alignCast(obj_ptr)),
        .result_aot_entry_obj = @ptrCast(@alignCast(ent_ptr)),
        .result_aot_meta = if (aot_meta_ptr) |p| @ptrCast(@alignCast(p)) else null,
        .result_spirv = @ptrCast(@alignCast(spv_ptr)),
        .result_error_utf8 = @ptrCast(@alignCast(err_ptr)),
        .result_destroy = @ptrCast(@alignCast(res_destroy_ptr)),
    };
}
