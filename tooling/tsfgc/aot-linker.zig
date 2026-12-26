// SPDX-License-Identifier: MIT
//! Native AOT Compiler & Direct Linker Driver (`tsfgc aot` + hot-reload patch linker).
//! Emits module `.obj` + native entry `.obj` in memory via `libtsfg_core_ir`, then directly
//! invokes `lld-link.exe` (Windows PE32+ + detached `.pdb`) or `ld.lld` / `zig cc` (Linux ELF64).
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const compile_run = @import("cmd-compile-run.zig");
const pkg_mod = @import("pkg-manager.zig");
const aot_profile = @import("aot-profile.zig");

pub const WASM32_WEB_TARGET = "wasm32-web";
pub const WASM32_WEB_TRIPLE = "wasm32-unknown-unknown";

pub const AotArtifact = struct {
    allocator: std.mem.Allocator,
    target: []u8,
    triple: []u8,
    mode: []u8,
    profile: []u8,
    aot_profile: []u8,
    fast_dev: bool = false,
    out_path: []u8,
    obj_path: []u8,
    pdb_path: ?[]u8 = null,
    debug_symbols_path: ?[]u8 = null,
    shared_out_path: ?[]u8 = null,
    shared_debug_symbols_path: ?[]u8 = null,
    bytecode: []u8 = &.{},
    tmeta: []u8 = &.{},
    aot_meta: []u8 = &.{},
    static_module: ?[]u8 = null,
    timings: ju.StageTimingsNs = .{},

    pub fn deinit(self: *AotArtifact) void {
        self.allocator.free(self.target);
        self.allocator.free(self.triple);
        self.allocator.free(self.mode);
        self.allocator.free(self.profile);
        self.allocator.free(self.aot_profile);
        self.allocator.free(self.out_path);
        self.allocator.free(self.obj_path);
        if (self.pdb_path) |p| self.allocator.free(p);
        if (self.debug_symbols_path) |p| self.allocator.free(p);
        if (self.shared_out_path) |p| self.allocator.free(p);
        if (self.shared_debug_symbols_path) |p| self.allocator.free(p);
        if (self.bytecode.len > 0) self.allocator.free(self.bytecode);
        if (self.tmeta.len > 0) self.allocator.free(self.tmeta);
        if (self.aot_meta.len > 0) self.allocator.free(self.aot_meta);
        if (self.static_module) |sm| self.allocator.free(sm);
        self.* = undefined;
    }
};

pub const AotCompileParams = struct {
    ts_file: ?[]const u8 = null,
    project_root: ?[]const u8 = null,
    package_dts: []const fe_mod.VirtualFile = &.{},
    virtual_source: ?[]const u8 = null,
    virtual_path: []const u8 = "/src/main.ts",
    target: []const u8 = rt.platform.TARGET_NAME,
    web_threading: []const u8 = "auto",
    entry: []const u8 = "main",
    mode: []const u8 = "exe", // exe | dll | so | obj | static-obj | hot-dll | hot-so | wasm | hot-wasm
    static_module: ?[]const u8 = null,
    profile: []const u8 = "release",
    fast_dev: bool = false,
    emit_pdb: bool = true,
    emit_also_bytecode: bool = false,
    emit_only_fn_ids: []const []const u8 = &.{},
    vm_tier_directives: []const u8 = "",
    isa: ?[]const u8 = null,
    out_path: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
    tag: ?[]const u8 = null,
};

pub fn normalizeTarget(target: []const u8) []const u8 {
    return args_mod.normalizeTargetName(target) orelse target;
}

pub fn isLinuxX64Target(target: []const u8) bool {
    return std.mem.eql(u8, normalizeTarget(target), "linux-x86_64-gnu");
}

pub fn isLinuxArm64Target(target: []const u8) bool {
    return std.mem.eql(u8, normalizeTarget(target), "linux-aarch64-gnu");
}

pub fn isLinuxArm64MuslTarget(target: []const u8) bool {
    return std.mem.eql(u8, normalizeTarget(target), "linux-aarch64-musl");
}

pub fn isOhosArm64Target(target: []const u8) bool {
    return std.mem.eql(u8, normalizeTarget(target), "ohos-arm64");
}

pub fn isAndroidArm64Target(target: []const u8) bool {
    return std.mem.eql(u8, normalizeTarget(target), "android-arm64");
}

pub fn isMacosArm64Target(target: []const u8) bool {
    return std.mem.eql(u8, normalizeTarget(target), "macos-arm64");
}

pub fn isIosTarget(target: []const u8) bool {
    return args_mod.isIosTarget(target);
}

pub fn isElfTarget(target: []const u8) bool {
    return isLinuxX64Target(target) or isLinuxArm64Target(target) or isLinuxArm64MuslTarget(target) or isOhosArm64Target(target) or isAndroidArm64Target(target);
}

pub fn isMachOTarget(target: []const u8) bool {
    return isMacosArm64Target(target) or isIosTarget(target);
}

pub fn isAArch64Target(target: []const u8) bool {
    return isLinuxArm64Target(target) or isLinuxArm64MuslTarget(target) or isOhosArm64Target(target) or isAndroidArm64Target(target) or isMacosArm64Target(target) or isIosTarget(target);
}

pub fn targetToTriple(target: []const u8) error{UnsupportedTarget}![]const u8 {
    const norm = args_mod.normalizeTargetName(target) orelse return error.UnsupportedTarget;
    if (std.mem.eql(u8, norm, "windows-x86_64-msvc")) return "x86_64-pc-windows-msvc";
    if (std.mem.eql(u8, norm, WASM32_WEB_TARGET)) return WASM32_WEB_TRIPLE;
    if (std.mem.eql(u8, norm, "linux-x86_64-gnu")) return "x86_64-unknown-linux-gnu";
    if (std.mem.eql(u8, norm, "linux-aarch64-gnu")) return "aarch64-unknown-linux-gnu";
    if (std.mem.eql(u8, norm, "linux-aarch64-musl")) return "aarch64-unknown-linux-musl";
    if (std.mem.eql(u8, norm, "ohos-arm64")) return "aarch64-linux-ohos";
    if (std.mem.eql(u8, norm, "macos-arm64")) return "aarch64-apple-macosx13.0.0";
    if (std.mem.eql(u8, norm, "android-arm64")) return "aarch64-linux-android24";
    if (std.mem.eql(u8, norm, "ios-arm64")) return "aarch64-apple-ios16.0";
    if (std.mem.eql(u8, norm, "ios-arm64-sim")) return "aarch64-apple-ios16.0-simulator";
    return error.UnsupportedTarget;
}

pub fn effectiveAotMode(target: []const u8, mode: []const u8) []const u8 {
    if (std.mem.eql(u8, mode, "static-obj")) return "static-obj";
    if (std.mem.eql(u8, mode, "obj")) return "obj";
    const norm = normalizeTarget(target);
    if (std.mem.eql(u8, norm, WASM32_WEB_TARGET)) {
        if (std.mem.eql(u8, mode, "hot-dll") or std.mem.eql(u8, mode, "hot-so") or std.mem.eql(u8, mode, "hot-dylib") or std.mem.eql(u8, mode, "hot-wasm")) {
            return "hot-wasm";
        }
        return "wasm";
    }
    if (isIosTarget(norm)) {
        // Keep disallowed modes verbatim so fail-closed iOS compliance rejects them clearly.
        return mode;
    }
    if (isMacosArm64Target(norm)) {
        if (std.mem.eql(u8, mode, "dll") or std.mem.eql(u8, mode, "so") or std.mem.eql(u8, mode, "dylib")) return "dylib";
        if (std.mem.eql(u8, mode, "hot-dll") or std.mem.eql(u8, mode, "hot-so") or std.mem.eql(u8, mode, "hot-dylib")) return "hot-dylib";
        return mode;
    }
    if (isElfTarget(norm)) {
        if (std.mem.eql(u8, mode, "dll") or std.mem.eql(u8, mode, "dylib")) return "so";
        if (std.mem.eql(u8, mode, "hot-dll") or std.mem.eql(u8, mode, "hot-dylib")) return "hot-so";
        return mode;
    }
    if (std.mem.eql(u8, mode, "so") or std.mem.eql(u8, mode, "dylib")) return "dll";
    if (std.mem.eql(u8, mode, "hot-so") or std.mem.eql(u8, mode, "hot-dylib")) return "hot-dll";
    return mode;
}

/// Sanitize a raw module name/stem into the exact C-identifier slug emitted by Core IR
/// (`compiler/core-ir/unified-mlir-aot.h:sanitizeStaticModuleSlug`).
pub fn sanitizeStaticSlugAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    var has_alnum = false;
    for (raw) |c| {
        if (c == '@') continue;
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9')) {
            try buf.append(allocator, c);
            has_alnum = true;
        } else {
            try buf.append(allocator, '_');
        }
    }
    if (buf.items.len == 0 or !has_alnum) {
        buf.deinit(allocator);
        return allocator.dupe(u8, "module");
    }
    if (buf.items[0] >= '0' and buf.items[0] <= '9') {
        try buf.insert(allocator, 0, 'm');
    }
    return buf.toOwnedSlice(allocator);
}

pub fn aotOutputExt(target: []const u8, mode: []const u8) []const u8 {
    const norm = normalizeTarget(target);
    const eff = effectiveAotMode(norm, mode);
    if (std.mem.eql(u8, norm, WASM32_WEB_TARGET)) {
        if (std.mem.eql(u8, eff, "obj") or std.mem.eql(u8, eff, "static-obj")) return "o";
        return "wasm";
    }
    if (isMachOTarget(norm)) {
        if (std.mem.eql(u8, eff, "obj") or std.mem.eql(u8, eff, "static-obj")) return "o";
        if (std.mem.eql(u8, eff, "hot-dylib") or std.mem.eql(u8, eff, "dylib")) return "dylib";
        return "";
    }
    if (isElfTarget(norm)) {
        if (std.mem.eql(u8, eff, "obj") or std.mem.eql(u8, eff, "static-obj")) return "o";
        if (std.mem.eql(u8, eff, "hot-so") or std.mem.eql(u8, eff, "so")) return "so";
        return "";
    }
    if (std.mem.eql(u8, eff, "obj") or std.mem.eql(u8, eff, "static-obj")) return "obj";
    if (std.mem.eql(u8, eff, "hot-dll") or std.mem.eql(u8, eff, "dll")) return "dll";
    return "exe";
}

