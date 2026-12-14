// SPDX-License-Identifier: MIT
//! Self-Contained SDK & Toolchain Path Discovery relative to `std.process.executableDirPathAlloc`.
//! Strictly zero hardcoded drive letters or machine-specific paths in production code.
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("json-util.zig");

pub const IS_WINDOWS = rt.platform.IS_WINDOWS;
pub const EXE_EXT: []const u8 = if (IS_WINDOWS) ".exe" else "";
pub const SHARED_EXT: []const u8 = if (IS_WINDOWS) ".dll" else if (rt.platform.IS_DARWIN) ".dylib" else ".so";
pub const SHARED_PREFIX: []const u8 = if (IS_WINDOWS) "" else "lib";
pub const STATIC_LIB_NAME: []const u8 = if (IS_WINDOWS) "tsfg_runtime.lib" else "libtsfg_runtime.a";

pub const WinSdkPaths = struct {
    msvc_lib: []u8,
    ucrt_lib: []u8,
    um_lib: []u8,
    msvc_inc: ?[]u8 = null,
    ucrt_inc: ?[]u8 = null,
    um_inc: ?[]u8 = null,
    shared_inc: ?[]u8 = null,
    builtins_lib: ?[]u8 = null,

    pub fn deinit(self: *WinSdkPaths, allocator: std.mem.Allocator) void {
        allocator.free(self.msvc_lib);
        allocator.free(self.ucrt_lib);
        allocator.free(self.um_lib);
        if (self.msvc_inc) |p| allocator.free(p);
        if (self.ucrt_inc) |p| allocator.free(p);
        if (self.um_inc) |p| allocator.free(p);
        if (self.shared_inc) |p| allocator.free(p);
        if (self.builtins_lib) |p| allocator.free(p);
        self.* = undefined;
    }
};

