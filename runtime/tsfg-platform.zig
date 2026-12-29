// SPDX-License-Identifier: MIT
//! Cross-Platform OS Abstraction Layer for tsfg Runtime (Windows, Linux, macOS, iOS, Android, Wasm).
//! Provides dynamic library loading, environment configuration, monotonic high-resolution clock,
//! process/thread identity, and target ABI constants without external dependencies.
const std = @import("std");
const builtin = @import("builtin");
const web_host = @import("web-host.zig");

pub const DynLibHandle = *anyopaque;
pub const SymbolPtr = *const anyopaque;

pub const IS_WASM = (builtin.target.cpu.arch == .wasm32);
pub const IS_AARCH64 = (builtin.target.cpu.arch == .aarch64);
pub const IS_SHARED_WASM = web_host.IS_SHARED_WASM;
pub const IS_WINDOWS = !IS_WASM and builtin.target.os.tag == .windows;
pub const IS_LINUX = !IS_WASM and builtin.target.os.tag == .linux;
pub const IS_MACOS = !IS_WASM and builtin.target.os.tag == .macos;
pub const IS_IOS = !IS_WASM and builtin.target.os.tag == .ios;
pub const IS_IOS_SIMULATOR = IS_IOS and builtin.target.abi == .simulator;
pub const IS_DARWIN = IS_MACOS or IS_IOS;
pub const IS_ANDROID = IS_LINUX and builtin.target.abi.isAndroid();
pub const IS_OHOS = IS_LINUX and builtin.target.abi.isOpenHarmony();
pub const IS_POSIX = !IS_WINDOWS and !IS_WASM;

/// Dynamic native library loading (`dlopen` / `LoadLibrary`) policy.
/// Disabled on WebAssembly (`wasm32`) and iOS (`ios-arm64` / `ios-arm64-sim`) for
/// sandbox and App Store zero-JIT / zero-dynamic-unsigned-code compliance.
pub const DYNAMIC_NATIVE_CODE_ALLOWED: bool = !IS_WASM and !IS_IOS;

pub const DYNAMIC_NATIVE_CODE_DENIED_MSG: []const u8 =
    "dynamic native library loading is disabled on this platform (use static AOT + .tpak)";

pub fn isDynamicNativeCodeAllowedFor(is_wasm: bool, is_ios: bool) bool {
    return !is_wasm and !is_ios;
}

pub fn isDynamicNativeCodeAllowed() bool {
    return DYNAMIC_NATIVE_CODE_ALLOWED;
}

pub const TARGET_NAME: []const u8 = if (IS_WASM)
    "wasm32-web"
else if (IS_WINDOWS)
    (if (IS_AARCH64) "windows-aarch64-msvc" else "windows-x86_64-msvc")
else if (IS_MACOS)
    (if (IS_AARCH64) "macos-arm64" else "macos-x86_64")
else if (IS_IOS_SIMULATOR)
    "ios-arm64-sim"
else if (IS_IOS)
    "ios-arm64"
else if (IS_ANDROID)
    (if (IS_AARCH64) "android-arm64" else "android-x86_64")
else if (IS_OHOS)
    "ohos-arm64"
else if (IS_LINUX)
    (if (IS_AARCH64)
        (if (builtin.target.abi.isMusl()) "linux-aarch64-musl" else "linux-aarch64-gnu")
    else if (builtin.target.abi.isMusl())
        "linux-x86_64-musl"
    else
        "linux-x86_64-gnu")
else
    "unknown-posix";

pub const TARGET_TRIPLE: []const u8 = if (IS_WASM)
    "wasm32-unknown-unknown"
else if (IS_WINDOWS)
    (if (IS_AARCH64) "aarch64-pc-windows-msvc" else "x86_64-pc-windows-msvc")
else if (IS_MACOS)
    (if (IS_AARCH64) "aarch64-apple-macosx13.0.0" else "x86_64-apple-darwin")
else if (IS_IOS_SIMULATOR)
    "aarch64-apple-ios16.0-simulator"
else if (IS_IOS)
    "aarch64-apple-ios16.0"
else if (IS_ANDROID)
    (if (IS_AARCH64) "aarch64-linux-android24" else "x86_64-linux-android24")