pub fn deriveWebVariantPathAlloc(
    allocator: std.mem.Allocator,
    base_path: []const u8,
    variant: []const u8,
) ![]u8 {
    const suffix_dot = try std.fmt.allocPrint(allocator, ".{s}", .{variant});
    defer allocator.free(suffix_dot);
    if (std.mem.endsWith(u8, base_path, ".patch.wasm")) {
        const stem = base_path[0 .. base_path.len - ".patch.wasm".len];
        if (std.mem.endsWith(u8, stem, suffix_dot)) return allocator.dupe(u8, base_path);
        return std.fmt.allocPrint(allocator, "{s}.{s}.patch.wasm", .{ stem, variant });
    }
    if (std.mem.endsWith(u8, base_path, ".wasm")) {
        const stem = base_path[0 .. base_path.len - ".wasm".len];
        if (std.mem.endsWith(u8, stem, suffix_dot)) return allocator.dupe(u8, base_path);
        return std.fmt.allocPrint(allocator, "{s}.{s}.wasm", .{ stem, variant });
    }
    if (std.mem.endsWith(u8, base_path, ".o")) {
        const stem = base_path[0 .. base_path.len - ".o".len];
        if (std.mem.endsWith(u8, stem, suffix_dot)) return allocator.dupe(u8, base_path);
        return std.fmt.allocPrint(allocator, "{s}.{s}.o", .{ stem, variant });
    }
    if (std.mem.endsWith(u8, base_path, suffix_dot)) return allocator.dupe(u8, base_path);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ base_path, variant });
}

pub fn buildCoreIrEmitFlagsWithThreading(
    target: []const u8,
    mode: []const u8,
    profile: []const u8,
    fast_dev: bool,
    isa: ?[]const u8,
    emit_also_bytecode: bool,
    web_threading: []const u8,
) u32 {
    const norm = normalizeTarget(target);
    const is_wasm_target = std.mem.eql(u8, norm, WASM32_WEB_TARGET);
    const eff_mode = effectiveAotMode(norm, mode);
    const is_static_obj = std.mem.eql(u8, eff_mode, "static-obj");
    const is_obj_only = std.mem.eql(u8, eff_mode, "obj") or is_static_obj;
    const is_hot = std.mem.eql(u8, eff_mode, "hot-dll") or std.mem.eql(u8, eff_mode, "hot-so") or std.mem.eql(u8, eff_mode, "hot-dylib") or std.mem.eql(u8, eff_mode, "hot-wasm");
    const is_shared = std.mem.eql(u8, eff_mode, "dll") or std.mem.eql(u8, eff_mode, "so") or std.mem.eql(u8, eff_mode, "dylib") or is_hot;
    const resolved_profile = aot_profile.resolveProfileString(profile, fast_dev);

    var emit_flags: u32 = core_mod.EmitFlags.AOT_OBJ | resolved_profile.emitFlags();
    if (emit_also_bytecode) emit_flags |= core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA;
    if (is_static_obj) emit_flags |= core_mod.EmitFlags.STATIC_MODULE;
    if (!is_obj_only) {
        emit_flags |= core_mod.EmitFlags.AOT_ENTRY_OBJ;
        if (is_hot) {
            emit_flags |= core_mod.EmitFlags.AOT_ENTRY_HOT;
        } else if (is_shared) {
            emit_flags |= core_mod.EmitFlags.AOT_ENTRY_DLL;
        }
    }
    if (is_wasm_target) {
        if (is_hot) emit_flags |= core_mod.EmitFlags.WASM_PIC;
        if (std.mem.eql(u8, web_threading, "shared")) emit_flags |= core_mod.EmitFlags.WASM_ATOMICS;
    } else if (!isAArch64Target(norm)) {
        if (isa) |isa_s| {
            if (std.mem.eql(u8, isa_s, "avx2")) emit_flags |= core_mod.EmitFlags.ISA_AVX2;
        }
    }
    return emit_flags;
}

pub fn buildCoreIrEmitFlags(
    target: []const u8,
    mode: []const u8,
    profile: []const u8,
    fast_dev: bool,
    isa: ?[]const u8,
    emit_also_bytecode: bool,
) u32 {
    return buildCoreIrEmitFlagsWithThreading(target, mode, profile, fast_dev, isa, emit_also_bytecode, "single");
}

pub const LinkCoreOutputParams = struct {
    target: []const u8 = rt.platform.TARGET_NAME,
    web_threading: []const u8 = "auto",
    mode: []const u8 = "exe",
    profile: []const u8 = "release",
    fast_dev: bool = false,
    emit_pdb: bool = true,
    out_path: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    source_hint: []const u8 = "/src/main.ts",
    frontend_snapshot_ns: u64 = 0,
    hir_core_ir_ns: u64 = 0,
    bytecode_emit_ns: u64 = 0,
    mlir_llvm_codegen_ns: u64 = 0,
};

/// Atomically replace `final_path` with a newly linked/written `tmp_path` so existing mmap'd
/// Mach-O code-signature pages on macOS (`dyld`) are never overwritten in place.
pub fn renameFreshInode(io: std.Io, tmp_path: []const u8, final_path: []const u8) !void {
    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), final_path, io);
}

pub fn writeFileBytesFreshInode(
    allocator: std.mem.Allocator,
    io: std.Io,
    final_path: []const u8,
    data: []const u8,
    executable: bool,
) !void {
    const ts: u64 = @intCast(@max(@as(i96, 0), std.Io.Timestamp.now(io, .real).toNanoseconds()));
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tsfg_inode_{d}.tmp", .{ final_path, ts });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    if (executable) {
        try ju.writeFileBytesExecutable(io, tmp_path, data);
    } else {
        try ju.writeFileBytes(io, tmp_path, data);
    }
    try renameFreshInode(io, tmp_path, final_path);
}