pub const SdkPaths = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_dir: []u8,
    sdk_root: []u8,
    aot_toolchain_dir: ?[]u8,
    repo_root: ?[]u8,
    closure_dir: ?[]u8,

    pub fn discover(allocator: std.mem.Allocator, io: std.Io) !SdkPaths {
        const exe_dir = try std.process.executableDirPathAlloc(io, allocator);
        errdefer allocator.free(exe_dir);

        var env_buf: [1024]u8 = undefined;
        const repo_root = try findRepoRoot(allocator, io, exe_dir);
        errdefer if (repo_root) |r| allocator.free(r);

        const sdk_root = blk: {
            if (rt.platform.getEnvBuf("TSFG_SDK_ROOT", &env_buf)) |v| {
                break :blk try allocator.dupe(u8, v);
            }
            if (std.fs.path.dirname(exe_dir)) |parent| {
                const probe_stdlib = try std.fs.path.join(allocator, &.{ parent, "stdlib" });
                defer allocator.free(probe_stdlib);
                const probe_lib = try std.fs.path.join(allocator, &.{ parent, "lib" });
                defer allocator.free(probe_lib);
                const probe_tc = try std.fs.path.join(allocator, &.{ parent, "toolchain" });
                defer allocator.free(probe_tc);
                if (ju.dirExists(io, probe_stdlib) or ju.dirExists(io, probe_lib) or ju.dirExists(io, probe_tc)) {
                    break :blk try allocator.dupe(u8, parent);
                }
            }
            if (repo_root) |rr| break :blk try allocator.dupe(u8, rr);
            break :blk try allocator.dupe(u8, exe_dir);
        };
        errdefer allocator.free(sdk_root);

        const aot_toolchain_dir = try findAotToolchainDirAlloc(allocator, io, sdk_root);
        errdefer if (aot_toolchain_dir) |d| allocator.free(d);

        return .{
            .allocator = allocator,
            .io = io,
            .exe_dir = exe_dir,
            .sdk_root = sdk_root,
            .aot_toolchain_dir = aot_toolchain_dir,
            .repo_root = repo_root,
            .closure_dir = null,
        };
    }

    pub fn deinit(self: *SdkPaths) void {
        self.allocator.free(self.exe_dir);
        self.allocator.free(self.sdk_root);
        if (self.aot_toolchain_dir) |d| self.allocator.free(d);
        if (self.repo_root) |r| self.allocator.free(r);
        if (self.closure_dir) |c| self.allocator.free(c);
        self.* = undefined;
    }

    pub fn tempDirAlloc(self: *const SdkPaths, subdir: ?[]const u8) ![]u8 {
        var buf: [1024]u8 = undefined;
        const base: []const u8 = rt.platform.getEnvBuf("TSFG_TEMP_DIR", &buf) orelse
            rt.platform.getEnvBuf("TEMP", &buf) orelse
            rt.platform.getEnvBuf("TMP", &buf) orelse
            rt.platform.getEnvBuf("TMPDIR", &buf) orelse
            if (IS_WINDOWS) "." else "/tmp";
        if (subdir) |sub| {
            return std.fs.path.join(self.allocator, &.{ base, sub });
        }
        return self.allocator.dupe(u8, base);
    }

    pub fn resolveFrontendExeAlloc(self: *const SdkPaths, override: ?[]const u8) ![]u8 {
        if (override) |o| return self.allocator.dupe(u8, o);
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_FRONTEND_EXE", &env_buf)) |v| {
            return self.allocator.dupe(u8, v);
        }
        const name = "tsfg-frontend" ++ EXE_EXT;
        const candidates = [_][]const []const u8{
            &.{ self.exe_dir, name },
            &.{ self.sdk_root, "bin", name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (rt.platform.getEnvBuf("TSFG_BUILD_ROOT", &env_buf)) |br| {
            const p = try std.fs.path.join(self.allocator, &.{ br, "frontend", name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return self.allocator.dupe(u8, name);
    }

    pub fn resolveCoreIrLibAlloc(self: *const SdkPaths, override: ?[]const u8) !?[]u8 {
        if (override) |o| return try self.allocator.dupe(u8, o);
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_CORE_IR_DLL", &env_buf)) |v| {
            if (ju.fileExists(self.io, v)) return try self.allocator.dupe(u8, v);
        }
        if (rt.platform.getEnvBuf("TSFG_CORE_IR_LIB", &env_buf)) |v| {
            if (ju.fileExists(self.io, v)) return try self.allocator.dupe(u8, v);
        }
        const name = SHARED_PREFIX ++ "tsfg_core_ir" ++ SHARED_EXT;
        const candidates = [_][]const []const u8{
            &.{ self.exe_dir, name },
            &.{ self.sdk_root, "bin", name },
            &.{ self.sdk_root, "lib", name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (self.aot_toolchain_dir) |atd| {
            const at_cands = [_][]const []const u8{
                &.{ atd, "bin", name },
                &.{ atd, "lib", name },
                &.{ atd, name },
            };
            if (try self.firstExistingJoin(&at_cands)) |p| return p;
        }
        if (rt.platform.getEnvBuf("TSFG_BUILD_ROOT", &env_buf)) |br| {
            const p1 = try std.fs.path.join(self.allocator, &.{ br, "mlir-sdk", "bin", name });
            if (ju.fileExists(self.io, p1)) return p1;
            self.allocator.free(p1);
            const p2 = try std.fs.path.join(self.allocator, &.{ br, "core-ir-unified", "bin", name });
            if (ju.fileExists(self.io, p2)) return p2;
            self.allocator.free(p2);
            const p3 = try std.fs.path.join(self.allocator, &.{ br, "core-ir", name });
            if (ju.fileExists(self.io, p3)) return p3;
            self.allocator.free(p3);
        }
        return null;
    }

    pub fn resolveCoreIrExeAlloc(self: *const SdkPaths, override: ?[]const u8) !?[]u8 {
        if (override) |o| return try self.allocator.dupe(u8, o);
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_CORE_IR_EXE", &env_buf)) |v| {
            if (ju.fileExists(self.io, v)) return try self.allocator.dupe(u8, v);
        }
        const name = "tsfg-core-ir" ++ EXE_EXT;
        const candidates = [_][]const []const u8{
            &.{ self.exe_dir, name },
            &.{ self.sdk_root, "bin", name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (rt.platform.getEnvBuf("TSFG_BUILD_ROOT", &env_buf)) |br| {
            const p1 = try std.fs.path.join(self.allocator, &.{ br, "mlir-sdk", "bin", name });
            if (ju.fileExists(self.io, p1)) return p1;
            self.allocator.free(p1);
            const p2 = try std.fs.path.join(self.allocator, &.{ br, "core-ir-unified", "bin", name });
            if (ju.fileExists(self.io, p2)) return p2;
            self.allocator.free(p2);
        }
        return null;
    }

    pub fn resolveRuntimeExeAlloc(self: *const SdkPaths, override: ?[]const u8) ![]u8 {
        if (override) |o| return self.allocator.dupe(u8, o);
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_RUNTIME_EXE", &env_buf)) |v| {
            return self.allocator.dupe(u8, v);
        }
        const name = "tsfg-runtime" ++ EXE_EXT;
        const candidates = [_][]const []const u8{
            &.{ self.exe_dir, name },
            &.{ self.sdk_root, "bin", name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (rt.platform.getEnvBuf("TSFG_BUILD_ROOT", &env_buf)) |br| {
            const p = try std.fs.path.join(self.allocator, &.{ br, "runtime", name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return self.allocator.dupe(u8, name);
    }

    pub fn resolveRuntimeStaticLibAlloc(self: *const SdkPaths, target_name: []const u8) !?[]u8 {
        var env_buf: [1024]u8 = undefined;
        const is_linux_target = std.mem.eql(u8, target_name, "linux-x86_64-gnu");
        const lib_name = if (is_linux_target) "libtsfg_runtime.a" else "tsfg_runtime.lib";
        if (!is_linux_target) {
            if (rt.platform.getEnvBuf("TSFG_RUNTIME_LIB", &env_buf)) |v| {
                if (ju.fileExists(self.io, v)) return try self.allocator.dupe(u8, v);
            }
        }
        const candidates = [_][]const []const u8{
            &.{ self.sdk_root, "lib", lib_name },
            &.{ self.exe_dir, lib_name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (rt.platform.getEnvBuf("TSFG_BUILD_ROOT", &env_buf)) |br| {
            const sub = if (is_linux_target) "linux-x64" else "runtime";
            const p = try std.fs.path.join(self.allocator, &.{ br, sub, lib_name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return null;
    }

    fn resolveClosureDirAlloc(self: *const SdkPaths) !?[]u8 {
        if (self.closure_dir) |cd| return try self.allocator.dupe(u8, cd);
        return findLockedClosureDir(self.allocator, self.io, self.repo_root);
    }

    pub fn resolveLldLinkExeAlloc(self: *const SdkPaths) ![]u8 {
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_LLD_LINK", &env_buf)) |v| {
            return self.allocator.dupe(u8, v);
        }
        const name = "lld-link" ++ EXE_EXT;
        if (rt.platform.getEnvBuf("TSFG_LOCKED_LLVM", &env_buf)) |llvm_bin| {
            const p = try std.fs.path.join(self.allocator, &.{ llvm_bin, name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        const candidates = [_][]const []const u8{
            &.{ self.sdk_root, "toolchain", "llvm", "bin", name },
            &.{ self.exe_dir, name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (self.aot_toolchain_dir) |atd| {
            const at_cands = [_][]const []const u8{
                &.{ atd, "toolchain", "llvm", "bin", name },
                &.{ atd, "llvm", "bin", name },
                &.{ atd, "bin", name },
                &.{ atd, name },
            };
            if (try self.firstExistingJoin(&at_cands)) |p| return p;
        }
        if (try self.resolveClosureDirAlloc()) |cd| {
            defer self.allocator.free(cd);
            const p = try std.fs.path.join(self.allocator, &.{ cd, "llvm", "bin", name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return self.allocator.dupe(u8, name);
    }

    pub fn resolveLdLldExeAlloc(self: *const SdkPaths) ![]u8 {
        var env_buf: [1024]u8 = undefined;
        const name = "ld.lld" ++ EXE_EXT;
        if (rt.platform.getEnvBuf("TSFG_LOCKED_LLVM", &env_buf)) |llvm_bin| {
            const p = try std.fs.path.join(self.allocator, &.{ llvm_bin, name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        const candidates = [_][]const []const u8{
            &.{ self.sdk_root, "toolchain", "llvm", "bin", name },
            &.{ self.exe_dir, name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (self.aot_toolchain_dir) |atd| {
            const at_cands = [_][]const []const u8{
                &.{ atd, "toolchain", "llvm", "bin", name },
                &.{ atd, "llvm", "bin", name },
                &.{ atd, "bin", name },
                &.{ atd, name },
            };
            if (try self.firstExistingJoin(&at_cands)) |p| return p;
        }
        if (try self.resolveClosureDirAlloc()) |cd| {
            defer self.allocator.free(cd);
            const p = try std.fs.path.join(self.allocator, &.{ cd, "llvm", "bin", name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return self.allocator.dupe(u8, name);
    }

    pub fn resolveZigExeAlloc(self: *const SdkPaths) ![]u8 {
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_LOCKED_ZIG", &env_buf)) |v| {
            return self.allocator.dupe(u8, v);
        }
        const name = "zig" ++ EXE_EXT;
        const candidates = [_][]const []const u8{
            &.{ self.sdk_root, "toolchain", "zig", name },
            &.{ self.exe_dir, name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (self.aot_toolchain_dir) |atd| {
            const at_cands = [_][]const []const u8{
                &.{ atd, "toolchain", "zig", name },
                &.{ atd, "zig", name },
                &.{ atd, "bin", name },
                &.{ atd, name },
            };
            if (try self.firstExistingJoin(&at_cands)) |p| return p;
        }
        if (try self.resolveClosureDirAlloc()) |cd| {
            defer self.allocator.free(cd);
            const p = try std.fs.path.join(self.allocator, &.{ cd, "zig", name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return self.allocator.dupe(u8, name);
    }

    pub fn resolveLlvmObjdumpExeAlloc(self: *const SdkPaths) ![]u8 {
        var env_buf: [1024]u8 = undefined;
        if (rt.platform.getEnvBuf("TSFG_LLVM_OBJDUMP", &env_buf)) |v| {
            return self.allocator.dupe(u8, v);
        }
        const name = "llvm-objdump" ++ EXE_EXT;
        if (rt.platform.getEnvBuf("TSFG_LOCKED_LLVM", &env_buf)) |llvm_bin| {
            const p = try std.fs.path.join(self.allocator, &.{ llvm_bin, name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        const candidates = [_][]const []const u8{
            &.{ self.sdk_root, "toolchain", "llvm", "bin", name },
            &.{ self.exe_dir, name },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (self.aot_toolchain_dir) |atd| {
            const at_cands = [_][]const []const u8{
                &.{ atd, "toolchain", "llvm", "bin", name },
                &.{ atd, "llvm", "bin", name },
                &.{ atd, "bin", name },
                &.{ atd, name },
            };
            if (try self.firstExistingJoin(&at_cands)) |p| return p;
        }
        if (try self.resolveClosureDirAlloc()) |cd| {
            defer self.allocator.free(cd);
            const p = try std.fs.path.join(self.allocator, &.{ cd, "llvm", "bin", name });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return self.allocator.dupe(u8, name);
    }

    pub fn resolvePreludeDtsAlloc(self: *const SdkPaths) ![]u8 {
        const candidates = [_][]const []const u8{
            &.{ self.sdk_root, "stdlib", "tsfg-prelude.d.ts" },
            &.{ self.sdk_root, "compiler", "stdlib", "tsfg-prelude.d.ts" },
        };
        if (try self.firstExistingJoin(&candidates)) |p| return p;
        if (self.repo_root) |rr| {
            const p = try std.fs.path.join(self.allocator, &.{ rr, "compiler", "stdlib", "tsfg-prelude.d.ts" });
            if (ju.fileExists(self.io, p)) return p;
            self.allocator.free(p);
        }
        return std.fs.path.join(self.allocator, &.{ self.sdk_root, "stdlib", "tsfg-prelude.d.ts" });
    }

    pub fn resolveWindowsSdkPathsAlloc(self: *const SdkPaths) !?WinSdkPaths {
        var roots: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (roots.items) |r| self.allocator.free(r);
            roots.deinit(self.allocator);
        }
        const tc_dir = try std.fs.path.join(self.allocator, &.{ self.sdk_root, "toolchain" });
        if (ju.dirExists(self.io, tc_dir)) {
            try roots.append(self.allocator, tc_dir);
        } else {
            self.allocator.free(tc_dir);
        }
        if (self.aot_toolchain_dir) |atd| {
            const at_tc = try std.fs.path.join(self.allocator, &.{ atd, "toolchain" });
            if (ju.dirExists(self.io, at_tc)) {
                try roots.append(self.allocator, at_tc);
            } else {
                self.allocator.free(at_tc);
            }
            if (ju.dirExists(self.io, atd)) {
                try roots.append(self.allocator, try self.allocator.dupe(u8, atd));
            }
        }
        if (try self.resolveClosureDirAlloc()) |cd| {
            if (ju.dirExists(self.io, cd)) {
                try roots.append(self.allocator, cd);
            } else {
                self.allocator.free(cd);
            }
        }

        for (roots.items) |root| {
            if (try probeWinSdkRoot(self.allocator, self.io, root)) |found| return found;
        }
        return null;
    }

    fn firstExistingJoin(self: *const SdkPaths, list: []const []const []const u8) !?[]u8 {
        for (list) |parts| {
            const joined = try std.fs.path.join(self.allocator, parts);
            if (ju.fileExists(self.io, joined)) return joined;
            self.allocator.free(joined);
        }
        return null;
    }
};

fn hostAotToolchainDirName() []const u8 {
    if (comptime IS_WINDOWS) return "tsfg-aot-toolchain-windows-x64";
    if (comptime rt.platform.IS_MACOS) return "tsfg-aot-toolchain-macos-arm64";
    return if (comptime @import("builtin").cpu.arch == .aarch64)
        "tsfg-aot-toolchain-linux-arm64"
    else
        "tsfg-aot-toolchain-linux-x64";
}

/// Auto-discover an optional split AOT toolchain directory from `TSFG_AOT_TOOLCHAIN_DIR`
/// or sibling directories (`../tsfg-aot-toolchain-<os>-<arch>`, `../tsfg-aot-toolchain`).
pub fn findAotToolchainDirAlloc(allocator: std.mem.Allocator, io: std.Io, sdk_root: []const u8) !?[]u8 {
    var env_buf: [1024]u8 = undefined;
    if (rt.platform.getEnvBuf("TSFG_AOT_TOOLCHAIN_DIR", &env_buf)) |v| {
        if (ju.dirExists(io, v)) return try allocator.dupe(u8, v);
    }
    if (std.fs.path.dirname(sdk_root)) |parent| {
        const sibling_names = [_][]const u8{
            hostAotToolchainDirName(),
            "tsfg-aot-toolchain",
        };
        for (sibling_names) |sib| {
            const cand = try std.fs.path.join(allocator, &.{ parent, sib });
            if (ju.dirExists(io, cand)) return cand;
            allocator.free(cand);
        }
    }
    return null;
}

fn firstSubdirAlloc(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) !?[]u8 {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?[]u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (best == null or std.mem.order(u8, entry.name, best.?) == .gt) {
            if (best) |b| allocator.free(b);
            best = try allocator.dupe(u8, entry.name);
        }
    }
    const chosen = best orelse return null;
    defer allocator.free(chosen);
    return try std.fs.path.join(allocator, &.{ dir_path, chosen });
}

fn probeWinSdkRoot(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !?WinSdkPaths {
    const msvc_base = try std.fs.path.join(allocator, &.{ root, "msvc-tools", "VC", "Tools", "MSVC" });
    defer allocator.free(msvc_base);
    const msvc_ver = try firstSubdirAlloc(allocator, io, msvc_base);
    defer if (msvc_ver) |v| allocator.free(v);

    const msvc_lib = if (msvc_ver) |v|
        try std.fs.path.join(allocator, &.{ v, "lib", "x64" })
    else
        try std.fs.path.join(allocator, &.{ root, "msvc", "lib", "x64" });
    errdefer allocator.free(msvc_lib);

    var ucrt_lib = try std.fs.path.join(allocator, &.{ root, "windows-sdk", "c", "ucrt", "x64" });
    errdefer allocator.free(ucrt_lib);
    var um_lib = try std.fs.path.join(allocator, &.{ root, "windows-sdk", "c", "um", "x64" });
    errdefer allocator.free(um_lib);

    if (!ju.dirExists(io, ucrt_lib)) {
        const flat_base = try std.fs.path.join(allocator, &.{ root, "winsdk", "Lib" });
        defer allocator.free(flat_base);
        if (try firstSubdirAlloc(allocator, io, flat_base)) |flat_ver| {
            defer allocator.free(flat_ver);
            allocator.free(ucrt_lib);
            allocator.free(um_lib);
            ucrt_lib = try std.fs.path.join(allocator, &.{ flat_ver, "ucrt", "x64" });
            um_lib = try std.fs.path.join(allocator, &.{ flat_ver, "um", "x64" });
        }
    }

    if (!ju.dirExists(io, msvc_lib) or !ju.dirExists(io, ucrt_lib) or !ju.dirExists(io, um_lib)) {
        allocator.free(msvc_lib);
        allocator.free(ucrt_lib);
        allocator.free(um_lib);
        return null;
    }

    const clang_base = try std.fs.path.join(allocator, &.{ root, "llvm", "lib", "clang" });
    defer allocator.free(clang_base);
    var builtins_lib: ?[]u8 = null;
    if (try firstSubdirAlloc(allocator, io, clang_base)) |clang_ver| {
        defer allocator.free(clang_ver);
        const cand = try std.fs.path.join(allocator, &.{ clang_ver, "lib", "windows", "clang_rt.builtins-x86_64.lib" });
        if (ju.fileExists(io, cand)) {
            builtins_lib = cand;
        } else {
            allocator.free(cand);
        }
    }

    return WinSdkPaths{
        .msvc_lib = msvc_lib,
        .ucrt_lib = ucrt_lib,
        .um_lib = um_lib,
        .builtins_lib = builtins_lib,
    };
}

fn findRepoRoot(allocator: std.mem.Allocator, io: std.Io, start_dir: []const u8) !?[]u8 {
    var cur = try allocator.dupe(u8, start_dir);
    for (0..8) |_| {
        const reg = try std.fs.path.join(allocator, &.{ cur, "contracts", "registry.json" });
        defer allocator.free(reg);
        const rt_build = try std.fs.path.join(allocator, &.{ cur, "runtime", "build.zig" });
        defer allocator.free(rt_build);
        if (ju.fileExists(io, reg) and ju.fileExists(io, rt_build)) {
            return cur;
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        const next = try allocator.dupe(u8, parent);
        allocator.free(cur);
        cur = next;
    }
    allocator.free(cur);

    // Also try walking up from current working directory
    const cwd_z = std.process.currentPathAlloc(io, allocator) catch return null;
    defer allocator.free(cwd_z);
    var cur2 = try allocator.dupe(u8, cwd_z);
    for (0..8) |_| {
        const reg = try std.fs.path.join(allocator, &.{ cur2, "contracts", "registry.json" });
        defer allocator.free(reg);
        const rt_build = try std.fs.path.join(allocator, &.{ cur2, "runtime", "build.zig" });
        defer allocator.free(rt_build);
        if (ju.fileExists(io, reg) and ju.fileExists(io, rt_build)) {
            return cur2;
        }
        const parent = std.fs.path.dirname(cur2) orelse break;
        if (std.mem.eql(u8, parent, cur2)) break;
        const next = try allocator.dupe(u8, parent);
        allocator.free(cur2);
        cur2 = next;
    }
    allocator.free(cur2);
    return null;
}

fn findLockedClosureDir(allocator: std.mem.Allocator, io: std.Io, repo_root: ?[]const u8) !?[]u8 {
    var env_buf: [1024]u8 = undefined;
    if (rt.platform.getEnvBuf("TSFG_LOCKED_ZIG", &env_buf)) |z| {
        if (std.fs.path.dirname(z)) |d1| {
            if (std.fs.path.dirname(d1)) |d2| {
                if (ju.dirExists(io, d2)) return try allocator.dupe(u8, d2);
            }
        }
    }
    if (rt.platform.getEnvBuf("TSFG_LOCKED_LLVM", &env_buf)) |l| {
        if (std.fs.path.dirname(l)) |d1| {
            if (std.fs.path.dirname(d1)) |d2| {
                if (ju.dirExists(io, d2)) return try allocator.dupe(u8, d2);
            }
        }
    }
    const cache_dir: []const u8 = rt.platform.getEnvBuf("TSFG_CACHE_DIR", &env_buf) orelse
        rt.platform.getEnvBuf("TSFG_RUNTIME_CACHE", &env_buf) orelse return null;

    const active_ptr = try std.fs.path.join(allocator, &.{ cache_dir, "active", "windows-x86_64-msvc.json" });
    defer allocator.free(active_ptr);
    if (ju.readFileAlloc(allocator, io, active_ptr, 256 * 1024)) |raw| {
        defer allocator.free(raw);
        if (std.json.parseFromSlice(std.json.Value, allocator, raw, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("closurePath")) |cp| {
                    if (cp == .string and ju.dirExists(io, cp.string)) {
                        return try allocator.dupe(u8, cp.string);
                    }
                }
                if (parsed.value.object.get("digest")) |dv| {
                    if (dv == .string) {
                        const hex = if (std.mem.startsWith(u8, dv.string, "sha256:")) dv.string[7..] else dv.string;
                        const p = try std.fs.path.join(allocator, &.{ cache_dir, "closures", "sha256", hex, "windows-x86_64-msvc" });
                        if (ju.dirExists(io, p)) return p;
                        allocator.free(p);
                    }
                }
            }
        } else |_| {}
    } else |_| {}

    if (repo_root) |rr| {
        const lock_path = try std.fs.path.join(allocator, &.{ rr, "eng", "toolchains.lock.json" });
        defer allocator.free(lock_path);
        if (ju.readFileAlloc(allocator, io, lock_path, 512 * 1024)) |raw| {
            defer allocator.free(raw);
            if (std.json.parseFromSlice(std.json.Value, allocator, raw, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("targets")) |tv| {
                        if (tv == .object) {
                            if (tv.object.get("windows-x86_64-msvc")) |wv| {
                                if (wv == .object) {
                                    if (wv.object.get("closureDigest")) |cd| {
                                        if (cd == .string) {
                                            const hex = if (std.mem.startsWith(u8, cd.string, "sha256:")) cd.string[7..] else cd.string;
                                            const p = try std.fs.path.join(allocator, &.{ cache_dir, "closures", "sha256", hex, "windows-x86_64-msvc" });
                                            if (ju.dirExists(io, p)) return p;
                                            allocator.free(p);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
    }

    // Scan installed closures for a complete windows-x86_64-msvc closure (matches tsfg-paths.mjs)
    const closures_root = try std.fs.path.join(allocator, &.{ cache_dir, "closures", "sha256" });
    defer allocator.free(closures_root);
    var root_dir = std.Io.Dir.cwd().openDir(io, closures_root, .{ .iterate = true }) catch return null;
    defer root_dir.close(io);
    var it = root_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const cand = try std.fs.path.join(allocator, &.{ closures_root, entry.name, "windows-x86_64-msvc" });
        const flat_a = try std.fs.path.join(allocator, &.{ cand, "msvc", "lib", "x64" });
        defer allocator.free(flat_a);
        const locked_a = try std.fs.path.join(allocator, &.{ cand, "msvc-tools", "VC", "Tools", "MSVC" });
        defer allocator.free(locked_a);
        if (ju.dirExists(io, flat_a) or ju.dirExists(io, locked_a)) return cand;
        allocator.free(cand);
    }
    return null;
}
