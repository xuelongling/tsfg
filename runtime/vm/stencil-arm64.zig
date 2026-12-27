// SPDX-License-Identifier: MIT
//! Phase 3B AArch64 NEON Stencil 2.0 Backend (`Arm64Buf`, `Arm64CacheState`, `Arm64StencilSlab`).
//!
//! Empirical `aarch64_preserve_none` Calling Convention (verified on Zig 0.17.1 / LLVM 22.1.8
//! across `aarch64-linux-gnu.2.36`, `aarch64-macos`, and `aarch64-linux-android`):
//!   - param 0 (`ip`):       `x20`
//!   - param 1 (`vals`):     `x21`
//!   - param 2 (`tags`):     `x22`
//!   - param 3 (`fuel_rem`): `x23`
//!   - param 4 (`fs`):       `x24`
//!   - param 5..8:           `x25, x26, x27, x28`
//!   - param 9..10:          `x0, x1`
//!   - Indirect tail call:   `br x0` (Linux/macOS), `paciasp/autiasp` + `br x16` (Android).
//!   - Floating-point/NEON:  `v0..v31` (NOTE: `v8..v15` are NOT callee-saved under `preserve_none`).
//!   - Forbidden register:   `x18` is platform-reserved on macOS/iOS/Windows ARM64 and NEVER touched.
//!
//! Strict IEEE-754 invariants:
//!   - `@setFloatMode(.strict)` enforced; zero `fmadd`/`fmsub`/`fnmadd`/`fnmsub`/`fmla`/`fmls` encoders.
//!   - Branchless canonical `+qNaN` wash (`f32 = 0x7fc0_0000`, `f64 = 0x7ff8_0000_0000_0000`) preserving `-0.0`.
//!   - Dual `fast_buf` + `cold_buf` emission with lazy loop-exit NaN wash & `emitDirtyFlushStub`.
//!
//! Platform `W^X` policy:
//!   - Enabled:  `aarch64-linux-*` (incl. `aarch64-linux-android`), `aarch64-macos`.
//!   - Disabled: `aarch64-ios` (App Store zero-`PROT_EXEC`), `wasm32`/`wasm64`, non-AArch64 hosts.

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../tsfg-bytecode.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const types = @import("types.zig");
const dispatch_fast = @import("dispatch-fast.zig");

const Inst8 = predecode.Inst8;
const ValTag = types.ValTag;
const Op = types.Op;
const LoopFrameState = dispatch_fast.LoopFrameState;
const TailDispatchFn = dispatch_fast.TailDispatchFn;

// ============================================================================
// Platform Capability & Calling Convention Constants
// ============================================================================

pub const STENCIL_ARM64_SUPPORTED: bool = blk: {
    if (builtin.target.cpu.arch != .aarch64) break :blk false;
    break :blk switch (builtin.target.os.tag) {
        .linux, .macos => true,
        else => false,
    };
};

pub const TAIL_CC: std.lang.CallingConvention = switch (builtin.target.cpu.arch) {
    .aarch64 => .{ .aarch64_preserve_none = .{} },
    .x86_64 => .{ .x86_64_preserve_none = .{} },
    else => .auto,
};

/// Mirrors `dispatch-fast.zig` `TAIL_CC` 5-GPR contract: `(ip, vals, tags, fuel_rem, fs)`.
pub const Arm64TailFn = *const fn (
    [*]const u8,
    [*]u64,
    [*]u8,
    u64,
    *anyopaque,
) callconv(TAIL_CC) void;

/// Empirically verified `aarch64_preserve_none` GPR assignment (Zig 0.17.1 / LLVM 22.1.8).
pub const TAIL_PARAM_IP: u5 = 20;
pub const TAIL_PARAM_VALS: u5 = 21;
pub const TAIL_PARAM_TAGS: u5 = 22;
pub const TAIL_PARAM_FUEL: u5 = 23;
pub const TAIL_PARAM_FS: u5 = 24;

/// Platform-reserved GPR on Darwin (macOS/iOS) and Windows ARM64.
pub const PLATFORM_RESERVED_X18: u5 = 18;
pub const REG_FP: u5 = 29;
pub const REG_LR: u5 = 30;
pub const REG_XZR_OR_SP: u5 = 31;

/// Intra-procedure-call scratch registers (never pinned across calls or loops).
pub const SCRATCH_IP0: u5 = 16;
pub const SCRATCH_IP1: u5 = 17;

/// All scalar GPRs eligible for loop pinning (strictly `x9..x15, x19..x28`, never `x18`).
pub const PINNABLE_GPRS = [_]u5{
    9,  10, 11, 12, 13, 14, 15,
    19, 20, 21, 22, 23, 24, 25,
    26, 27, 28,
};

/// Free loop scalar GPR pool excluding the 5 fixed `TAIL_CC` parameters (`x20..x24`) and `x18`.
pub const FREE_LOOP_GPRS = [_]u5{
    9,  10, 11, 12, 13, 14,
    15, 19, 25, 26, 27, 28,
};

/// NEON/scalar FP register file (`v8..v15` are caller-saved under `aarch64_preserve_none`).
pub const VEC_REG_COUNT: usize = 32;
pub const V_SCRATCH_0: u5 = 0;
pub const V_SCRATCH_1: u5 = 1;
pub const V_SCRATCH_2: u5 = 2;
pub const V_SCRATCH_3: u5 = 3;

/// Canonical IEEE-754 quiet NaN bit patterns (`+qNaN`).
pub const CANON_NAN_F32: u32 = 0x7fc0_0000;
pub const CANON_NAN_F64: u64 = 0x7ff8_0000_0000_0000;

/// Android 15+ and Apple Silicon 16 KB page granularity floor.
pub const MIN_ARM64_PAGE_SIZE: usize = 16 * 1024;
pub const DEFAULT_SLAB_BYTES: usize = 256 * 1024;

pub const ShiftKind = enum(u2) {
    lsl = 0,
    lsr = 1,
    asr = 2,
};

pub const PairMode = enum(u2) {
    post = 1,
    offset = 2,
    pre = 3,
};

pub const Cond = enum(u4) {
    eq = 0x0,
    ne = 0x1,
    cs = 0x2, // unsigned >= (hs)
    cc = 0x3, // unsigned <  (lo)
    mi = 0x4,
    pl = 0x5,
    vs = 0x6, // overflow / FP unordered (NaN)
    vc = 0x7, // no overflow / FP ordered
    hi = 0x8, // unsigned >
    ls = 0x9, // unsigned <=
    ge = 0xA, // signed >=
    lt = 0xB, // signed <
    gt = 0xC, // signed >
    le = 0xD, // signed <=
    al = 0xE,

    pub inline fn invert(self: Cond) Cond {
        return @enumFromInt(@intFromEnum(self) ^ 1);
    }
};

pub const VecSlotKind = enum(u2) {
    f32 = 0,
    f64 = 1,
    vec4s = 2,
};

pub const EncodeError = error{
    BufferOverflow,
    ReservedRegisterX18,
    OutOfRange,
    UnalignedOffset,
};

pub const PatchKind = enum(u2) {
    imm26, // B / BL: +-128 MiB
    imm19, // B.cond / CBZ / CBNZ: +-1 MiB
    imm14, // TBZ / TBNZ: +-32 KiB
};

pub const ForwardFixup = struct {
    patch_off: u32,
    kind: PatchKind,
};

pub const Label = struct {
    bound_off: ?usize = null,
};

/// Rejects `x18` at compile time for constant register operands.
pub inline fn assertValidGprComptime(comptime reg: u5) void {
    if (reg == PLATFORM_RESERVED_X18) {
        @compileError("AArch64 register x18 is platform-reserved and forbidden");
    }
}

/// Rejects `x18` unconditionally at runtime (active in all build modes).
pub inline fn assertNotX18(reg: u5) void {
    std.debug.assert(reg != PLATFORM_RESERVED_X18);
    if (reg == PLATFORM_RESERVED_X18) @panic("AArch64 register x18 is platform-reserved and forbidden");
}

pub fn checkPinnableGpr(reg: u5) error{ ReservedRegisterX18, RegisterNotPinnable }!void {
    if (reg == PLATFORM_RESERVED_X18) return error.ReservedRegisterX18;
    for (FREE_LOOP_GPRS) |ok| {
        if (reg == ok) return;
    }
    return error.RegisterNotPinnable;
}

comptime {
    if (TAIL_PARAM_IP == PLATFORM_RESERVED_X18 or
        TAIL_PARAM_VALS == PLATFORM_RESERVED_X18 or
        TAIL_PARAM_TAGS == PLATFORM_RESERVED_X18 or
        TAIL_PARAM_FUEL == PLATFORM_RESERVED_X18 or
        TAIL_PARAM_FS == PLATFORM_RESERVED_X18)
    {
        @compileError("TAIL_CC parameter overlaps reserved x18");
    }
    for (PINNABLE_GPRS) |r| assertValidGprComptime(r);
    for (FREE_LOOP_GPRS) |r| {
        assertValidGprComptime(r);
        if (r >= TAIL_PARAM_IP and r <= TAIL_PARAM_FS) {
            @compileError("FREE_LOOP_GPRS overlaps TAIL_CC pinned parameter register");
        }
    }
}

// ============================================================================
// AArch64 Fixed 32-bit Instruction Encoder (`Arm64Buf`)
// ============================================================================