/// Link an already-emitted `core_mod.CompileOutput` into its target artifact without
/// re-running the TypeScript frontend or Core IR verification.
pub fn linkAotFromCoreOutput(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    core_out: *const core_mod.CompileOutput,
    params: LinkCoreOutputParams,
) !AotArtifact {
    const t_link_total = std.Io.Timestamp.now(io, .awake);
    const norm_target = normalizeTarget(params.target);
    const is_wasm_target = std.mem.eql(u8, norm_target, WASM32_WEB_TARGET);
    const is_linux_x64 = isLinuxX64Target(norm_target);
    const is_linux_arm64 = isLinuxArm64Target(norm_target);
    const is_android_arm64 = isAndroidArm64Target(norm_target);
    const is_macos_arm64 = isMacosArm64Target(norm_target);
    const is_elf_target = isElfTarget(norm_target);
    const is_macho_target = isMachOTarget(norm_target);
    const triple = try targetToTriple(norm_target);
    const eff_mode = effectiveAotMode(norm_target, params.mode);
    const is_obj_only = std.mem.eql(u8, eff_mode, "obj") or std.mem.eql(u8, eff_mode, "static-obj");
    const is_hot = std.mem.eql(u8, eff_mode, "hot-dll") or std.mem.eql(u8, eff_mode, "hot-so") or std.mem.eql(u8, eff_mode, "hot-dylib") or std.mem.eql(u8, eff_mode, "hot-wasm");
    const is_shared = std.mem.eql(u8, eff_mode, "dll") or std.mem.eql(u8, eff_mode, "so") or std.mem.eql(u8, eff_mode, "dylib") or is_hot;
    const eff_web_variant: []const u8 = if (std.mem.eql(u8, params.web_threading, "shared")) "shared" else "single";

    if (isIosTarget(norm_target) and !args_mod.isModeAllowedForTarget(norm_target, eff_mode)) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc aot: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)\n",
            .{ norm_target, eff_mode },
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.IosDynamicCodeForbidden;
    }

    if (core_out.status != 0 or core_out.aot_obj.len == 0) {
        try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "tsfgc aot: core-ir object emission failed");
        try ju.writeStderr(io, "\n");
        return error.CoreIrEmitFailed;
    }

    const hash_hex = try ju.sha256HexAlloc(allocator, core_out.aot_obj);
    defer allocator.free(hash_hex);
    const work_dir = if (params.out_dir) |od|
        try ju.resolvePathAlloc(allocator, io, od)
    else blk: {
        const tb = try sdk.tempDirAlloc("tsfg-aot");
        defer allocator.free(tb);
        const tag = params.tag orelse "app";
        break :blk try std.fmt.allocPrint(allocator, "{s}/{s}_{s}", .{ tb, tag, hash_hex[0..12] });
    };
    defer allocator.free(work_dir);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);

    const stem = params.tag orelse blk: {
        const base = std.fs.path.basename(params.source_hint);
        break :blk if (std.mem.endsWith(u8, base, ".ts")) base[0 .. base.len - 3] else base;
    };

    const obj_ext = if (is_elf_target or is_macho_target or is_wasm_target) "o" else "obj";
    const ir_obj_path = if (is_obj_only and params.out_path != null)
        try ju.resolvePathAlloc(allocator, io, params.out_path.?)
    else if (is_wasm_target)
        try std.fmt.allocPrint(allocator, "{s}/{s}_{s}_ir.{s}", .{ work_dir, stem, eff_web_variant, obj_ext })
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}_ir.{s}", .{ work_dir, stem, obj_ext });
    errdefer allocator.free(ir_obj_path);

    try ju.writeFileBytes(io, ir_obj_path, core_out.aot_obj);

    if (is_obj_only) {
        const resolved_prof = aot_profile.resolveProfileString(params.profile, params.fast_dev);
        return AotArtifact{
            .allocator = allocator,
            .target = try allocator.dupe(u8, norm_target),
            .triple = try allocator.dupe(u8, triple),
            .mode = try allocator.dupe(u8, eff_mode),
            .profile = try allocator.dupe(u8, params.profile),
            .aot_profile = try allocator.dupe(u8, resolved_prof.asStr()),
            .fast_dev = params.fast_dev,
            .out_path = try allocator.dupe(u8, ir_obj_path),
            .obj_path = ir_obj_path,
            .pdb_path = null,
            .debug_symbols_path = null,
            .bytecode = if (core_out.bytecode.len > 0) try allocator.dupe(u8, core_out.bytecode) else &.{},
            .tmeta = if (core_out.tmeta.len > 0) try allocator.dupe(u8, core_out.tmeta) else &.{},
            .aot_meta = if (core_out.aot_meta.len > 0) try allocator.dupe(u8, core_out.aot_meta) else &.{},
            .timings = .{
                .frontend_snapshot_ns = params.frontend_snapshot_ns,
                .hir_core_ir_ns = params.hir_core_ir_ns,
                .bytecode_emit_ns = params.bytecode_emit_ns,
                .mlir_llvm_codegen_ns = params.mlir_llvm_codegen_ns,
                .total_ns = params.frontend_snapshot_ns +| params.hir_core_ir_ns +| params.bytecode_emit_ns +| params.mlir_llvm_codegen_ns +| ju.elapsedNs(t_link_total, io),
            },
        };
    }

    var entry_obj_path: ?[]u8 = null;
    defer if (entry_obj_path) |ep| {
        std.Io.Dir.cwd().deleteFile(io, ep) catch {};
        allocator.free(ep);
    };
    if (core_out.aot_entry_obj.len > 0) {
        const ep = if (is_wasm_target)
            try std.fmt.allocPrint(allocator, "{s}/{s}_{s}_entry.{s}", .{ work_dir, stem, eff_web_variant, obj_ext })
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}_entry.{s}", .{ work_dir, stem, obj_ext });
        errdefer allocator.free(ep);
        try ju.writeFileBytes(io, ep, core_out.aot_entry_obj);
        entry_obj_path = ep;
    } else if (!is_wasm_target) {
        try ju.writeStderr(io, "tsfgc aot: libtsfg_core_ir did not emit native AOT entry object (ensure N5 tsfg_core_ir library is loaded)\n");
        return error.MissingAotEntryObject;
    }

    const out_path = if (params.out_path) |op|
        try ju.resolvePathAlloc(allocator, io, op)
    else if (is_wasm_target)
        if (is_hot)
            try std.fmt.allocPrint(allocator, "{s}/{s}.{s}.patch.wasm", .{ work_dir, stem, eff_web_variant })
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}.{s}.wasm", .{ work_dir, stem, eff_web_variant })
    else if (is_macos_arm64)
        if (is_shared)
            try std.fmt.allocPrint(allocator, "{s}/lib{s}.dylib", .{ work_dir, stem })
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ work_dir, stem })
    else if (is_elf_target)
        if (is_shared)
            try std.fmt.allocPrint(allocator, "{s}/lib{s}.so", .{ work_dir, stem })
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ work_dir, stem })
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ work_dir, stem, if (is_shared) "dll" else "exe" });
    errdefer allocator.free(out_path);
    if (std.fs.path.dirname(out_path)) |pdir| {
        if (pdir.len > 0) try std.Io.Dir.cwd().createDirPath(io, pdir);
    }

    const t_link = std.Io.Timestamp.now(io, .awake);
    var pdb_path: ?[]u8 = null;
    errdefer if (pdb_path) |p| allocator.free(p);
    var debug_symbols_path: ?[]u8 = null;
    errdefer if (debug_symbols_path) |p| allocator.free(p);

    if (is_wasm_target) {
        const want_debug_split = params.emit_pdb and !params.fast_dev;
        if (want_debug_split) {
            debug_symbols_path = try std.fmt.allocPrint(allocator, "{s}.debug", .{out_path});
        }
        try linkWasm32(
            allocator,
            io,
            sdk,
            ir_obj_path,
            entry_obj_path,
            out_path,
            debug_symbols_path,
            is_hot,
            eff_web_variant,
        );
        if (debug_symbols_path) |dp| {
            if (!ju.fileExists(io, dp)) {
                allocator.free(dp);
                debug_symbols_path = null;
            }
        }
    } else if (is_macos_arm64) {
        try linkMacosArm64MachO(
            allocator,
            io,
            sdk,
            ir_obj_path,
            entry_obj_path.?,
            out_path,
            is_shared,
            is_hot,
            params.fast_dev,
            params.profile,
        );
    } else if (is_android_arm64) {
        const want_debug_split = is_shared and is_hot and params.emit_pdb and !params.fast_dev;
        if (want_debug_split) {
            debug_symbols_path = try std.fmt.allocPrint(allocator, "{s}.debug", .{out_path});
        }
        try linkAndroidArm64Elf(
            allocator,
            io,
            sdk,
            ir_obj_path,
            entry_obj_path.?,
            out_path,
            debug_symbols_path,
            is_shared,
            is_hot,
            params.fast_dev,
            params.profile,
        );
        if (debug_symbols_path) |dp| {
            if (!ju.fileExists(io, dp)) {
                allocator.free(dp);
                debug_symbols_path = null;
            }
        }
    } else if (is_linux_arm64 or isLinuxArm64MuslTarget(norm_target) or isOhosArm64Target(norm_target)) {
        const want_debug_split = is_shared and is_hot and params.emit_pdb and !params.fast_dev;
        if (want_debug_split) {
            debug_symbols_path = try std.fmt.allocPrint(allocator, "{s}.debug", .{out_path});
        }
        try linkLinuxArm64Elf(
            allocator,
            io,
            sdk,
            norm_target,
            ir_obj_path,
            entry_obj_path.?,
            out_path,
            debug_symbols_path,
            is_shared,
            is_hot,
            params.fast_dev,
            params.profile,
        );
        if (debug_symbols_path) |dp| {
            if (!ju.fileExists(io, dp)) {
                allocator.free(dp);
                debug_symbols_path = null;
            }
        }
    } else if (is_linux_x64) {
        try linkLinuxElf(allocator, io, sdk, ir_obj_path, entry_obj_path.?, out_path, is_shared, is_hot, params.fast_dev, params.profile);
    } else if (std.mem.eql(u8, norm_target, "windows-x86_64-msvc")) {
        const want_pdb = params.emit_pdb and !params.fast_dev;
        if (want_pdb) {
            pdb_path = try replaceExtAlloc(allocator, out_path, ".pdb");
        }
        try linkWindowsPe(
            allocator,
            io,
            sdk,
            ir_obj_path,
            entry_obj_path.?,
            out_path,
            pdb_path,
            core_out.aot_meta,
            is_shared,
            is_hot,
            params.fast_dev,
        );
        if (pdb_path) |pp| {
            if (!ju.fileExists(io, pp)) {
                allocator.free(pp);
                pdb_path = null;
            }
        }
    } else {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc aot: unsupported link target '{s}'\n", .{norm_target});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.UnsupportedTarget;
    }
    const link_ns = ju.elapsedNs(t_link, io);
    const resolved_prof = aot_profile.resolveProfileString(params.profile, params.fast_dev);

    return AotArtifact{
        .allocator = allocator,
        .target = try allocator.dupe(u8, norm_target),
        .triple = try allocator.dupe(u8, triple),
        .mode = try allocator.dupe(u8, eff_mode),
        .profile = try allocator.dupe(u8, params.profile),
        .aot_profile = try allocator.dupe(u8, resolved_prof.asStr()),
        .fast_dev = params.fast_dev,
        .out_path = out_path,
        .obj_path = ir_obj_path,
        .pdb_path = pdb_path,
        .debug_symbols_path = debug_symbols_path,
        .bytecode = if (core_out.bytecode.len > 0) try allocator.dupe(u8, core_out.bytecode) else &.{},
        .tmeta = if (core_out.tmeta.len > 0) try allocator.dupe(u8, core_out.tmeta) else &.{},
        .aot_meta = if (core_out.aot_meta.len > 0) try allocator.dupe(u8, core_out.aot_meta) else &.{},
        .timings = .{
            .frontend_snapshot_ns = params.frontend_snapshot_ns,
            .hir_core_ir_ns = params.hir_core_ir_ns,
            .bytecode_emit_ns = params.bytecode_emit_ns,
            .mlir_llvm_codegen_ns = params.mlir_llvm_codegen_ns,
            .lld_link_ns = link_ns,
            .total_ns = params.frontend_snapshot_ns +| params.hir_core_ir_ns +| params.bytecode_emit_ns +| params.mlir_llvm_codegen_ns +| link_ns,
        },
    };
}