else if (IS_OHOS)
    "aarch64-linux-ohos"
else if (IS_LINUX)
    (if (IS_AARCH64)
        (if (builtin.target.abi.isMusl()) "aarch64-unknown-linux-musl" else "aarch64-unknown-linux-gnu")
    else if (builtin.target.abi.isMusl())
        "x86_64-unknown-linux-musl"
    else
        "x86_64-unknown-linux-gnu")
else
    "unknown-unknown-unknown";

pub const LLVM_DATALAYOUT: []const u8 = if (IS_WASM)
    "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
else if (IS_AARCH64)
    (if (IS_DARWIN)
        "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
    else
        "e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32")
else if (IS_LINUX)
    "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
else
    "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128";

pub const VK_CALLCONV: std.lang.CallingConvention = if (IS_WINDOWS) .winapi else .c;

const Win32 = if (!IS_WASM and IS_WINDOWS) struct {
    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?DynLibHandle;
    extern "kernel32" fn GetProcAddress(hModule: DynLibHandle, lpProcName: [*:0]const u8) callconv(.winapi) ?SymbolPtr;
    extern "kernel32" fn FreeLibrary(hLibModule: DynLibHandle) callconv(.winapi) c_int;
    extern "kernel32" fn SetEnvironmentVariableW(lpName: [*:0]const u16, lpValue: ?[*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: ?[*]u16, nSize: u32) callconv(.winapi) u32;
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
} else struct {};

const PosixDynLib = if (DYNAMIC_NATIVE_CODE_ALLOWED and !IS_WINDOWS) struct {
    const RTLD_NOW: c_int = 2;
    // Darwin <dlfcn.h> defines RTLD_LOCAL as 0x4 (0 defaults to RTLD_GLOBAL on macOS).
    const RTLD_LOCAL: c_int = if (IS_DARWIN) 4 else 0;
    extern "c" fn dlopen(filename: [*:0]const u8, flags: c_int) callconv(.c) ?DynLibHandle;
    extern "c" fn dlsym(handle: DynLibHandle, symbol: [*:0]const u8) callconv(.c) ?SymbolPtr;
    extern "c" fn dlclose(handle: DynLibHandle) callconv(.c) c_int;
} else struct {};

const Posix = if (!IS_WASM and !IS_WINDOWS) struct {
    const CLOCK_MONOTONIC: c_int = if (IS_DARWIN) 6 else 1;
    const Timespec = extern struct {
        tv_sec: i64,
        tv_nsec: i64,
    };
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) callconv(.c) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) callconv(.c) c_int;
    extern "c" fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]const u8;
    extern "c" fn getpid() callconv(.c) c_int;
    extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) callconv(.c) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) callconv(.c) isize;
} else struct {};

const Darwin = if (IS_DARWIN) struct {
    extern "c" fn pthread_threadid_np(thread: ?*anyopaque, thread_id: *u64) callconv(.c) c_int;
} else struct {};

/// Portable 64-bit atomic counter:
/// - On 64-bit targets: zero-overhead direct `std.atomic.Value(u64)`.
/// - On 32-bit targets (wasm32): 32-bit atomic spinlock-guarded `u64` avoiding Zig's `<= @bitSizeOf(usize)` `@atomicLoad` cap.
pub const AtomicU64 = if (@sizeOf(usize) >= 8)
    std.atomic.Value(u64)