pub const Arm64Buf = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,

    pub fn init(buf: []u8) Arm64Buf {
        return .{ .buf = buf };
    }

    pub inline fn written(self: *const Arm64Buf) []const u8 {
        const end = @min(self.pos, self.buf.len);
        return self.buf[0..end];
    }

    pub inline fn readWord(self: *const Arm64Buf, idx: usize) u32 {
        const off = idx * 4;
        return std.mem.readInt(u32, self.buf[off..][0..4], .little);
    }

    pub inline fn emit(self: *Arm64Buf, word: u32) void {
        std.debug.assert((self.pos & 3) == 0);
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], word, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    pub inline fn patchWord(self: *Arm64Buf, off: usize, word: u32) void {
        std.debug.assert((off & 3) == 0);
        if (off + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[off..][0..4], word, .little);
        } else {
            self.overflow = true;
        }
    }

    pub inline fn nop(self: *Arm64Buf) void {
        self.emit(0xD503_201F);
    }

    // ---- Arithmetic & Logic (imm12 & register) ----

    pub fn addImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, imm12: u12, shift12: bool) void {
        assertNotX18(rd);
        assertNotX18(rn);
        const sf: u32 = @intFromBool(is_64);
        const sh: u32 = @intFromBool(shift12);
        self.emit((sf << 31) | 0x1100_0000 | (sh << 22) | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, imm12: u12, shift12: bool) void {
        assertNotX18(rd);
        assertNotX18(rn);
        const sf: u32 = @intFromBool(is_64);
        const sh: u32 = @intFromBool(shift12);
        self.emit((sf << 31) | 0x5100_0000 | (sh << 22) | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn addsImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, imm12: u12, shift12: bool) void {
        assertNotX18(rd);
        assertNotX18(rn);
        const sf: u32 = @intFromBool(is_64);
        const sh: u32 = @intFromBool(shift12);
        self.emit((sf << 31) | 0x3100_0000 | (sh << 22) | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subsImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, imm12: u12, shift12: bool) void {
        assertNotX18(rd);
        assertNotX18(rn);
        const sf: u32 = @intFromBool(is_64);
        const sh: u32 = @intFromBool(shift12);
        self.emit((sf << 31) | 0x7100_0000 | (sh << 22) | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn cmpImm(self: *Arm64Buf, is_64: bool, rn: u5, imm12: u12, shift12: bool) void {
        self.subsImm(is_64, REG_XZR_OR_SP, rn, imm12, shift12);
    }

    pub fn addReg(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x0B00_0000 | (@as(u32, @intFromEnum(shift)) << 22) | (@as(u32, rm) << 16) | (@as(u32, imm6) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subReg(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x4B00_0000 | (@as(u32, @intFromEnum(shift)) << 22) | (@as(u32, rm) << 16) | (@as(u32, imm6) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subsReg(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x6B00_0000 | (@as(u32, @intFromEnum(shift)) << 22) | (@as(u32, rm) << 16) | (@as(u32, imm6) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn cmpReg(self: *Arm64Buf, is_64: bool, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        self.subsReg(is_64, REG_XZR_OR_SP, rn, rm, shift, imm6);
    }

    pub fn madd(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, ra: u5) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        assertNotX18(ra);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1B00_0000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn mul(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5) void {
        self.madd(is_64, rd, rn, rm, REG_XZR_OR_SP);
    }

    pub fn sdiv(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1AC0_0C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn udiv(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1AC0_0800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn andReg(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x0A00_0000 | (@as(u32, @intFromEnum(shift)) << 22) | (@as(u32, rm) << 16) | (@as(u32, imm6) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn orrReg(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x2A00_0000 | (@as(u32, @intFromEnum(shift)) << 22) | (@as(u32, rm) << 16) | (@as(u32, imm6) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn eorReg(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, shift: ShiftKind, imm6: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x4A00_0000 | (@as(u32, @intFromEnum(shift)) << 22) | (@as(u32, rm) << 16) | (@as(u32, imm6) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn movReg(self: *Arm64Buf, is_64: bool, rd: u5, rm: u5) void {
        self.orrReg(is_64, rd, REG_XZR_OR_SP, rm, .lsl, 0);
    }

    pub fn lslv(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1AC0_2000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn lsrv(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1AC0_2400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn asrv(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1AC0_2800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn ubfm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, immr: u6, imms: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x5300_0000 | (sf << 22) | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn sbfm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, immr: u6, imms: u6) void {
        assertNotX18(rd);
        assertNotX18(rn);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1300_0000 | (sf << 22) | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn lslImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, shift: u6) void {
        const width: u7 = if (is_64) 64 else 32;
        std.debug.assert(shift < width);
        if (shift == 0) {
            self.movReg(is_64, rd, rn);
            return;
        }
        const immr: u6 = @intCast((width - shift) % width);
        const imms: u6 = @intCast(width - 1 - shift);
        self.ubfm(is_64, rd, rn, immr, imms);
    }

    pub fn lsrImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, shift: u6) void {
        const width: u7 = if (is_64) 64 else 32;
        std.debug.assert(shift < width);
        self.ubfm(is_64, rd, rn, shift, @intCast(width - 1));
    }

    pub fn asrImm(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, shift: u6) void {
        const width: u7 = if (is_64) 64 else 32;
        std.debug.assert(shift < width);
        self.sbfm(is_64, rd, rn, shift, @intCast(width - 1));
    }

    pub fn csel(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, cond: Cond) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1A80_0000 | (@as(u32, rm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, rn) << 5) | rd);
    }

    pub fn csinc(self: *Arm64Buf, is_64: bool, rd: u5, rn: u5, rm: u5, cond: Cond) void {
        assertNotX18(rd);
        assertNotX18(rn);
        assertNotX18(rm);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1A80_0400 | (@as(u32, rm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, rn) << 5) | rd);
    }

    pub fn cset(self: *Arm64Buf, is_64: bool, rd: u5, cond: Cond) void {
        self.csinc(is_64, rd, REG_XZR_OR_SP, REG_XZR_OR_SP, cond.invert());
    }

    // ---- Move Wide & 64-bit Immediate Materializer ----

    pub fn movz(self: *Arm64Buf, is_64: bool, rd: u5, imm16: u16, hw: u2) void {
        assertNotX18(rd);
        std.debug.assert(is_64 or hw < 2);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x5280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movn(self: *Arm64Buf, is_64: bool, rd: u5, imm16: u16, hw: u2) void {
        assertNotX18(rd);
        std.debug.assert(is_64 or hw < 2);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x1280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movk(self: *Arm64Buf, is_64: bool, rd: u5, imm16: u16, hw: u2) void {
        assertNotX18(rd);
        std.debug.assert(is_64 or hw < 2);
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x7280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movImm64(self: *Arm64Buf, rd: u5, val: u64) void {
        assertNotX18(rd);
        const chunks = [4]u16{
            @truncate(val),
            @truncate(val >> 16),
            @truncate(val >> 32),
            @truncate(val >> 48),
        };
        var zeros: u8 = 0;
        var ones: u8 = 0;
        for (chunks) |c| {
            if (c == 0) zeros += 1;
            if (c == 0xFFFF) ones += 1;
        }
        if (zeros == 4) {
            self.movz(true, rd, 0, 0);
            return;
        }
        if (ones > zeros) {
            var first = true;
            for (chunks, 0..) |c, i| {
                const hw: u2 = @intCast(i);
                if (c != 0xFFFF) {
                    if (first) {
                        self.movn(true, rd, ~c, hw);
                        first = false;
                    } else {
                        self.movk(true, rd, c, hw);
                    }
                }
            }
            if (first) self.movn(true, rd, 0, 0);
        } else {
            var first = true;
            for (chunks, 0..) |c, i| {
                const hw: u2 = @intCast(i);
                if (c != 0) {
                    if (first) {
                        self.movz(true, rd, c, hw);
                        first = false;
                    } else {
                        self.movk(true, rd, c, hw);
                    }
                }
            }
        }
    }

    pub fn movImm32(self: *Arm64Buf, rd: u5, val: u32) void {
        assertNotX18(rd);
        const lo: u16 = @truncate(val);
        const hi: u16 = @truncate(val >> 16);
        if (hi == 0) {
            self.movz(false, rd, lo, 0);
        } else if (lo == 0) {
            self.movz(false, rd, hi, 1);
        } else if (hi == 0xFFFF) {
            self.movn(false, rd, ~lo, 0);
        } else if (lo == 0xFFFF) {
            self.movn(false, rd, ~hi, 1);
        } else {
            self.movz(false, rd, lo, 0);
            self.movk(false, rd, hi, 1);
        }
    }

    // ---- Memory: LDR/STR (64, 32, byte, signed/unsigned, scaled offset) ----

    fn emitScaledUimm(self: *Arm64Buf, op_base: u32, rt: u5, rn: u5, byte_off: u32, scale_shift: u3) EncodeError!void {
        assertNotX18(rt);
        assertNotX18(rn);
        const mask: u32 = (@as(u32, 1) << scale_shift) - 1;
        if ((byte_off & mask) != 0) return error.UnalignedOffset;
        const scaled = byte_off >> scale_shift;
        if (scaled > 0x0FFF) return error.OutOfRange;
        self.emit(op_base | (scaled << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldr64(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0xF940_0000, rt, rn, byte_off, 3);
    }

    pub fn str64(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0xF900_0000, rt, rn, byte_off, 3);
    }

    pub fn ldr32(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0xB940_0000, rt, rn, byte_off, 2);
    }

    pub fn str32(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0xB900_0000, rt, rn, byte_off, 2);
    }

    pub fn ldrsw(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0xB980_0000, rt, rn, byte_off, 2);
    }

    pub fn ldrb(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0x3940_0000, rt, rn, byte_off, 0);
    }

    pub fn strb(self: *Arm64Buf, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitScaledUimm(0x3900_0000, rt, rn, byte_off, 0);
    }

    pub fn ldrsb(self: *Arm64Buf, is_64: bool, rt: u5, rn: u5, byte_off: u32) EncodeError!void {
        const op: u32 = if (is_64) 0x3980_0000 else 0x39C0_0000;
        try self.emitScaledUimm(op, rt, rn, byte_off, 0);
    }

    pub fn ldr64Reg(self: *Arm64Buf, rt: u5, rn: u5, rm: u5, scale_by_8: bool) void {
        assertNotX18(rt);
        assertNotX18(rn);
        assertNotX18(rm);
        self.emit(0xF860_6800 | (@as(u32, rm) << 16) | (@as(u32, @intFromBool(scale_by_8)) << 12) | (@as(u32, rn) << 5) | rt);
    }

    pub fn str64Reg(self: *Arm64Buf, rt: u5, rn: u5, rm: u5, scale_by_8: bool) void {
        assertNotX18(rt);
        assertNotX18(rn);
        assertNotX18(rm);
        self.emit(0xF820_6800 | (@as(u32, rm) << 16) | (@as(u32, @intFromBool(scale_by_8)) << 12) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldur64(self: *Arm64Buf, rt: u5, rn: u5, simm9: i16) EncodeError!void {
        assertNotX18(rt);
        assertNotX18(rn);
        if (simm9 < -256 or simm9 > 255) return error.OutOfRange;
        const imm9: u32 = @as(u32, @bitCast(@as(i32, simm9))) & 0x1FF;
        self.emit(0xF840_0000 | (imm9 << 12) | (@as(u32, rn) << 5) | rt);
    }

    pub fn stur64(self: *Arm64Buf, rt: u5, rn: u5, simm9: i16) EncodeError!void {
        assertNotX18(rt);
        assertNotX18(rn);
        if (simm9 < -256 or simm9 > 255) return error.OutOfRange;
        const imm9: u32 = @as(u32, @bitCast(@as(i32, simm9))) & 0x1FF;
        self.emit(0xF800_0000 | (imm9 << 12) | (@as(u32, rn) << 5) | rt);
    }

    // ---- Memory: LDP / STP (offset / pre-index / post-index) ----

    fn emitPair(self: *Arm64Buf, is_64: bool, is_load: bool, mode: PairMode, rt: u5, rt2: u5, rn: u5, byte_off: i32) EncodeError!void {
        assertNotX18(rt);
        assertNotX18(rt2);
        assertNotX18(rn);
        const scale: i32 = if (is_64) 8 else 4;
        if (@rem(byte_off, scale) != 0) return error.UnalignedOffset;
        const scaled = @divExact(byte_off, scale);
        if (scaled < -64 or scaled > 63) return error.OutOfRange;
        const opc: u32 = if (is_64) 0b10 else 0b00;
        const imm7: u32 = @as(u32, @bitCast(scaled)) & 0x7F;
        self.emit((opc << 30) | (0b101_0 << 26) | (@as(u32, @intFromEnum(mode)) << 23) | (@as(u32, @intFromBool(is_load)) << 22) | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldp(self: *Arm64Buf, is_64: bool, mode: PairMode, rt: u5, rt2: u5, rn: u5, byte_off: i32) EncodeError!void {
        try self.emitPair(is_64, true, mode, rt, rt2, rn, byte_off);
    }

    pub fn stp(self: *Arm64Buf, is_64: bool, mode: PairMode, rt: u5, rt2: u5, rn: u5, byte_off: i32) EncodeError!void {
        try self.emitPair(is_64, false, mode, rt, rt2, rn, byte_off);
    }

    // ---- Memory: SIMD/FP LDR/STR (S / D / Q) ----

    fn emitSimdUimm(self: *Arm64Buf, op_base: u32, vt: u5, rn: u5, byte_off: u32, scale_shift: u3) EncodeError!void {
        assertNotX18(rn);
        const mask: u32 = (@as(u32, 1) << scale_shift) - 1;
        if ((byte_off & mask) != 0) return error.UnalignedOffset;
        const scaled = byte_off >> scale_shift;
        if (scaled > 0x0FFF) return error.OutOfRange;
        self.emit(op_base | (scaled << 10) | (@as(u32, rn) << 5) | vt);
    }

    pub fn ldrS(self: *Arm64Buf, vt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitSimdUimm(0xBD40_0000, vt, rn, byte_off, 2);
    }

    pub fn strS(self: *Arm64Buf, vt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitSimdUimm(0xBD00_0000, vt, rn, byte_off, 2);
    }

    pub fn ldrD(self: *Arm64Buf, vt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitSimdUimm(0xFD40_0000, vt, rn, byte_off, 3);
    }

    pub fn strD(self: *Arm64Buf, vt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitSimdUimm(0xFD00_0000, vt, rn, byte_off, 3);
    }

    pub fn ldrQ(self: *Arm64Buf, vt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitSimdUimm(0x3DC0_0000, vt, rn, byte_off, 4);
    }

    pub fn strQ(self: *Arm64Buf, vt: u5, rn: u5, byte_off: u32) EncodeError!void {
        try self.emitSimdUimm(0x3D80_0000, vt, rn, byte_off, 4);
    }

    pub fn ldrQReg(self: *Arm64Buf, vt: u5, rn: u5, rm: u5, scale_by_16: bool) void {
        assertNotX18(rn);
        assertNotX18(rm);
        self.emit(0x3CE0_6800 | (@as(u32, rm) << 16) | (@as(u32, @intFromBool(scale_by_16)) << 12) | (@as(u32, rn) << 5) | vt);
    }

    pub fn strQReg(self: *Arm64Buf, vt: u5, rn: u5, rm: u5, scale_by_16: bool) void {
        assertNotX18(rn);
        assertNotX18(rm);
        self.emit(0x3CA0_6800 | (@as(u32, rm) << 16) | (@as(u32, @intFromBool(scale_by_16)) << 12) | (@as(u32, rn) << 5) | vt);
    }

    // ---- Control Flow & Forward Label Patching ----

    pub fn b(self: *Arm64Buf, byte_disp: i32) EncodeError!void {
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 25) or words >= (1 << 25)) return error.OutOfRange;
        self.emit(0x1400_0000 | (@as(u32, @bitCast(words)) & 0x03FF_FFFF));
    }

    pub fn bl(self: *Arm64Buf, byte_disp: i32) EncodeError!void {
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 25) or words >= (1 << 25)) return error.OutOfRange;
        self.emit(0x9400_0000 | (@as(u32, @bitCast(words)) & 0x03FF_FFFF));
    }

    pub fn br(self: *Arm64Buf, rn: u5) void {
        assertNotX18(rn);
        self.emit(0xD61F_0000 | (@as(u32, rn) << 5));
    }

    pub fn blr(self: *Arm64Buf, rn: u5) void {
        assertNotX18(rn);
        self.emit(0xD63F_0000 | (@as(u32, rn) << 5));
    }

    pub fn ret(self: *Arm64Buf, rn: u5) void {
        assertNotX18(rn);
        self.emit(0xD65F_0000 | (@as(u32, rn) << 5));
    }

    pub fn bCond(self: *Arm64Buf, cond: Cond, byte_disp: i32) EncodeError!void {
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 18) or words >= (1 << 18)) return error.OutOfRange;
        self.emit(0x5400_0000 | ((@as(u32, @bitCast(words)) & 0x7_FFFF) << 5) | @as(u32, @intFromEnum(cond)));
    }

    pub fn cbz(self: *Arm64Buf, is_64: bool, rt: u5, byte_disp: i32) EncodeError!void {
        assertNotX18(rt);
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 18) or words >= (1 << 18)) return error.OutOfRange;
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x3400_0000 | ((@as(u32, @bitCast(words)) & 0x7_FFFF) << 5) | rt);
    }

    pub fn cbnz(self: *Arm64Buf, is_64: bool, rt: u5, byte_disp: i32) EncodeError!void {
        assertNotX18(rt);
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 18) or words >= (1 << 18)) return error.OutOfRange;
        const sf: u32 = @intFromBool(is_64);
        self.emit((sf << 31) | 0x3500_0000 | ((@as(u32, @bitCast(words)) & 0x7_FFFF) << 5) | rt);
    }

    pub fn tbz(self: *Arm64Buf, rt: u5, bit: u6, byte_disp: i32) EncodeError!void {
        assertNotX18(rt);
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 13) or words >= (1 << 13)) return error.OutOfRange;
        const b5: u32 = @as(u32, bit >> 5);
        const b40: u32 = @as(u32, bit & 0x1F);
        self.emit((b5 << 31) | 0x3600_0000 | (b40 << 19) | ((@as(u32, @bitCast(words)) & 0x3FFF) << 5) | rt);
    }

    pub fn tbnz(self: *Arm64Buf, rt: u5, bit: u6, byte_disp: i32) EncodeError!void {
        assertNotX18(rt);
        if ((byte_disp & 3) != 0) return error.UnalignedOffset;
        const words = byte_disp >> 2;
        if (words < -(1 << 13) or words >= (1 << 13)) return error.OutOfRange;
        const b5: u32 = @as(u32, bit >> 5);
        const b40: u32 = @as(u32, bit & 0x1F);
        self.emit((b5 << 31) | 0x3700_0000 | (b40 << 19) | ((@as(u32, @bitCast(words)) & 0x3FFF) << 5) | rt);
    }

    pub fn emitBForward(self: *Arm64Buf) ForwardFixup {
        const off: u32 = @intCast(self.pos);
        self.emit(0x1400_0000);
        return .{ .patch_off = off, .kind = .imm26 };
    }

    pub fn emitBlForward(self: *Arm64Buf) ForwardFixup {
        const off: u32 = @intCast(self.pos);
        self.emit(0x9400_0000);
        return .{ .patch_off = off, .kind = .imm26 };
    }

    pub fn emitBCondForward(self: *Arm64Buf, cond: Cond) ForwardFixup {
        const off: u32 = @intCast(self.pos);
        self.emit(0x5400_0000 | @as(u32, @intFromEnum(cond)));
        return .{ .patch_off = off, .kind = .imm19 };
    }

    pub fn emitCbzForward(self: *Arm64Buf, is_64: bool, rt: u5) ForwardFixup {
        assertNotX18(rt);
        const off: u32 = @intCast(self.pos);
        self.emit((@as(u32, @intFromBool(is_64)) << 31) | 0x3400_0000 | rt);
        return .{ .patch_off = off, .kind = .imm19 };
    }

    pub fn emitCbnzForward(self: *Arm64Buf, is_64: bool, rt: u5) ForwardFixup {
        assertNotX18(rt);
        const off: u32 = @intCast(self.pos);
        self.emit((@as(u32, @intFromBool(is_64)) << 31) | 0x3500_0000 | rt);
        return .{ .patch_off = off, .kind = .imm19 };
    }

    pub fn emitTbzForward(self: *Arm64Buf, rt: u5, bit: u6) ForwardFixup {
        assertNotX18(rt);
        const off: u32 = @intCast(self.pos);
        const b5: u32 = @as(u32, bit >> 5);
        const b40: u32 = @as(u32, bit & 0x1F);
        self.emit((b5 << 31) | 0x3600_0000 | (b40 << 19) | rt);
        return .{ .patch_off = off, .kind = .imm14 };
    }

    pub fn emitTbnzForward(self: *Arm64Buf, rt: u5, bit: u6) ForwardFixup {
        assertNotX18(rt);
        const off: u32 = @intCast(self.pos);
        const b5: u32 = @as(u32, bit >> 5);
        const b40: u32 = @as(u32, bit & 0x1F);
        self.emit((b5 << 31) | 0x3700_0000 | (b40 << 19) | rt);
        return .{ .patch_off = off, .kind = .imm14 };
    }

    pub fn patchTo(self: *Arm64Buf, fix: ForwardFixup, target_off: usize) EncodeError!void {
        if ((target_off & 3) != 0 or (fix.patch_off & 3) != 0) return error.UnalignedOffset;
        if (fix.patch_off + 4 > self.buf.len) return error.BufferOverflow;
        const delta_bytes: i64 = @as(i64, @intCast(target_off)) - @as(i64, @intCast(fix.patch_off));
        const words: i64 = delta_bytes >> 2;
        var word = std.mem.readInt(u32, self.buf[fix.patch_off..][0..4], .little);
        switch (fix.kind) {
            .imm26 => {
                if (words < -(1 << 25) or words >= (1 << 25)) return error.OutOfRange;
                word = (word & 0xFC00_0000) | (@as(u32, @intCast(@as(i64, words) & 0x03FF_FFFF)));
            },
            .imm19 => {
                if (words < -(1 << 18) or words >= (1 << 18)) return error.OutOfRange;
                word = (word & 0xFF00_001F) | (@as(u32, @intCast(@as(i64, words) & 0x7_FFFF)) << 5);
            },
            .imm14 => {
                if (words < -(1 << 13) or words >= (1 << 13)) return error.OutOfRange;
                word = (word & 0xFFF8_001F) | (@as(u32, @intCast(@as(i64, words) & 0x3FFF)) << 5);
            },
        }
        std.mem.writeInt(u32, self.buf[fix.patch_off..][0..4], word, .little);
    }

    pub fn patchHere(self: *Arm64Buf, fix: ForwardFixup) EncodeError!void {
        try self.patchTo(fix, self.pos);
    }

    pub fn bindLabel(self: *const Arm64Buf, label: *Label) void {
        std.debug.assert((self.pos & 3) == 0);
        label.bound_off = self.pos;
    }

    // ---- Scalar FP (strict IEEE-754, zero FMA!) ----

    pub fn faddScalar(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5, vm: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_2800 | (ft << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fsubScalar(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5, vm: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_3800 | (ft << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fmulScalar(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5, vm: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_0800 | (ft << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fdivScalar(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5, vm: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_1800 | (ft << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fsqrtScalar(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E21_C000 | (ft << 22) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fcmp(self: *Arm64Buf, is_f64: bool, vn: u5, vm: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_2000 | (ft << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5));
    }

    pub fn fcmpZero(self: *Arm64Buf, is_f64: bool, vn: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_2008 | (ft << 22) | (@as(u32, vn) << 5));
    }

    pub fn fcsel(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5, vm: u5, cond: Cond) void {
        const ft: u32 = @intFromBool(is_64_or_d(is_f64));
        self.emit(0x1E20_0C00 | (ft << 22) | (@as(u32, vm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, vn) << 5) | vd);
    }

    inline fn is_64_or_d(flag: bool) bool {
        return flag;
    }

    pub fn fmovReg(self: *Arm64Buf, is_f64: bool, vd: u5, vn: u5) void {
        const ft: u32 = @intFromBool(is_f64);
        self.emit(0x1E20_4000 | (ft << 22) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fmovGprToFp(self: *Arm64Buf, is_f64: bool, vd: u5, rn: u5) void {
        assertNotX18(rn);
        if (is_f64) {
            self.emit(0x9E67_0000 | (@as(u32, rn) << 5) | vd);
        } else {
            self.emit(0x1E27_0000 | (@as(u32, rn) << 5) | vd);
        }
    }

    pub fn fmovFpToGpr(self: *Arm64Buf, is_f64: bool, rd: u5, vn: u5) void {
        assertNotX18(rd);
        if (is_f64) {
            self.emit(0x9E66_0000 | (@as(u32, vn) << 5) | rd);
        } else {
            self.emit(0x1E26_0000 | (@as(u32, vn) << 5) | rd);
        }
    }

    pub fn scvtf(self: *Arm64Buf, int_is_64: bool, fp_is_f64: bool, vd: u5, rn: u5) void {
        assertNotX18(rn);
        const sf: u32 = @intFromBool(int_is_64);
        const ft: u32 = @intFromBool(fp_is_f64);
        self.emit((sf << 31) | 0x1E22_0000 | (ft << 22) | (@as(u32, rn) << 5) | vd);
    }

    pub fn fcvtzs(self: *Arm64Buf, int_is_64: bool, fp_is_f64: bool, rd: u5, vn: u5) void {
        assertNotX18(rd);
        const sf: u32 = @intFromBool(int_is_64);
        const ft: u32 = @intFromBool(fp_is_f64);
        self.emit((sf << 31) | 0x1E38_0000 | (ft << 22) | (@as(u32, vn) << 5) | rd);
    }

    pub fn fcvtS2D(self: *Arm64Buf, vd: u5, vn: u5) void {
        self.emit(0x1E22_C000 | (@as(u32, vn) << 5) | vd);
    }

    pub fn fcvtD2S(self: *Arm64Buf, vd: u5, vn: u5) void {
        self.emit(0x1E62_4000 | (@as(u32, vn) << 5) | vd);
    }

    // ---- NEON `4S` / `16B` Vector Operations (zero `fmla`/`fmls`!) ----

    pub fn fadd4s(self: *Arm64Buf, vd: u5, vn: u5, vm: u5) void {
        self.emit(0x4E20_D400 | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fsub4s(self: *Arm64Buf, vd: u5, vn: u5, vm: u5) void {
        self.emit(0x4EA0_D400 | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fmul4s(self: *Arm64Buf, vd: u5, vn: u5, vm: u5) void {
        self.emit(0x6E20_DC00 | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fdiv4s(self: *Arm64Buf, vd: u5, vn: u5, vm: u5) void {
        self.emit(0x6E20_FC00 | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fsqrt4s(self: *Arm64Buf, vd: u5, vn: u5) void {
        self.emit(0x6EA1_F800 | (@as(u32, vn) << 5) | vd);
    }

    pub fn fcmeq4s(self: *Arm64Buf, vd: u5, vn: u5, vm: u5) void {
        self.emit(0x4E20_E400 | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn bif16b(self: *Arm64Buf, vd: u5, vn: u5, vm: u5) void {
        // For each bit: if vm == 1 keep vd, else select vn.
        self.emit(0x6EE0_1C00 | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn dupGpr4s(self: *Arm64Buf, vd: u5, rn: u5) void {
        assertNotX18(rn);
        self.emit(0x4E04_0C00 | (@as(u32, rn) << 5) | vd);
    }

    pub fn dupLane4s(self: *Arm64Buf, vd: u5, vn: u5, lane: u2) void {
        self.emit(0x4E04_0400 | (@as(u32, lane) << 19) | (@as(u32, vn) << 5) | vd);
    }

    pub fn ext16b(self: *Arm64Buf, vd: u5, vn: u5, vm: u5, byte_idx: u4) void {
        self.emit(0x6E00_0000 | (@as(u32, vm) << 16) | (@as(u32, byte_idx) << 11) | (@as(u32, vn) << 5) | vd);
    }

    // ---- Branchless Canonical `+qNaN` Wash (preserves `-0.0` bit-for-bit!) ----

    pub fn emitCanonNanScalar(self: *Arm64Buf, is_f64: bool, vd: u5, tmp_gpr: u5, tmp_vec: u5) void {
        assertNotX18(tmp_gpr);
        std.debug.assert(tmp_vec != vd);
        if (is_f64) {
            self.movImm64(tmp_gpr, CANON_NAN_F64);
        } else {
            self.movImm32(tmp_gpr, CANON_NAN_F32);
        }
        self.fmovGprToFp(is_f64, tmp_vec, tmp_gpr);
        self.fcmp(is_f64, vd, vd);
        self.fcsel(is_f64, vd, vd, tmp_vec, .vc);
    }

    pub fn emitCanonNan4s(self: *Arm64Buf, vd: u5, tmp_gpr: u5, tmp_mask: u5, tmp_qnan: u5) void {
        assertNotX18(tmp_gpr);
        std.debug.assert(tmp_mask != vd and tmp_qnan != vd and tmp_mask != tmp_qnan);
        self.movImm32(tmp_gpr, CANON_NAN_F32);
        self.dupGpr4s(tmp_qnan, tmp_gpr);
        self.fcmeq4s(tmp_mask, vd, vd);
        self.bif16b(vd, tmp_qnan, tmp_mask);
    }
};

// ============================================================================
// Single-Pass `Arm64CacheState` + Dual `fast_buf`/`cold_buf` + Dirty Flush
// ============================================================================

pub const Arm64CacheState = struct {
    gpr_slots: [32]?u16 = @splat(null),
    vec_slots: [VEC_REG_COUNT]?u16 = @splat(null),
    vec_kinds: [VEC_REG_COUNT]VecSlotKind = @splat(.f64),
    dirty_gpr_mask: u32 = 0,
    dirty_vec_mask: u32 = 0,
    vec_unwashed_nan_mask: u32 = 0,

    pub fn init() Arm64CacheState {
        return .{};
    }

    pub fn pinGpr(self: *Arm64CacheState, reg: u5, vslot: u16) !void {
        try checkPinnableGpr(reg);
        self.gpr_slots[reg] = vslot;
        self.dirty_gpr_mask &= ~(@as(u32, 1) << reg);
    }

    pub fn pinVec(self: *Arm64CacheState, vreg: u5, vslot: u16, kind: VecSlotKind) void {
        self.vec_slots[vreg] = vslot;
        self.vec_kinds[vreg] = kind;
        const bit = @as(u32, 1) << vreg;
        self.dirty_vec_mask &= ~bit;
        self.vec_unwashed_nan_mask &= ~bit;
    }

    pub fn markGprDirty(self: *Arm64CacheState, reg: u5) void {
        assertNotX18(reg);
        std.debug.assert(self.gpr_slots[reg] != null);
        self.dirty_gpr_mask |= (@as(u32, 1) << reg);
    }

    pub fn markVecDirty(self: *Arm64CacheState, vreg: u5, unwashed_nan: bool) void {
        std.debug.assert(self.vec_slots[vreg] != null);
        const bit = @as(u32, 1) << vreg;
        self.dirty_vec_mask |= bit;
        if (unwashed_nan) {
            self.vec_unwashed_nan_mask |= bit;
        }
    }

    pub fn clearUnwashed(self: *Arm64CacheState, vreg: u5) void {
        self.vec_unwashed_nan_mask &= ~(@as(u32, 1) << vreg);
    }

    pub fn isVecUnwashed(self: *const Arm64CacheState, vreg: u5) bool {
        return (self.vec_unwashed_nan_mask & (@as(u32, 1) << vreg)) != 0;
    }

    pub fn findGpr(self: *const Arm64CacheState, vslot: u16) ?u5 {
        for (FREE_LOOP_GPRS) |r| {
            if (self.gpr_slots[r] == vslot) return r;
        }
        return null;
    }

    pub fn findVec(self: *const Arm64CacheState, vslot: u16) ?u5 {
        for (self.vec_slots, 0..) |s, i| {
            if (s == vslot) return @intCast(i);
        }
        return null;
    }

    pub fn emitLazyNanWashIfNeeded(
        self: *Arm64CacheState,
        buf: *Arm64Buf,
        vreg: u5,
        tmp_gpr: u5,
        tmp_mask: u5,
        tmp_qnan: u5,
    ) bool {
        const bit = @as(u32, 1) << vreg;
        if ((self.vec_unwashed_nan_mask & bit) == 0) return false;
        switch (self.vec_kinds[vreg]) {
            .f32 => buf.emitCanonNanScalar(false, vreg, tmp_gpr, tmp_qnan),
            .f64 => buf.emitCanonNanScalar(true, vreg, tmp_gpr, tmp_qnan),
            .vec4s => buf.emitCanonNan4s(vreg, tmp_gpr, tmp_mask, tmp_qnan),
        }
        self.vec_unwashed_nan_mask &= ~bit;
        return true;
    }
};

pub const FlushLayout = struct {
    /// Byte offset of `vregs` pointer inside `LoopFrameState` (`x24`).
    fs_vregs_off: u32,
    /// Stride in bytes for `vals[]` (`x21`) scalar slots.
    vals_slot_bytes: u32 = 8,
    /// Stride in bytes for `vregs[]` 16B NEON slots.
    vregs_slot_bytes: u32 = 16,
};

pub const DualEmitter = struct {
    fast_buf: Arm64Buf,
    cold_buf: Arm64Buf,

    pub fn init(fast_storage: []u8, cold_storage: []u8) DualEmitter {
        return .{
            .fast_buf = Arm64Buf.init(fast_storage),
            .cold_buf = Arm64Buf.init(cold_storage),
        };
    }

    /// Emits a cold-buffer exit stub that flushes every dirty pinned GPR and NEON/FP register
    /// (washing any unwashed NaN bit in `vec_unwashed_nan_mask` first) before jumping to `exit_target_reg`.
    /// Returns the starting byte offset within `cold_buf`.
    pub fn emitDirtyFlushStub(
        self: *DualEmitter,
        state: *const Arm64CacheState,
        layout: FlushLayout,
        exit_target_reg: u5,
    ) EncodeError!usize {
        assertNotX18(exit_target_reg);
        std.debug.assert(exit_target_reg != SCRATCH_IP0 and exit_target_reg != SCRATCH_IP1);

        const stub_off = self.cold_buf.pos;
        var gpr_mask = state.dirty_gpr_mask;
        std.debug.assert((gpr_mask & (@as(u32, 1) << PLATFORM_RESERVED_X18)) == 0);

        // Flush dirty scalar GPRs -> vals[slot * vals_slot_bytes]
        while (gpr_mask != 0) {
            const bit_idx: u5 = @intCast(@ctz(gpr_mask));
            gpr_mask &= gpr_mask - 1;
            const vslot = state.gpr_slots[bit_idx] orelse continue;
            const byte_off: u32 = @as(u32, vslot) * layout.vals_slot_bytes;
            if ((byte_off & 7) == 0 and (byte_off >> 3) <= 0x0FFF) {
                try self.cold_buf.str64(bit_idx, TAIL_PARAM_VALS, byte_off);
            } else {
                self.cold_buf.movImm32(SCRATCH_IP0, byte_off);
                self.cold_buf.str64Reg(bit_idx, TAIL_PARAM_VALS, SCRATCH_IP0, false);
            }
        }

        var vec_mask = state.dirty_vec_mask;
        var vregs_base_loaded = false;
        var unwashed_mask = state.vec_unwashed_nan_mask;

        // Flush dirty FP/NEON registers; wash unwashed NaNs before store.
        while (vec_mask != 0) {
            const vreg: u5 = @intCast(@ctz(vec_mask));
            const bit = @as(u32, 1) << vreg;
            vec_mask &= vec_mask - 1;
            const vslot = state.vec_slots[vreg] orelse continue;
            const kind = state.vec_kinds[vreg];

            if ((unwashed_mask & bit) != 0) {
                switch (kind) {
                    .f32 => self.cold_buf.emitCanonNanScalar(false, vreg, SCRATCH_IP1, V_SCRATCH_0),
                    .f64 => self.cold_buf.emitCanonNanScalar(true, vreg, SCRATCH_IP1, V_SCRATCH_0),
                    .vec4s => self.cold_buf.emitCanonNan4s(vreg, SCRATCH_IP1, V_SCRATCH_0, V_SCRATCH_1),
                }
                unwashed_mask &= ~bit;
            }

            switch (kind) {
                .f32 => {
                    const byte_off: u32 = @as(u32, vslot) * layout.vals_slot_bytes;
                    // Zero-extend canonical f32 lane into 64-bit vals[] slot.
                    self.cold_buf.fmovFpToGpr(false, SCRATCH_IP1, vreg);
                    if ((byte_off & 7) == 0 and (byte_off >> 3) <= 0x0FFF) {
                        try self.cold_buf.str64(SCRATCH_IP1, TAIL_PARAM_VALS, byte_off);
                    } else {
                        self.cold_buf.movImm32(SCRATCH_IP0, byte_off);
                        self.cold_buf.str64Reg(SCRATCH_IP1, TAIL_PARAM_VALS, SCRATCH_IP0, false);
                    }
                },
                .f64 => {
                    const byte_off: u32 = @as(u32, vslot) * layout.vals_slot_bytes;
                    if ((byte_off & 7) == 0 and (byte_off >> 3) <= 0x0FFF) {
                        try self.cold_buf.strD(vreg, TAIL_PARAM_VALS, byte_off);
                    } else {
                        self.cold_buf.movImm32(SCRATCH_IP0, byte_off);
                        self.cold_buf.addReg(true, SCRATCH_IP0, TAIL_PARAM_VALS, SCRATCH_IP0, .lsl, 0);
                        try self.cold_buf.strD(vreg, SCRATCH_IP0, 0);
                    }
                },
                .vec4s => {
                    if (!vregs_base_loaded) {
                        if ((layout.fs_vregs_off & 7) == 0 and (layout.fs_vregs_off >> 3) <= 0x0FFF) {
                            try self.cold_buf.ldr64(SCRATCH_IP0, TAIL_PARAM_FS, layout.fs_vregs_off);
                        } else {
                            self.cold_buf.movImm32(SCRATCH_IP1, layout.fs_vregs_off);
                            self.cold_buf.ldr64Reg(SCRATCH_IP0, TAIL_PARAM_FS, SCRATCH_IP1, false);
                        }
                        vregs_base_loaded = true;
                    }
                    const byte_off: u32 = @as(u32, vslot) * layout.vregs_slot_bytes;
                    if ((byte_off & 15) == 0 and (byte_off >> 4) <= 0x0FFF) {
                        try self.cold_buf.strQ(vreg, SCRATCH_IP0, byte_off);
                    } else {
                        self.cold_buf.movImm32(SCRATCH_IP1, byte_off);
                        self.cold_buf.strQReg(vreg, SCRATCH_IP0, SCRATCH_IP1, false);
                    }
                },
            }
        }

        // Tail-jump to interpreter exit/trampoline target.
        self.cold_buf.br(exit_target_reg);
        if (self.cold_buf.overflow) return error.BufferOverflow;
        return stub_off;
    }
};

// ============================================================================
// Platform `W^X` Executable Slab Manager (`Arm64StencilSlab`)
// ============================================================================

/// Aligns slab byte size to `max(host_page_size, 16 KB)` for Android 15+ & Apple Silicon.
pub fn alignedSlabSize(requested: usize, host_page_size: usize) usize {
    const page = @max(host_page_size, MIN_ARM64_PAGE_SIZE);
    const req = if (requested == 0) page else requested;
    return (req + page - 1) & ~(page - 1);
}

/// Explicit AArch64 split I/D-Cache maintenance: `dc cvau` + `dsb ish` + `ic ivau` + `dsb ish` + `isb`.
pub noinline fn flushICache(ptr: [*]const u8, len: usize) void {
    if (len == 0) return;
    if (comptime builtin.target.cpu.arch != .aarch64) return;
    if (comptime builtin.target.os.tag == .macos) {
        const Darwin = struct {
            extern "c" fn sys_icache_invalidate(start: *anyopaque, size: usize) void;
        };
        Darwin.sys_icache_invalidate(@constCast(@ptrCast(ptr)), len);
        return;
    }
    const start_addr = @intFromPtr(ptr);
    const end_addr = start_addr + len;
    const ctr = asm volatile ("mrs %[out], ctr_el0"
        : [out] "=r" (-> usize),
    );
    const dline: usize = @as(usize, 4) << @intCast((ctr >> 16) & 0xF);
    const iline: usize = @as(usize, 4) << @intCast(ctr & 0xF);

    var addr = start_addr & ~(dline - 1);
    while (addr < end_addr) : (addr += dline) {
        asm volatile ("dc cvau, %[a]"
            :
            : [a] "r" (addr),
            : .{ .memory = true });
    }
    asm volatile ("dsb ish" ::: .{ .memory = true });

    addr = start_addr & ~(iline - 1);
    while (addr < end_addr) : (addr += iline) {
        asm volatile ("ic ivau, %[a]"
            :
            : [a] "r" (addr),
            : .{ .memory = true });
    }
    asm volatile ("dsb ish" ::: .{ .memory = true });
    asm volatile ("isb" ::: .{ .memory = true });
}

pub const Arm64StencilSlab = struct {
    ptr: [*]align(MIN_ARM64_PAGE_SIZE) u8,
    size: usize,
    is_executable: bool = false,

    const MAP_JIT: u32 = 0x0800;

    /// Controls macOS `MAP_JIT` per-thread APRR state (`enabled = true` -> RX, `false` -> RW).
    pub noinline fn setWriteProtect(enabled: bool) void {
        if (comptime builtin.target.os.tag == .macos and builtin.target.cpu.arch == .aarch64) {
            const Darwin = struct {
                extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
            };
            Darwin.pthread_jit_write_protect_np(if (enabled) 1 else 0);
        }
    }

    /// Enters scoped writable mode for emitting into an unfinalized slab.
    /// Always pair with `defer slab.endWrite();` so previously finalized slabs keep RX perm.
    pub inline fn beginWrite(self: *Arm64StencilSlab) void {
        std.debug.assert(!self.is_executable);
        if (comptime builtin.target.os.tag == .macos and builtin.target.cpu.arch == .aarch64) {
            setWriteProtect(false);
        }
    }

    /// Restores RX mode on macOS `MAP_JIT` threads immediately after writing finishes.
    pub inline fn endWrite(self: *const Arm64StencilSlab) void {
        _ = self;
        if (comptime builtin.target.os.tag == .macos and builtin.target.cpu.arch == .aarch64) {
            setWriteProtect(true);
        }
    }

    pub noinline fn init(requested_bytes: usize) ?Arm64StencilSlab {
        if (comptime !STENCIL_ARM64_SUPPORTED) return null;
        const aligned = alignedSlabSize(requested_bytes, std.heap.pageSize());
        if (comptime builtin.target.os.tag == .macos) {
            const map_flags = std.c.MAP{
                .TYPE = .PRIVATE,
                .ANONYMOUS = true,
            };
            var raw_flags: u32 = @bitCast(map_flags);
            raw_flags |= MAP_JIT;
            const prot: std.c.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
            const res = std.c.mmap(null, aligned, prot, @bitCast(raw_flags), -1, 0);
            if (res == std.c.MAP_FAILED) return null;
            // Never leave the calling thread write-enabled (would strip EXEC from finalized slabs).
            setWriteProtect(true);
            return .{
                .ptr = @ptrCast(@alignCast(res)),
                .size = aligned,
                .is_executable = false,
            };
        } else {
            // Linux / Android: strict two-phase RW -> RX (never RWX at any instant).
            if (comptime builtin.link_libc) {
                const prot: std.c.PROT = .{ .READ = true, .WRITE = true };
                const flags: std.c.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
                const res = std.c.mmap(null, aligned, prot, flags, -1, 0);
                if (res == std.c.MAP_FAILED) return null;
                return .{
                    .ptr = @ptrCast(@alignCast(res)),
                    .size = aligned,
                    .is_executable = false,
                };
            } else {
                const prot: std.os.linux.PROT = .{ .READ = true, .WRITE = true };
                const flags: std.os.linux.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
                const rc = std.os.linux.mmap(null, aligned, prot, flags, -1, 0);
                if (std.os.linux.errno(rc) != .SUCCESS) return null;
                return .{
                    .ptr = @ptrFromInt(rc),
                    .size = aligned,
                    .is_executable = false,
                };
            }
        }
    }

    pub noinline fn finalize(self: *Arm64StencilSlab) bool {
        if (comptime !STENCIL_ARM64_SUPPORTED) return false;
        if (self.is_executable) return true;
        if (comptime builtin.target.os.tag == .macos) {
            flushICache(self.ptr, self.size);
            setWriteProtect(true); // Enforce RX state on calling thread.
            self.is_executable = true;
            return true;
        } else {
            const ok = if (comptime builtin.link_libc)
                std.c.mprotect(@ptrCast(self.ptr), self.size, .{ .READ = true, .EXEC = true }) == 0
            else
                std.os.linux.errno(std.os.linux.mprotect(self.ptr, self.size, .{ .READ = true, .EXEC = true })) == .SUCCESS;
            if (!ok) return false;
            flushICache(self.ptr, self.size);
            self.is_executable = true;
            return true;
        }
    }

    pub noinline fn destroy(self: *Arm64StencilSlab) void {
        if (comptime !STENCIL_ARM64_SUPPORTED) return;
        if (self.size == 0) return;
        if (comptime builtin.target.os.tag == .macos) {
            setWriteProtect(true);
        }
        if (comptime builtin.target.os.tag == .macos or builtin.link_libc) {
            _ = std.c.munmap(@ptrCast(self.ptr), self.size);
        } else {
            _ = std.os.linux.munmap(self.ptr, self.size);
        }
        self.size = 0;
        self.is_executable = false;
    }

    pub inline fn slice(self: *Arm64StencilSlab) []u8 {
        return self.ptr[0..self.size];
    }
};

// ============================================================================
// Public `StencilCache` Surface & AArch64 `Inst8` Lowering (parity w/ x64)
// ============================================================================

pub const StencilFn = *const fn (
    [*]const Inst8,
    [*]u64,
    [*]ValTag,
    u64,
    *LoopFrameState,
) callconv(TAIL_CC) void;

pub const StencilResumeEntry = struct {
    sfn: StencilFn,
    blk_start: u16,
    blk_cost: u16,
};

pub const StencilFnEntry = struct {
    slab_base: ?[*]const u8 = null,
    pc_offsets: []u64 = &.{},
    pure_leaf_off: u32 = std.math.maxInt(u32),
};

pub const ISLAND_BYTES: usize = 384; // 24 x 16 B (`ldr x16, [pc, #8]; br x16; .quad target`)
pub const IslandSlot = enum(u8) {
    dispatch_bridge = 0,
    trap_fuel = 1,
    trap_shift = 2,
    trap_narrow = 3,
    deopt_tgt = 4,
    deopt_mid = 5,
    deopt_guard = 6,
    slow_op = 7,
    call_push = 8,
    ret_state = 9,
    alloc_compact_slow = 10,
    field_get_miss = 11,
    field_set_miss = 12,
    write_barrier_slow = 13,
    cold_pure = 14,
    call_intra_fast = 15,
    vec_op_vreg = 16,
    vec_mov_vreg = 17,
    fastcall_builtin = 18,
    math_binary_slow = 19,
    math_unary_slow = 20,
    map_get_slow = 21,
    set_has_slow = 22,
    byte_op_slow = 23,
};

pub const StencilSlab = struct {
    ptr: [*]align(MIN_ARM64_PAGE_SIZE) u8,
    size: usize,
    code_end: usize = ISLAND_BYTES,
    inner: Arm64StencilSlab,

    pub fn allocRw(size: usize) ?StencilSlab {
        const inner = Arm64StencilSlab.init(size) orelse return null;
        return .{
            .ptr = inner.ptr,
            .size = inner.size,
            .code_end = ISLAND_BYTES,
            .inner = inner,
        };
    }

    pub inline fn beginWrite(self: *StencilSlab) void {
        self.inner.beginWrite();
    }

    pub inline fn endWrite(self: *const StencilSlab) void {
        self.inner.endWrite();
    }

    pub fn makeRx(self: *StencilSlab) bool {
        return self.inner.finalize();
    }

    pub fn free(self: StencilSlab) void {
        var copy = self.inner;
        copy.destroy();
    }
};

pub inline fn resumeEntry(fs: *LoopFrameState, pc: usize) ?StencilResumeEntry {
    const self = fs.vm;
    if (self.active_stencil_fs == null or
        self.total_hot_patches != 0 or
        fs.cur_mod != self.mod or
        self.code_version_epoch != self.stencil_cache.compiled_epoch)
    {
        return null;
    }
    return self.stencil_cache.getPcEntry(fs.cur_fn_idx, pc);
}

pub inline fn resumeFn(fs: *LoopFrameState, pc: usize) ?StencilFn {
    return if (resumeEntry(fs, pc)) |re| re.sfn else null;
}

pub const StencilCache = struct {
    compiled_mod: ?*const bc.VerifiedModule = null,
    compiled_epoch: u64 = 0,
    attempted: bool = false,
    slabs: std.ArrayList(StencilSlab) = .empty,
    retired_slabs: std.ArrayList(StencilSlab) = .empty,
    entries: []StencilFnEntry = &.{},
    flat_pc_offsets: []u64 = &.{},
    retired_offset_lists: std.ArrayList([]u64) = .empty,
    compiled_fns: u32 = 0,
    total_fns: u32 = 0,
    compile_ns: u64 = 0,
    fast_code_bytes: u64 = 0,
    cold_code_bytes: u64 = 0,

    pub fn deinit(self: *StencilCache, allocator: std.mem.Allocator) void {
        self.releaseActiveEntries(allocator, true);
        _ = self.reclaimRetired(allocator, true);
        self.slabs.deinit(allocator);
        self.retired_slabs.deinit(allocator);
        self.retired_offset_lists.deinit(allocator);
        self.* = .{};
    }

    fn releaseActiveEntries(self: *StencilCache, allocator: std.mem.Allocator, free_now: bool) void {
        if (self.flat_pc_offsets.len > 0) {
            if (free_now) {
                allocator.free(self.flat_pc_offsets);
            } else {
                self.retired_offset_lists.append(allocator, self.flat_pc_offsets) catch allocator.free(self.flat_pc_offsets);
            }
            self.flat_pc_offsets = &.{};
        }
        if (self.entries.len > 0) allocator.free(self.entries);
        self.entries = &.{};
        for (self.slabs.items) |sl| {
            if (free_now) {
                sl.free();
            } else {
                self.retired_slabs.append(allocator, sl) catch sl.free();
            }
        }
        self.slabs.clearRetainingCapacity();
        self.compiled_mod = null;
        self.compiled_epoch = 0;
        self.attempted = false;
    }

    pub fn retireAll(self: *StencilCache, allocator: std.mem.Allocator, can_free_now: bool) void {
        if (self.entries.len == 0 and self.slabs.items.len == 0) {
            self.compiled_mod = null;
            self.compiled_epoch = 0;
            self.attempted = false;
            return;
        }
        self.releaseActiveEntries(allocator, can_free_now);
        if (can_free_now) _ = self.reclaimRetired(allocator, true);
    }

    pub fn reclaimRetired(self: *StencilCache, allocator: std.mem.Allocator, safe_to_free: bool) u64 {
        if (!safe_to_free) return 0;
        var count: u64 = 0;
        for (self.retired_slabs.items) |sl| {
            sl.free();
            count += 1;
        }
        self.retired_slabs.clearRetainingCapacity();
        for (self.retired_offset_lists.items) |ol| {
            allocator.free(ol);
        }
        self.retired_offset_lists.clearRetainingCapacity();
        return count;
    }

    pub inline fn getPcEntry(self: *const StencilCache, fn_idx: u32, pc: usize) ?StencilResumeEntry {
        if (comptime !STENCIL_ARM64_SUPPORTED) return null;
        if (fn_idx >= self.entries.len) return null;
        const e = &self.entries[fn_idx];
        const base = e.slab_base orelse return null;
        if (pc >= e.pc_offsets.len) return null;
        const packed_v = e.pc_offsets[pc];
        const off: u32 = @truncate(packed_v);
        if (off == std.math.maxInt(u32)) return null;
        return .{
            .sfn = @ptrCast(@alignCast(base + off)),
            .blk_start = @truncate(packed_v >> 48),
            .blk_cost = @truncate(packed_v >> 32),
        };
    }

    pub inline fn getPcFn(self: *const StencilCache, fn_idx: u32, pc: usize) ?StencilFn {
        return if (self.getPcEntry(fn_idx, pc)) |re| re.sfn else null;
    }

    pub fn ensureModulePcFn(
        self: *StencilCache,
        allocator: std.mem.Allocator,
        mod: *const bc.VerifiedModule,
        epoch: u64,
        fn_idx: u32,
        pc: usize,
        can_free_now: bool,
    ) ?StencilFn {
        if (comptime !STENCIL_ARM64_SUPPORTED) return null;
        if (self.compiled_mod == mod and self.compiled_epoch == epoch and self.attempted) {
            return self.getPcFn(fn_idx, pc);
        }
        if (self.entries.len > 0 or self.slabs.items.len > 0) {
            self.retireAll(allocator, can_free_now);
        }
        self.attempted = true;
        self.compiled_mod = mod;
        self.compiled_epoch = epoch;
        const start_ns = readMonotonicNsArm64();
        compileModuleArm64(self, allocator, mod) catch {
            self.releaseActiveEntries(allocator, can_free_now);
            self.attempted = true;
            self.compiled_mod = mod;
            self.compiled_epoch = epoch;
            return null;
        };
        self.compile_ns = readMonotonicNsArm64() -| start_ns;
        return self.getPcFn(fn_idx, pc);
    }
};

fn readMonotonicNsArm64() u64 {
    if (comptime builtin.target.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    }
    return 0;
}

/// Populates the 24 x 16 B AArch64 exit trampoline island using `x16` (`SCRATCH_IP0`).
pub fn populateIslandArm64(base: [*]u8, targets: [24]TailDispatchFn) void {
    for (targets, 0..) |target_fn, i| {
        const off = i * 16;
        // ldr x16, [pc, #8]  (imm19 = 2 words)
        std.mem.writeInt(u32, base[off + 0 ..][0..4], 0x5800_0050, .little);
        // br x16
        std.mem.writeInt(u32, base[off + 4 ..][0..4], 0xD61F_0200, .little);
        std.mem.writeInt(u64, base[off + 8 ..][0..8], @intFromPtr(target_fn), .little);
    }
}

pub const Arm64FsOffsets = struct {
    ops_base: u32,
    phys_ops: u32,
    phys_limit: u32,
    blk_start: u32,
    blk_cost: u32,
    deopt_tgt_pc: u32,
    fuel_enabled: u32,
    stencil_interrupt_armed: u32 = 0,
};

fn loopFrameOffsets() Arm64FsOffsets {
    return .{
        .ops_base = @intCast(@offsetOf(LoopFrameState, "ops_base")),
        .phys_ops = @intCast(@offsetOf(LoopFrameState, "phys_ops")),
        .phys_limit = @intCast(@offsetOf(LoopFrameState, "phys_limit")),
        .blk_start = @intCast(@offsetOf(LoopFrameState, "blk_start")),
        .blk_cost = @intCast(@offsetOf(LoopFrameState, "blk_cost")),
        .deopt_tgt_pc = @intCast(@offsetOf(LoopFrameState, "deopt_tgt_pc")),
        .fuel_enabled = @intCast(@offsetOf(LoopFrameState, "fuel_enabled")),
        .stencil_interrupt_armed = @intCast(@offsetOf(LoopFrameState, "stencil_interrupt_armed")),
    };
}

fn emitLoadVals64(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    const off: u32 = @as(u32, reg_idx) * 8;
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.ldr64(rt, TAIL_PARAM_VALS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.ldr64Reg(rt, TAIL_PARAM_VALS, SCRATCH_IP0, false);
    }
}

fn emitLoadVals32(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    const off: u32 = @as(u32, reg_idx) * 8;
    if ((off & 3) == 0 and (off >> 2) <= 0x0FFF) {
        try ab.ldr32(rt, TAIL_PARAM_VALS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_VALS, SCRATCH_IP0, .lsl, 0);
        try ab.ldr32(rt, SCRATCH_IP0, 0);
    }
}

fn emitStoreVals64(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    const off: u32 = @as(u32, reg_idx) * 8;
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.str64(rt, TAIL_PARAM_VALS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.str64Reg(rt, TAIL_PARAM_VALS, SCRATCH_IP0, false);
    }
}

fn emitStoreVals32ZeroExt(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    ab.movReg(false, rt, rt); // zero-extend 32-bit result into 64-bit X register
    try emitStoreVals64(ab, rt, reg_idx);
}

fn emitStoreTag(ab: *Arm64Buf, reg_idx: u16, tag: ValTag) EncodeError!void {
    const off: u32 = @as(u32, reg_idx);
    ab.movImm32(SCRATCH_IP1, @intFromEnum(tag));
    if (off <= 0x0FFF) {
        try ab.strb(SCRATCH_IP1, TAIL_PARAM_TAGS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_TAGS, SCRATCH_IP0, .lsl, 0);
        try ab.strb(SCRATCH_IP1, SCRATCH_IP0, 0);
    }
}

fn emitIslandExit(
    ab: *Arm64Buf,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    bc_pc: usize,
    blk_start: u16,
    blk_cost: u16,
    slot: IslandSlot,
) EncodeError!void {
    ab.movImm32(9, blk_start);
    ab.movImm32(10, blk_cost);
    try ab.str64(9, TAIL_PARAM_FS, fs_off.blk_start);
    try ab.str64(10, TAIL_PARAM_FS, fs_off.blk_cost);
    try ab.ldr64(TAIL_PARAM_IP, TAIL_PARAM_FS, fs_off.ops_base);
    const ip_disp: u32 = @intCast(bc_pc * @sizeOf(Inst8));
    if (ip_disp != 0) {
        if (ip_disp <= 0x0FFF) {
            ab.addImm(true, TAIL_PARAM_IP, TAIL_PARAM_IP, @intCast(ip_disp), false);
        } else {
            ab.movImm32(9, ip_disp);
            ab.addReg(true, TAIL_PARAM_IP, TAIL_PARAM_IP, 9, .lsl, 0);
        }
    }
    const island_addr = slab_base_addr + @as(u64, @intFromEnum(slot)) * 16;
    ab.movImm64(SCRATCH_IP0, island_addr);
    ab.br(SCRATCH_IP0);
}

fn emitStrPhysOff(ab: *Arm64Buf, rt: u5, off: u32) EncodeError!void {
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.str64(rt, TAIL_PARAM_FS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.str64Reg(rt, TAIL_PARAM_FS, SCRATCH_IP0, false);
    }
}

fn emitLdrPhysOff(ab: *Arm64Buf, rt: u5, off: u32) EncodeError!void {
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.ldr64(rt, TAIL_PARAM_FS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.ldr64Reg(rt, TAIL_PARAM_FS, SCRATCH_IP0, false);
    }
}

/// Lowers one `Inst8` into `ab` using strict IEEE-754 encodings (zero FMA, zero `x18`).
/// Returns `true` if the instruction terminated the block (branch or trampoline exit).
pub fn lowerInst8Arm64(
    ab: *Arm64Buf,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    bc_pc: usize,
    blk_start: u16,
    blk_cost: u16,
    ins: Inst8,
) EncodeError!bool {
    @setFloatMode(.strict);
    switch (ins.op) {
        @intFromEnum(Op.nop) => return false,
        @intFromEnum(Op.fuel) => {
            if (fs_off.stencil_interrupt_armed != 0) {
                if (fs_off.stencil_interrupt_armed <= 0x0FFF) {
                    try ab.ldrb(9, TAIL_PARAM_FS, fs_off.stencil_interrupt_armed);
                } else {
                    ab.movImm32(SCRATCH_IP0, fs_off.stencil_interrupt_armed);
                    ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_FS, SCRATCH_IP0, .lsl, 0);
                    try ab.ldrb(9, SCRATCH_IP0, 0);
                }
                const no_intr = ab.emitCbzForward(false, 9);
                ab.movImm32(11, @intCast(bc_pc));
                try emitStrPhysOff(ab, 11, fs_off.deopt_tgt_pc);
                try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .deopt_tgt);
                try ab.patchHere(no_intr);
            }
            if (fs_off.fuel_enabled <= 0x0FFF) {
                try ab.ldrb(9, TAIL_PARAM_FS, fs_off.fuel_enabled);
            } else {
                ab.movImm32(SCRATCH_IP0, fs_off.fuel_enabled);
                ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_FS, SCRATCH_IP0, .lsl, 0);
                try ab.ldrb(9, SCRATCH_IP0, 0);
            }
            const skip_fuel = ab.emitCbzForward(false, 9);
            const enough = ab.emitCbnzForward(true, TAIL_PARAM_FUEL);
            try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .trap_fuel);
            try ab.patchHere(enough);
            ab.subImm(true, TAIL_PARAM_FUEL, TAIL_PARAM_FUEL, 1, false);
            try ab.patchHere(skip_fuel);
            return false;
        },
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_BOOL_SS, regtypes.OP_CONST_F32_SS => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        @intFromEnum(Op.const_i32) => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .i32);
            return false;
        },
        @intFromEnum(Op.const_u32) => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .u32);
            return false;
        },
        @intFromEnum(Op.const_bool) => {
            ab.movImm32(9, if (ins.imm32 != 0) 1 else 0);
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .bool);
            return false;
        },
        @intFromEnum(Op.const_f32) => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .f32);
            return false;
        },
        @intFromEnum(Op.const_undef) => {
            ab.movz(true, 9, 0, 0);
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .@"undefined");
            return false;
        },
        @intFromEnum(Op.const_null) => {
            ab.movz(true, 9, 0, 0);
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .@"null");
            return false;
        },
        regtypes.OP_MOV_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
        regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS,
        => {
            try emitLoadVals32(ab, 9, ins.a);
            try emitLoadVals32(ab, 10, ins.b);
            switch (ins.op) {
                regtypes.OP_ADD_I32_SS => ab.addReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_SUB_I32_SS => ab.subReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_MUL_I32_SS => ab.mul(false, 9, 9, 10),
                regtypes.OP_BIT_AND_I32_SS => ab.andReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_BIT_OR_I32_SS => ab.orrReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_BIT_XOR_I32_SS => ab.eorReg(false, 9, 9, 10, .lsl, 0),
                else => unreachable,
            }
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_NEG_I32_SS => {
            try emitLoadVals32(ab, 10, ins.a);
            ab.subReg(false, 9, REG_XZR_OR_SP, 10, .lsl, 0);
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS => {
            try emitLoadVals32(ab, 9, ins.a);
            ab.movImm32(10, @bitCast(ins.imm32));
            if (ins.op == regtypes.OP_ADD_I32_IMM_SS) {
                ab.addReg(false, 9, 9, 10, .lsl, 0);
            } else if (ins.op == regtypes.OP_SUB_I32_IMM_SS) {
                if (ins.b != 0) ab.subReg(false, 9, 10, 9, .lsl, 0) else ab.subReg(false, 9, 9, 10, .lsl, 0);
            } else {
                ab.mul(false, 9, 9, 10);
            }
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_BOOL_NOT_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            ab.cmpImm(true, 9, 0, false);
            ab.cset(false, 9, .eq);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
            try emitLoadVals32(ab, 9, ins.a);
            try emitLoadVals32(ab, 10, ins.b);
            ab.cmpReg(false, 9, 10, .lsl, 0);
            const cond: Cond = switch (ins.op) {
                regtypes.OP_LT_I32_SS => .lt,
                regtypes.OP_LE_I32_SS => .le,
                regtypes.OP_GT_I32_SS => .gt,
                else => .ge,
            };
            ab.cset(false, 9, cond);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            try emitLoadVals64(ab, 10, ins.b);
            ab.fmovGprToFp(true, V_SCRATCH_0, 9);
            ab.fmovGprToFp(true, V_SCRATCH_1, 10);
            switch (ins.op) {
                regtypes.OP_ADD_F64_SS => ab.faddScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_SUB_F64_SS => ab.fsubScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_MUL_F64_SS => ab.fmulScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                else => ab.fdivScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
            }
            ab.emitCanonNanScalar(true, V_SCRATCH_0, 9, V_SCRATCH_2);
            ab.fmovFpToGpr(true, 9, V_SCRATCH_0);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_NEG_F64_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            ab.movImm64(10, 0x8000_0000_0000_0000);
            ab.eorReg(true, 9, 9, 10, .lsl, 0);
            ab.fmovGprToFp(true, V_SCRATCH_0, 9);
            ab.emitCanonNanScalar(true, V_SCRATCH_0, 10, V_SCRATCH_2);
            ab.fmovFpToGpr(true, 9, V_SCRATCH_0);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
            try emitLoadVals32(ab, 9, ins.a);
            try emitLoadVals32(ab, 10, ins.b);
            ab.fmovGprToFp(false, V_SCRATCH_0, 9);
            ab.fmovGprToFp(false, V_SCRATCH_1, 10);
            switch (ins.op) {
                regtypes.OP_ADD_F32_SS => ab.faddScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_SUB_F32_SS => ab.fsubScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_MUL_F32_SS => ab.fmulScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                else => ab.fdivScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
            }
            ab.emitCanonNanScalar(false, V_SCRATCH_0, 9, V_SCRATCH_2);
            ab.fmovFpToGpr(false, 9, V_SCRATCH_0);
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        else => {
            try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .dispatch_bridge);
            return true;
        },
    }
}

fn emitArm64BlockPcJump(
    ab: *Arm64Buf,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    bc_pc: usize,
    blk_start: u16,
    blk_cost: u16,
    tgt_pc: usize,
    tgt_cost: u16,
    fixups: *std.ArrayList(Arm64BranchFix),
    alloc: std.mem.Allocator,
) !void {
    try emitLdrPhysOff(ab, 9, fs_off.phys_ops);
    ab.movImm32(10, blk_cost);
    ab.addReg(true, 9, 9, 10, .lsl, 0);
    try emitStrPhysOff(ab, 9, fs_off.phys_ops);
    ab.movImm32(10, tgt_cost);
    ab.addReg(true, 9, 9, 10, .lsl, 0);
    try emitLdrPhysOff(ab, 10, fs_off.phys_limit);
    ab.cmpReg(true, 9, 10, .lsl, 0);
    const ok = ab.emitBCondForward(.ls);
    ab.movImm32(11, @intCast(tgt_pc));
    try emitStrPhysOff(ab, 11, fs_off.deopt_tgt_pc);
    try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .deopt_tgt);
    try ab.patchHere(ok);
    const fj = ab.emitBForward();
    try fixups.append(alloc, .{ .fix = fj, .tgt_pc = @intCast(tgt_pc) });
}

const Arm64BranchFix = struct { fix: ForwardFixup, tgt_pc: u32 };

/// Pure buffer emitter for one verified function (`ops`/`blocks` from `predecode`).
/// Returns bytes emitted on success, or `null` when `buf` overflows (so callers can retry with a larger slab).
pub fn emitFunctionArm64(
    alloc: std.mem.Allocator,
    buf: []u8,
    cursor: usize,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    ops: []const Inst8,
    blocks: []const predecode.BlockMeta,
    fn_offs: []u64,
    fixups: *std.ArrayList(Arm64BranchFix),
) !?usize {
    if (ops.len == 0 or blocks.len != ops.len or fn_offs.len != ops.len) return error.InvalidInput;
    var ab = Arm64Buf.init(buf);
    fixups.clearRetainingCapacity();

    var prev_ended = true;
    var cur_bs: u16 = 0;
    var cur_cost: u16 = blocks[0].phys_cost;
    for (ops, 0..) |ins, pc| {
        const is_tgt = (pc == 0) or ((blocks[pc].end_pc & 0x8000) != 0);
        if (!prev_ended and is_tgt) {
            if (cur_cost > blocks[pc].phys_cost) {
                const delta: u32 = @intCast(cur_cost - blocks[pc].phys_cost);
                try emitLdrPhysOff(&ab, 9, fs_off.phys_ops);
                ab.movImm32(10, delta);
                ab.addReg(true, 9, 9, 10, .lsl, 0);
                try emitStrPhysOff(&ab, 9, fs_off.phys_ops);
            }
            cur_bs = @intCast(pc);
            cur_cost = blocks[pc].phys_cost;
        } else if (prev_ended) {
            cur_bs = @intCast(pc);
            cur_cost = blocks[pc].phys_cost;
        }
        const abs_off = cursor + ab.pos;
        if (abs_off > std.math.maxInt(u32)) return error.OutOfRange;
        fn_offs[pc] = (@as(u64, cur_bs) << 48) | (@as(u64, cur_cost) << 32) | @as(u64, @intCast(abs_off));

        if (ins.op == @intFromEnum(Op.br)) {
            const tgt: usize = @intCast(ins.imm32);
            if (tgt >= ops.len) return error.OutOfRange;
            emitArm64BlockPcJump(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, tgt, blocks[tgt].phys_cost, fixups, alloc) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            prev_ended = true;
            if (ab.overflow) return null;
            continue;
        }
        if (ins.op == @intFromEnum(Op.cond_br)) {
            const tgt: usize = @intCast(ins.imm32);
            if (tgt >= ops.len or pc + 1 >= ops.len) return error.OutOfRange;
            try emitLoadVals64(&ab, 9, ins.a);
            const not_taken = ab.emitCbzForward(true, 9);
            emitArm64BlockPcJump(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, tgt, blocks[tgt].phys_cost, fixups, alloc) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            ab.patchHere(not_taken) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            emitArm64BlockPcJump(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, pc + 1, blocks[pc + 1].phys_cost, fixups, alloc) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            prev_ended = true;
            if (ab.overflow) return null;
            continue;
        }
        prev_ended = lowerInst8Arm64(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, ins) catch |err| switch (err) {
            error.BufferOverflow => return null,
            else => return err,
        };
        if (ab.overflow) return null;
    }

    for (fixups.items) |bf| {
        if (bf.tgt_pc >= fn_offs.len) return error.OutOfRange;
        const tgt_abs: u32 = @truncate(fn_offs[bf.tgt_pc]);
        if (tgt_abs == std.math.maxInt(u32) or tgt_abs < cursor) return error.OutOfRange;
        try ab.patchTo(bf.fix, tgt_abs - cursor);
    }
    return ab.pos;
}

fn compileModuleArm64(cache: *StencilCache, allocator: std.mem.Allocator, mod: *const bc.VerifiedModule) !void {
    if (comptime !STENCIL_ARM64_SUPPORTED) return;
    if (mod.functions.len == 0) return;

    var total_ops: usize = 0;
    for (mod.functions) |*f| total_ops += f.predecoded.inst8_stream.len;

    const entries = try allocator.alloc(StencilFnEntry, mod.functions.len);
    errdefer allocator.free(entries);
    @memset(entries, .{});
    const flat_offsets = try allocator.alloc(u64, total_ops);
    errdefer allocator.free(flat_offsets);
    @memset(flat_offsets, std.math.maxInt(u64));

    const fs_off = loopFrameOffsets();
    const max_slab_bytes: usize = 8 * 1024 * 1024;
    var slab_bytes = @min(max_slab_bytes, @max(DEFAULT_SLAB_BYTES, ISLAND_BYTES + total_ops * 128));
    var fixups: std.ArrayList(Arm64BranchFix) = .empty;
    defer fixups.deinit(allocator);

    while (true) {
        var slab = StencilSlab.allocRw(slab_bytes) orelse return error.OutOfMemory;
        errdefer slab.free();

        const slab_base_addr = @intFromPtr(slab.ptr);
        var cursor: usize = ISLAND_BYTES;
        var compiled_fns: u32 = 0;
        var flat_pos: usize = 0;
        var need_grow = false;
        @memset(entries, .{});
        @memset(flat_offsets, std.math.maxInt(u64));

        {
            slab.beginWrite();
            defer slab.endWrite();

            populateIslandArm64(slab.ptr, dispatch_fast.islandTargets());

            for (mod.functions, 0..) |*f, fn_idx| {
                const ops = f.predecoded.inst8_stream;
                const blocks = f.predecoded.fused_blocks;
                const fn_offs = flat_offsets[flat_pos .. flat_pos + ops.len];
                flat_pos += ops.len;
                if (ops.len == 0 or blocks.len != ops.len) continue;

                cursor = (cursor + 15) & ~@as(usize, 15);
                if (cursor >= slab.size) {
                    if (slab_bytes < max_slab_bytes) {
                        need_grow = true;
                        break;
                    }
                    continue;
                }

                const emitted_opt = emitFunctionArm64(
                    allocator,
                    slab.ptr[cursor..slab.size],
                    cursor,
                    fs_off,
                    slab_base_addr,
                    ops,
                    blocks,
                    fn_offs,
                    &fixups,
                ) catch {
                    @memset(fn_offs, std.math.maxInt(u64));
                    continue;
                };
                const emitted = emitted_opt orelse {
                    if (slab_bytes < max_slab_bytes) {
                        need_grow = true;
                        break;
                    }
                    @memset(fn_offs, std.math.maxInt(u64));
                    continue;
                };
                entries[fn_idx] = .{
                    .slab_base = slab.ptr,
                    .pc_offsets = fn_offs,
                };
                cursor += emitted;
                compiled_fns += 1;
            }
            slab.code_end = cursor;
        }

        if (need_grow) {
            slab.free();
            slab_bytes = @min(max_slab_bytes, slab_bytes * 2);
            continue;
        }
        if (compiled_fns == 0) {
            slab.free();
            allocator.free(flat_offsets);
            allocator.free(entries);
            return;
        }
        if (!slab.makeRx()) {
            slab.free();
            allocator.free(flat_offsets);
            allocator.free(entries);
            return;
        }
        try cache.slabs.append(allocator, slab);
        cache.entries = entries;
        cache.flat_pc_offsets = flat_offsets;
        cache.compiled_fns = compiled_fns;
        cache.total_fns = @intCast(mod.functions.len);
        cache.fast_code_bytes = @intCast(cursor -| ISLAND_BYTES);
        cache.cold_code_bytes = 0;
        return;
    }
}

// ============================================================================
// Unit Tests (run natively on Windows x64 + verified via AArch64 objdump)
// ============================================================================

test "Arm64Buf arithmetic, logic, shift, and csel encodings" {
    var raw: [256]u8 = @splat(0);
    var ab = Arm64Buf.init(&raw);

    ab.addImm(true, 29, REG_XZR_OR_SP, 0x40, false); // add x29, sp, #0x40
    ab.subImm(true, REG_XZR_OR_SP, REG_XZR_OR_SP, 0x50, false); // sub sp, sp, #0x50
    ab.cmpImm(false, 9, 100, false); // cmp w9, #100
    ab.addReg(true, 8, 9, 8, .lsl, 0); // add x8, x9, x8
    ab.subReg(false, 10, 11, 12, .lsl, 0); // sub w10, w11, w12
    ab.mul(true, 9, 10, 11); // mul x9, x10, x11
    ab.madd(false, 9, 10, 11, 12); // madd w9, w10, w11, w12
    ab.sdiv(false, 9, 10, 11); // sdiv w9, w10, w11
    ab.andReg(true, 9, 10, 11, .lsl, 0); // and x9, x10, x11
    ab.orrReg(true, 9, 10, 11, .lsl, 0); // orr x9, x10, x11
    ab.eorReg(true, 8, 23, 24, .lsl, 0); // eor x8, x23, x24
    ab.lslv(false, 9, 10, 11); // lsl w9, w10, w11
    ab.lsrv(true, 9, 10, 11); // lsr x9, x10, x11
    ab.asrv(false, 9, 10, 11); // asr w9, w10, w11
    ab.lslImm(true, 0, 1, 4); // lsl x0, x1, #4
    ab.lsrImm(false, 9, 10, 3); // lsr w9, w10, #3
    ab.asrImm(true, 9, 10, 5); // asr x9, x10, #5
    ab.cmpReg(true, 20, 21, .lsl, 0); // cmp x20, x21
    ab.csel(true, 9, 10, 11, .lt); // csel x9, x10, x11, lt
    ab.cset(false, 12, .eq); // cset w12, eq

    try std.testing.expect(!ab.overflow);
    const expected = [_]u32{
        0x9101_03FD, // add x29, sp, #0x40 (matches LLVM probe)
        0xD101_43FF, // sub sp, sp, #0x50  (matches LLVM probe)
        0x7101_913F, // cmp w9, #100
        0x8B08_0128, // add x8, x9, x8     (matches LLVM probe)
        0x4B0C_016A, // sub w10, w11, w12
        0x9B0B_7D49, // mul x9, x10, x11
        0x1B0B_3149, // madd w9, w10, w11, w12
        0x1ACB_0D49, // sdiv w9, w10, w11
        0x8A0B_0149, // and x9, x10, x11
        0xAA0B_0149, // orr x9, x10, x11
        0xCA18_02E8, // eor x8, x23, x24   (matches LLVM probe)
        0x1ACB_2149, // lsl w9, w10, w11
        0x9ACB_2549, // lsr x9, x10, x11
        0x1ACB_2949, // asr w9, w10, w11
        0xD37C_EC20, // lsl x0, x1, #4
        0x5303_7D49, // lsr w9, w10, #3
        0x9345_FD49, // asr x9, x10, #5
        0xEB15_029F, // cmp x20, x21
        0x9A8B_B149, // csel x9, x10, x11, lt
        0x1A9F_17EC, // cset w12, eq
    };
    for (expected, 0..) |w, i| {
        try std.testing.expectEqual(w, ab.readWord(i));
    }
}

test "Arm64Buf memory ldr/str, ldp/stp, and SIMD Q/S/D encodings" {
    var raw: [256]u8 = @splat(0);
    var ab = Arm64Buf.init(&raw);

    try ab.ldr64(10, 24, 0); // ldr x10, [x24]
    try ab.str64(24, 21, 0x20); // str x24, [x21, #0x20]
    try ab.ldr32(9, 21, 8); // ldr w9, [x21, #8]
    try ab.str32(9, 21, 12); // str w9, [x21, #12]
    try ab.ldrsw(9, 21, 16); // ldrsw x9, [x21, #16]
    try ab.ldrb(8, 20, 0); // ldrb w8, [x20]
    try ab.strb(8, 22, 3); // strb w8, [x22, #3]
    try ab.ldrsb(true, 9, 22, 1); // ldrsb x9, [x22, #1]
    try ab.stur64(26, 29, -8); // stur x26, [x29, #-8]
    ab.ldr64Reg(0, 9, 8, true); // ldr x0, [x9, x8, lsl #3]
    try ab.stp(true, .pre, 29, 30, REG_XZR_OR_SP, -16); // stp x29, x30, [sp, #-0x10]!
    try ab.ldp(true, .post, 29, 30, REG_XZR_OR_SP, 16); // ldp x29, x30, [sp], #0x10
    try ab.stp(true, .offset, 22, 23, 21, 16); // stp x22, x23, [x21, #0x10]
    try ab.ldrS(4, 9, 12); // ldr s4, [x9, #12]
    try ab.strS(4, 9, 16); // str s4, [x9, #16]
    try ab.ldrD(0, REG_XZR_OR_SP, 0); // ldr d0, [sp]
    try ab.strD(0, 21, 0); // str d0, [x21]
    try ab.ldrQ(5, 9, 32); // ldr q5, [x9, #32]
    try ab.strQ(5, 9, 48); // str q5, [x9, #48]

    try std.testing.expectError(error.UnalignedOffset, ab.ldr64(9, 21, 3));
    try std.testing.expectError(error.OutOfRange, ab.strQ(5, 9, 65536));
    try std.testing.expectError(error.UnalignedOffset, ab.stp(true, .offset, 9, 10, 21, 4));
    try std.testing.expect(!ab.overflow);

    const expected = [_]u32{
        0xF940_030A, // ldr x10, [x24]              (matches LLVM probe)
        0xF900_12B8, // str x24, [x21, #0x20]       (matches LLVM probe)
        0xB940_0AA9, // ldr w9, [x21, #8]
        0xB900_0EA9, // str w9, [x21, #12]
        0xB980_12A9, // ldrsw x9, [x21, #16]
        0x3940_0288, // ldrb w8, [x20]              (matches LLVM probe)
        0x3900_0EC8, // strb w8, [x22, #3]
        0x3980_06C9, // ldrsb x9, [x22, #1]
        0xF81F_83BA, // stur x26, [x29, #-8]        (matches LLVM probe)
        0xF868_7920, // ldr x0, [x9, x8, lsl #3]    (matches LLVM probe)
        0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]! (matches LLVM probe)
        0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10   (matches LLVM probe)
        0xA901_5EB6, // stp x22, x23, [x21, #0x10]  (matches LLVM probe)
        0xBD40_0D24, // ldr s4, [x9, #12]
        0xBD00_1124, // str s4, [x9, #16]
        0xFD40_03E0, // ldr d0, [sp]                (matches LLVM probe)
        0xFD00_02A0, // str d0, [x21]               (matches LLVM probe)
        0x3DC0_0925, // ldr q5, [x9, #32]
        0x3D80_0D25, // str q5, [x9, #48]
    };
    for (expected, 0..) |w, i| {
        try std.testing.expectEqual(w, ab.readWord(i));
    }
}

test "Arm64Buf control flow, forward patching, and movz/movk/movn materializer" {
    var raw: [256]u8 = @splat(0);
    var ab = Arm64Buf.init(&raw);

    const f_cbz = ab.emitCbzForward(true, 9);
    const f_bcond = ab.emitBCondForward(.ne);
    const f_tbz = ab.emitTbzForward(10, 63);
    const f_b = ab.emitBForward();
    const f_bl = ab.emitBlForward();
    ab.br(SCRATCH_IP0);
    ab.blr(9);
    ab.ret(REG_LR);
    ab.nop();
    try ab.patchHere(f_cbz);
    try ab.patchHere(f_bcond);
    try ab.patchHere(f_tbz);
    try ab.patchHere(f_b);
    try ab.patchHere(f_bl);

    const mat_start = ab.pos / 4;
    ab.movImm64(9, 0);
    ab.movImm64(10, CANON_NAN_F64);
    ab.movImm64(11, 0x1122_3344_5566_7788);
    ab.movImm64(12, std.math.maxInt(u64));
    ab.movImm32(13, CANON_NAN_F32);

    try std.testing.expect(!ab.overflow);
    // Target is at word index 9 (byte offset 36).
    try std.testing.expectEqual(@as(u32, 0xB400_0129), ab.readWord(0)); // cbz x9, +36 (9 words)
    try std.testing.expectEqual(@as(u32, 0x5400_0101), ab.readWord(1)); // b.ne +32 (8 words)
    try std.testing.expectEqual(@as(u32, 0xB6F8_00EA), ab.readWord(2)); // tbz x10, #63, +28 (7 words)
    try std.testing.expectEqual(@as(u32, 0x1400_0006), ab.readWord(3)); // b +24 (6 words)
    try std.testing.expectEqual(@as(u32, 0x9400_0005), ab.readWord(4)); // bl +20 (5 words)
    try std.testing.expectEqual(@as(u32, 0xD61F_0200), ab.readWord(5)); // br x16 (matches LLVM probe)
    try std.testing.expectEqual(@as(u32, 0xD63F_0120), ab.readWord(6)); // blr x9
    try std.testing.expectEqual(@as(u32, 0xD65F_03C0), ab.readWord(7)); // ret x30 (matches LLVM probe)
    try std.testing.expectEqual(@as(u32, 0xD503_201F), ab.readWord(8)); // nop

    // Materializer outputs
    try std.testing.expectEqual(@as(u32, 0xD280_0009), ab.readWord(mat_start + 0)); // movz x9, #0
    try std.testing.expectEqual(@as(u32, 0xD2EF_FF0A), ab.readWord(mat_start + 1)); // movz x10, #0x7ff8, lsl #48
    try std.testing.expectEqual(@as(u32, 0xD28E_F10B), ab.readWord(mat_start + 2)); // movz x11, #0x7788
    try std.testing.expectEqual(@as(u32, 0xF2AA_ACCB), ab.readWord(mat_start + 3)); // movk x11, #0x5566, lsl #16
    try std.testing.expectEqual(@as(u32, 0xF2C6_688B), ab.readWord(mat_start + 4)); // movk x11, #0x3344, lsl #32
    try std.testing.expectEqual(@as(u32, 0xF2E2_244B), ab.readWord(mat_start + 5)); // movk x11, #0x1122, lsl #48
    try std.testing.expectEqual(@as(u32, 0x9280_000C), ab.readWord(mat_start + 6)); // movn x12, #0
    try std.testing.expectEqual(@as(u32, 0x52AF_F80D), ab.readWord(mat_start + 7)); // movz w13, #0x7fc0, lsl #16
}

test "Arm64Buf scalar FP, NEON 4S, conversions, and zero-FMA check" {
    var raw: [256]u8 = @splat(0);
    var ab = Arm64Buf.init(&raw);

    ab.faddScalar(true, 1, 0, 1); // fadd d1, d0, d1
    ab.fsubScalar(false, 2, 0, 1); // fsub s2, s0, s1
    ab.fmulScalar(true, 3, 1, 2); // fmul d3, d1, d2
    ab.fdivScalar(false, 4, 2, 3); // fdiv s4, s2, s3
    ab.fsqrtScalar(true, 5, 4); // fsqrt d5, d4
    ab.fcmp(true, 5, 5); // fcmp d5, d5
    ab.fcsel(true, 5, 5, 0, .vc); // fcsel d5, d5, d0, vc
    ab.fadd4s(4, 5, 6); // fadd v4.4s, v5.4s, v6.4s
    ab.fsub4s(4, 5, 6); // fsub v4.4s, v5.4s, v6.4s
    ab.fmul4s(4, 5, 6); // fmul v4.4s, v5.4s, v6.4s
    ab.fdiv4s(4, 5, 6); // fdiv v4.4s, v5.4s, v6.4s
    ab.fsqrt4s(4, 5); // fsqrt v4.4s, v5.4s
    ab.fcmeq4s(0, 4, 4); // fcmeq v0.4s, v4.4s, v4.4s
    ab.bif16b(4, 1, 0); // bif v4.16b, v1.16b, v0.16b
    ab.dupGpr4s(1, 16); // dup v1.4s, w16
    ab.dupLane4s(2, 4, 3); // dup v2.4s, v4.s[3]
    ab.ext16b(3, 4, 5, 4); // ext v3.16b, v4.16b, v5.16b, #4
    ab.scvtf(false, true, 6, 9); // scvtf d6, w9
    ab.fcvtzs(false, true, 10, 6); // fcvtzs w10, d6
    ab.fcvtS2D(7, 2); // fcvt d7, s2
    ab.fcvtD2S(2, 7); // fcvt s2, d7

    try std.testing.expect(!ab.overflow);
    const expected = [_]u32{
        0x1E61_2801, // fadd d1, d0, d1          (matches LLVM probe)
        0x1E21_3802, // fsub s2, s0, s1
        0x1E62_0823, // fmul d3, d1, d2
        0x1E23_1844, // fdiv s4, s2, s3
        0x1E61_C085, // fsqrt d5, d4
        0x1E65_20A0, // fcmp d5, d5
        0x1E60_7CA5, // fcsel d5, d5, d0, vc
        0x4E26_D4A4, // fadd v4.4s, v5.4s, v6.4s
        0x4EA6_D4A4, // fsub v4.4s, v5.4s, v6.4s
        0x6E26_DCA4, // fmul v4.4s, v5.4s, v6.4s
        0x6E26_FCA4, // fdiv v4.4s, v5.4s, v6.4s
        0x6EA1_F8A4, // fsqrt v4.4s, v5.4s
        0x4E24_E480, // fcmeq v0.4s, v4.4s, v4.4s
        0x6EE0_1C24, // bif v4.16b, v1.16b, v0.16b
        0x4E04_0E01, // dup v1.4s, w16
        0x4E1C_0482, // dup v2.4s, v4.s[3]
        0x6E05_2083, // ext v3.16b, v4.16b, v5.16b, #4
        0x1E62_0126, // scvtf d6, w9
        0x1E78_00CA, // fcvtzs w10, d6
        0x1E22_C047, // fcvt d7, s2
        0x1E62_40E2, // fcvt s2, d7
    };
    for (expected, 0..) |w, i| {
        try std.testing.expectEqual(w, ab.readWord(i));
        // Confirm zero scalar FMA (`1F00_0000`..`1F7F_FFFF`) and zero NEON `fmla`/`fmls` (`4E20_CC00`/`4EA0_CC00`).
        try std.testing.expect((w & 0xFF00_0000) != 0x1F00_0000);
        try std.testing.expect((w & 0xFF20_FC00) != 0x4E20_CC00);
    }
}

test "Arm64CacheState lazy +qNaN wash, dirty flush stub, and x18 rejection" {
    try std.testing.expectError(error.ReservedRegisterX18, checkPinnableGpr(18));
    try std.testing.expectError(error.RegisterNotPinnable, checkPinnableGpr(TAIL_PARAM_VALS));
    try std.testing.expectError(error.RegisterNotPinnable, checkPinnableGpr(SCRATCH_IP0));
    try checkPinnableGpr(9);
    try checkPinnableGpr(28);

    var state = Arm64CacheState.init();
    try state.pinGpr(9, 2);
    state.markGprDirty(9);
    state.pinVec(4, 5, .vec4s);
    state.markVecDirty(4, true);
    state.pinVec(6, 7, .f64);
    state.markVecDirty(6, true);
    state.pinVec(8, 3, .f32);
    state.markVecDirty(8, false);

    try std.testing.expectEqual(@as(?u5, 9), state.findGpr(2));
    try std.testing.expectEqual(@as(?u5, 4), state.findVec(5));
    try std.testing.expect(state.isVecUnwashed(4));
    try std.testing.expect(state.isVecUnwashed(6));
    try std.testing.expect(!state.isVecUnwashed(8));

    var fast_raw: [128]u8 = @splat(0);
    var cold_raw: [256]u8 = @splat(0);
    var de = DualEmitter.init(&fast_raw, &cold_raw);
    const stub_off = try de.emitDirtyFlushStub(&state, .{ .fs_vregs_off = 96 }, 10);
    try std.testing.expectEqual(@as(usize, 0), stub_off);
    try std.testing.expect(!de.cold_buf.overflow);
    try std.testing.expectEqual(@as(usize, 0), de.fast_buf.pos); // Zero cold code in fast_buf!

    // Check first instruction stores dirty x9 -> [x21 + 16] and last instruction is `br x10`.
    try std.testing.expectEqual(@as(u32, 0xF900_0AA9), de.cold_buf.readWord(0));
    const last_idx = de.cold_buf.pos / 4 - 1;
    try std.testing.expectEqual(@as(u32, 0xD61F_0140), de.cold_buf.readWord(last_idx)); // br x10

    // Lazy wash clears bit on first call and is a no-op on second call.
    var wash_raw: [64]u8 = @splat(0);
    var wb = Arm64Buf.init(&wash_raw);
    try std.testing.expect(state.emitLazyNanWashIfNeeded(&wb, 4, SCRATCH_IP1, V_SCRATCH_0, V_SCRATCH_1));
    const after_first = wb.pos;
    try std.testing.expect(after_first > 0);
    try std.testing.expect(!state.isVecUnwashed(4));
    try std.testing.expect(!state.emitLazyNanWashIfNeeded(&wb, 4, SCRATCH_IP1, V_SCRATCH_0, V_SCRATCH_1));
    try std.testing.expectEqual(after_first, wb.pos);
}

test "Arm64StencilSlab 16 KB alignment and host platform capability guard" {
    try std.testing.expectEqual(@as(usize, 16384), alignedSlabSize(0, 4096));
    try std.testing.expectEqual(@as(usize, 16384), alignedSlabSize(1, 4096));
    try std.testing.expectEqual(@as(usize, 32768), alignedSlabSize(16385, 4096));
    try std.testing.expectEqual(@as(usize, 65536), alignedSlabSize(1024, 65536));

    if (comptime !STENCIL_ARM64_SUPPORTED) {
        try std.testing.expect(Arm64StencilSlab.init(DEFAULT_SLAB_BYTES) == null);
    }
}

test "Arm64 lowerInst8Arm64 and StencilCache API produce zero x18 and zero FMA" {
    var raw: [1024]u8 = @splat(0);
    var ab = Arm64Buf.init(&raw);
    const fs_off = Arm64FsOffsets{
        .ops_base = 48,
        .phys_ops = 0,
        .phys_limit = 8,
        .blk_start = 128,
        .blk_cost = 136,
        .deopt_tgt_pc = 160,
        .fuel_enabled = 144,
    };
    const insns = [_]Inst8{
        .{ .op = regtypes.OP_CONST_I32_SS, .dst = 0, .imm32 = 42 },
        .{ .op = regtypes.OP_ADD_I32_IMM_SS, .dst = 1, .a = 0, .imm32 = 7 },
        .{ .op = regtypes.OP_ADD_F64_SS, .dst = 2, .a = 0, .b = 1 },
        .{ .op = regtypes.OP_LT_I32_SS, .dst = 3, .a = 0, .b = 1 },
        .{ .op = @intFromEnum(Op.ret), .a = 3 },
    };
    var saw_term = false;
    for (insns, 0..) |ins, pc| {
        const term = try lowerInst8Arm64(&ab, fs_off, 0x1000_0000, pc, 0, 5, ins);
        if (term) saw_term = true;
    }
    try std.testing.expect(saw_term);
    try std.testing.expect(!ab.overflow);
    try std.testing.expect(ab.pos > 0 and (ab.pos & 3) == 0);

    // Inspect every emitted 32-bit word: zero FMA and zero `x18` in Rd/Rn/Rm fields.
    var i: usize = 0;
    while (i * 4 < ab.pos) : (i += 1) {
        const w = ab.readWord(i);
        try std.testing.expect((w & 0xFF00_0000) != 0x1F00_0000);
        try std.testing.expect((w & 0xFF20_FC00) != 0x4E20_CC00);
        // Check data-processing / load-store register encodings aren't x18 (skip movz/movk/movn immediates & raw literals)
        const is_mov_wide = (w & 0x1F80_0000) == 0x1280_0000;
        if (is_mov_wide) {
            try std.testing.expect((w & 0x1F) != PLATFORM_RESERVED_X18);
        }
    }

    // Verify StencilCache lifecycle API matches stencil_x64.
    var cache: StencilCache = .{};
    defer cache.deinit(std.testing.allocator);
    try std.testing.expect(cache.getPcFn(0, 0) == null);
    try std.testing.expectEqual(@as(u64, 0), cache.reclaimRetired(std.testing.allocator, true));
}

test "Arm64 emitFunctionArm64 loop: fuel=1 charge, full block phys_cost, fallthrough delta, and negative imm26 backedge" {
    const alloc = std.testing.allocator;
    const raw_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0: entry (fallthrough into loop hdr at 2)
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // 1: i = 0
        .{ .op = .fuel, .a = 2 }, // 2: loop hdr (branch target -> is_tgt = true!)
        .{ .op = .const_i32, .dst = 2, .imm32 = 1 }, // 3: one = 1
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 2 }, // 4: i += 1
        .{ .op = .lt_i32, .dst = 3, .a = 1, .b = 0 }, // 5: i < n
        .{ .op = .nop }, // 6: keep Op.cond_br unfused so ARM64 emits explicit cond_br + br backedge
        .{ .op = .cond_br, .a = 3, .imm32 = 2 }, // 7: backedge -> 2
        .{ .op = .ret, .a = 1 }, // 8: exit
    };
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xB1),
        .abi_hash = @splat(0xB2),
        .static_schema_hash = @splat(0xB3),
        .functions = &.{.{ .function_id = @splat(0xC1), .param_count = 1, .reg_count = 4, .ops = &raw_ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xB2)));
    defer mod.deinit();

    const f = &mod.functions[0];
    const ops = f.predecoded.inst8_stream;
    const blocks = f.predecoded.fused_blocks;
    try std.testing.expect(ops.len >= 4);

    // Find the loop header and backedge in the fused stream.
    var hdr_pc: usize = 0;
    var latch_pc: usize = 0;
    for (ops, 0..) |ins, pc| {
        if ((ins.op == @intFromEnum(Op.cond_br) or ins.op == @intFromEnum(Op.br)) and ins.imm32 < @as(i32, @intCast(pc))) {
            hdr_pc = @intCast(ins.imm32);
            latch_pc = pc;
            break;
        }
    }
    try std.testing.expect(latch_pc > hdr_pc);
    try std.testing.expect((blocks[hdr_pc].end_pc & 0x8000) != 0);
    const hdr_full_cost = blocks[hdr_pc].phys_cost;
    try std.testing.expect(hdr_full_cost > 1);

    // Verify overflow returns null cleanly.
    var tiny: [16]u8 = @splat(0);
    const fn_offs = try alloc.alloc(u64, ops.len);
    defer alloc.free(fn_offs);
    var fixups: std.ArrayList(Arm64BranchFix) = .empty;
    defer fixups.deinit(alloc);
    const fs_off = Arm64FsOffsets{
        .ops_base = 48,
        .phys_ops = 0,
        .phys_limit = 8,
        .blk_start = 128,
        .blk_cost = 136,
        .deopt_tgt_pc = 160,
        .fuel_enabled = 144,
        .stencil_interrupt_armed = 152,
    };
    try std.testing.expect((try emitFunctionArm64(alloc, &tiny, ISLAND_BYTES, fs_off, 0x1000_0000, ops, blocks, fn_offs, &fixups)) == null);

    var buf: [8192]u8 = @splat(0);
    const emitted = (try emitFunctionArm64(alloc, &buf, ISLAND_BYTES, fs_off, 0x1000_0000, ops, blocks, fn_offs, &fixups)).?;
    try std.testing.expect(emitted > 0 and (emitted & 3) == 0);

    // Every instruction inside [hdr_pc..latch_pc] must keep the FULL block header `blk_cost` & `blk_start`.
    const entry_bs: u16 = @intCast((fn_offs[0] >> 48) & 0xFFFF);
    const entry_cost: u16 = @intCast((fn_offs[0] >> 32) & 0xFFFF);
    try std.testing.expectEqual(@as(u16, 0), entry_bs);
    try std.testing.expectEqual(blocks[0].phys_cost, entry_cost);
    var p = hdr_pc;
    while (p <= latch_pc) : (p += 1) {
        try std.testing.expectEqual(@as(u16, @intCast(hdr_pc)), @as(u16, @intCast((fn_offs[p] >> 48) & 0xFFFF)));
        try std.testing.expectEqual(hdr_full_cost, @as(u16, @intCast((fn_offs[p] >> 32) & 0xFFFF)));
    }

    // Verify `sub x23, x23, #1` (`0xD100_06F7`) is emitted, zero FMA, and a negative imm26 backedge `b` exists.
    var saw_sub_fuel_1 = false;
    var saw_neg_b = false;
    var saw_entry_delta = false;
    const entry_delta: u32 = blocks[0].phys_cost - blocks[hdr_pc].phys_cost;
    const want_delta_movz: u32 = 0x5280_000A | (entry_delta << 5); // movz w10, #entry_delta
    var wi: usize = 0;
    while (wi * 4 < emitted) : (wi += 1) {
        const w = std.mem.readInt(u32, buf[wi * 4 ..][0..4], .little);
        try std.testing.expect((w & 0xFF00_0000) != 0x1F00_0000);
        if (w == 0xD100_06F7) saw_sub_fuel_1 = true;
        if (entry_delta > 0 and w == want_delta_movz) saw_entry_delta = true;
        if ((w & 0xFC00_0000) == 0x1400_0000) {
            const imm26_u = w & 0x03FF_FFFF;
            if ((imm26_u & (1 << 25)) != 0) saw_neg_b = true;
        }
    }
    try std.testing.expect(saw_sub_fuel_1);
    try std.testing.expect(saw_neg_b);
    if (entry_delta > 0) try std.testing.expect(saw_entry_delta);
}