pub fn compileAotArtifact(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    fe: *fe_mod.FrontendClient,
    bridge: *core_mod.CoreIrBridge,
    params: AotCompileParams,
) !AotArtifact {
    const t_total = std.Io.Timestamp.now(io, .awake);
    const norm_target = normalizeTarget(params.target);
    const eff_mode_check = effectiveAotMode(norm_target, params.mode);
    if (isIosTarget(norm_target) and !args_mod.isModeAllowedForTarget(norm_target, eff_mode_check)) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc aot: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)\n",
            .{ norm_target, eff_mode_check },
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.IosDynamicCodeForbidden;
    }
    const triple = try targetToTriple(norm_target);
    const is_wasm_target = std.mem.eql(u8, norm_target, WASM32_WEB_TARGET);
    const is_wasm_auto = is_wasm_target and std.mem.eql(u8, params.web_threading, "auto");

    // 1. Frontend -> HIR (TSFGHIR2 or JSON), pipelining Core IR library load behind frontend boot
    var abs_ts: ?[]u8 = null;
    defer if (abs_ts) |p| allocator.free(p);
    var discovered_deps: ?pkg_mod.ProjectDepsContext = null;
    defer if (discovered_deps) |*d| d.deinit();

    var pending = if (params.virtual_source) |src|
        try fe.beginCompile(.{
            .root_file = params.virtual_path,
            .files = &.{.{ .path = params.virtual_path, .content = src }},
            .package_dts = params.package_dts,
            .target = norm_target,
            .prefer_binary_hir = true,
            .resolve_imports_from_disk = false,
        })
    else blk: {
        const ts_p = params.ts_file orelse return error.MissingInputFile;
        abs_ts = try ju.resolvePathAlloc(allocator, io, ts_p);
        var eff_root: ?[]const u8 = params.project_root;
        var eff_pkg_dts: []const fe_mod.VirtualFile = params.package_dts;
        if (eff_root == null and eff_pkg_dts.len == 0) {
            discovered_deps = try pkg_mod.discoverEnclosingProjectDeps(allocator, io, abs_ts.?);
            if (discovered_deps) |*d| {
                eff_root = d.project_root;
                eff_pkg_dts = d.virtual_files;
            }
        }
        break :blk try fe.beginCompile(.{
            .project_root = eff_root orelse std.fs.path.dirname(abs_ts.?),
            .root_file = abs_ts.?,
            .package_dts = eff_pkg_dts,
            .target = norm_target,
            .prefer_binary_hir = true,
            .resolve_imports_from_disk = true,
        });
    };
    errdefer pending.deinit(allocator);
    if (pending.in_flight and bridge.ctx == null) {
        bridge.preload();
    }
    var fe_res = try fe.finishCompile(&pending);
    defer fe_res.deinit();
    if (!fe_res.ok) {
        try ju.writeStderr(io, fe_res.error_message);
        try ju.writeStderr(io, "\n");
        return error.FrontendCompileFailed;
    }

    // 2. Core IR -> memory .obj (+ native entry .obj + optional .tbc/.tmeta in ONE single pass)
    const primary_threading = if (is_wasm_auto) "single" else params.web_threading;
    const emit_flags = buildCoreIrEmitFlagsWithThreading(
        norm_target,
        params.mode,
        params.profile,
        params.fast_dev,
        params.isa,
        params.emit_also_bytecode,
        primary_threading,
    );

    var only_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer only_buf.deinit(allocator);
    for (params.emit_only_fn_ids) |id| {
        if (id.len == 0) continue;
        if (only_buf.items.len > 0) try only_buf.append(allocator, ',');
        try only_buf.appendSlice(allocator, id);
    }
    if (params.vm_tier_directives.len > 0) {
        if (only_buf.items.len > 0) try only_buf.append(allocator, ',');
        try only_buf.appendSlice(allocator, params.vm_tier_directives);
    }
    if (discovered_deps) |*d| {
        if (d.vm_tier_directives.len > 0) {
            if (only_buf.items.len > 0) try only_buf.append(allocator, ',');
            try only_buf.appendSlice(allocator, d.vm_tier_directives);
        }
    }
    const only_joined: ?[]const u8 = if (only_buf.items.len > 0) only_buf.items else null;

    var primary_out_opt: ?[]u8 = null;
    defer if (primary_out_opt) |p| allocator.free(p);
    if (is_wasm_auto) {
        if (params.out_path) |op| {
            primary_out_opt = try deriveWebVariantPathAlloc(allocator, op, "single");
        }
    }

    const is_static_obj = std.mem.eql(u8, effectiveAotMode(params.target, params.mode), "static-obj");
    var derived_slug_buf: ?[]u8 = null;
    defer if (derived_slug_buf) |s| allocator.free(s);
    const effective_entry_or_slug: []const u8 = if (is_static_obj) blk: {
        const raw_slug: []const u8 = if (params.static_module) |sm|
            (if (sm.len > 0) sm else "module")
        else stem_blk: {
            const hint = abs_ts orelse params.virtual_path;
            const base = std.fs.path.basename(hint);
            const ext = std.fs.path.extension(base);
            const stem = if (ext.len > 0 and ext.len < base.len) base[0 .. base.len - ext.len] else base;
            break :stem_blk if (stem.len > 0) stem else "module";
        };
        derived_slug_buf = try sanitizeStaticSlugAlloc(allocator, raw_slug);
        break :blk derived_slug_buf.?;
    } else params.entry;

    const t_cg = std.Io.Timestamp.now(io, .awake);
    var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
        .emit_flags = emit_flags,
        .bytecode_version = 3,
        .target_triple = triple,
        .entry_export_name = effective_entry_or_slug,
        .emit_only_fn_ids = only_joined,
    });
    defer core_out.deinit();
    const codegen_ns = ju.elapsedNs(t_cg, io);

    var art = try linkAotFromCoreOutput(allocator, io, sdk, &core_out, .{
        .target = params.target,
        .web_threading = primary_threading,
        .mode = params.mode,
        .profile = params.profile,
        .fast_dev = params.fast_dev,
        .emit_pdb = params.emit_pdb,
        .out_path = if (is_wasm_auto) primary_out_opt else params.out_path,
        .out_dir = params.out_dir,
        .tag = params.tag,
        .source_hint = abs_ts orelse params.virtual_path,
        .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
        .hir_core_ir_ns = fe_res.hir_compile_ns,
        .mlir_llvm_codegen_ns = codegen_ns,
    });
    errdefer art.deinit();
    if (is_static_obj) {
        art.static_module = try allocator.dupe(u8, effective_entry_or_slug);
    }

    if (is_wasm_auto) {
        const shared_emit_flags = buildCoreIrEmitFlagsWithThreading(
            params.target,
            params.mode,
            params.profile,
            params.fast_dev,
            params.isa,
            false,
            "shared",
        );
        const t_cg_shared = std.Io.Timestamp.now(io, .awake);
        var shared_core = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = shared_emit_flags,
            .bytecode_version = 3,
            .target_triple = triple,
            .entry_export_name = effective_entry_or_slug,
            .emit_only_fn_ids = only_joined,
        });
        defer shared_core.deinit();
        const shared_cg_ns = ju.elapsedNs(t_cg_shared, io);

        const shared_out_opt: ?[]u8 = if (params.out_path) |op|
            try deriveWebVariantPathAlloc(allocator, op, "shared")
        else
            null;
        defer if (shared_out_opt) |p| allocator.free(p);

        const shared_out_dir = params.out_dir orelse std.fs.path.dirname(art.out_path);
        var shared_art = try linkAotFromCoreOutput(allocator, io, sdk, &shared_core, .{
            .target = params.target,
            .web_threading = "shared",
            .mode = params.mode,
            .profile = params.profile,
            .fast_dev = params.fast_dev,
            .emit_pdb = params.emit_pdb,
            .out_path = shared_out_opt,
            .out_dir = shared_out_dir,
            .tag = params.tag,
            .source_hint = abs_ts orelse params.virtual_path,
            .mlir_llvm_codegen_ns = shared_cg_ns,
        });
        defer shared_art.deinit();

        art.shared_out_path = try allocator.dupe(u8, shared_art.out_path);
        if (shared_art.debug_symbols_path) |sdp| {
            art.shared_debug_symbols_path = try allocator.dupe(u8, sdp);
        }
        art.timings.mlir_llvm_codegen_ns +|= shared_cg_ns;
        art.timings.lld_link_ns +|= shared_art.timings.lld_link_ns;
    }

    art.timings.total_ns = ju.elapsedNs(t_total, io);
    return art;
}

fn linkWasm32(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    ir_obj_path: []const u8,
    entry_obj_path: ?[]const u8,
    out_path: []const u8,
    debug_symbols_path: ?[]const u8,
    is_hot: bool,
    web_threading: []const u8,
) !void {
    const wasm_ld = try sdk.resolveWasmLdExeAlloc();
    defer allocator.free(wasm_ld);

    const is_shared_mem = std.mem.eql(u8, web_threading, "shared");
    const rt_lib = if (is_hot) null else try sdk.resolveRuntimeStaticLibAlloc(WASM32_WEB_TARGET, web_threading);
    defer if (rt_lib) |p| allocator.free(p);
    if (!is_hot and rt_lib == null) {
        try ju.writeStderr(io, "tsfgc aot: libtsfg_runtime.a for wasm32-web not found in SDK lib/ or TSFG_BUILD_ROOT\n");
        return error.RuntimeLibNotFound;
    }

    const raw_wasm_path = if (debug_symbols_path != null)
        try std.fmt.allocPrint(allocator, "{s}.raw.tmp", .{out_path})
    else
        try allocator.dupe(u8, out_path);
    defer {
        if (debug_symbols_path != null) {
            std.Io.Dir.cwd().deleteFile(io, raw_wasm_path) catch {};
        }
        allocator.free(raw_wasm_path);
    }

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, wasm_ld);
    try argv.append(allocator, "--threads=1");
    if (is_hot) {
        try argv.appendSlice(allocator, &.{
            "--experimental-pic",
            "-shared",
            "--export-dynamic",
        });
        if (is_shared_mem) {
            try argv.appendSlice(allocator, &.{
                "--shared-memory",
                "--max-memory=67108864",
            });
        }
    } else {
        try argv.appendSlice(allocator, &.{
            "--no-entry",
            "--export-dynamic",
            "--export-table",
            "--growable-table",
            "--export=__stack_pointer",
            "--gc-sections",
            "--initial-memory=2097152",
        });
        if (is_shared_mem) {
            try argv.appendSlice(allocator, &.{
                "--import-memory",
                "--export-memory",
                "--shared-memory",
                "--max-memory=67108864",
                "--export-if-defined=__tls_size",
                "--export-if-defined=__tls_align",
                "--export-if-defined=__wasm_init_tls",
            });
        }
    }
    if (entry_obj_path) |ep| try argv.append(allocator, ep);
    try argv.append(allocator, ir_obj_path);
    if (rt_lib) |rl| try argv.append(allocator, rl);
    try argv.appendSlice(allocator, &.{ "-o", raw_wasm_path });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    if (cap.exit_code != 0) {
        try ju.writeStderr(io, "tsfgc aot wasm-ld failed:\n");
        try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
        try ju.writeStderr(io, "\n");
        return error.LinkerFailed;
    }

    if (debug_symbols_path) |dbg_path| {
        const objcopy = try sdk.resolveLlvmObjcopyExeAlloc();
        defer allocator.free(objcopy);

        const keep_argv = [_][]const u8{ objcopy, "--only-keep-debug", raw_wasm_path, dbg_path };
        var keep_cap = try ju.runProcessCapture(allocator, io, &keep_argv, null, null);
        defer keep_cap.deinit(allocator);
        if (keep_cap.exit_code != 0) {
            try ju.writeStderr(io, "tsfgc aot llvm-objcopy --only-keep-debug failed:\n");
            try ju.writeStderr(io, if (keep_cap.stderr.len > 0) keep_cap.stderr else keep_cap.stdout);
            try ju.writeStderr(io, "\n");
            return error.LinkerFailed;
        }

        const strip_argv = [_][]const u8{ objcopy, "--strip-debug", raw_wasm_path, out_path };
        var strip_cap = try ju.runProcessCapture(allocator, io, &strip_argv, null, null);
        defer strip_cap.deinit(allocator);
        if (strip_cap.exit_code != 0) {
            try ju.writeStderr(io, "tsfgc aot llvm-objcopy --strip-debug failed:\n");
            try ju.writeStderr(io, if (strip_cap.stderr.len > 0) strip_cap.stderr else strip_cap.stdout);
            try ju.writeStderr(io, "\n");
            return error.LinkerFailed;
        }
    }
}