else
    struct {
        lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        val: u64 = 0,

        pub fn init(v: u64) @This() {
            return .{ .val = v };
        }

        inline fn acquireLock(self: *const @This()) void {
            const mu: *std.atomic.Value(u32) = @constCast(&self.lock);
            while (mu.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
        }

        inline fn releaseLock(self: *const @This()) void {
            const mu: *std.atomic.Value(u32) = @constCast(&self.lock);
            mu.store(0, .release);
        }

        pub fn load(self: *const @This(), _: std.lang.AtomicOrder) u64 {
            self.acquireLock();
            defer self.releaseLock();
            return self.val;
        }

        pub fn store(self: *@This(), v: u64, _: std.lang.AtomicOrder) void {
            self.acquireLock();
            defer self.releaseLock();
            self.val = v;
        }

        pub fn fetchAdd(self: *@This(), delta: u64, _: std.lang.AtomicOrder) u64 {
            self.acquireLock();
            defer self.releaseLock();
            const prev = self.val;
            self.val +%= delta;
            return prev;
        }

        pub fn fetchSub(self: *@This(), delta: u64, _: std.lang.AtomicOrder) u64 {
            self.acquireLock();
            defer self.releaseLock();
            const prev = self.val;
            self.val -%= delta;
            return prev;
        }
    };

pub fn openLibrary(allocator: std.mem.Allocator, path: []const u8) ?DynLibHandle {
    if (comptime !DYNAMIC_NATIVE_CODE_ALLOWED) {
        return null;
    } else if (comptime IS_WINDOWS) {
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return null;
        defer allocator.free(wpath);
        return Win32.LoadLibraryW(wpath);
    } else {
        const cpath = allocator.dupeSentinel(u8, path, 0) catch return null;
        defer allocator.free(cpath);
        return PosixDynLib.dlopen(cpath.ptr, PosixDynLib.RTLD_NOW | PosixDynLib.RTLD_LOCAL);
    }
}

pub fn lookupSymbol(handle: DynLibHandle, symbol: [*:0]const u8) ?SymbolPtr {
    if (comptime !DYNAMIC_NATIVE_CODE_ALLOWED) {
        return null;
    } else if (comptime IS_WINDOWS) {
        return Win32.GetProcAddress(handle, symbol);
    } else {
        return PosixDynLib.dlsym(handle, symbol);
    }
}

pub fn closeLibrary(handle: DynLibHandle) void {
    if (comptime !DYNAMIC_NATIVE_CODE_ALLOWED) {
        return;
    } else if (comptime IS_WINDOWS) {
        _ = Win32.FreeLibrary(handle);
    } else {
        _ = PosixDynLib.dlclose(handle);
    }
}

pub fn setEnv(allocator: std.mem.Allocator, name: []const u8, value: []const u8) void {
    if (comptime IS_WASM) {
        return;
    } else if (comptime IS_WINDOWS) {
        const wname = std.unicode.utf8ToUtf16LeAllocZ(allocator, name) catch return;
        defer allocator.free(wname);
        const wval = std.unicode.utf8ToUtf16LeAllocZ(allocator, value) catch return;
        defer allocator.free(wval);
        _ = Win32.SetEnvironmentVariableW(wname, wval);
    } else {
        const cname = allocator.dupeSentinel(u8, name, 0) catch return;
        defer allocator.free(cname);
        const cval = allocator.dupeSentinel(u8, value, 0) catch return;
        defer allocator.free(cval);
        _ = Posix.setenv(cname.ptr, cval.ptr, 1);
    }
}

pub fn unsetEnv(allocator: std.mem.Allocator, name: []const u8) void {
    if (comptime IS_WASM) {
        return;
    } else if (comptime IS_WINDOWS) {
        const wname = std.unicode.utf8ToUtf16LeAllocZ(allocator, name) catch return;
        defer allocator.free(wname);
        _ = Win32.SetEnvironmentVariableW(wname, null);
    } else {
        const cname = allocator.dupeSentinel(u8, name, 0) catch return;
        defer allocator.free(cname);
        _ = Posix.unsetenv(cname.ptr);
    }
}

/// Read an environment variable into `out_buf` without allocating.
/// Returns `null` if unset, empty, or if `name` / value exceeds buffer capacity.
pub fn getEnvBuf(name: []const u8, out_buf: []u8) ?[]const u8 {
    if (name.len == 0 or out_buf.len == 0) return null;
    if (comptime IS_WASM) {
        return null;
    } else if (comptime IS_WINDOWS) {
        if (name.len >= 128) return null;
        var wname: [128:0]u16 = undefined;
        const wn_len = std.unicode.utf8ToUtf16Le(&wname, name) catch return null;
        wname[wn_len] = 0;
        var wval: [256]u16 = undefined;
        const got = Win32.GetEnvironmentVariableW(@ptrCast(&wname), &wval, @intCast(wval.len));
        if (got == 0 or got >= wval.len) return null;
        const utf8_len = std.unicode.utf16LeToUtf8(out_buf, wval[0..got]) catch return null;
        return out_buf[0..utf8_len];
    } else {
        if (name.len >= 128) return null;
        var cname: [128:0]u8 = undefined;
        @memcpy(cname[0..name.len], name);
        cname[name.len] = 0;
        const ptr = Posix.getenv(@ptrCast(&cname)) orelse return null;
        const slice = std.mem.span(ptr);
        if (slice.len == 0 or slice.len > out_buf.len) return null;
        @memcpy(out_buf[0..slice.len], slice);
        return out_buf[0..slice.len];
    }
}

/// Hardware CPUID + OS XGETBV YMM state probe for x86-64 ISA dispatch (`x86-64-v2` vs `AVX2`).
pub const X86Features = struct {
    max_cpuid_leaf: u32 = 0,
    osxsave: bool = false,
    avx: bool = false,
    os_ymm_state: bool = false,
    avx2: bool = false,

    pub fn supportsAvx2(self: X86Features) bool {
        return self.max_cpuid_leaf >= 7 and self.osxsave and self.avx and self.os_ymm_state and self.avx2;
    }
};

const X86Probe = if (!IS_WASM and builtin.target.cpu.arch == .x86_64) struct {
    fn x86Cpuid(leaf: u32, subleaf: u32) struct { eax: u32, ebx: u32, ecx: u32, edx: u32 } {
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile ("cpuid"
            : [eax] "={eax}" (eax),
              [ebx] "={ebx}" (ebx),
              [ecx] "={ecx}" (ecx),
              [edx] "={edx}" (edx),
            : [leaf] "{eax}" (leaf),
              [subleaf] "{ecx}" (subleaf),
        );
        return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
    }

    fn x86Xgetbv(xcr: u32) u64 {
        var eax: u32 = undefined;
        var edx: u32 = undefined;
        // Raw encoding of `xgetbv` (`0F 01 D0`) so `-mcpu=x86_64_v2` builds cleanly without `+xsave`;
        // callers strictly guard invocation with `CPUID.1:ECX.OSXSAVE[bit 27] == 1`.
        asm volatile (".byte 0x0f, 0x01, 0xd0"
            : [eax] "={eax}" (eax),
              [edx] "={edx}" (edx),
            : [ecx] "{ecx}" (xcr),
        );
        return (@as(u64, edx) << 32) | @as(u64, eax);
    }
} else struct {};

pub fn probeX86Features() X86Features {
    if (comptime IS_WASM or builtin.target.cpu.arch != .x86_64) {
        return .{};
    }
    const leaf0 = X86Probe.x86Cpuid(0, 0);
    var feats = X86Features{ .max_cpuid_leaf = leaf0.eax };
    if (leaf0.eax < 1) return feats;

    const leaf1 = X86Probe.x86Cpuid(1, 0);
    feats.osxsave = (leaf1.ecx & (@as(u32, 1) << 27)) != 0;
    feats.avx = (leaf1.ecx & (@as(u32, 1) << 28)) != 0;

    if (feats.osxsave) {
        const xcr0 = X86Probe.x86Xgetbv(0);
        // XCR0 bits 1 (XMM/SSE) and 2 (YMM/AVX) MUST both be enabled by the OS kernel.
        feats.os_ymm_state = (xcr0 & 0x06) == 0x06;
    }

    if (leaf0.eax >= 7) {
        const leaf7 = X86Probe.x86Cpuid(7, 0);
        feats.avx2 = (leaf7.ebx & (@as(u32, 1) << 5)) != 0;
    }
    return feats;
}

pub fn monotonicTicks() i64 {
    if (comptime IS_WASM) {
        return web_host.monotonicNowNs();
    } else if (comptime IS_WINDOWS) {
        var v: i64 = 0;
        _ = Win32.QueryPerformanceCounter(&v);
        return v;
    } else if (comptime IS_LINUX) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
    } else {
        var ts: Posix.Timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
        _ = Posix.clock_gettime(Posix.CLOCK_MONOTONIC, &ts);
        return ts.tv_sec * 1_000_000_000 + ts.tv_nsec;
    }
}

