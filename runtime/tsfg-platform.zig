// SPDX-License-Identifier: MIT
//! Cross-Platform OS Abstraction Layer for tsfg Runtime (Windows x64 MSVC & Linux x86_64 GNU).
//! Provides dynamic library loading, environment configuration, monotonic high-resolution clock,
//! process/thread identity, and target ABI constants without external dependencies.
const std = @import("std");
const builtin = @import("builtin");

pub const DynLibHandle = *anyopaque;
pub const SymbolPtr = *const anyopaque;

pub const IS_WINDOWS = builtin.os.tag == .windows;
pub const IS_LINUX = builtin.os.tag == .linux;

pub const TARGET_NAME: []const u8 = if (IS_LINUX)
    "linux-x86_64-gnu"
else
    "windows-x86_64-msvc";

pub const TARGET_TRIPLE: []const u8 = if (IS_LINUX)
    "x86_64-unknown-linux-gnu"
else
    "x86_64-pc-windows-msvc";

pub const LLVM_DATALAYOUT: []const u8 = if (IS_LINUX)
    "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
else
    "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128";

pub const VK_CALLCONV: std.builtin.CallingConvention = if (IS_WINDOWS) .winapi else .c;

const Win32 = struct {
    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?DynLibHandle;
    extern "kernel32" fn GetProcAddress(hModule: DynLibHandle, lpProcName: [*:0]const u8) callconv(.winapi) ?SymbolPtr;
    extern "kernel32" fn FreeLibrary(hLibModule: DynLibHandle) callconv(.winapi) c_int;
    extern "kernel32" fn SetEnvironmentVariableW(lpName: [*:0]const u16, lpValue: ?[*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn WriteFile(
        hFile: *anyopaque,
        lpBuffer: [*]const u8,
        nNumberOfBytesToWrite: u32,
        lpNumberOfBytesWritten: ?*u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) c_int;
};

const Posix = struct {
    const RTLD_NOW: c_int = 2;
    const RTLD_LOCAL: c_int = 0;
    extern "c" fn dlopen(filename: [*:0]const u8, flags: c_int) callconv(.c) ?DynLibHandle;
    extern "c" fn dlsym(handle: DynLibHandle, symbol: [*:0]const u8) callconv(.c) ?SymbolPtr;
    extern "c" fn dlclose(handle: DynLibHandle) callconv(.c) c_int;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) callconv(.c) c_int;
};

pub fn openLibrary(allocator: std.mem.Allocator, path: []const u8) ?DynLibHandle {
    if (comptime IS_WINDOWS) {
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return null;
        defer allocator.free(wpath);
        return Win32.LoadLibraryW(wpath);
    } else {
        const cpath = allocator.dupeZ(u8, path) catch return null;
        defer allocator.free(cpath);
        return Posix.dlopen(cpath.ptr, Posix.RTLD_NOW | Posix.RTLD_LOCAL);
    }
}

pub fn lookupSymbol(handle: DynLibHandle, symbol: [*:0]const u8) ?SymbolPtr {
    if (comptime IS_WINDOWS) {
        return Win32.GetProcAddress(handle, symbol);
    } else {
        return Posix.dlsym(handle, symbol);
    }
}

pub fn closeLibrary(handle: DynLibHandle) void {
    if (comptime IS_WINDOWS) {
        _ = Win32.FreeLibrary(handle);
    } else {
        _ = Posix.dlclose(handle);
    }
}

pub fn setEnv(allocator: std.mem.Allocator, name: []const u8, value: []const u8) void {
    if (comptime IS_WINDOWS) {
        const wname = std.unicode.utf8ToUtf16LeAllocZ(allocator, name) catch return;
        defer allocator.free(wname);
        const wval = std.unicode.utf8ToUtf16LeAllocZ(allocator, value) catch return;
        defer allocator.free(wval);
        _ = Win32.SetEnvironmentVariableW(wname, wval);
    } else {
        const cname = allocator.dupeZ(u8, name) catch return;
        defer allocator.free(cname);
        const cval = allocator.dupeZ(u8, value) catch return;
        defer allocator.free(cval);
        _ = Posix.setenv(cname.ptr, cval.ptr, 1);
    }
}

pub fn monotonicTicks() i64 {
    if (comptime IS_WINDOWS) {
        var v: i64 = 0;
        _ = Win32.QueryPerformanceCounter(&v);
        return v;
    } else if (comptime IS_LINUX) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
    } else {
        return 0;
    }
}

pub fn ticksPerSecond() i64 {
    if (comptime IS_WINDOWS) {
        var f: i64 = 1;
        _ = Win32.QueryPerformanceFrequency(&f);
        return if (f > 0) f else 1;
    } else {
        return 1_000_000_000;
    }
}

pub fn currentProcessId() u32 {
    if (comptime IS_WINDOWS) {
        return Win32.GetCurrentProcessId();
    } else if (comptime IS_LINUX) {
        return @intCast(@max(0, std.os.linux.getpid()));
    } else {
        return 0;
    }
}

pub fn currentThreadId() u32 {
    if (comptime IS_WINDOWS) {
        return Win32.GetCurrentThreadId();
    } else if (comptime IS_LINUX) {
        return @intCast(@max(0, std.os.linux.gettid()));
    } else {
        return 0;
    }
}

/// Write UTF-8 console output bytes directly to OS stdout (level==0) or stderr (level!=0)
/// using only kernel32.dll / Linux syscall (zero extra runtime DLL dependencies).
pub fn writeConsole(level: i32, bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (comptime IS_WINDOWS) {
        const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
        const STD_ERROR_HANDLE: u32 = @bitCast(@as(i32, -12));
        const h = Win32.GetStdHandle(if (level == 0) STD_OUTPUT_HANDLE else STD_ERROR_HANDLE) orelse return;
        var off: usize = 0;
        while (off < bytes.len) {
            const chunk: u32 = @intCast(@min(bytes.len - off, 65536));
            var written: u32 = 0;
            if (Win32.WriteFile(h, bytes.ptr + off, chunk, &written, null) == 0) break;
            if (written == 0) break;
            off += written;
        }
    } else if (comptime IS_LINUX) {
        const fd: i32 = if (level == 0) 1 else 2;
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = std.os.linux.write(fd, bytes.ptr + off, bytes.len - off);
            if (@as(isize, @bitCast(rc)) <= 0) break;
            off += rc;
        }
    }
}