fn linkWindowsPe(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    ir_obj_path: []const u8,
    entry_obj_path: []const u8,
    out_path: []const u8,
    pdb_path: ?[]const u8,
    aot_meta: []const u8,
    is_shared: bool,
    is_hot: bool,
    fast_dev: bool,
) !void {
    const lld_link = try sdk.resolveLldLinkExeAlloc();
    defer allocator.free(lld_link);

    var win_sdk = (try sdk.resolveWindowsSdkPathsAlloc()) orelse {
        try ju.writeStderr(io, "tsfgc aot: could not locate MSVC/Windows SDK libraries in toolchain closure\n");
        return error.WindowsSdkNotFound;
    };
    defer win_sdk.deinit(allocator);

    const rt_lib = if (is_hot) null else try sdk.resolveRuntimeStaticLibAlloc("windows-x86_64-msvc", null);
    defer if (rt_lib) |p| allocator.free(p);
    if (!is_hot and rt_lib == null) {
        try ju.writeStderr(io, "tsfgc aot: tsfg_runtime.lib not found in SDK lib/ or TSFG_BUILD_ROOT\n");
        return error.RuntimeLibNotFound;
    }

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |s| allocator.free(s);
        owned.deinit(allocator);
    }

    try argv.append(allocator, lld_link);
    if (is_shared) try argv.append(allocator, "/DLL");
    if (is_hot or is_shared) {
        try collectWindowsExportFlags(allocator, aot_meta, is_hot, &argv, &owned);
    }

    try argv.appendSlice(allocator, &.{ "/MACHINE:X64", "/NODEFAULTLIB" });
    if (!is_shared and !is_hot) try argv.append(allocator, "/STACK:8388608");
    const out_flag = try std.fmt.allocPrint(allocator, "/OUT:{s}", .{out_path});
    try owned.append(allocator, out_flag);
    try argv.append(allocator, out_flag);

    if (fast_dev) {
        try argv.appendSlice(allocator, &.{ "/DEBUG:NONE", "/INCREMENTAL:NO", "/OPT:NOREF", "/OPT:NOICF" });
    } else if (pdb_path) |pp| {
        try argv.append(allocator, "/DEBUG:FULL");
        const pdb_flag = try std.fmt.allocPrint(allocator, "/PDB:{s}", .{pp});
        try owned.append(allocator, pdb_flag);
        try argv.append(allocator, pdb_flag);
        try argv.append(allocator, "/PDBALTPATH:%_PDB%");
    }

    const lp_msvc = try std.fmt.allocPrint(allocator, "/LIBPATH:{s}", .{win_sdk.msvc_lib});
    try owned.append(allocator, lp_msvc);
    try argv.append(allocator, lp_msvc);
    const lp_ucrt = try std.fmt.allocPrint(allocator, "/LIBPATH:{s}", .{win_sdk.ucrt_lib});
    try owned.append(allocator, lp_ucrt);
    try argv.append(allocator, lp_ucrt);
    const lp_um = try std.fmt.allocPrint(allocator, "/LIBPATH:{s}", .{win_sdk.um_lib});
    try owned.append(allocator, lp_um);
    try argv.append(allocator, lp_um);

    try argv.appendSlice(allocator, &.{ entry_obj_path, ir_obj_path });
    if (rt_lib) |rl| try argv.append(allocator, rl);
    if (win_sdk.builtins_lib) |bl| try argv.append(allocator, bl);
    try argv.appendSlice(allocator, &.{ "libcmt.lib", "libvcruntime.lib", "libucrt.lib", "kernel32.lib", "ntdll.lib" });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    if (cap.exit_code != 0) {
        try ju.writeStderr(io, "tsfgc aot lld-link failed:\n");
        try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
        try ju.writeStderr(io, "\n");
        return error.LinkerFailed;
    }
}

fn linkLinuxElf(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    ir_obj_path: []const u8,
    entry_obj_path: []const u8,
    out_path: []const u8,
    is_shared: bool,
    is_hot: bool,
    fast_dev: bool,
    profile: []const u8,
) !void {
    const rt_lib = if (is_hot) null else try sdk.resolveRuntimeStaticLibAlloc("linux-x86_64-gnu", null);
    defer if (rt_lib) |p| allocator.free(p);

    // For `hot-so` (calls host via TsfgHostApi table; libc/libm resolved dynamically by host),
    // link directly with companion `ld.lld -shared` from `tsfg-aot-toolchain-linux-*` so no
    // system `zig` or C sysroot is required.
    if (is_shared and is_hot) {
        if (sdk.resolveLdLldExeAlloc()) |lld_exe| {
            defer allocator.free(lld_exe);
            var lld_argv: std.ArrayListUnmanaged([]const u8) = .empty;
            defer lld_argv.deinit(allocator);
            try lld_argv.appendSlice(allocator, &.{
                lld_exe,
                "-shared",
                "--eh-frame-hdr",
                "-z",
                "noexecstack",
                entry_obj_path,
                ir_obj_path,
                "-o",
                out_path,
            });
            if (ju.runProcessCapture(allocator, io, lld_argv.items, null, null)) |lld_cap_val| {
                var lld_cap = lld_cap_val;
                defer lld_cap.deinit(allocator);
                if (lld_cap.exit_code == 0) return;
                // Fall through to zig cc if available; otherwise emit ld.lld diagnostics.
                const zig_fallback = sdk.resolveZigExeAlloc() catch {
                    try ju.writeStderr(io, "tsfgc aot linux ld.lld failed:\n");
                    try ju.writeStderr(io, if (lld_cap.stderr.len > 0) lld_cap.stderr else lld_cap.stdout);
                    try ju.writeStderr(io, "\n");
                    return error.LinkerFailed;
                };
                defer allocator.free(zig_fallback);
                var z_argv: std.ArrayListUnmanaged([]const u8) = .empty;
                defer z_argv.deinit(allocator);
                try z_argv.appendSlice(allocator, &.{
                    zig_fallback,
                    "cc",
                    "-target",
                    "x86_64-linux-gnu",
                    "-mcpu=x86_64_v2",
                    "-fno-lto",
                    "-fno-fast-math",
                    if (aot_profile.resolveProfileString(profile, fast_dev).usesO2()) "-O2" else "-O0",
                    "-shared",
                    "-fPIC",
                    entry_obj_path,
                    ir_obj_path,
                    "-lm",
                    "-lpthread",
                    "-ldl",
                    "-o",
                    out_path,
                });
                var z_cap = ju.runProcessCapture(allocator, io, z_argv.items, null, null) catch {
                    try ju.writeStderr(io, "tsfgc aot linux ld.lld failed:\n");
                    try ju.writeStderr(io, if (lld_cap.stderr.len > 0) lld_cap.stderr else lld_cap.stdout);
                    try ju.writeStderr(io, "\n");
                    return error.LinkerFailed;
                };
                defer z_cap.deinit(allocator);
                if (z_cap.exit_code != 0) {
                    try ju.writeStderr(io, "tsfgc aot linux link failed:\n");
                    try ju.writeStderr(io, if (z_cap.stderr.len > 0) z_cap.stderr else z_cap.stdout);
                    try ju.writeStderr(io, "\n");
                    return error.LinkerFailed;
                }
                return;
            } else |_| {}
        } else |_| {}
    }

    const zig_exe = try sdk.resolveZigExeAlloc();
    defer allocator.free(zig_exe);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        zig_exe,
        "cc",
        "-target",
        "x86_64-linux-gnu",
        "-mcpu=x86_64_v2",
        "-fno-lto",
        "-fno-fast-math",
        if (aot_profile.resolveProfileString(profile, fast_dev).usesO2()) "-O2" else "-O0",
    });
    if (is_shared) try argv.appendSlice(allocator, &.{ "-shared", "-fPIC" });
    try argv.appendSlice(allocator, &.{ entry_obj_path, ir_obj_path });
    if (rt_lib) |rl| try argv.append(allocator, rl);
    try argv.appendSlice(allocator, &.{ "-lm", "-lpthread", "-ldl", "-o", out_path });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    if (cap.exit_code != 0) {
        try ju.writeStderr(io, "tsfgc aot linux link failed:\n");
        try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
        try ju.writeStderr(io, "\n");
        return error.LinkerFailed;
    }
}

fn trySplitElfDebugSymbols(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    raw_path: []const u8,
    out_path: []const u8,
    debug_symbols_path: []const u8,
) !void {
    const objcopy = sdk.resolveLlvmObjcopyExeAlloc() catch {
        try renameFreshInode(io, raw_path, out_path);
        return;
    };
    defer allocator.free(objcopy);

    const keep_argv = [_][]const u8{ objcopy, "--only-keep-debug", raw_path, debug_symbols_path };
    var keep_cap = ju.runProcessCapture(allocator, io, &keep_argv, null, null) catch {
        try renameFreshInode(io, raw_path, out_path);
        return;
    };
    defer keep_cap.deinit(allocator);
    if (keep_cap.exit_code != 0) {
        std.Io.Dir.cwd().deleteFile(io, debug_symbols_path) catch {};
        try renameFreshInode(io, raw_path, out_path);
        return;
    }

    const strip_argv = [_][]const u8{ objcopy, "--strip-debug", raw_path, out_path };
    var strip_cap = ju.runProcessCapture(allocator, io, &strip_argv, null, null) catch {
        std.Io.Dir.cwd().deleteFile(io, debug_symbols_path) catch {};
        try renameFreshInode(io, raw_path, out_path);
        return;
    };
    defer strip_cap.deinit(allocator);
    if (strip_cap.exit_code != 0) {
        std.Io.Dir.cwd().deleteFile(io, debug_symbols_path) catch {};
        try renameFreshInode(io, raw_path, out_path);
        return;
    }
}