pub fn ticksPerSecond() i64 {
    if (comptime IS_WASM) {
        return 1_000_000_000;
    } else if (comptime IS_WINDOWS) {
        var f: i64 = 1;
        _ = Win32.QueryPerformanceFrequency(&f);
        return if (f > 0) f else 1;
    } else {
        return 1_000_000_000;
    }
}

pub fn currentProcessId() u32 {
    if (comptime IS_WASM) {
        return 1;
    } else if (comptime IS_WINDOWS) {
        return Win32.GetCurrentProcessId();
    } else if (comptime IS_LINUX) {
        return @intCast(@max(0, std.os.linux.getpid()));
    } else {
        return @intCast(@max(0, Posix.getpid()));
    }
}

pub fn currentThreadId() u32 {
    if (comptime IS_SHARED_WASM) {
        const pool = @import("ecs/work-stealing-pool.zig");
        return @as(u32, @truncate(pool.currentWorkerId() +% 1));
    } else if (comptime IS_WASM) {
        return 1;
    } else if (comptime IS_WINDOWS) {
        return Win32.GetCurrentThreadId();
    } else if (comptime IS_LINUX) {
        return @intCast(@max(0, std.os.linux.gettid()));
    } else if (comptime IS_DARWIN) {
        var tid: u64 = 0;
        if (Darwin.pthread_threadid_np(null, &tid) == 0) {
            return @truncate(tid);
        }
        return @intCast(@max(0, Posix.getpid()));
    } else {
        return @intCast(@max(0, Posix.getpid()));
    }
}