fn linkLinuxArm64Elf(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    norm_target: []const u8,
    ir_obj_path: []const u8,
    entry_obj_path: []const u8,
    out_path: []const u8,
    debug_symbols_path: ?[]const u8,
    is_shared: bool,
    is_hot: bool,
    fast_dev: bool,
    profile: []const u8,
) !void {
    if (is_shared and is_hot) {
        const lld_exe = try sdk.resolveLdLldExeAlloc();
        defer allocator.free(lld_exe);

        const raw_out = if (debug_symbols_path != null)
            try std.fmt.allocPrint(allocator, "{s}.raw.tmp", .{out_path})
        else
            try allocator.dupe(u8, out_path);
        defer {
            if (debug_symbols_path != null) {
                std.Io.Dir.cwd().deleteFile(io, raw_out) catch {};
            }
            allocator.free(raw_out);
        }

        const lld_argv = [_][]const u8{
            lld_exe,
            "-m",
            "aarch64linux",
            "-shared",
            "--eh-frame-hdr",
            "-z",
            "noexecstack",
            "-Bsymbolic-functions",
            "--gc-sections",
            entry_obj_path,
            ir_obj_path,
            "-o",
            raw_out,
        };
        var cap = try ju.runProcessCapture(allocator, io, &lld_argv, null, null);
        defer cap.deinit(allocator);
        if (cap.exit_code != 0) {
            try ju.writeStderr(io, "tsfgc aot linux-arm64 ld.lld failed:\n");
            try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
            try ju.writeStderr(io, "\n");
            return error.LinkerFailed;
        }
        if (debug_symbols_path) |dbg_p| {
            try trySplitElfDebugSymbols(allocator, io, sdk, raw_out, out_path, dbg_p);
        }
        return;
    }

    if (std.mem.eql(u8, norm_target, "ohos-arm64")) {
        const mode_lbl: []const u8 = if (is_shared) "so" else "exe";
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc aot: standalone OpenHarmony ARM64 linking (--mode {s}) requires an OpenHarmony NDK/SDK sysroot; use --mode static-obj (link inside your OHOS CMake/DevEco build) or --mode hot-so (CRT-less host-shared plugin)\n",
            .{mode_lbl},
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.LinkerFailed;
    }

    const is_musl = std.mem.eql(u8, norm_target, "linux-aarch64-musl");
    const rt_lib = (try sdk.resolveRuntimeStaticLibAlloc(norm_target, null)) orelse {
        const msg = if (is_musl)
            "tsfgc aot: libtsfg_runtime.a for linux-aarch64-musl not found (checked runtime-targets/lib/linux-arm64-musl/libtsfg_runtime.a and TSFG_LINUX_ARM64_MUSL_RUNTIME_LIB)\n"
        else
            "tsfgc aot: libtsfg_runtime.a for linux-aarch64-gnu not found (checked runtime-targets/lib/linux-arm64/libtsfg_runtime.a and TSFG_LINUX_ARM64_RUNTIME_LIB)\n";
        try ju.writeStderr(io, msg);
        return error.RuntimeLibNotFound;
    };
    defer allocator.free(rt_lib);

    const zig_exe = try sdk.resolveZigExeAlloc();
    defer allocator.free(zig_exe);

    const zig_target: []const u8 = if (is_musl) "aarch64-linux-musl" else "aarch64-linux-gnu.2.36";

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        zig_exe,
        "cc",
        "-target",
        zig_target,
        "-mcpu=baseline",
        "-fno-lto",
        "-fno-fast-math",
        if (aot_profile.resolveProfileString(profile, fast_dev).usesO2()) "-O2" else "-O0",
    });
    if (is_shared) try argv.appendSlice(allocator, &.{ "-shared", "-fPIC" });
    try argv.appendSlice(allocator, &.{ entry_obj_path, ir_obj_path, rt_lib, "-lm", "-lpthread", "-ldl", "-o", out_path });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    if (cap.exit_code != 0) {
        try ju.writeStderr(io, "tsfgc aot linux-arm64 zig cc link failed:\n");
        try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
        try ju.writeStderr(io, "\n");
        return error.LinkerFailed;
    }
}

fn linkAndroidArm64Elf(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    ir_obj_path: []const u8,
    entry_obj_path: []const u8,
    out_path: []const u8,
    debug_symbols_path: ?[]const u8,
    is_shared: bool,
    is_hot: bool,
    fast_dev: bool,
    profile: []const u8,
) !void {
    if (is_shared and is_hot) {
        const lld_exe = try sdk.resolveLdLldExeAlloc();
        defer allocator.free(lld_exe);

        const raw_out = if (debug_symbols_path != null)
            try std.fmt.allocPrint(allocator, "{s}.raw.tmp", .{out_path})
        else
            try allocator.dupe(u8, out_path);
        defer {
            if (debug_symbols_path != null) {
                std.Io.Dir.cwd().deleteFile(io, raw_out) catch {};
            }
            allocator.free(raw_out);
        }

        // Android 15+ requires mandatory 16 KB ELF PT_LOAD alignment (max-page-size=16384).
        const lld_argv = [_][]const u8{
            lld_exe,
            "-m",
            "aarch64linux",
            "-shared",
            "-z",
            "max-page-size=16384",
            "-z",
            "common-page-size=16384",
            "--eh-frame-hdr",
            "-z",
            "noexecstack",
            "-Bsymbolic-functions",
            "--gc-sections",
            entry_obj_path,
            ir_obj_path,
            "-o",
            raw_out,
        };
        var cap = try ju.runProcessCapture(allocator, io, &lld_argv, null, null);
        defer cap.deinit(allocator);
        if (cap.exit_code != 0) {
            try ju.writeStderr(io, "tsfgc aot android-arm64 ld.lld failed:\n");
            try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
            try ju.writeStderr(io, "\n");
            return error.LinkerFailed;
        }
        if (debug_symbols_path) |dbg_p| {
            try trySplitElfDebugSymbols(allocator, io, sdk, raw_out, out_path, dbg_p);
        }
        return;
    }

    const ndk_sysroot = (try discoverAndroidNdkSysrootAlloc(allocator, io)) orelse {
        const mode_lbl: []const u8 = if (is_shared) "so" else "exe";
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc aot: standalone Android ARM64 linking (--mode {s}) requires an Android NDK Bionic sysroot (Zig 0.16 does not bundle Android libc/libm/liblog).\n" ++
                "Set ANDROID_NDK_HOME / ANDROID_NDK_ROOT or TSFG_ANDROID_NDK_SYSROOT=<ndk>/toolchains/llvm/prebuilt/<host>/sysroot (optionally TSFG_ANDROID_API_LEVEL=24),\n" ++
                "or use --mode static-obj (link inside your Android NDK/CMake/Gradle build) or --mode hot-so (CRT-less host-shared plugin, zero NDK required).\n",
            .{mode_lbl},
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.LinkerFailed;
    };
    defer ndk_sysroot.deinit(allocator);

    const rt_lib = (try sdk.resolveRuntimeStaticLibAlloc("android-arm64", null)) orelse {
        try ju.writeStderr(io, "tsfgc aot: libtsfg_runtime.a for android-arm64 not found (checked runtime-targets/lib/android-arm64/libtsfg_runtime.a and TSFG_ANDROID_ARM64_RUNTIME_LIB)\n");
        return error.RuntimeLibNotFound;
    };
    defer allocator.free(rt_lib);

    const zig_exe = try sdk.resolveZigExeAlloc();
    defer allocator.free(zig_exe);

    const sysroot_flag = try std.fmt.allocPrint(allocator, "--sysroot={s}", .{ndk_sysroot.sysroot});
    defer allocator.free(sysroot_flag);
    const arch_lib_flag = try std.fmt.allocPrint(allocator, "-L{s}", .{ndk_sysroot.arch_libdir});
    defer allocator.free(arch_lib_flag);
    const api_lib_flag: ?[]u8 = if (ndk_sysroot.api_libdir) |al|
        try std.fmt.allocPrint(allocator, "-L{s}", .{al})
    else
        null;
    defer if (api_lib_flag) |f| allocator.free(f);
    const api_b_flag: ?[]u8 = if (ndk_sysroot.api_libdir) |al|
        try std.fmt.allocPrint(allocator, "-B{s}", .{al})
    else
        null;
    defer if (api_b_flag) |f| allocator.free(f);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        zig_exe,
        "cc",
        "-target",
        "aarch64-linux-android",
        sysroot_flag,
        "-fno-lto",
        "-fno-fast-math",
        if (aot_profile.resolveProfileString(profile, fast_dev).usesO2()) "-O2" else "-O0",
        "-Wl,-z,max-page-size=16384,-z,common-page-size=16384",
    });
    if (api_b_flag) |f| try argv.append(allocator, f);
    if (api_lib_flag) |f| try argv.append(allocator, f);
    try argv.append(allocator, arch_lib_flag);
    if (is_shared) try argv.appendSlice(allocator, &.{ "-shared", "-fPIC" });
    try argv.appendSlice(allocator, &.{ entry_obj_path, ir_obj_path, rt_lib, "-lm", "-ldl", "-llog", "-o", out_path });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    if (cap.exit_code != 0) {
        try ju.writeStderr(io, "tsfgc aot android-arm64 zig cc link failed:\n");
        try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
        try ju.writeStderr(io, "\n");
        return error.LinkerFailed;
    }
}

pub const AndroidNdkSysroot = struct {
    sysroot: []u8,
    arch_libdir: []u8,
    api_libdir: ?[]u8,

    pub fn deinit(self: AndroidNdkSysroot, allocator: std.mem.Allocator) void {
        allocator.free(self.sysroot);
        allocator.free(self.arch_libdir);
        if (self.api_libdir) |p| allocator.free(p);
    }
};

fn resolveAndroidApiLibdirAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    arch_libdir: []const u8,
) !?[]u8 {
    var env_buf: [64]u8 = undefined;
    if (rt.platform.getEnvBuf("TSFG_ANDROID_API_LEVEL", &env_buf)) |api_env| {
        const trimmed = std.mem.trim(u8, api_env, " \t\r\n");
        if (trimmed.len > 0) {
            const p = try std.fs.path.join(allocator, &.{ arch_libdir, trimmed });
            if (ju.dirExists(io, p)) return p;
            allocator.free(p);
        }
    }
    var api: u32 = 24;
    while (api <= 36) : (api += 1) {
        var num_buf: [16]u8 = undefined;
        const api_str = std.fmt.bufPrint(&num_buf, "{d}", .{api}) catch continue;
        const p = try std.fs.path.join(allocator, &.{ arch_libdir, api_str });
        if (ju.dirExists(io, p)) return p;
        allocator.free(p);
    }
    return null;
}

pub fn discoverAndroidNdkSysrootAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
) !?AndroidNdkSysroot {
    var env_buf: [1024]u8 = undefined;
    var candidate_sysroot: ?[]u8 = null;
    errdefer if (candidate_sysroot) |s| allocator.free(s);

    if (rt.platform.getEnvBuf("TSFG_ANDROID_NDK_SYSROOT", &env_buf)) |sr| {
        const trimmed = std.mem.trim(u8, sr, " \t\r\n");
        if (trimmed.len > 0 and ju.dirExists(io, trimmed)) {
            candidate_sysroot = try allocator.dupe(u8, trimmed);
        }
    }

    if (candidate_sysroot == null) {
        const ndk_envs = [_][]const u8{ "ANDROID_NDK_HOME", "ANDROID_NDK_ROOT" };
        const host_tags = [_][]const u8{
            "linux-x86_64",
            "linux-aarch64",
            "darwin-arm64",
            "darwin-x86_64",
            "windows-x86_64",
        };
        outer: for (ndk_envs) |ev| {
            if (rt.platform.getEnvBuf(ev, &env_buf)) |ndk_root_raw| {
                const ndk_root = std.mem.trim(u8, ndk_root_raw, " \t\r\n");
                if (ndk_root.len == 0) continue;
                for (host_tags) |tag| {
                    const sr = try std.fs.path.join(allocator, &.{ ndk_root, "toolchains", "llvm", "prebuilt", tag, "sysroot" });
                    if (ju.dirExists(io, sr)) {
                        candidate_sysroot = sr;
                        break :outer;
                    }
                    allocator.free(sr);
                }
            }
        }
    }

    const sysroot = candidate_sysroot orelse return null;
    const arch_libdir = try std.fs.path.join(allocator, &.{ sysroot, "usr", "lib", "aarch64-linux-android" });
    if (!ju.dirExists(io, arch_libdir)) {
        allocator.free(arch_libdir);
        allocator.free(sysroot);
        return null;
    }
    errdefer allocator.free(arch_libdir);
    const api_libdir = try resolveAndroidApiLibdirAlloc(allocator, io, arch_libdir);
    return .{
        .sysroot = sysroot,
        .arch_libdir = arch_libdir,
        .api_libdir = api_libdir,
    };
}

fn linkMacosArm64MachO(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    ir_obj_path: []const u8,
    entry_obj_path: []const u8,
    out_path: []const u8,
    is_shared: bool,
    is_hot: bool,
    fast_dev: bool,
    profile: []const u8,
) !void {
    // Always link into a fresh sibling temp file and atomically rename into `out_path` so
    // macOS `dyld` code-signature pages on any previously mapped inode are never corrupted.
    const ts: u64 = @intCast(@max(@as(i96, 0), std.Io.Timestamp.now(io, .real).toNanoseconds()));
    const tmp_out = try std.fmt.allocPrint(allocator, "{s}.tsfg_inode_{d}.tmp", .{ out_path, ts });
    defer allocator.free(tmp_out);
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_out) catch {};

    if (is_shared and is_hot) {
        const ld64_exe = try sdk.resolveLd64LldExeAlloc();
        defer allocator.free(ld64_exe);

        const base_name = std.fs.path.basename(out_path);
        const install_name = try std.fmt.allocPrint(allocator, "@rpath/{s}", .{base_name});
        defer allocator.free(install_name);

        const lld_argv = [_][]const u8{
            ld64_exe,
            "-arch",
            "arm64",
            "-platform_version",
            "macos",
            "13.0.0",
            "14.0",
            "-dylib",
            "-undefined",
            "dynamic_lookup",
            "-adhoc_codesign",
            "-install_name",
            install_name,
            entry_obj_path,
            ir_obj_path,
            "-o",
            tmp_out,
        };
        var cap = try ju.runProcessCapture(allocator, io, &lld_argv, null, null);
        defer cap.deinit(allocator);
        if (cap.exit_code != 0) {
            try ju.writeStderr(io, "tsfgc aot macos-arm64 ld64.lld failed:\n");
            try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
            try ju.writeStderr(io, "\n");
            return error.LinkerFailed;
        }
        try renameFreshInode(io, tmp_out, out_path);
        return;
    }

    const rt_lib = (try sdk.resolveRuntimeStaticLibAlloc("macos-arm64", null)) orelse {
        try ju.writeStderr(io, "tsfgc aot: libtsfg_runtime.a for macos-arm64 not found (checked runtime-targets/lib/macos-arm64/libtsfg_runtime.a and TSFG_MACOS_ARM64_RUNTIME_LIB)\n");
        return error.RuntimeLibNotFound;
    };
    defer allocator.free(rt_lib);

    const zig_exe = try sdk.resolveZigExeAlloc();
    defer allocator.free(zig_exe);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        zig_exe,
        "cc",
        "-target",
        "aarch64-macos",
        "-fno-lto",
        "-fno-fast-math",
        if (aot_profile.resolveProfileString(profile, fast_dev).usesO2()) "-O2" else "-O0",
    });
    var install_name_flag: ?[]u8 = null;
    defer if (install_name_flag) |f| allocator.free(f);
    if (is_shared) {
        const base_name = std.fs.path.basename(out_path);
        install_name_flag = try std.fmt.allocPrint(allocator, "-Wl,-install_name,@rpath/{s}", .{base_name});
        try argv.appendSlice(allocator, &.{ "-dynamiclib", install_name_flag.? });
    }
    try argv.appendSlice(allocator, &.{ entry_obj_path, ir_obj_path, rt_lib, "-o", tmp_out });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    if (cap.exit_code != 0) {
        try ju.writeStderr(io, "tsfgc aot macos-arm64 zig cc link failed:\n");
        try ju.writeStderr(io, if (cap.stderr.len > 0) cap.stderr else cap.stdout);
        try ju.writeStderr(io, "\n");
        return error.LinkerFailed;
    }
    try renameFreshInode(io, tmp_out, out_path);
}

fn collectWindowsExportFlags(
    allocator: std.mem.Allocator,
    aot_meta: []const u8,
    is_hot: bool,
    argv: *std.ArrayListUnmanaged([]const u8),
    owned: *std.ArrayListUnmanaged([]u8),
) !void {
    try argv.append(allocator, "/EXPORT:tsfg_aot_profile_id");
    if (is_hot) {
        try argv.appendSlice(allocator, &.{
            "/EXPORT:tsfg_hot_module_fn_count",
            "/EXPORT:tsfg_hot_module_get_fn",
        });
    }
    if (aot_meta.len == 0) return;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, aot_meta, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;

    if (obj.get("patchRedirectTable")) |prt| {
        if (prt == .object) {
            if (prt.object.get("enabled")) |en| {
                if (en == .bool and en.bool) {
                    for (aot_profile.PATCH_REDIRECT_EXPORT_SYMS) |sym| {
                        const fl = try std.fmt.allocPrint(allocator, "/EXPORT:{s}", .{sym});
                        try owned.append(allocator, fl);
                        try argv.append(allocator, fl);
                    }
                }
            }
        }
    }

    if (is_hot) {
        if (obj.get("emittedFnIndices")) |ev| {
            if (ev == .array) {
                for (ev.array.items) |it| {
                    if (it == .integer and it.integer >= 0) {
                        const fl = try std.fmt.allocPrint(allocator, "/EXPORT:tsfg_hot_fn_{d}", .{it.integer});
                        try owned.append(allocator, fl);
                        try argv.append(allocator, fl);
                    }
                }
                return;
            }
        }
        if (obj.get("functions")) |fv| {
            if (fv == .array) {
                for (fv.array.items, 0..) |fnv, idx| {
                    if (fnv == .object) {
                        if (fnv.object.get("kind")) |kv| {
                            if (kv == .string and std.mem.eql(u8, kv.string, "gpu_kernel")) continue;
                        }
                    }
                    const fl = try std.fmt.allocPrint(allocator, "/EXPORT:tsfg_hot_fn_{d}", .{idx});
                    try owned.append(allocator, fl);
                    try argv.append(allocator, fl);
                }
            }
        }
        return;
    }

    if (obj.get("exports")) |ev| {
        if (ev == .object) {
            var it = ev.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                if (entry.value_ptr.object.get("emitted")) |em| {
                    if (em == .bool and !em.bool) continue;
                }
                if (entry.value_ptr.object.get("hotSym")) |hs| {
                    if (hs == .string and hs.string.len > 0) {
                        const fl = try std.fmt.allocPrint(allocator, "/EXPORT:{s}", .{hs.string});
                        try owned.append(allocator, fl);
                        try argv.append(allocator, fl);
                    }
                }
            }
        }
    }
    if (obj.get("ecsKernels")) |kv| {
        if (kv == .array) {
            for (kv.array.items) |item| {
                if (item != .object) continue;
                if (item.object.get("symV2")) |s2| {
                    if (s2 == .string and s2.string.len > 0) {
                        const fl = try std.fmt.allocPrint(allocator, "/EXPORT:{s}", .{s2.string});
                        try owned.append(allocator, fl);
                        try argv.append(allocator, fl);
                    }
                }
                if (item.object.get("symAvx2")) |sa| {
                    if (sa == .string and sa.string.len > 0) {
                        const fl = try std.fmt.allocPrint(allocator, "/EXPORT:{s}", .{sa.string});
                        try owned.append(allocator, fl);
                        try argv.append(allocator, fl);
                    }
                }
            }
        }
    }
}

fn replaceExtAlloc(allocator: std.mem.Allocator, p: []const u8, new_ext: []const u8) ![]u8 {
    const ext = std.fs.path.extension(p);
    const stem = if (ext.len > 0) p[0 .. p.len - ext.len] else p;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ stem, new_ext });
}


fn writeAotOptGoalsSidecar(
    allocator: std.mem.Allocator,
    io: std.Io,
    aot_meta: []const u8,
    dest_path: []const u8,
) !void {
    if (aot_meta.len == 0) return;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, aot_meta, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const og = parsed.value.object.get("optGoals") orelse return;
    const serialized = try std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(og, .{ .whitespace = .indent_2 })});
    defer allocator.free(serialized);
    if (std.mem.eql(u8, dest_path, "-")) {
        try ju.writeStdout(io, serialized);
    } else {
        const abs_gp = try ju.resolvePathAlloc(allocator, io, dest_path);
        defer allocator.free(abs_gp);
        try ju.writeFileBytes(io, abs_gp, serialized);
    }
}

pub fn runAotCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.AotOpts,
) !u8 {
    _ = aot_profile.parseProfile(opts.profile) catch {
        const msg = try std.fmt.allocPrint(
            allocator,
            "r12-aot-profile-invalid: unsupported --profile '{s}' (expected dev-hotreload|release-patchable|release-lto|debug|release)\n",
            .{opts.profile},
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };

    const norm_target = normalizeTarget(opts.target);
    const req_mode = if (opts.run) "exe" else opts.mode;
    if (isIosTarget(norm_target) and !args_mod.isModeAllowedForTarget(norm_target, req_mode)) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc aot: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)\n",
            .{ norm_target, req_mode },
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }
    if (opts.run and (std.mem.eql(u8, norm_target, WASM32_WEB_TARGET) or isIosTarget(norm_target) or isAndroidArm64Target(norm_target))) {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc aot usage: --run is not supported for --target {s}\n", .{norm_target});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }
    if (opts.run and std.mem.eql(u8, opts.mode, "static-obj")) {
        try ju.writeStderr(io, "tsfgc aot usage: --run is not supported for --mode static-obj\n");
        return 2;
    }

    const abs_input = try ju.resolvePathAlloc(allocator, io, opts.ts_file);
    defer allocator.free(abs_input);
    if (!ju.fileExists(io, abs_input)) {
        const msg = try std.fmt.allocPrint(allocator, "r01-d-input: file not found '{s}'\n", .{opts.ts_file});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    var art = compileAotArtifact(allocator, io, sdk, &fe, &bridge, .{
        .ts_file = abs_input,
        .target = norm_target,
        .web_threading = opts.web_threading,
        .entry = opts.entry,
        .mode = req_mode,
        .static_module = opts.static_module,
        .profile = opts.profile,
        .fast_dev = opts.fast_dev,
        .emit_also_bytecode = opts.emit_tbc,
        .emit_only_fn_ids = opts.emit_only_fn_ids,
        .isa = opts.isa,
        .out_path = opts.out_path,
    }) catch return 2;
    defer art.deinit();

    if (opts.emit_opt_goals) |gp| {
        try writeAotOptGoalsSidecar(allocator, io, art.aot_meta, gp);
    }
    var bc_path: ?[]u8 = null;
    defer if (bc_path) |p| allocator.free(p);
    if (opts.emit_tbc and art.bytecode.len > 0) {
        bc_path = try replaceExtAlloc(allocator, art.out_path, ".tbc");
        try ju.writeFileBytes(io, bc_path.?, art.bytecode);
    }

    const is_wasm_target = std.mem.eql(u8, art.target, WASM32_WEB_TARGET);
    const can_run_native = !is_wasm_target and std.mem.eql(u8, art.target, rt.platform.TARGET_NAME);
    if (opts.run and can_run_native) {
        var meta = try compile_run.parseTmetaExports(allocator, if (art.aot_meta.len > 0) art.aot_meta else art.tmeta, opts.entry);
        defer meta.deinit();
        const ptypes: ?[]const []const u8 = if (meta.param_types.len > 0) meta.param_types else null;
        var norm_args: [][]u8 = &.{};
        defer {
            for (norm_args) |s| allocator.free(s);
            if (norm_args.len > 0) allocator.free(norm_args);
        }
        switch (try compile_run.validateAndNormalizeCliArgs(allocator, opts.args, ptypes, opts.entry)) {
            .ok => |l| norm_args = l,
            .reject => |em| {
                defer allocator.free(em);
                var rej: std.ArrayListUnmanaged(u8) = .empty;
                defer rej.deinit(allocator);
                try rej.appendSlice(allocator, "{\"status\":\"reject\",\"code\":\"r05-arg-type-mismatch\",\"message\":");
                try ju.appendJsonString(&rej, allocator, em);
                try rej.appendSlice(allocator, "}\n");
                try ju.writeStdout(io, rej.items);
                try ju.writeStderr(io, em);
                try ju.writeStderr(io, "\n");
                return 2;
            },
        }

        var run_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer run_argv.deinit(allocator);
        try run_argv.appendSlice(allocator, &.{ art.out_path, "--entry", opts.entry });
        var args_joined: ?[]u8 = null;
        defer if (args_joined) |aj| allocator.free(aj);
        if (norm_args.len > 0) {
            args_joined = try std.mem.join(allocator, ",", norm_args);
            try run_argv.appendSlice(allocator, &.{ "--args", args_joined.? });
        }
        var fuel_str: ?[]u8 = null;
        defer if (fuel_str) |fs| allocator.free(fs);
        if (opts.fuel) |f| {
            fuel_str = try std.fmt.allocPrint(allocator, "{d}", .{f});
            try run_argv.appendSlice(allocator, &.{ "--fuel", fuel_str.? });
        }

        var cap = try ju.runProcessCapture(allocator, io, run_argv.items, null, null);
        defer cap.deinit(allocator);
        const split = ju.splitStdoutJsonLine(cap.stdout);
        if (split.console_prefix.len > 0) try ju.writeStdout(io, split.console_prefix);
        if (cap.stderr.len > 0) try ju.writeStderr(io, cap.stderr);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        const body = std.mem.trim(u8, split.json_line, " \t\r\n");
        if (body.len >= 2 and body[0] == '{' and body[body.len - 1] == '}') {
            try out.appendSlice(allocator, body[0 .. body.len - 1]);
            try out.appendSlice(allocator, ",\"aotProfile\":");
            try ju.appendJsonString(&out, allocator, art.aot_profile);
            try out.appendSlice(allocator, ",\"exePath\":");
            try ju.appendJsonString(&out, allocator, art.out_path);
            try out.appendSlice(allocator, ",\"pdbPath\":");
            if (art.pdb_path) |pp| try ju.appendJsonString(&out, allocator, pp) else try out.appendSlice(allocator, "null");
            if (bc_path) |bp| {
                try out.appendSlice(allocator, ",\"bytecodePath\":");
                try ju.appendJsonString(&out, allocator, bp);
                try out.appendSlice(allocator, ",\"singlePassDualEmit\":true");
            }
            if (art.fast_dev) try out.appendSlice(allocator, ",\"fastDevLink\":true");
            if (opts.timings) {
                try out.appendSlice(allocator, ",\"timingsMs\":");
                try art.timings.appendJson(&out, allocator);
            }
            try out.appendSlice(allocator, "}\n");
        } else {
            try out.appendSlice(allocator, "{\"status\":\"error\",\"exePath\":");
            try ju.appendJsonString(&out, allocator, art.out_path);
            try out.appendSlice(allocator, "}\n");
        }
        if (opts.report_path) |rp| {
            const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
            defer allocator.free(abs_rp);
            try ju.writeFileBytes(io, abs_rp, out.items);
        }
        try ju.writeStdout(io, out.items);
        return if (cap.exit_code == 0) 0 else 2;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"status\":\"ok\",\"target\":");
    try ju.appendJsonString(&out, allocator, art.target);
    try out.appendSlice(allocator, ",\"triple\":");
    try ju.appendJsonString(&out, allocator, art.triple);
    try out.appendSlice(allocator, ",\"mode\":");
    try ju.appendJsonString(&out, allocator, art.mode);
    if (art.static_module) |sm| {
        try out.appendSlice(allocator, ",\"staticModule\":");
        try ju.appendJsonString(&out, allocator, sm);
    }
    try out.appendSlice(allocator, ",\"profile\":");
    try ju.appendJsonString(&out, allocator, art.profile);
    try out.appendSlice(allocator, ",\"aotProfile\":");
    try ju.appendJsonString(&out, allocator, art.aot_profile);
    if (is_wasm_target) {
        try out.appendSlice(allocator, ",\"webThreading\":");
        try ju.appendJsonString(&out, allocator, opts.web_threading);
    }
    if (art.fast_dev) try out.appendSlice(allocator, ",\"fastDevLink\":true");
    try out.appendSlice(allocator, ",\"outPath\":");
    try ju.appendJsonString(&out, allocator, art.out_path);
    try out.appendSlice(allocator, ",\"objPath\":");
    try ju.appendJsonString(&out, allocator, art.obj_path);
    try out.appendSlice(allocator, ",\"pdbPath\":");
    if (art.pdb_path) |pp| try ju.appendJsonString(&out, allocator, pp) else try out.appendSlice(allocator, "null");
    if (art.debug_symbols_path) |dp| {
        try out.appendSlice(allocator, ",\"debugSymbolsPath\":");
        try ju.appendJsonString(&out, allocator, dp);
    }
    if (art.shared_out_path) |sp| {
        try out.appendSlice(allocator, ",\"sharedOutPath\":");
        try ju.appendJsonString(&out, allocator, sp);
    }
    if (art.shared_debug_symbols_path) |sdp| {
        try out.appendSlice(allocator, ",\"sharedDebugSymbolsPath\":");
        try ju.appendJsonString(&out, allocator, sdp);
    }
    if (bc_path) |bp| {
        try out.appendSlice(allocator, ",\"bytecodePath\":");
        try ju.appendJsonString(&out, allocator, bp);
        try out.appendSlice(allocator, ",\"singlePassDualEmit\":true");
    }
    if (opts.timings) {
        try out.appendSlice(allocator, ",\"timingsMs\":");
        try art.timings.appendJson(&out, allocator);
    }
    try out.appendSlice(allocator, "}\n");

    if (opts.report_path) |rp| {
        const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
        defer allocator.free(abs_rp);
        try ju.writeFileBytes(io, abs_rp, out.items);
    }
    try ju.writeStdout(io, out.items);
    return 0;
}