pub fn fillEntropy(buf: []u8) bool {
    if (comptime IS_WASM) {
        return web_host.fillEntropy(buf);
    }
    if (buf.len == 0) return true;
    @memset(buf, 0);
    return false;
}

pub fn notifyTrap(trap_code: i32, msg: []const u8) void {
    if (comptime IS_WASM) {
        web_host.onTrap(trap_code, msg);
    }
}

/// Write UTF-8 console output bytes directly to OS stdout (level==0) or stderr (level!=0)
/// using only kernel32.dll / Linux syscall / POSIX write / `tsfg_host.log_write`.
pub fn writeConsole(level: i32, bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (comptime IS_WASM) {
        web_host.logWrite(level, bytes);
    } else if (comptime IS_WINDOWS) {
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
    } else {
        const fd: c_int = if (level == 0) 1 else 2;
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = Posix.write(fd, bytes.ptr + off, bytes.len - off);
            if (rc <= 0) break;
            off += @intCast(rc);
        }
    }
}

test "platform dynamic native code policy and target metadata" {
    try std.testing.expect(isDynamicNativeCodeAllowedFor(false, false));
    try std.testing.expect(!isDynamicNativeCodeAllowedFor(true, false));
    try std.testing.expect(!isDynamicNativeCodeAllowedFor(false, true));
    try std.testing.expect(!isDynamicNativeCodeAllowedFor(true, true));
    try std.testing.expectEqual(DYNAMIC_NATIVE_CODE_ALLOWED, isDynamicNativeCodeAllowed());
    try std.testing.expectEqual(!IS_WASM and !IS_IOS, DYNAMIC_NATIVE_CODE_ALLOWED);
    try std.testing.expect(TARGET_NAME.len > 0);
    try std.testing.expect(TARGET_TRIPLE.len > 0);
    try std.testing.expect(LLVM_DATALAYOUT.len > 0);
    if (comptime IS_AARCH64 and IS_LINUX and !IS_ANDROID and !IS_OHOS and !builtin.target.abi.isMusl()) {
        try std.testing.expectEqualStrings("aarch64-unknown-linux-gnu", TARGET_TRIPLE);
        try std.testing.expectEqualStrings("e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32", LLVM_DATALAYOUT);
    } else if (comptime IS_AARCH64 and IS_LINUX and builtin.target.abi.isMusl()) {
        try std.testing.expectEqualStrings("linux-aarch64-musl", TARGET_NAME);
        try std.testing.expectEqualStrings("aarch64-unknown-linux-musl", TARGET_TRIPLE);
        try std.testing.expectEqualStrings("e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32", LLVM_DATALAYOUT);
    }
}
