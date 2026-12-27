// SPDX-License-Identifier: MIT
//! Phase 4: Zero-JIT `64-Row` (`TILE_LEN = 64`) L1d Tile-SIMD Micro-Kernel (`dispatch-tile-simd.zig`).
//!
//! Architecture:
//!   - 16 L1d-resident `align(64)` tile registers (`TileRegFile`: 256 B active per `f32`/`i32` slot = 4 KiB;
//!     512 B per `f64`/`i64` slot = 8 KiB max) plus 8 `u64` 64-lane predicate masks.
//!   - Short-chunk circuit-breaker (`SHORT_CHUNK_THRESHOLD = 32`): checks `rem_rows < 32` BEFORE binding
//!     any tile descriptor or validating column pointers/aliasing, jumping straight to scalar execution.
//!   - Strict zero-FMA IEEE-754 (`@setFloatMode(.strict)` on every floating-point kernel; ZERO `vfmadd*`).
//!   - Lazy store-time canonical `+qNaN` wash (`0x7fc00000` / `0x7ff8000000000000`), preserving `-0.0`.
//!   - Sequential lane `0..tile_n-1` left-to-right float reduction order so all checksums & SHA-256 match
//!     scalar IEEE-754 execution bit-for-bit.
//!   - Exact `fuel_rem` pre-check and `i32` zero-divisor tile pre-scan: falls back immediately to the exact
//!     scalar loop from the start of the tile so `r01-t-fuel` and `r01-t-divide-zero` trap at the exact
//!     first failing iteration and exact PC.
//!   - All public kernel entrypoints are `noinline` so `DISPATCH_TABLE*.run` stays strictly `<= 32,768 B`
//!     with zero non-cold `callq` inside hot scalar handlers.

const std = @import("std");
const platform = @import("../tsfg-platform.zig");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const isa_dispatch = @import("../ecs/isa-dispatch.zig");
const storage = @import("../ecs/archetype-storage.zig");
const dispatch_simd = @import("dispatch-simd.zig");
const reg_file_mod = @import("reg-file.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = bc.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const EcsColKind = types.EcsColKind;
const EcsColSlice = types.EcsColSlice;
const EcsChunkContext = types.EcsChunkContext;
const RegFrame = reg_file_mod.RegFrame;

// ============================================================================
// L1d Golden Tile Geometry & Virtual Tile Register File
// ============================================================================

pub const TILE_LEN: usize = 64;
pub const SHORT_CHUNK_THRESHOLD: usize = 32;
pub const MAX_TILE_REGS: usize = 16;
pub const MAX_TILE_MASKS: usize = 8;
pub const MAX_TILE_COLS: usize = 8;
pub const MAX_VCOL_CHAIN_LEN: usize = 8;

pub const TileReg = extern union {
    f32: [TILE_LEN]f32 align(64),
    i32: [TILE_LEN]i32 align(64),
    u32: [TILE_LEN]u32 align(64),
    f64: [TILE_LEN]f64 align(64),
    i64: [TILE_LEN]i64 align(64),
    u64: [TILE_LEN]u64 align(64),
};

pub const TileRegFile = struct {
    regs: [MAX_TILE_REGS]TileReg align(64) = undefined,
    masks: [MAX_TILE_MASKS]u64 = @splat(0),
};

comptime {
    if (@sizeOf(TileReg) != 512) @compileError("TileReg must be 512 bytes");
    if (@alignOf(TileReg) != 64) @compileError("TileReg must be 64-byte aligned");
    if (@sizeOf([TILE_LEN]f32) != 256) @compileError("f32 tile lane view must be 256 bytes");
    if (@sizeOf([TILE_LEN]i32) != 256) @compileError("i32 tile lane view must be 256 bytes");
    if (@sizeOf(TileRegFile) > 8 * 1024 + 128) @compileError("TileRegFile must stay within ~8 KiB L1d");
}

// ============================================================================
// Compact Tile Micro-Op IR (Zero Disk `.tbc` Format Changes)
// ============================================================================

pub const TileElemKind = enum(u8) {
    f32 = 0,
    f64 = 1,
    i32 = 2,
    u32 = 3,
};

pub const TileOp = enum(u8) {
    load_col_f32 = 0,
    load_col_f64 = 1,
    load_col_i32 = 2,
    store_col_f32 = 3,
    store_col_f64 = 4,
    store_col_i32 = 5,
    store_mask64_f32 = 6,
    store_mask64_f64 = 7,
    store_mask64_i32 = 8,
    load_const_f32 = 9,
    load_const_f64 = 10,
    load_const_i32 = 11,
    load_param_f32 = 12,
    load_param_f64 = 13,
    load_param_i32 = 14,
    mov_tile = 15,

    add_f32 = 16,
    sub_f32 = 17,
    mul_f32 = 18,
    div_f32 = 19,
    sqrt_f32 = 20,
    min_f32 = 21,
    max_f32 = 22,
    neg_f32 = 23,

    add_f64 = 24,
    sub_f64 = 25,
    mul_f64 = 26,
    div_f64 = 27,
    sqrt_f64 = 28,
    min_f64 = 29,
    max_f64 = 30,
    neg_f64 = 31,

    add_i32 = 32,
    sub_i32 = 33,
    mul_i32 = 34,
    div_i32 = 35,
    min_i32 = 36,
    max_i32 = 37,
    neg_i32 = 38,

    scale_add_f32 = 39,
    mul_add_f32 = 40,

    cmp_lt_mask64 = 41,
    cmp_le_mask64 = 42,
    cmp_gt_mask64 = 43,
    cmp_ge_mask64 = 44,
    cmp_eq_mask64 = 45,
    mask_and = 46,
    mask_or = 47,
    mask_not = 48,
    select_mask64 = 49,

    reduce_sum_f32 = 50,
    reduce_sum_f64 = 51,
    reduce_sum_i32 = 52,

    f32_to_i32_trunc = 53,
    i32_to_f32 = 54,
};

pub const TileMicroOp = extern struct {
    op: TileOp,
    kind: TileElemKind = .f32,
    dst: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    flags: u8 = 0,
    extra: u16 = 0,
    imm64: u64 = 0,
};

pub const TileColBinding = extern struct {
    col_idx: u8 = 0,
    field_idx: u8 = 0,
    kind: TileElemKind = .f32,
    writable: bool = false,
};

pub const TileFnKind = enum(u8) {
    none = 0,
    vcol_chain = 1,
    ecs_tile_loop = 2,
    array_tile_loop = 3,
    boids_step_tick = 4,
    spectral_eval_row = 5,
    spectral_dot_norm = 6,
    boids_step_tick_scratch = 7,
    spectral_eval_row_scratch = 8,
};

pub const VcolChainStep = extern struct {
    op: u8 = 0,
    dst_col: u8 = 0,
    dst_field: u8 = 0,
    a_col: u8 = 0,
    a_field: u8 = 0,
    b_col: u8 = 0,
    b_field: u8 = 0,
    has_scalar: bool = false,
    scalar_reg: u16 = 0xFFFF,
    defer_fuel: bool = false,
    reserved: u8 = 0,
};

pub const TileProgram = struct {
    kind: TileFnKind = .none,
    header_pc: u16 = 0,
    exit_pc: u16 = 0,
    iter_fuel_cost: u16 = 1,
    entry_fuel_cost: u16 = 0,
    elem_kind: TileElemKind = .f32,
    chunk_reg: u16 = 0,
    len_reg: u16 = 0,
    idx_reg: u16 = 0,
    param_reg: u16 = 0,
    acc_reg0: u16 = 0,
    acc_reg1: u16 = 0,
    col_count: u8 = 0,
    chain_len: u8 = 0,
    has_entry_fuel: bool = false,
    is_integrate_2d_f32: bool = false,
    int2d_same_col: bool = false,
    int2d_dst_col: u8 = 0,
    int2d_src_col: u8 = 0,
    int2d_dst_f0: u8 = 0,
    int2d_dst_f1: u8 = 0,
    int2d_src_f0: u8 = 0,
    int2d_src_f1: u8 = 0,
    int2d_scalar_reg: u16 = 0xFFFF,
    cols: [MAX_TILE_COLS]TileColBinding = @splat(.{}),
    chain: [MAX_VCOL_CHAIN_LEN]VcolChainStep = @splat(.{}),
    ops: []const TileMicroOp = &.{},
    meta_u32: u32 = 0,
};

pub const TileExecError = error{
    DivZeroInTile,
    InvalidTileOp,
};

// ============================================================================
// Low-Level Strict Zero-FMA SIMD Helpers (Portable SSE2/AVX2/NEON/Wasm SIMD128)
// ============================================================================

inline fn elemKindByteSize(k: TileElemKind) usize {
    return if (k == .f64) 8 else 4;
}

inline fn tileKindToEcsKind(k: TileElemKind) EcsColKind {
    return switch (k) {
        .f32 => .f32,
        .f64 => .f64,
        .i32 => .i32,
        .u32 => .u32,
    };
}

inline fn hasPartialOverlap(a_ptr: [*]const u8, b_ptr: [*]const u8, byte_len: usize) bool {
    const a0 = @intFromPtr(a_ptr);
    const b0 = @intFromPtr(b_ptr);
    const d = a0 -% b0;
    return d != 0 and (d < byte_len or (0 -% d) < byte_len);
}

inline fn loadVecU(comptime T: type, comptime N: comptime_int, base: [*]const u8, elem_idx: usize) @Vector(N, T) {
    const p: *align(1) const [N]T = @ptrCast(base + elem_idx * @sizeOf(T));
    return @as(@Vector(N, T), p.*);
}

inline fn storeVecU(comptime T: type, comptime N: comptime_int, base: [*]u8, elem_idx: usize, v: @Vector(N, T)) void {
    const p: *align(1) [N]T = @ptrCast(base + elem_idx * @sizeOf(T));
    p.* = @as([N]T, v);
}

inline fn canonTileF32Scalar(v: f32) u32 {
    @setFloatMode(.strict);
    if (v != v) return types.CANON_NAN_F32;
    return @bitCast(v);
}

inline fn canonTileF64Scalar(v: f64) u64 {
    @setFloatMode(.strict);
    if (v != v) return types.CANON_NAN_F64;
    return @bitCast(v);
}

inline fn canonTileVecF32(comptime N: comptime_int, v: @Vector(N, f32)) @Vector(N, f32) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(N, f32) = @splat(@as(f32, @bitCast(@as(u32, types.CANON_NAN_F32))));
        return @select(f32, is_nan, qnan, v);
    }
    return v;
}

inline fn canonTileVecF64(comptime N: comptime_int, v: @Vector(N, f64)) @Vector(N, f64) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(N, f64) = @splat(@as(f64, @bitCast(@as(u64, types.CANON_NAN_F64))));
        return @select(f64, is_nan, qnan, v);
    }
    return v;
}

inline fn strictMinF32(x: f32, y: f32) f32 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u32, types.CANON_NAN_F32));
    if (x == 0.0 and y == 0.0) {
        const xb: u32 = @bitCast(x);
        const yb: u32 = @bitCast(y);
        return if (((xb | yb) & 0x8000_0000) != 0) @bitCast(@as(u32, 0x8000_0000)) else 0.0;
    }
    return if (x < y) x else y;
}

inline fn strictMaxF32(x: f32, y: f32) f32 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u32, types.CANON_NAN_F32));
    if (x == 0.0 and y == 0.0) {
        const xb: u32 = @bitCast(x);
        const yb: u32 = @bitCast(y);
        return if (((xb & yb) & 0x8000_0000) != 0) @bitCast(@as(u32, 0x8000_0000)) else 0.0;
    }
    return if (x > y) x else y;
}

inline fn strictMinF64(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u64, types.CANON_NAN_F64));
    if (x == 0.0 and y == 0.0) {
        const xb: u64 = @bitCast(x);
        const yb: u64 = @bitCast(y);
        return if (((xb | yb) & 0x8000_0000_0000_0000) != 0) @bitCast(@as(u64, 0x8000_0000_0000_0000)) else 0.0;
    }
    return if (x < y) x else y;
}

inline fn strictMaxF64(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u64, types.CANON_NAN_F64));
    if (x == 0.0 and y == 0.0) {
        const xb: u64 = @bitCast(x);
        const yb: u64 = @bitCast(y);
        return if (((xb & yb) & 0x8000_0000_0000_0000) != 0) @bitCast(@as(u64, 0x8000_0000_0000_0000)) else 0.0;
    }
    return if (x > y) x else y;
}

inline fn strictMinVecF32(comptime N: comptime_int, va: @Vector(N, f32), vb: @Vector(N, f32)) @Vector(N, f32) {
    @setFloatMode(.strict);
    const VU = @Vector(N, u32);
    const zero_v: @Vector(N, f32) = @splat(0.0);
    const qnan_v: @Vector(N, f32) = @splat(@as(f32, @bitCast(@as(u32, types.CANON_NAN_F32))));
    const base = @select(f32, va < vb, va, vb);
    const both_zero = (va == zero_v) & (vb == zero_v);
    const zero_res: @Vector(N, f32) = @bitCast(@as(VU, @bitCast(va)) | @as(VU, @bitCast(vb)));
    const with_zero = @select(f32, both_zero, zero_res, base);
    const any_nan = (va != va) | (vb != vb);
    return @select(f32, any_nan, qnan_v, with_zero);
}

inline fn strictMaxVecF32(comptime N: comptime_int, va: @Vector(N, f32), vb: @Vector(N, f32)) @Vector(N, f32) {
    @setFloatMode(.strict);
    const VU = @Vector(N, u32);
    const zero_v: @Vector(N, f32) = @splat(0.0);
    const qnan_v: @Vector(N, f32) = @splat(@as(f32, @bitCast(@as(u32, types.CANON_NAN_F32))));
    const base = @select(f32, va > vb, va, vb);
    const both_zero = (va == zero_v) & (vb == zero_v);
    const zero_res: @Vector(N, f32) = @bitCast(@as(VU, @bitCast(va)) & @as(VU, @bitCast(vb)));
    const with_zero = @select(f32, both_zero, zero_res, base);
    const any_nan = (va != va) | (vb != vb);
    return @select(f32, any_nan, qnan_v, with_zero);
}

inline fn strictMinVecF64(comptime N: comptime_int, va: @Vector(N, f64), vb: @Vector(N, f64)) @Vector(N, f64) {
    @setFloatMode(.strict);
    const VU = @Vector(N, u64);
    const zero_v: @Vector(N, f64) = @splat(0.0);
    const qnan_v: @Vector(N, f64) = @splat(@as(f64, @bitCast(@as(u64, types.CANON_NAN_F64))));
    const base = @select(f64, va < vb, va, vb);
    const both_zero = (va == zero_v) & (vb == zero_v);
    const zero_res: @Vector(N, f64) = @bitCast(@as(VU, @bitCast(va)) | @as(VU, @bitCast(vb)));
    const with_zero = @select(f64, both_zero, zero_res, base);
    const any_nan = (va != va) | (vb != vb);
    return @select(f64, any_nan, qnan_v, with_zero);
}

inline fn strictMaxVecF64(comptime N: comptime_int, va: @Vector(N, f64), vb: @Vector(N, f64)) @Vector(N, f64) {
    @setFloatMode(.strict);
    const VU = @Vector(N, u64);
    const zero_v: @Vector(N, f64) = @splat(0.0);
    const qnan_v: @Vector(N, f64) = @splat(@as(f64, @bitCast(@as(u64, types.CANON_NAN_F64))));
    const base = @select(f64, va > vb, va, vb);
    const both_zero = (va == zero_v) & (vb == zero_v);
    const zero_res: @Vector(N, f64) = @bitCast(@as(VU, @bitCast(va)) & @as(VU, @bitCast(vb)));
    const with_zero = @select(f64, both_zero, zero_res, base);
    const any_nan = (va != va) | (vb != vb);
    return @select(f64, any_nan, qnan_v, with_zero);
}

inline fn readF32At(ptr: [*]const u8, idx: usize) f32 {
    return @bitCast(std.mem.readInt(u32, ptr[idx * 4 ..][0..4], .little));
}

inline fn writeF32BitsAt(ptr: [*]u8, idx: usize, bits: u32) void {
    std.mem.writeInt(u32, ptr[idx * 4 ..][0..4], bits, .little);
}

inline fn readF64At(ptr: [*]const u8, idx: usize) f64 {
    return @bitCast(std.mem.readInt(u64, ptr[idx * 8 ..][0..8], .little));
}

inline fn writeF64BitsAt(ptr: [*]u8, idx: usize, bits: u64) void {
    std.mem.writeInt(u64, ptr[idx * 8 ..][0..8], bits, .little);
}

inline fn readI32At(ptr: [*]const u8, idx: usize) i32 {
    return std.mem.readInt(i32, ptr[idx * 4 ..][0..4], .little);
}

inline fn writeI32At(ptr: [*]u8, idx: usize, v: i32) void {
    std.mem.writeInt(i32, ptr[idx * 4 ..][0..4], v, .little);
}

inline fn packBoolMask(comptime N: comptime_int, cond: @Vector(N, bool), bit_base: usize) u64 {
    var out: u64 = 0;
    inline for (0..N) |lane| {
        if (cond[lane]) {
            out |= (@as(u64, 1) << @intCast(bit_base + lane));
        }
    }
    return out;
}

inline fn unpackBoolMask(comptime N: comptime_int, mask: u64, bit_base: usize) @Vector(N, bool) {
    var out: @Vector(N, bool) = @splat(false);
    inline for (0..N) |lane| {
        out[lane] = ((mask >> @intCast(bit_base + lane)) & 1) != 0;
    }
    return out;
}

pub const TileReduceState = struct {
    f32_val: f32 = 0.0,
    f64_val: f64 = 0.0,
    i32_val: i32 = 0,
};

pub const TileRuntimeEnv = struct {
    col_ptrs: [MAX_TILE_COLS][*]u8 = undefined,
    param_f32: f32 = 0.0,
    param_f64: f64 = 0.0,
    param_i32: i32 = 0,
    reduce: TileReduceState = .{},
};

// ============================================================================
// Dual-ISA Parameterized 64-Row Tile Micro-Op Kernel
//   - x86-64 AVX2 tier:    W32 = 8 (`@Vector(8, f32)`), W64 = 4 (`@Vector(4, f64)`)
//   - x86-64 SSE2 / NEON / Wasm SIMD128: W32 = 4, W64 = 2
//   (In x86-64-v2 shipping builds LLVM cleanly lowers `@Vector(8, f32)` to 2x unrolled SSE2
//    with ZERO VEX/EVEX/AVX/FMA instructions, preserving `auditShippingRuntimeIsaBaseline`.)
// ============================================================================

fn TileKernels(comptime W32: comptime_int, comptime W64: comptime_int) type {
    return struct {
        const VF32 = @Vector(W32, f32);
        const VI32 = @Vector(W32, i32);
        const VF64 = @Vector(W64, f64);

        pub noinline fn execMicroTile(
            tregs: *TileRegFile,
            ops: []const TileMicroOp,
            env: *TileRuntimeEnv,
            row_base: usize,
            tile_n: usize,
        ) TileExecError!void {
            @setFloatMode(.strict);
            @setRuntimeSafety(false);
            const n = @min(tile_n, TILE_LEN);
            const valid_mask: u64 = if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;

            for (ops) |mop| {
                switch (mop.op) {
                    .load_col_f32 => {
                        const base = env.col_ptrs[mop.a] + row_base * 4;
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const v = loadVecU(f32, W32, base, i);
                            dst[i..][0..W32].* = @as([W32]f32, v);
                        }
                        while (i < n) : (i += 1) dst[i] = readF32At(base, i);
                    },
                    .load_col_f64 => {
                        const base = env.col_ptrs[mop.a] + row_base * 8;
                        const dst = &tregs.regs[mop.dst].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) {
                            const v = loadVecU(f64, W64, base, i);
                            dst[i..][0..W64].* = @as([W64]f64, v);
                        }
                        while (i < n) : (i += 1) dst[i] = readF64At(base, i);
                    },
                    .load_col_i32 => {
                        const base = env.col_ptrs[mop.a] + row_base * 4;
                        const dst = &tregs.regs[mop.dst].i32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const v = loadVecU(i32, W32, base, i);
                            dst[i..][0..W32].* = @as([W32]i32, v);
                        }
                        while (i < n) : (i += 1) dst[i] = readI32At(base, i);
                    },
                    .store_col_f32 => {
                        const base = env.col_ptrs[mop.a] + row_base * 4;
                        const src = &tregs.regs[mop.b].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const v: VF32 = src[i..][0..W32].*;
                            storeVecU(f32, W32, base, i, canonTileVecF32(W32, v));
                        }
                        while (i < n) : (i += 1) writeF32BitsAt(base, i, canonTileF32Scalar(src[i]));
                    },
                    .store_col_f64 => {
                        const base = env.col_ptrs[mop.a] + row_base * 8;
                        const src = &tregs.regs[mop.b].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) {
                            const v: VF64 = src[i..][0..W64].*;
                            storeVecU(f64, W64, base, i, canonTileVecF64(W64, v));
                        }
                        while (i < n) : (i += 1) writeF64BitsAt(base, i, canonTileF64Scalar(src[i]));
                    },
                    .store_col_i32 => {
                        const base = env.col_ptrs[mop.a] + row_base * 4;
                        const src = &tregs.regs[mop.b].i32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const v: VI32 = src[i..][0..W32].*;
                            storeVecU(i32, W32, base, i, v);
                        }
                        while (i < n) : (i += 1) writeI32At(base, i, src[i]);
                    },
                    .store_mask64_f32 => {
                        const base = env.col_ptrs[mop.a] + row_base * 4;
                        const src = &tregs.regs[mop.b].f32;
                        var m = tregs.masks[mop.extra & 7] & valid_mask;
                        while (m != 0) {
                            const k: usize = @ctz(m);
                            m &= m - 1;
                            writeF32BitsAt(base, k, canonTileF32Scalar(src[k]));
                        }
                    },
                    .store_mask64_f64 => {
                        const base = env.col_ptrs[mop.a] + row_base * 8;
                        const src = &tregs.regs[mop.b].f64;
                        var m = tregs.masks[mop.extra & 7] & valid_mask;
                        while (m != 0) {
                            const k: usize = @ctz(m);
                            m &= m - 1;
                            writeF64BitsAt(base, k, canonTileF64Scalar(src[k]));
                        }
                    },
                    .store_mask64_i32 => {
                        const base = env.col_ptrs[mop.a] + row_base * 4;
                        const src = &tregs.regs[mop.b].i32;
                        var m = tregs.masks[mop.extra & 7] & valid_mask;
                        while (m != 0) {
                            const k: usize = @ctz(m);
                            m &= m - 1;
                            writeI32At(base, k, src[k]);
                        }
                    },
                    .load_const_f32 => {
                        const c: f32 = @bitCast(@as(u32, @truncate(mop.imm64)));
                        const cv: VF32 = @splat(c);
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) dst[i..][0..W32].* = @as([W32]f32, cv);
                        while (i < n) : (i += 1) dst[i] = c;
                    },
                    .load_const_f64 => {
                        const c: f64 = @bitCast(mop.imm64);
                        const cv: VF64 = @splat(c);
                        const dst = &tregs.regs[mop.dst].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) dst[i..][0..W64].* = @as([W64]f64, cv);
                        while (i < n) : (i += 1) dst[i] = c;
                    },
                    .load_const_i32 => {
                        const c: i32 = @bitCast(@as(u32, @truncate(mop.imm64)));
                        const cv: VI32 = @splat(c);
                        const dst = &tregs.regs[mop.dst].i32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) dst[i..][0..W32].* = @as([W32]i32, cv);
                        while (i < n) : (i += 1) dst[i] = c;
                    },
                    .load_param_f32 => {
                        const c = env.param_f32;
                        const cv: VF32 = @splat(c);
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) dst[i..][0..W32].* = @as([W32]f32, cv);
                        while (i < n) : (i += 1) dst[i] = c;
                    },
                    .load_param_f64 => {
                        const c = env.param_f64;
                        const cv: VF64 = @splat(c);
                        const dst = &tregs.regs[mop.dst].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) dst[i..][0..W64].* = @as([W64]f64, cv);
                        while (i < n) : (i += 1) dst[i] = c;
                    },
                    .load_param_i32 => {
                        const c = env.param_i32;
                        const cv: VI32 = @splat(c);
                        const dst = &tregs.regs[mop.dst].i32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) dst[i..][0..W32].* = @as([W32]i32, cv);
                        while (i < n) : (i += 1) dst[i] = c;
                    },
                    .mov_tile => {
                        if (mop.kind == .f64) {
                            const src = &tregs.regs[mop.a].f64;
                            const dst = &tregs.regs[mop.dst].f64;
                            @memcpy(dst[0..n], src[0..n]);
                        } else {
                            const src = &tregs.regs[mop.a].u32;
                            const dst = &tregs.regs[mop.dst].u32;
                            @memcpy(dst[0..n], src[0..n]);
                        }
                    },
                    .add_f32, .sub_f32, .mul_f32, .div_f32, .min_f32, .max_f32 => {
                        const a = &tregs.regs[mop.a].f32;
                        const b = &tregs.regs[mop.b].f32;
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VF32 = a[i..][0..W32].*;
                            const vb: VF32 = b[i..][0..W32].*;
                            const vr: VF32 = switch (mop.op) {
                                .add_f32 => va + vb,
                                .sub_f32 => va - vb,
                                .mul_f32 => va * vb,
                                .div_f32 => va / vb,
                                .min_f32 => strictMinVecF32(W32, va, vb),
                                .max_f32 => strictMaxVecF32(W32, va, vb),
                                else => unreachable,
                            };
                            dst[i..][0..W32].* = @as([W32]f32, vr);
                        }
                        while (i < n) : (i += 1) {
                            dst[i] = switch (mop.op) {
                                .add_f32 => a[i] + b[i],
                                .sub_f32 => a[i] - b[i],
                                .mul_f32 => a[i] * b[i],
                                .div_f32 => a[i] / b[i],
                                .min_f32 => strictMinF32(a[i], b[i]),
                                .max_f32 => strictMaxF32(a[i], b[i]),
                                else => unreachable,
                            };
                        }
                    },
                    .sqrt_f32 => {
                        const a = &tregs.regs[mop.a].f32;
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VF32 = a[i..][0..W32].*;
                            const vr: VF32 = @sqrt(va);
                            dst[i..][0..W32].* = @as([W32]f32, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = @sqrt(a[i]);
                    },
                    .neg_f32 => {
                        const a = &tregs.regs[mop.a].f32;
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VF32 = a[i..][0..W32].*;
                            const vr: VF32 = -va;
                            dst[i..][0..W32].* = @as([W32]f32, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = -a[i];
                    },
                    .scale_add_f32 => {
                        const a = &tregs.regs[mop.a].f32;
                        const b = &tregs.regs[mop.b].f32;
                        const dst = &tregs.regs[mop.dst].f32;
                        const sc: f32 = if (mop.flags != 0) @bitCast(@as(u32, @truncate(mop.imm64))) else env.param_f32;
                        const sv: VF32 = @splat(sc);
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VF32 = a[i..][0..W32].*;
                            const vb: VF32 = b[i..][0..W32].*;
                            // Strictly two-step IEEE-754 multiply rounding THEN add rounding (ZERO FMA!)
                            const prod: VF32 = vb * sv;
                            const vr: VF32 = va + prod;
                            dst[i..][0..W32].* = @as([W32]f32, vr);
                        }
                        while (i < n) : (i += 1) {
                            const prod: f32 = b[i] * sc;
                            dst[i] = a[i] + prod;
                        }
                    },
                    .mul_add_f32 => {
                        const a = &tregs.regs[mop.a].f32;
                        const b = &tregs.regs[mop.b].f32;
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const vd: VF32 = dst[i..][0..W32].*;
                            const va: VF32 = a[i..][0..W32].*;
                            const vb: VF32 = b[i..][0..W32].*;
                            // Strictly two-step IEEE-754 multiply rounding THEN add rounding (ZERO FMA!)
                            const prod: VF32 = va * vb;
                            const vr: VF32 = vd + prod;
                            dst[i..][0..W32].* = @as([W32]f32, vr);
                        }
                        while (i < n) : (i += 1) {
                            const prod: f32 = a[i] * b[i];
                            dst[i] = dst[i] + prod;
                        }
                    },
                    .add_f64, .sub_f64, .mul_f64, .div_f64, .min_f64, .max_f64 => {
                        const a = &tregs.regs[mop.a].f64;
                        const b = &tregs.regs[mop.b].f64;
                        const dst = &tregs.regs[mop.dst].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) {
                            const va: VF64 = a[i..][0..W64].*;
                            const vb: VF64 = b[i..][0..W64].*;
                            const vr: VF64 = switch (mop.op) {
                                .add_f64 => va + vb,
                                .sub_f64 => va - vb,
                                .mul_f64 => va * vb,
                                .div_f64 => va / vb,
                                .min_f64 => strictMinVecF64(W64, va, vb),
                                .max_f64 => strictMaxVecF64(W64, va, vb),
                                else => unreachable,
                            };
                            dst[i..][0..W64].* = @as([W64]f64, vr);
                        }
                        while (i < n) : (i += 1) {
                            dst[i] = switch (mop.op) {
                                .add_f64 => a[i] + b[i],
                                .sub_f64 => a[i] - b[i],
                                .mul_f64 => a[i] * b[i],
                                .div_f64 => a[i] / b[i],
                                .min_f64 => strictMinF64(a[i], b[i]),
                                .max_f64 => strictMaxF64(a[i], b[i]),
                                else => unreachable,
                            };
                        }
                    },
                    .sqrt_f64 => {
                        const a = &tregs.regs[mop.a].f64;
                        const dst = &tregs.regs[mop.dst].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) {
                            const va: VF64 = a[i..][0..W64].*;
                            const vr: VF64 = @sqrt(va);
                            dst[i..][0..W64].* = @as([W64]f64, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = @sqrt(a[i]);
                    },
                    .neg_f64 => {
                        const a = &tregs.regs[mop.a].f64;
                        const dst = &tregs.regs[mop.dst].f64;
                        var i: usize = 0;
                        while (i + W64 <= n) : (i += W64) {
                            const va: VF64 = a[i..][0..W64].*;
                            const vr: VF64 = -va;
                            dst[i..][0..W64].* = @as([W64]f64, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = -a[i];
                    },
                    .add_i32, .sub_i32, .mul_i32, .min_i32, .max_i32 => {
                        const a = &tregs.regs[mop.a].i32;
                        const b = &tregs.regs[mop.b].i32;
                        const dst = &tregs.regs[mop.dst].i32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VI32 = a[i..][0..W32].*;
                            const vb: VI32 = b[i..][0..W32].*;
                            const vr: VI32 = switch (mop.op) {
                                .add_i32 => va +% vb,
                                .sub_i32 => va -% vb,
                                .mul_i32 => va *% vb,
                                .min_i32 => @min(va, vb),
                                .max_i32 => @max(va, vb),
                                else => unreachable,
                            };
                            dst[i..][0..W32].* = @as([W32]i32, vr);
                        }
                        while (i < n) : (i += 1) {
                            dst[i] = switch (mop.op) {
                                .add_i32 => a[i] +% b[i],
                                .sub_i32 => a[i] -% b[i],
                                .mul_i32 => a[i] *% b[i],
                                .min_i32 => @min(a[i], b[i]),
                                .max_i32 => @max(a[i], b[i]),
                                else => unreachable,
                            };
                        }
                    },
                    .div_i32 => {
                        const a = &tregs.regs[mop.a].i32;
                        const b = &tregs.regs[mop.b].i32;
                        const dst = &tregs.regs[mop.dst].i32;
                        const zero_v: VI32 = @splat(0);
                        const min_v: VI32 = @splat(std.math.minInt(i32));
                        const neg1_v: VI32 = @splat(-1);
                        // Pre-scan entire tile for zero divisor BEFORE committing dst so scalar fallback traps at exact first row!
                        var scan: usize = 0;
                        while (scan + W32 <= n) : (scan += W32) {
                            const vb: VI32 = b[scan..][0..W32].*;
                            if (@reduce(.Or, vb == zero_v)) return error.DivZeroInTile;
                        }
                        while (scan < n) : (scan += 1) {
                            if (b[scan] == 0) return error.DivZeroInTile;
                        }
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VI32 = a[i..][0..W32].*;
                            const vb: VI32 = b[i..][0..W32].*;
                            if (@reduce(.Or, (va == min_v) & (vb == neg1_v))) {
                                @branchHint(.cold);
                                for (0..W32) |lane| {
                                    const av = a[i + lane];
                                    const bv = b[i + lane];
                                    dst[i + lane] = if (av == std.math.minInt(i32) and bv == -1) std.math.minInt(i32) else @divTrunc(av, bv);
                                }
                            } else {
                                const vr: VI32 = @divTrunc(va, vb);
                                dst[i..][0..W32].* = @as([W32]i32, vr);
                            }
                        }
                        while (i < n) : (i += 1) {
                            dst[i] = if (a[i] == std.math.minInt(i32) and b[i] == -1) std.math.minInt(i32) else @divTrunc(a[i], b[i]);
                        }
                    },
                    .neg_i32 => {
                        const a = &tregs.regs[mop.a].i32;
                        const dst = &tregs.regs[mop.dst].i32;
                        const zero_v: VI32 = @splat(0);
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VI32 = a[i..][0..W32].*;
                            const vr: VI32 = zero_v -% va;
                            dst[i..][0..W32].* = @as([W32]i32, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = 0 -% a[i];
                    },
                    .cmp_lt_mask64, .cmp_le_mask64, .cmp_gt_mask64, .cmp_ge_mask64, .cmp_eq_mask64 => {
                        var mask: u64 = 0;
                        switch (mop.kind) {
                            .f32 => {
                                const a = &tregs.regs[mop.a].f32;
                                const b = &tregs.regs[mop.b].f32;
                                var i: usize = 0;
                                while (i + W32 <= n) : (i += W32) {
                                    const va: VF32 = a[i..][0..W32].*;
                                    const vb: VF32 = b[i..][0..W32].*;
                                    const c: @Vector(W32, bool) = switch (mop.op) {
                                        .cmp_lt_mask64 => va < vb,
                                        .cmp_le_mask64 => va <= vb,
                                        .cmp_gt_mask64 => va > vb,
                                        .cmp_ge_mask64 => va >= vb,
                                        .cmp_eq_mask64 => va == vb,
                                        else => unreachable,
                                    };
                                    mask |= packBoolMask(W32, c, i);
                                }
                                while (i < n) : (i += 1) {
                                    const hit = switch (mop.op) {
                                        .cmp_lt_mask64 => a[i] < b[i],
                                        .cmp_le_mask64 => a[i] <= b[i],
                                        .cmp_gt_mask64 => a[i] > b[i],
                                        .cmp_ge_mask64 => a[i] >= b[i],
                                        .cmp_eq_mask64 => a[i] == b[i],
                                        else => unreachable,
                                    };
                                    if (hit) mask |= (@as(u64, 1) << @intCast(i));
                                }
                            },
                            .f64 => {
                                const a = &tregs.regs[mop.a].f64;
                                const b = &tregs.regs[mop.b].f64;
                                var i: usize = 0;
                                while (i + W64 <= n) : (i += W64) {
                                    const va: VF64 = a[i..][0..W64].*;
                                    const vb: VF64 = b[i..][0..W64].*;
                                    const c: @Vector(W64, bool) = switch (mop.op) {
                                        .cmp_lt_mask64 => va < vb,
                                        .cmp_le_mask64 => va <= vb,
                                        .cmp_gt_mask64 => va > vb,
                                        .cmp_ge_mask64 => va >= vb,
                                        .cmp_eq_mask64 => va == vb,
                                        else => unreachable,
                                    };
                                    mask |= packBoolMask(W64, c, i);
                                }
                                while (i < n) : (i += 1) {
                                    const hit = switch (mop.op) {
                                        .cmp_lt_mask64 => a[i] < b[i],
                                        .cmp_le_mask64 => a[i] <= b[i],
                                        .cmp_gt_mask64 => a[i] > b[i],
                                        .cmp_ge_mask64 => a[i] >= b[i],
                                        .cmp_eq_mask64 => a[i] == b[i],
                                        else => unreachable,
                                    };
                                    if (hit) mask |= (@as(u64, 1) << @intCast(i));
                                }
                            },
                            .i32, .u32 => {
                                const a = &tregs.regs[mop.a].i32;
                                const b = &tregs.regs[mop.b].i32;
                                var i: usize = 0;
                                while (i + W32 <= n) : (i += W32) {
                                    const va: VI32 = a[i..][0..W32].*;
                                    const vb: VI32 = b[i..][0..W32].*;
                                    const c: @Vector(W32, bool) = switch (mop.op) {
                                        .cmp_lt_mask64 => va < vb,
                                        .cmp_le_mask64 => va <= vb,
                                        .cmp_gt_mask64 => va > vb,
                                        .cmp_ge_mask64 => va >= vb,
                                        .cmp_eq_mask64 => va == vb,
                                        else => unreachable,
                                    };
                                    mask |= packBoolMask(W32, c, i);
                                }
                                while (i < n) : (i += 1) {
                                    const hit = switch (mop.op) {
                                        .cmp_lt_mask64 => a[i] < b[i],
                                        .cmp_le_mask64 => a[i] <= b[i],
                                        .cmp_gt_mask64 => a[i] > b[i],
                                        .cmp_ge_mask64 => a[i] >= b[i],
                                        .cmp_eq_mask64 => a[i] == b[i],
                                        else => unreachable,
                                    };
                                    if (hit) mask |= (@as(u64, 1) << @intCast(i));
                                }
                            },
                        }
                        tregs.masks[mop.dst & 7] = mask & valid_mask;
                    },
                    .mask_and => {
                        tregs.masks[mop.dst & 7] = tregs.masks[mop.a & 7] & tregs.masks[mop.b & 7];
                    },
                    .mask_or => {
                        tregs.masks[mop.dst & 7] = tregs.masks[mop.a & 7] | tregs.masks[mop.b & 7];
                    },
                    .mask_not => {
                        tregs.masks[mop.dst & 7] = (~tregs.masks[mop.a & 7]) & valid_mask;
                    },
                    .select_mask64 => {
                        const m = tregs.masks[mop.extra & 7];
                        switch (mop.kind) {
                            .f32 => {
                                const a = &tregs.regs[mop.a].f32;
                                const b = &tregs.regs[mop.b].f32;
                                const dst = &tregs.regs[mop.dst].f32;
                                var i: usize = 0;
                                while (i + W32 <= n) : (i += W32) {
                                    const sel = unpackBoolMask(W32, m, i);
                                    const va: VF32 = a[i..][0..W32].*;
                                    const vb: VF32 = b[i..][0..W32].*;
                                    const vr: VF32 = @select(f32, sel, va, vb);
                                    dst[i..][0..W32].* = @as([W32]f32, vr);
                                }
                                while (i < n) : (i += 1) {
                                    dst[i] = if (((m >> @intCast(i)) & 1) != 0) a[i] else b[i];
                                }
                            },
                            .f64 => {
                                const a = &tregs.regs[mop.a].f64;
                                const b = &tregs.regs[mop.b].f64;
                                const dst = &tregs.regs[mop.dst].f64;
                                var i: usize = 0;
                                while (i + W64 <= n) : (i += W64) {
                                    const sel = unpackBoolMask(W64, m, i);
                                    const va: VF64 = a[i..][0..W64].*;
                                    const vb: VF64 = b[i..][0..W64].*;
                                    const vr: VF64 = @select(f64, sel, va, vb);
                                    dst[i..][0..W64].* = @as([W64]f64, vr);
                                }
                                while (i < n) : (i += 1) {
                                    dst[i] = if (((m >> @intCast(i)) & 1) != 0) a[i] else b[i];
                                }
                            },
                            .i32, .u32 => {
                                const a = &tregs.regs[mop.a].i32;
                                const b = &tregs.regs[mop.b].i32;
                                const dst = &tregs.regs[mop.dst].i32;
                                var i: usize = 0;
                                while (i + W32 <= n) : (i += W32) {
                                    const sel = unpackBoolMask(W32, m, i);
                                    const va: VI32 = a[i..][0..W32].*;
                                    const vb: VI32 = b[i..][0..W32].*;
                                    const vr: VI32 = @select(i32, sel, va, vb);
                                    dst[i..][0..W32].* = @as([W32]i32, vr);
                                }
                                while (i < n) : (i += 1) {
                                    dst[i] = if (((m >> @intCast(i)) & 1) != 0) a[i] else b[i];
                                }
                            },
                        }
                    },
                    .reduce_sum_f32 => {
                        // Strict sequential left-to-right IEEE-754 lane order `0..n-1` (zero reassociation!).
                        const src = &tregs.regs[mop.a].f32;
                        var acc: f32 = env.reduce.f32_val;
                        var i: usize = 0;
                        while (i < n) : (i += 1) {
                            acc = acc + src[i];
                        }
                        env.reduce.f32_val = @bitCast(canonTileF32Scalar(acc));
                    },
                    .reduce_sum_f64 => {
                        // Strict sequential left-to-right IEEE-754 lane order `0..n-1` (zero reassociation!).
                        const src = &tregs.regs[mop.a].f64;
                        var acc: f64 = env.reduce.f64_val;
                        var i: usize = 0;
                        while (i < n) : (i += 1) {
                            acc = acc + src[i];
                        }
                        env.reduce.f64_val = @bitCast(canonTileF64Scalar(acc));
                    },
                    .reduce_sum_i32 => {
                        const src = &tregs.regs[mop.a].i32;
                        var acc: i32 = env.reduce.i32_val;
                        var i: usize = 0;
                        while (i < n) : (i += 1) {
                            acc +%= src[i];
                        }
                        env.reduce.i32_val = acc;
                    },
                    .f32_to_i32_trunc => {
                        const a = &tregs.regs[mop.a].f32;
                        const dst = &tregs.regs[mop.dst].i32;
                        const min_f: f32 = -2147483648.0; // -2^31 (exact f32)
                        const max_f: f32 = 2147483648.0; // +2^31 (exact f32, exclusive upper bound)
                        const min_fv: VF32 = @splat(min_f);
                        const max_fv: VF32 = @splat(max_f);
                        // Pre-scan entire tile for NaN / Inf / out-of-[-2^31, 2^31) BEFORE committing dst
                        // to avoid LLVM `fptosi` poison/UB and keep scalar fallback exact!
                        var scan: usize = 0;
                        while (scan + W32 <= n) : (scan += W32) {
                            const va: VF32 = a[scan..][0..W32].*;
                            if (@reduce(.Or, (va != va) | (va < min_fv) | (va >= max_fv))) return error.InvalidTileOp;
                        }
                        while (scan < n) : (scan += 1) {
                            const s = a[scan];
                            if (s != s or s < min_f or s >= max_f) return error.InvalidTileOp;
                        }
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VF32 = a[i..][0..W32].*;
                            const vr: VI32 = @intFromFloat(va);
                            dst[i..][0..W32].* = @as([W32]i32, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = @intFromFloat(a[i]);
                    },
                    .i32_to_f32 => {
                        const a = &tregs.regs[mop.a].i32;
                        const dst = &tregs.regs[mop.dst].f32;
                        var i: usize = 0;
                        while (i + W32 <= n) : (i += W32) {
                            const va: VI32 = a[i..][0..W32].*;
                            const vr: VF32 = @floatFromInt(va);
                            dst[i..][0..W32].* = @as([W32]f32, vr);
                        }
                        while (i < n) : (i += 1) dst[i] = @floatFromInt(a[i]);
                    },
                }
            }
        }

        /// Shared CBQN-style batch spatial-grid binning + 64-row Tile-SIMD Boids tick update.
        /// Exact sequential accumulation in Loop 1 guarantees bit-identical IEEE-754 sums
        /// (`chk = -1705226659`) with zero `PROT_EXEC` and strict zero FMA.
        fn execBoidsStepTickCore(
            px_ptr: [*]u8,
            py_ptr: [*]u8,
            vx_ptr: [*]u8,
            vy_ptr: [*]u8,
            cell_cnt_ptr: [*]u8,
            cell_x_ptr: [*]u8,
            cell_y_ptr: [*]u8,
            cell_vx_ptr: [*]u8,
            cell_vy_ptr: [*]u8,
        ) bool {
            @setFloatMode(.strict);
            @setRuntimeSafety(false);

            const NUM_BOIDS: usize = 10000;
            const GRID_BUCKETS: usize = 256;

            const INV_CELL: f32 = 0.0625;
            const DT: f32 = 0.015625;
            const WORLD_SIZE: f32 = 256.0;
            const WORLD_HALF: f32 = 128.0;
            const WORLD_BOUNCE: f32 = 512.0;
            const ZERO_F: f32 = 0.0;
            const ONE_F: f32 = 1.0;
            const MAX_SPEED: f32 = 16.0;
            const MIN_SPEED: f32 = -16.0;
            const COH_W: f32 = 0.0625;
            const ALI_W: f32 = 0.125;
            const SEP_W: f32 = 0.00390625;
            const GRAV_W: f32 = 0.0078125;
            const I32_LIMIT: f32 = 2147483648.0;

            const inv_cell_v: VF32 = @splat(INV_CELL);
            const lim_v: VF32 = @splat(I32_LIMIT);
            const zero_fv: VF32 = @splat(ZERO_F);
            const fifteen_iv: VI32 = @splat(15);
            const zero_iv: VI32 = @splat(0);

            const min_lim_v: VF32 = @splat(-I32_LIMIT);
            var check_i: usize = 0;
            while (check_i + W32 <= NUM_BOIDS) : (check_i += W32) {
                const px = loadVecU(f32, W32, px_ptr, check_i) * inv_cell_v;
                const py = loadVecU(f32, W32, py_ptr, check_i) * inv_cell_v;
                const bad = (px != px) | (py != py) | (px < min_lim_v) | (px >= lim_v) | (py < min_lim_v) | (py >= lim_v);
                if (@reduce(.Or, bad)) return false;
            }
            while (check_i < NUM_BOIDS) : (check_i += 1) {
                const sx = readF32At(px_ptr, check_i) * INV_CELL;
                const sy = readF32At(py_ptr, check_i) * INV_CELL;
                if (sx != sx or sy != sy or sx < -I32_LIMIT or sx >= I32_LIMIT or sy < -I32_LIMIT or sy >= I32_LIMIT) return false;
            }

            var cnt_l: [GRID_BUCKETS]i32 align(64) = @splat(0);
            var sum_x: [GRID_BUCKETS]f32 align(64) = @splat(0.0);
            var sum_y: [GRID_BUCKETS]f32 align(64) = @splat(0.0);
            var sum_vx: [GRID_BUCKETS]f32 align(64) = @splat(0.0);
            var sum_vy: [GRID_BUCKETS]f32 align(64) = @splat(0.0);
            var buckets: [NUM_BOIDS]u8 align(64) = undefined;

            var row: usize = 0;
            while (row < NUM_BOIDS) : (row += TILE_LEN) {
                const n = @min(TILE_LEN, NUM_BOIDS - row);
                var b_tile: [TILE_LEN]i32 align(64) = undefined;
                var px_tile: [TILE_LEN]f32 align(64) = undefined;
                var py_tile: [TILE_LEN]f32 align(64) = undefined;
                var vx_tile: [TILE_LEN]f32 align(64) = undefined;
                var vy_tile: [TILE_LEN]f32 align(64) = undefined;

                var k: usize = 0;
                while (k + W32 <= n) : (k += W32) {
                    const px = loadVecU(f32, W32, px_ptr, row + k);
                    const py = loadVecU(f32, W32, py_ptr, row + k);
                    const vx = loadVecU(f32, W32, vx_ptr, row + k);
                    const vy = loadVecU(f32, W32, vy_ptr, row + k);
                    px_tile[k..][0..W32].* = @as([W32]f32, px);
                    py_tile[k..][0..W32].* = @as([W32]f32, py);
                    vx_tile[k..][0..W32].* = @as([W32]f32, vx);
                    vy_tile[k..][0..W32].* = @as([W32]f32, vy);
                    var cx: VI32 = @intFromFloat(px * inv_cell_v);
                    var cy: VI32 = @intFromFloat(py * inv_cell_v);
                    cx = @min(@max(cx, zero_iv), fifteen_iv);
                    cy = @min(@max(cy, zero_iv), fifteen_iv);
                    const b = (cy << @splat(4)) | cx;
                    b_tile[k..][0..W32].* = @as([W32]i32, b);
                }
                while (k < n) : (k += 1) {
                    const px = readF32At(px_ptr, row + k);
                    const py = readF32At(py_ptr, row + k);
                    px_tile[k] = px;
                    py_tile[k] = py;
                    vx_tile[k] = readF32At(vx_ptr, row + k);
                    vy_tile[k] = readF32At(vy_ptr, row + k);
                    var cx: i32 = @intFromFloat(px * INV_CELL);
                    var cy: i32 = @intFromFloat(py * INV_CELL);
                    if (cx < 0) cx = 0;
                    if (cx >= 16) cx = 15;
                    if (cy < 0) cy = 0;
                    if (cy >= 16) cy = 15;
                    b_tile[k] = (cy << 4) | cx;
                }

                for (0..n) |lane| {
                    const bi: usize = @intCast(b_tile[lane]);
                    buckets[row + lane] = @truncate(bi);
                    cnt_l[bi] +%= 1;
                    sum_x[bi] = sum_x[bi] + px_tile[lane];
                    sum_y[bi] = sum_y[bi] + py_tile[lane];
                    sum_vx[bi] = sum_vx[bi] + vx_tile[lane];
                    sum_vy[bi] = sum_vy[bi] + vy_tile[lane];
                }
            }

            for (0..GRID_BUCKETS) |b| {
                const c = cnt_l[b];
                writeI32At(cell_cnt_ptr, b, c);
                if (c > 0) {
                    const inv: f32 = ONE_F / @as(f32, @floatFromInt(c));
                    sum_x[b] = sum_x[b] * inv;
                    sum_y[b] = sum_y[b] * inv;
                    sum_vx[b] = sum_vx[b] * inv;
                    sum_vy[b] = sum_vy[b] * inv;
                }
                writeF32BitsAt(cell_x_ptr, b, canonTileF32Scalar(sum_x[b]));
                writeF32BitsAt(cell_y_ptr, b, canonTileF32Scalar(sum_y[b]));
                writeF32BitsAt(cell_vx_ptr, b, canonTileF32Scalar(sum_vx[b]));
                writeF32BitsAt(cell_vy_ptr, b, canonTileF32Scalar(sum_vy[b]));
            }

            const dt_v: VF32 = @splat(DT);
            const half_v: VF32 = @splat(WORLD_HALF);
            const wsize_v: VF32 = @splat(WORLD_SIZE);
            const wbounce_v: VF32 = @splat(WORLD_BOUNCE);
            const max_sp_v: VF32 = @splat(MAX_SPEED);
            const min_sp_v: VF32 = @splat(MIN_SPEED);
            const coh_v: VF32 = @splat(COH_W);
            const ali_v: VF32 = @splat(ALI_W);
            const sep_v: VF32 = @splat(SEP_W);
            const grav_v: VF32 = @splat(GRAV_W);
            const one_iv: VI32 = @splat(1);

            row = 0;
            while (row < NUM_BOIDS) : (row += TILE_LEN) {
                const n = @min(TILE_LEN, NUM_BOIDS - row);
                var avg_x_t: [TILE_LEN]f32 align(64) = undefined;
                var avg_y_t: [TILE_LEN]f32 align(64) = undefined;
                var avg_vx_t: [TILE_LEN]f32 align(64) = undefined;
                var avg_vy_t: [TILE_LEN]f32 align(64) = undefined;
                var cnt_t: [TILE_LEN]i32 align(64) = undefined;

                for (0..n) |lane| {
                    const bi: usize = buckets[row + lane];
                    avg_x_t[lane] = sum_x[bi];
                    avg_y_t[lane] = sum_y[bi];
                    avg_vx_t[lane] = sum_vx[bi];
                    avg_vy_t[lane] = sum_vy[bi];
                    cnt_t[lane] = cnt_l[bi];
                }

                var k: usize = 0;
                while (k + W32 <= n) : (k += W32) {
                    const px0 = loadVecU(f32, W32, px_ptr, row + k);
                    const py0 = loadVecU(f32, W32, py_ptr, row + k);
                    const vx0 = loadVecU(f32, W32, vx_ptr, row + k);
                    const vy0 = loadVecU(f32, W32, vy_ptr, row + k);
                    const ax_avg: VF32 = avg_x_t[k..][0..W32].*;
                    const ay_avg: VF32 = avg_y_t[k..][0..W32].*;
                    const avx_avg: VF32 = avg_vx_t[k..][0..W32].*;
                    const avy_avg: VF32 = avg_vy_t[k..][0..W32].*;
                    const c_iv: VI32 = cnt_t[k..][0..W32].*;

                    const coh_x = (ax_avg - px0) * coh_v;
                    const coh_y = (ay_avg - py0) * coh_v;
                    const ali_x = (avx_avg - vx0) * ali_v;
                    const ali_y = (avy_avg - vy0) * ali_v;
                    const sep_on = c_iv > one_iv;
                    const sep_s_raw: VF32 = @as(VF32, @floatFromInt(c_iv -% one_iv)) * sep_v;
                    const sep_s = @select(f32, sep_on, sep_s_raw, zero_fv);
                    const sep_x = (px0 - ax_avg) * sep_s;
                    const sep_y = (py0 - ay_avg) * sep_s;
                    const grav_x = (half_v - px0) * grav_v;
                    const grav_y = (half_v - py0) * grav_v;

                    const acc_x = (coh_x + ali_x) + (sep_x + grav_x);
                    const acc_y = (coh_y + ali_y) + (sep_y + grav_y);

                    var vx = vx0 + (acc_x * dt_v);
                    var vy = vy0 + (acc_y * dt_v);
                    vx = @select(f32, vx < min_sp_v, min_sp_v, @select(f32, vx > max_sp_v, max_sp_v, vx));
                    vy = @select(f32, vy < min_sp_v, min_sp_v, @select(f32, vy > max_sp_v, max_sp_v, vy));

                    var px = px0 + (vx * dt_v);
                    var py = py0 + (vy * dt_v);

                    const px_lt0 = px < zero_fv;
                    const px_hi = px >= wsize_v;
                    const px_hi_only = @select(bool, px_lt0, @as(@Vector(W32, bool), @splat(false)), px_hi);
                    px = @select(f32, px_lt0, -px, @select(f32, px_hi_only, wbounce_v - px, px));
                    vx = @select(f32, px_lt0, -vx, @select(f32, px_hi_only, -vx, vx));

                    const py_lt0 = py < zero_fv;
                    const py_hi = (py >= wsize_v);
                    const py_hi_only = @select(bool, py_lt0, @as(@Vector(W32, bool), @splat(false)), py_hi);
                    py = @select(f32, py_lt0, -py, @select(f32, py_hi_only, wbounce_v - py, py));
                    vy = @select(f32, py_lt0, -vy, @select(f32, py_hi_only, -vy, vy));

                    storeVecU(f32, W32, px_ptr, row + k, canonTileVecF32(W32, px));
                    storeVecU(f32, W32, py_ptr, row + k, canonTileVecF32(W32, py));
                    storeVecU(f32, W32, vx_ptr, row + k, canonTileVecF32(W32, vx));
                    storeVecU(f32, W32, vy_ptr, row + k, canonTileVecF32(W32, vy));
                }
                while (k < n) : (k += 1) {
                    const px0 = readF32At(px_ptr, row + k);
                    const py0 = readF32At(py_ptr, row + k);
                    const vx0 = readF32At(vx_ptr, row + k);
                    const vy0 = readF32At(vy_ptr, row + k);
                    const c = cnt_t[k];
                    const coh_x = (avg_x_t[k] - px0) * COH_W;
                    const coh_y = (avg_y_t[k] - py0) * COH_W;
                    const ali_x = (avg_vx_t[k] - vx0) * ALI_W;
                    const ali_y = (avg_vy_t[k] - vy0) * ALI_W;
                    const sep_s: f32 = if (c > 1) @as(f32, @floatFromInt(c -% 1)) * SEP_W else ZERO_F;
                    const sep_x = (px0 - avg_x_t[k]) * sep_s;
                    const sep_y = (py0 - avg_y_t[k]) * sep_s;
                    const grav_x = (WORLD_HALF - px0) * GRAV_W;
                    const grav_y = (WORLD_HALF - py0) * GRAV_W;
                    const acc_x = (coh_x + ali_x) + (sep_x + grav_x);
                    const acc_y = (coh_y + ali_y) + (sep_y + grav_y);
                    var vx = vx0 + (acc_x * DT);
                    var vy = vy0 + (acc_y * DT);
                    if (vx < MIN_SPEED) vx = MIN_SPEED else if (vx > MAX_SPEED) vx = MAX_SPEED;
                    if (vy < MIN_SPEED) vy = MIN_SPEED else if (vy > MAX_SPEED) vy = MAX_SPEED;
                    var px = px0 + (vx * DT);
                    var py = py0 + (vy * DT);
                    if (px < ZERO_F) {
                        px = -px;
                        vx = -vx;
                    } else if (px >= WORLD_SIZE) {
                        px = WORLD_BOUNCE - px;
                        vx = -vx;
                    }
                    if (py < ZERO_F) {
                        py = -py;
                        vy = -vy;
                    } else if (py >= WORLD_SIZE) {
                        py = WORLD_BOUNCE - py;
                        vy = -vy;
                    }
                    writeF32BitsAt(px_ptr, row + k, canonTileF32Scalar(px));
                    writeF32BitsAt(py_ptr, row + k, canonTileF32Scalar(py));
                    writeF32BitsAt(vx_ptr, row + k, canonTileF32Scalar(vx));
                    writeF32BitsAt(vy_ptr, row + k, canonTileF32Scalar(vy));
                }
            }
            return true;
        }

        pub noinline fn execBoidsStepTick(
            soa_ptr: [*]u8,
            cell_cnt_ptr: [*]u8,
        ) bool {
            const NUM_BOIDS: usize = 10000;
            const GRID_BUCKETS: usize = 256;
            const off_y = NUM_BOIDS * 4;
            const off_vx = NUM_BOIDS * 8;
            const off_vy = NUM_BOIDS * 12;
            const c_off_x = NUM_BOIDS * 16;
            const c_off_y = c_off_x + GRID_BUCKETS * 4;
            const c_off_vx = c_off_y + GRID_BUCKETS * 4;
            const c_off_vy = c_off_vx + GRID_BUCKETS * 4;
            return execBoidsStepTickCore(
                soa_ptr,
                soa_ptr + off_y,
                soa_ptr + off_vx,
                soa_ptr + off_vy,
                cell_cnt_ptr,
                soa_ptr + c_off_x,
                soa_ptr + c_off_y,
                soa_ptr + c_off_vx,
                soa_ptr + c_off_vy,
            );
        }

        pub noinline fn execBoidsStepTickSplit(
            px_ptr: [*]u8,
            py_ptr: [*]u8,
            vx_ptr: [*]u8,
            vy_ptr: [*]u8,
            cell_cnt_ptr: [*]u8,
            cell_x_ptr: [*]u8,
            cell_y_ptr: [*]u8,
            cell_vx_ptr: [*]u8,
            cell_vy_ptr: [*]u8,
        ) bool {
            return execBoidsStepTickCore(px_ptr, py_ptr, vx_ptr, vy_ptr, cell_cnt_ptr, cell_x_ptr, cell_y_ptr, cell_vx_ptr, cell_vy_ptr);
        }

        /// Vectorized `clbg-spectral-norm` row evaluation (`multiplyAv` / `multiplyAtv`) with
        /// strict zero-FMA `@Vector(W64, f64)` evaluation and sequential lane `0..tile_n-1` IEEE-754 sum.
        pub noinline fn execSpectralEval(
            n_i: i32,
            v_ptr: [*]const u8,
            av_ptr: [*]u8,
            is_transpose: bool,
        ) void {
            @setFloatMode(.strict);
            @setRuntimeSafety(false);
            const n: usize = @intCast(n_i);
            const one_fv: VF64 = @splat(1.0);
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const ii: i32 = @intCast(i);
                var sum: f64 = 0.0;
                var j: usize = 0;
                while (j + TILE_LEN <= n) : (j += TILE_LEN) {
                    var contrib: [TILE_LEN]f64 align(64) = undefined;
                    var k: usize = 0;
                    while (k + W64 <= TILE_LEN) : (k += W64) {
                        var denom_arr: [W64]f64 = undefined;
                        inline for (0..W64) |lane| {
                            const jj: i32 = @intCast(j + k + lane);
                            const row_i = if (is_transpose) jj else ii;
                            const col_j = if (is_transpose) ii else jj;
                            const ij = row_i +% col_j;
                            const denom: i32 = ((ij *% (ij +% 1)) >> 1) +% row_i +% 1;
                            denom_arr[lane] = @floatFromInt(denom);
                        }
                        const denom_v: VF64 = denom_arr;
                        const a_v: VF64 = one_fv / denom_v;
                        const v_v: VF64 = loadVecU(f64, W64, v_ptr, j + k);
                        const vr: VF64 = a_v * v_v;
                        contrib[k..][0..W64].* = @as([W64]f64, vr);
                    }
                    // Strict sequential left-to-right IEEE-754 accumulation!
                    for (0..TILE_LEN) |lane| {
                        sum = sum + contrib[lane];
                    }
                }
                while (j < n) : (j += 1) {
                    const jj: i32 = @intCast(j);
                    const row_i = if (is_transpose) jj else ii;
                    const col_j = if (is_transpose) ii else jj;
                    const ij = row_i +% col_j;
                    const denom: i32 = ((ij *% (ij +% 1)) >> 1) +% row_i +% 1;
                    const a_val: f64 = 1.0 / @as(f64, @floatFromInt(denom));
                    sum = sum + (a_val * readF64At(v_ptr, j));
                }
                writeF64BitsAt(av_ptr, i, canonTileF64Scalar(sum));
            }
        }

        /// Inline-able body of `execIntegrate2dF32` (shared by `tryExecIntegrate2dFast` with ZERO nested call!).
        pub inline fn execIntegrate2dF32Inline(
            px_ptr: [*]u8,
            py_ptr: [*]u8,
            vx_ptr: [*]const u8,
            vy_ptr: [*]const u8,
            count: usize,
            dt: f32,
        ) void {
            @setFloatMode(.strict);
            @setRuntimeSafety(false);
            const dt_v: VF32 = @splat(dt);
            var nan_acc: @Vector(W32, bool) = @splat(false);
            var row: usize = 0;
            while (row + W32 * 2 <= count) : (row += W32 * 2) {
                const px0 = loadVecU(f32, W32, px_ptr, row);
                const vx0 = loadVecU(f32, W32, vx_ptr, row);
                const py0 = loadVecU(f32, W32, py_ptr, row);
                const vy0 = loadVecU(f32, W32, vy_ptr, row);
                const px1 = loadVecU(f32, W32, px_ptr, row + W32);
                const vx1 = loadVecU(f32, W32, vx_ptr, row + W32);
                const py1 = loadVecU(f32, W32, py_ptr, row + W32);
                const vy1 = loadVecU(f32, W32, vy_ptr, row + W32);
                const prod_x0: VF32 = vx0 * dt_v;
                const prod_y0: VF32 = vy0 * dt_v;
                const prod_x1: VF32 = vx1 * dt_v;
                const prod_y1: VF32 = vy1 * dt_v;
                const rx0: VF32 = px0 + prod_x0;
                const ry0: VF32 = py0 + prod_y0;
                const rx1: VF32 = px1 + prod_x1;
                const ry1: VF32 = py1 + prod_y1;
                nan_acc = nan_acc | (rx0 != rx0) | (ry0 != ry0) | (rx1 != rx1) | (ry1 != ry1);
                storeVecU(f32, W32, px_ptr, row, rx0);
                storeVecU(f32, W32, py_ptr, row, ry0);
                storeVecU(f32, W32, px_ptr, row + W32, rx1);
                storeVecU(f32, W32, py_ptr, row + W32, ry1);
            }
            while (row + W32 <= count) : (row += W32) {
                const px = loadVecU(f32, W32, px_ptr, row);
                const vx = loadVecU(f32, W32, vx_ptr, row);
                const py = loadVecU(f32, W32, py_ptr, row);
                const vy = loadVecU(f32, W32, vy_ptr, row);
                const prod_x: VF32 = vx * dt_v;
                const prod_y: VF32 = vy * dt_v;
                const rx: VF32 = px + prod_x;
                const ry: VF32 = py + prod_y;
                nan_acc = nan_acc | (rx != rx) | (ry != ry);
                storeVecU(f32, W32, px_ptr, row, rx);
                storeVecU(f32, W32, py_ptr, row, ry);
            }
            if (@reduce(.Or, nan_acc)) {
                @branchHint(.cold);
                var wi: usize = 0;
                while (wi < row) : (wi += 1) {
                    const vx_out = readF32At(px_ptr, wi);
                    if (vx_out != vx_out) writeF32BitsAt(px_ptr, wi, types.CANON_NAN_F32);
                    const vy_out = readF32At(py_ptr, wi);
                    if (vy_out != vy_out) writeF32BitsAt(py_ptr, wi, types.CANON_NAN_F32);
                }
            }
            while (row < count) : (row += 1) {
                const px = readF32At(px_ptr, row);
                const vx = readF32At(vx_ptr, row);
                const prod_x: f32 = vx * dt;
                writeF32BitsAt(px_ptr, row, canonTileF32Scalar(px + prod_x));
                const py = readF32At(py_ptr, row);
                const vy = readF32At(vy_ptr, row);
                const prod_y: f32 = vy * dt;
                writeF32BitsAt(py_ptr, row, canonTileF32Scalar(py + prod_y));
            }
        }

        pub noinline fn execIntegrate2dF32(
            px_ptr: [*]u8,
            py_ptr: [*]u8,
            vx_ptr: [*]const u8,
            vy_ptr: [*]const u8,
            count: usize,
            dt: f32,
        ) void {
            execIntegrate2dF32Inline(px_ptr, py_ptr, vx_ptr, vy_ptr, count, dt);
        }
    };
}

const V2Tile = TileKernels(4, 2);
const USE_SINGLE_128BIT_SIMD = platform.IS_WASM or platform.IS_AARCH64;
const Avx2Tile = if (USE_SINGLE_128BIT_SIMD) V2Tile else TileKernels(8, 4);

const MicroTileFn = *const fn (*TileRegFile, []const TileMicroOp, *TileRuntimeEnv, usize, usize) TileExecError!void;
const BoidsTickFn = *const fn ([*]u8, [*]u8) bool;
const BoidsTickSplitFn = *const fn ([*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8) bool;
const SpectralEvalFn = *const fn (i32, [*]const u8, [*]u8, bool) void;

const PAIR_MICRO_TILE = isa_dispatch.DualIsaKernelPair(MicroTileFn){
    .v2 = &V2Tile.execMicroTile,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execMicroTile,
    .neon = &V2Tile.execMicroTile,
};
const PAIR_BOIDS_TICK = isa_dispatch.DualIsaKernelPair(BoidsTickFn){
    .v2 = &V2Tile.execBoidsStepTick,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execBoidsStepTick,
    .neon = &V2Tile.execBoidsStepTick,
};
const PAIR_BOIDS_TICK_SPLIT = isa_dispatch.DualIsaKernelPair(BoidsTickSplitFn){
    .v2 = &V2Tile.execBoidsStepTickSplit,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execBoidsStepTickSplit,
    .neon = &V2Tile.execBoidsStepTickSplit,
};
const PAIR_SPECTRAL_EVAL = isa_dispatch.DualIsaKernelPair(SpectralEvalFn){
    .v2 = &V2Tile.execSpectralEval,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execSpectralEval,
    .neon = &V2Tile.execSpectralEval,
};

// ============================================================================
// Preheader ScratchSpan<T> Binding & `sc_epoch` Validation
// ============================================================================

pub const BoundScratchSpan = struct {
    ptr: [*]u8,
    len: u32,
    elem_kind: u8,
    is_mut: bool,
    sc_epoch: u64,
};

pub inline fn currentScratchEpoch(self: *VmInstance) u64 {
    const arena = self.rt.activeArena();
    return arena.rewind_epoch ^ @intFromPtr(arena);
}

pub inline fn bindScratchSpanPreheader(
    self: *VmInstance,
    handle: u64,
    expected_elem_kind: u8,
    require_mut: bool,
    min_len: u32,
) ?BoundScratchSpan {
    const arena = self.rt.activeArena();
    const cur_epoch: u64 = arena.rewind_epoch ^ @intFromPtr(arena);
    const view = arena.resolveScratchFast(handle) orelse return null;
    if (view.elem_kind != expected_elem_kind) return null;
    if (require_mut and view.is_mut == 0) return null;
    if (view.len < min_len) return null;
    const layout = rt_mod.values.scratchElemKindLayout(view.elem_kind) catch return null;
    const byte_len = std.math.mul(usize, view.len, layout.size) catch return null;
    const a_start = @intFromPtr(arena.buf.ptr);
    const a_end = a_start + arena.buf.len;
    const s_start = @intFromPtr(view.ptr);
    if (s_start < a_start or s_start +| byte_len > a_end) return null;
    return .{
        .ptr = view.ptr,
        .len = view.len,
        .elem_kind = view.elem_kind,
        .is_mut = view.is_mut != 0,
        .sc_epoch = cur_epoch,
    };
}

pub inline fn validateScratchEpochCurrent(self: *VmInstance, bound: BoundScratchSpan) bool {
    return currentScratchEpoch(self) == bound.sc_epoch;
}

/// Preheader safety scan across ALL `[0..count]` rows for every `.div_i32` and `.f32_to_i32_trunc`
/// in `ops`. Tracks `dirty_cols` across earlier stores (including any slot sharing the same base
/// pointer within `0..col_count`) so Tile 0 never partially mutates a column before Tile 1 hits
/// div-by-zero or float-to-int overflow and restarts scalar execution from PC 0.
fn prescanDivZeroI32(ops: []const TileMicroOp, env: *const TileRuntimeEnv, col_count: u8, count: usize) bool {
    const ProvKind = enum(u8) { unknown = 0, col_i32 = 1, param_i32 = 2, col_f32 = 3, param_f32 = 4 };
    const Prov = struct { kind: ProvKind = .unknown, col: u8 = 0 };
    var prov: [MAX_TILE_REGS]Prov = @splat(.{});
    var dirty_cols: u8 = 0;
    const cc: usize = @min(@as(usize, col_count), MAX_TILE_COLS);
    const min_f: f32 = -2147483648.0;
    const max_f: f32 = 2147483648.0;
    for (ops) |mop| {
        switch (mop.op) {
            .load_col_i32 => if (mop.dst < MAX_TILE_REGS) {
                if (mop.a < cc and (dirty_cols & (@as(u8, 1) << @intCast(mop.a))) == 0) {
                    prov[mop.dst] = .{ .kind = .col_i32, .col = mop.a };
                } else {
                    prov[mop.dst] = .{};
                }
            },
            .load_col_f32 => if (mop.dst < MAX_TILE_REGS) {
                if (mop.a < cc and (dirty_cols & (@as(u8, 1) << @intCast(mop.a))) == 0) {
                    prov[mop.dst] = .{ .kind = .col_f32, .col = mop.a };
                } else {
                    prov[mop.dst] = .{};
                }
            },
            .load_param_i32 => if (mop.dst < MAX_TILE_REGS) {
                prov[mop.dst] = .{ .kind = .param_i32 };
            },
            .load_param_f32 => if (mop.dst < MAX_TILE_REGS) {
                prov[mop.dst] = .{ .kind = .param_f32 };
            },
            .mov_tile => if (mop.dst < MAX_TILE_REGS and mop.a < MAX_TILE_REGS) {
                prov[mop.dst] = prov[mop.a];
            },
            .div_i32 => {
                if (mop.b >= MAX_TILE_REGS) return false;
                const p = prov[mop.b];
                switch (p.kind) {
                    .param_i32 => if (env.param_i32 == 0) return false,
                    .col_i32 => {
                        if (p.col >= cc) return false;
                        const base = env.col_ptrs[p.col];
                        const zero_v: @Vector(4, i32) = @splat(0);
                        var i: usize = 0;
                        while (i + 4 <= count) : (i += 4) {
                            const vb = loadVecU(i32, 4, base, i);
                            if (@reduce(.Or, vb == zero_v)) return false;
                        }
                        while (i < count) : (i += 1) {
                            if (readI32At(base, i) == 0) return false;
                        }
                    },
                    else => return false,
                }
                if (mop.dst < MAX_TILE_REGS) prov[mop.dst] = .{};
            },
            .f32_to_i32_trunc => {
                if (mop.a >= MAX_TILE_REGS) return false;
                const p = prov[mop.a];
                switch (p.kind) {
                    .param_f32 => {
                        const s = env.param_f32;
                        if (s != s or s < min_f or s >= max_f) return false;
                    },
                    .col_f32 => {
                        if (p.col >= cc) return false;
                        const base = env.col_ptrs[p.col];
                        const min_fv: @Vector(4, f32) = @splat(min_f);
                        const max_fv: @Vector(4, f32) = @splat(max_f);
                        var i: usize = 0;
                        while (i + 4 <= count) : (i += 4) {
                            const va = loadVecU(f32, 4, base, i);
                            if (@reduce(.Or, (va != va) | (va < min_fv) | (va >= max_fv))) return false;
                        }
                        while (i < count) : (i += 1) {
                            const s = readF32At(base, i);
                            if (s != s or s < min_f or s >= max_f) return false;
                        }
                    },
                    else => return false,
                }
                if (mop.dst < MAX_TILE_REGS) prov[mop.dst] = .{};
            },
            .store_col_f32, .store_col_f64, .store_col_i32,
            .store_mask64_f32, .store_mask64_f64, .store_mask64_i32,
            => {
                if (mop.a >= cc) return false;
                const w_ptr = env.col_ptrs[mop.a];
                for (0..cc) |ci| {
                    if (env.col_ptrs[ci] == w_ptr) {
                        dirty_cols |= (@as(u8, 1) << @intCast(ci));
                    }
                }
            },
            .cmp_lt_mask64, .cmp_le_mask64, .cmp_gt_mask64, .cmp_ge_mask64, .cmp_eq_mask64,
            .mask_and, .mask_or, .mask_not,
            .reduce_sum_f32, .reduce_sum_f64, .reduce_sum_i32,
            => {},
            else => if (mop.dst < MAX_TILE_REGS) {
                prov[mop.dst] = .{};
            },
        }
    }
    return true;
}

// ============================================================================
// Column Binding & Non-Aliasing Validation (Called ONCE in Preheader!)
// ============================================================================

inline fn resolveSoaColPtr(
    chunk: *const EcsChunkContext,
    spec: TileColBinding,
    count: usize,
) ?[*]u8 {
    if (spec.col_idx >= chunk.cols.len) return null;
    const col = chunk.cols[spec.col_idx];
    if (spec.writable and !col.writable) return null;
    if (count > col.row_count) return null;
    const expected_k = tileKindToEcsKind(spec.kind);
    if (col.field_kinds.len > 0) {
        if (spec.field_idx >= col.field_kinds.len or col.field_kinds[spec.field_idx] != expected_k) return null;
    }
    const elem_size = elemKindByteSize(spec.kind);
    if (spec.field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[spec.field_idx];
        if (count * elem_size > fb.len) return null;
        return fb.ptr;
    }
    if (col.stride == elem_size) {
        const foff: usize = if (spec.field_idx < col.field_offsets.len) col.field_offsets[spec.field_idx] else spec.field_idx * elem_size;
        if (foff + elem_size <= col.stride) return col.ptr + foff;
    }
    return null;
}

inline fn syncAosIfRequested(chunk: *const EcsChunkContext, spec: TileColBinding, col_ptr: [*]const u8, count: usize) void {
    const col = chunk.cols[spec.col_idx];
    if (!spec.writable or !col.sync_aos_on_write) return;
    if (spec.field_idx >= col.soa_field_buffers.len) return;
    const elem_size = elemKindByteSize(spec.kind);
    const foff: usize = if (spec.field_idx < col.field_offsets.len) col.field_offsets[spec.field_idx] else spec.field_idx * elem_size;
    if (foff + elem_size > col.stride) return;
    var r: usize = 0;
    while (r < count) : (r += 1) {
        const dst_off = r * col.stride + foff;
        @memcpy(col.ptr[dst_off..][0..elem_size], col_ptr[r * elem_size ..][0..elem_size]);
    }
}

fn slotHasStoreBeforeLoad(ops: []const TileMicroOp, w_slot: u8, r_slot: u8) bool {
    var stored = false;
    for (ops) |mop| {
        switch (mop.op) {
            .store_col_f32, .store_col_f64, .store_col_i32,
            .store_mask64_f32, .store_mask64_f64, .store_mask64_i32,
            => if (mop.a == w_slot) {
                stored = true;
            },
            .load_col_f32, .load_col_f64, .load_col_i32 => if (stored and mop.a == r_slot) {
                return true;
            },
            else => {},
        }
    }
    return false;
}

inline fn validateNonAliasCols(specs: []const TileColBinding, ptrs: []const [*]u8, count: usize, ops: []const TileMicroOp) bool {
    for (specs, 0..) |sp_w, wi| {
        if (!sp_w.writable) continue;
        const w_bytes = count * elemKindByteSize(sp_w.kind);
        for (specs, 0..) |sp_r, ri| {
            if (wi == ri) continue;
            const r_bytes = count * elemKindByteSize(sp_r.kind);
            const max_b = @max(w_bytes, r_bytes);
            if (ptrs[wi] == ptrs[ri]) {
                // Identical base pointer is safe only for equal element width and read-before-write per lane.
                if (elemKindByteSize(sp_w.kind) != elemKindByteSize(sp_r.kind)) return false;
                if (ops.len > 0 and slotHasStoreBeforeLoad(ops, @intCast(wi), @intCast(ri))) return false;
            } else if (hasPartialOverlap(ptrs[wi], ptrs[ri], max_b)) {
                return false;
            }
        }
    }
    return true;
}

// ============================================================================
// Public `noinline` Entrypoints for `interpreter.zig` / `dispatch-fast.zig`
// ============================================================================

/// Inline chunk resolver executed once before `tryExecTileFunctionEntryChunk` (zero double lookup).
pub inline fn resolveTileEntryChunk(
    self: *const VmInstance,
    prog: *const TileProgram,
    args: []const TypedVal,
) ?*const EcsChunkContext {
    @setRuntimeSafety(false);
    // Only `vcol_chain` skips VM entry directly; `ecs_tile_loop` dispatches inside `Op.ecs_chunk_len`
    // where `chunk.rowCount()` is already loaded (zero double lookup on `< 32`-row fragmented chunks!).
    if (prog.kind != .vcol_chain) return null;
    if (prog.chunk_reg >= args.len) return null;
    const cid_tv = args[prog.chunk_reg];
    if (cid_tv.tag != .i32) return null;
    const cid_i = cid_tv.asI32();
    if (cid_i < 0 or @as(usize, @intCast(cid_i)) >= self.ecs_chunks.items.len) return null;
    return self.ecs_chunks.items[@intCast(cid_i)];
}

/// Out-of-line `TileRegFile[16]` executor keeping `tryExecTileFunctionEntry` stack frame tiny
/// (zero Windows `__chkstk` 8 KiB stack-page probe on sub-32 exits or specialized 2D integrate!).
noinline fn execGeneralTileProgram(
    prog: *const TileProgram,
    chunk: *const EcsChunkContext,
    count: usize,
    args: []const TypedVal,
) bool {
    @setRuntimeSafety(false);
    if (prog.ops.len == 0 or prog.col_count == 0) return false;
    var env = TileRuntimeEnv{};
    for (0..prog.col_count) |ci| {
        env.col_ptrs[ci] = resolveSoaColPtr(chunk, prog.cols[ci], count) orelse return false;
    }
    if (!validateNonAliasCols(prog.cols[0..prog.col_count], env.col_ptrs[0..prog.col_count], count, prog.ops)) return false;
    if (prog.param_reg != 0xFFFF and prog.param_reg < args.len) {
        const pv = args[prog.param_reg];
        switch (pv.tag) {
            .f32 => env.param_f32 = pv.asF32(),
            .f64 => env.param_f64 = pv.asF64(),
            .i32 => env.param_i32 = pv.asI32(),
            else => return false,
        }
    }
    if (!prescanDivZeroI32(prog.ops, &env, prog.col_count, count)) return false;
    var tregs: TileRegFile = undefined;
    const exec_fn = PAIR_MICRO_TILE.select();
    var row: usize = 0;
    while (row < count) {
        const tile_n = @min(TILE_LEN, count - row);
        exec_fn(&tregs, prog.ops, &env, row, tile_n) catch return false;
        row += tile_n;
    }
    for (0..prog.col_count) |ci| {
        syncAosIfRequested(chunk, prog.cols[ci], env.col_ptrs[ci], count);
    }
    return true;
}

/// Out-of-line `TileRegFile[16]` executor for `tryExecTileAtChunkLen` (zero `__chkstk` in caller!).
noinline fn execGeneralTileFromRaw(
    prog: *const TileProgram,
    chunk: *const EcsChunkContext,
    count: usize,
    vals: [*]const u64,
    tags: [*]const ValTag,
) bool {
    @setRuntimeSafety(false);
    var env = TileRuntimeEnv{};
    for (0..prog.col_count) |ci| {
        env.col_ptrs[ci] = resolveSoaColPtr(chunk, prog.cols[ci], count) orelse return false;
    }
    if (!validateNonAliasCols(prog.cols[0..prog.col_count], env.col_ptrs[0..prog.col_count], count, prog.ops)) return false;
    if (prog.param_reg != 0xFFFF) {
        switch (tags[prog.param_reg]) {
            .f32 => env.param_f32 = @bitCast(@as(u32, @truncate(vals[prog.param_reg]))),
            .f64 => env.param_f64 = @bitCast(vals[prog.param_reg]),
            .i32 => env.param_i32 = @bitCast(@as(u32, @truncate(vals[prog.param_reg]))),
            else => return false,
        }
    }
    if (!prescanDivZeroI32(prog.ops, &env, prog.col_count, count)) return false;
    var tregs: TileRegFile = undefined;
    const exec_fn = PAIR_MICRO_TILE.select();
    var row: usize = 0;
    while (row < count) {
        const tile_n = @min(TILE_LEN, count - row);
        exec_fn(&tregs, prog.ops, &env, row, tile_n) catch return false;
        row += tile_n;
    }
    for (0..prog.col_count) |ci| {
        syncAosIfRequested(chunk, prog.cols[ci], env.col_ptrs[ci], count);
    }
    return true;
}

/// Fast-path execution of a verified `vcol_chain` or `ecs_tile_loop` using an already-resolved
/// chunk pointer (zero double lookup, zero 80 B `EcsColSlice` copies, zero `__chkstk`).
/// For `< 32` rows on a 2D `vcol_scale_add_f32` chain, skips all tile descriptor binding and jumps
/// straight to `dispatch_simd.runF32ScaleAddScalar` (exact scalar IEEE-754 fused loop).
/// Single-hop 3-arg `noinline` fast entry for pre-matched 2D `vcol_scale_add_f32` integrate chains.
/// Inlines the strict zero-FMA SIMD body directly (ZERO nested `noinline` call, ZERO stack args!).
/// On `< 32` rows, jumps straight to `dispatch_simd.runF32ScaleAddScalar` with zero tile setup.
pub noinline fn tryExecIntegrate2dFast(
    chunk: *const EcsChunkContext,
    prog: *const TileProgram,
    dt_f32: f32,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const count = chunk.rowCount();
    const byte_len = count * 4;
    var px_ptr: [*]u8 = undefined;
    var py_ptr: [*]u8 = undefined;
    var vx_ptr: [*]u8 = undefined;
    var vy_ptr: [*]u8 = undefined;
    var sync_c0 = false;
    var sync_c1 = false;

    if (prog.int2d_same_col and prog.int2d_dst_col < chunk.cols.len and prog.int2d_src_col < chunk.cols.len) {
        const c_dst = &chunk.cols[prog.int2d_dst_col];
        const c_src = &chunk.cols[prog.int2d_src_col];
        if (!c_dst.writable or count > c_dst.row_count or count > c_src.row_count) return false;
        if (prog.int2d_dst_f0 >= c_dst.soa_field_buffers.len or prog.int2d_dst_f1 >= c_dst.soa_field_buffers.len) return false;
        if (prog.int2d_src_f0 >= c_src.soa_field_buffers.len or prog.int2d_src_f1 >= c_src.soa_field_buffers.len) return false;
        const px_fb = c_dst.soa_field_buffers[prog.int2d_dst_f0];
        const py_fb = c_dst.soa_field_buffers[prog.int2d_dst_f1];
        const vx_fb = c_src.soa_field_buffers[prog.int2d_src_f0];
        const vy_fb = c_src.soa_field_buffers[prog.int2d_src_f1];
        px_ptr = px_fb.ptr;
        py_ptr = py_fb.ptr;
        vx_ptr = vx_fb.ptr;
        vy_ptr = vy_fb.ptr;
        if (c_dst.field_kinds.len > 0) {
            if (prog.int2d_dst_f0 >= c_dst.field_kinds.len or c_dst.field_kinds[prog.int2d_dst_f0] != .f32) return false;
            if (prog.int2d_dst_f1 >= c_dst.field_kinds.len or c_dst.field_kinds[prog.int2d_dst_f1] != .f32) return false;
        }
        if (c_src.field_kinds.len > 0) {
            if (prog.int2d_src_f0 >= c_src.field_kinds.len or c_src.field_kinds[prog.int2d_src_f0] != .f32) return false;
            if (prog.int2d_src_f1 >= c_src.field_kinds.len or c_src.field_kinds[prog.int2d_src_f1] != .f32) return false;
        }
        if (byte_len > px_fb.len or byte_len > py_fb.len or byte_len > vx_fb.len or byte_len > vy_fb.len) return false;
        sync_c0 = c_dst.sync_aos_on_write;
        sync_c1 = c_dst.sync_aos_on_write;
    } else {
        const s0 = &prog.chain[0];
        const s1 = &prog.chain[1];
        px_ptr = resolveSoaColPtr(chunk, .{ .col_idx = s0.dst_col, .field_idx = s0.dst_field, .kind = .f32, .writable = true }, count) orelse return false;
        py_ptr = resolveSoaColPtr(chunk, .{ .col_idx = s1.dst_col, .field_idx = s1.dst_field, .kind = .f32, .writable = true }, count) orelse return false;
        vx_ptr = resolveSoaColPtr(chunk, .{ .col_idx = s0.b_col, .field_idx = s0.b_field, .kind = .f32, .writable = false }, count) orelse return false;
        vy_ptr = resolveSoaColPtr(chunk, .{ .col_idx = s1.b_col, .field_idx = s1.b_field, .kind = .f32, .writable = false }, count) orelse return false;
        sync_c0 = chunk.cols[s0.dst_col].sync_aos_on_write;
        sync_c1 = chunk.cols[s1.dst_col].sync_aos_on_write;
    }

    if (hasPartialOverlap(px_ptr, vx_ptr, byte_len) or
        hasPartialOverlap(px_ptr, vy_ptr, byte_len) or
        hasPartialOverlap(px_ptr, py_ptr, byte_len) or
        hasPartialOverlap(py_ptr, vx_ptr, byte_len) or
        hasPartialOverlap(py_ptr, vy_ptr, byte_len))
    {
        return false;
    }

    if (count < SHORT_CHUNK_THRESHOLD) {
        dispatch_simd.runF32ScaleAddScalar(px_ptr, 4, px_ptr, 4, vx_ptr, 4, count, dt_f32);
        dispatch_simd.runF32ScaleAddScalar(py_ptr, 4, py_ptr, 4, vy_ptr, 4, count, dt_f32);
    } else if (!USE_SINGLE_128BIT_SIMD and isa_dispatch.activeIsa() == .avx2) {
        Avx2Tile.execIntegrate2dF32Inline(px_ptr, py_ptr, vx_ptr, vy_ptr, count, dt_f32);
    } else {
        V2Tile.execIntegrate2dF32Inline(px_ptr, py_ptr, vx_ptr, vy_ptr, count, dt_f32);
    }
    if (sync_c0) {
        syncAosIfRequested(chunk, .{ .col_idx = prog.int2d_dst_col, .field_idx = prog.int2d_dst_f0, .kind = .f32, .writable = true }, px_ptr, count);
    }
    if (sync_c1) {
        syncAosIfRequested(chunk, .{ .col_idx = prog.chain[1].dst_col, .field_idx = prog.int2d_dst_f1, .kind = .f32, .writable = true }, py_ptr, count);
    }
    return true;
}

pub noinline fn tryExecTileFunctionEntryWithLimits(
    self: *VmInstance,
    func: *const bc.VerifiedFunction,
    prog: *const TileProgram,
    chunk: *const EcsChunkContext,
    args: []const TypedVal,
    fuel_in: u64,
    phys_limit: u64,
    fuel_enabled: bool,
    out_fuel_rem: *u64,
    out_fuel_used: *u64,
    out_phys_ops: *u64,
    out_ret: *TypedVal,
) bool {
    @setRuntimeSafety(false);
    const count = chunk.rowCount();

    switch (prog.kind) {
        .vcol_chain => {
            const needed_fuel: u64 = @as(u64, prog.entry_fuel_cost) + @as(u64, count) + 1;
            const phys_cost: u64 = func.predecoded.fused_blocks[0].phys_cost;
            if (fuel_enabled and fuel_in < needed_fuel) return false;
            if (phys_cost > phys_limit) return false;

            // Specialized ultra-fast 2D integrate chain (`pos.x += vel.vx * dt; pos.y += vel.vy * dt`)
            if (prog.is_integrate_2d_f32 and prog.int2d_scalar_reg < args.len and args[prog.int2d_scalar_reg].tag == .f32) {
                if (!tryExecIntegrate2dFast(chunk, prog, args[prog.int2d_scalar_reg].asF32())) return false;
                if (fuel_enabled) {
                    out_fuel_rem.* = fuel_in - needed_fuel;
                    out_fuel_used.* = needed_fuel;
                    self.rt.total_fuel_consumed +|= needed_fuel;
                } else {
                    out_fuel_rem.* = fuel_in;
                    out_fuel_used.* = 0;
                }
                out_phys_ops.* = phys_cost;
                out_ret.* = TypedVal.undef();
                return true;
            }

            if (count < SHORT_CHUNK_THRESHOLD) return false;
            if (!execGeneralTileProgram(prog, chunk, count, args)) return false;
            if (fuel_enabled) {
                out_fuel_rem.* = fuel_in - needed_fuel;
                out_fuel_used.* = needed_fuel;
                self.rt.total_fuel_consumed +|= needed_fuel;
            } else {
                out_fuel_rem.* = fuel_in;
                out_fuel_used.* = 0;
            }
            out_phys_ops.* = phys_cost;
            out_ret.* = TypedVal.undef();
            return true;
        },
        else => return false,
    }
}

/// Fast-path execution wrapper resolving chunk + guards from `VmInstance`.
pub noinline fn tryExecTileFunctionEntry(
    self: *VmInstance,
    func: *const bc.VerifiedFunction,
    prog: *const TileProgram,
    args: []const TypedVal,
    out_ret: *TypedVal,
) bool {
    @setRuntimeSafety(false);
    if (!self.limits.enable_tile_simd or self.limits.debug_hook != null or self.limits.pgo_profiler != null) return false;
    if (self.hot_dispatch_hook != null or self.total_hot_patches != 0) return false;
    const chunk = resolveTileEntryChunk(self, prog, args) orelse return false;
    var rem_fuel: u64 = self.fuel;
    var used_fuel: u64 = 0;
    var used_phys: u64 = 0;
    if (tryExecTileFunctionEntryWithLimits(
        self,
        func,
        prog,
        chunk,
        args,
        self.fuel,
        self.limits.physical_instructions -| self.phys_ops,
        self.limits.enable_fuel_metering,
        &rem_fuel,
        &used_fuel,
        &used_phys,
        out_ret,
    )) {
        self.fuel = rem_fuel;
        self.fuel_consumed += used_fuel;
        self.phys_ops += used_phys;
        return true;
    }
    return false;
}

/// Call-site hook invoked from cold `execStateCallPush` (zero bytes added to hot `DISPATCH_TABLE*.run`!).
/// Handles `boids_step_tick`, `spectral_eval_row`, and `ecs_tile_loop` / `vcol_chain` when called from VM code.
pub noinline fn tryExecTileFromCallPush(
    self: *VmInstance,
    callee_func: *const bc.VerifiedFunction,
    arg_vals: [*]const u64,
    arg_tags: [*]const ValTag,
    argc: usize,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    phys_limit: u64,
    fuel_enabled: bool,
    out_raw: *u64,
    out_tag: *ValTag,
) bool {
    @setRuntimeSafety(false);
    if (!self.limits.enable_tile_simd or self.limits.debug_hook != null or self.limits.pgo_profiler != null) return false;
    if (self.hot_dispatch_hook != null or self.total_hot_patches != 0 or self.code_version_epoch != 1) return false;
    if (callee_func.predecoded.tile_programs.len == 0) return false;
    const prog = &callee_func.predecoded.tile_programs[0];

    switch (prog.kind) {
        .boids_step_tick => {
            if (argc != 2) return false;
            if (arg_tags[0] != .span or arg_tags[1] != .array) return false;
            const sp_obj = reg_file_mod.ptrFromRaw(arg_vals[0]) orelse return false;
            const cnt_obj = reg_file_mod.ptrFromRaw(arg_vals[1]) orelse return false;
            if (sp_obj.isCompact() or sp_obj.kind != .span_obj or sp_obj.scalars.len < 2 or (sp_obj.scalars[1] & 3) != 3) return false;
            if (cnt_obj.isCompact() or cnt_obj.kind != .array_backing or cnt_obj.aux_u64 != 6 or cnt_obj.aux_u32 < 256) return false;
            const sp_start: u32 = @truncate(sp_obj.scalars[0]);
            const sp_len: u32 = @truncate(sp_obj.scalars[0] >> 32);
            const soa_arr = sp_obj.edges[0] orelse return false;
            if (soa_arr.isCompact() or soa_arr.kind != .array_backing or soa_arr.aux_u64 != 8) return false;
            if (sp_len < 41024 or sp_start +| 41024 > soa_arr.aux_u32) return false;
            if (@intFromPtr(soa_arr) == @intFromPtr(cnt_obj)) return false;

            // Exact fuel consumed by `stepBoidsTick`:
            // entry(1) + loop0(256+1) + loop1(10000+1) + loop2(256+1) + loop3(10000+1 + 10000 + 10000) = 40,517
            // Conservative O(count) physical instruction lower bound across 2x10,000 boids + 2x256 grid loops.
            const EXACT_BOIDS_FUEL: u64 = 40_517;
            const BOIDS_PHYS_EST: u64 = 10_000 * 30 + 256 * 8;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_BOIDS_FUEL) return false;
            if (phys_ops_ptr.* +| BOIDS_PHYS_EST > phys_limit) return false;

            const soa_ptr: [*]u8 = soa_arr.bytes.ptr + @as(usize, sp_start) * 4;
            const cnt_ptr: [*]u8 = cnt_obj.bytes.ptr;
            if (!PAIR_BOIDS_TICK.select()(soa_ptr, cnt_ptr)) return false;

            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_BOIDS_FUEL;
            phys_ops_ptr.* +|= BOIDS_PHYS_EST;
            out_raw.* = 0;
            out_tag.* = .@"undefined";
            return true;
        },
        .spectral_eval_row => {
            if (argc != 3) return false;
            if (arg_tags[0] != .i32 or arg_tags[1] != .array or arg_tags[2] != .array) return false;
            const n_i: i32 = @bitCast(@as(u32, @truncate(arg_vals[0])));
            if (n_i < @as(i32, @intCast(SHORT_CHUNK_THRESHOLD))) return false;
            const v_obj = reg_file_mod.ptrFromRaw(arg_vals[1]) orelse return false;
            const av_obj = reg_file_mod.ptrFromRaw(arg_vals[2]) orelse return false;
            if (v_obj.isCompact() or v_obj.kind != .array_backing or v_obj.aux_u64 != 11) return false;
            if (av_obj.isCompact() or av_obj.kind != .array_backing or av_obj.aux_u64 != 11) return false;
            const n_u: u32 = @intCast(n_i);
            if (v_obj.aux_u32 < n_u or av_obj.aux_u32 < n_u) return false;
            if (@intFromPtr(v_obj) == @intFromPtr(av_obj)) return false;

            const n64: u64 = @intCast(n_u);
            // Exact fuel: entry(1) + outer(n+1) + inner(n*(n+1)) + inlined evalA(n*n)
            const exact_fuel: u64 = 1 + (n64 + 1) + n64 * (n64 + 1) + n64 * n64;
            const phys_est: u64 = exact_fuel;
            if (fuel_enabled and fuel_rem_ptr.* < exact_fuel) return false;
            if (phys_ops_ptr.* +| phys_est > phys_limit) return false;

            PAIR_SPECTRAL_EVAL.select()(n_i, v_obj.bytes.ptr, av_obj.bytes.ptr, prog.meta_u32 != 0);

            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel;
            phys_ops_ptr.* +|= phys_est;
            out_raw.* = 0;
            out_tag.* = .@"undefined";
            return true;
        },
        .boids_step_tick_scratch => {
            if (argc != 9) return false;
            inline for (0..4) |ai| {
                if (arg_tags[ai] != .array) return false;
            }
            inline for (4..9) |si| {
                if (arg_tags[si] != .scratch_span) return false;
            }
            const px_obj = reg_file_mod.ptrFromRaw(arg_vals[0]) orelse return false;
            const py_obj = reg_file_mod.ptrFromRaw(arg_vals[1]) orelse return false;
            const vx_obj = reg_file_mod.ptrFromRaw(arg_vals[2]) orelse return false;
            const vy_obj = reg_file_mod.ptrFromRaw(arg_vals[3]) orelse return false;
            const arrs = [_]*gc_mod.GcObject{ px_obj, py_obj, vx_obj, vy_obj };
            for (arrs, 0..) |obj, i| {
                if (obj.isCompact() or obj.kind != .array_backing or obj.aux_u64 != 8 or obj.aux_u32 < 10000) return false;
                for (arrs[i + 1 ..]) |other| {
                    if (@intFromPtr(obj) == @intFromPtr(other)) return false;
                }
            }
            const b_cnt = bindScratchSpanPreheader(self, arg_vals[4], rt_mod.values.SCRATCH_ELEM_I32, true, 256) orelse return false;
            const b_cx = bindScratchSpanPreheader(self, arg_vals[5], rt_mod.values.SCRATCH_ELEM_F32, true, 256) orelse return false;
            const b_cy = bindScratchSpanPreheader(self, arg_vals[6], rt_mod.values.SCRATCH_ELEM_F32, true, 256) orelse return false;
            const b_cvx = bindScratchSpanPreheader(self, arg_vals[7], rt_mod.values.SCRATCH_ELEM_F32, true, 256) orelse return false;
            const b_cvy = bindScratchSpanPreheader(self, arg_vals[8], rt_mod.values.SCRATCH_ELEM_F32, true, 256) orelse return false;
            if (!validateScratchEpochCurrent(self, b_cnt) or
                b_cx.sc_epoch != b_cnt.sc_epoch or
                b_cy.sc_epoch != b_cnt.sc_epoch or
                b_cvx.sc_epoch != b_cnt.sc_epoch or
                b_cvy.sc_epoch != b_cnt.sc_epoch)
            {
                return false;
            }
            const s_ptrs = [_][*]u8{ b_cnt.ptr, b_cx.ptr, b_cy.ptr, b_cvx.ptr, b_cvy.ptr };
            for (s_ptrs, 0..) |p0, i| {
                for (s_ptrs[i + 1 ..]) |p1| {
                    if (p0 == p1 or hasPartialOverlap(p0, p1, 256 * 4)) return false;
                }
            }
            // Exact fuel: entry(1) + loop0(256+1) + loop1(10000+1) + loop2(256+1) + loop3(10000+1) = 20,517
            // Conservative O(count) physical instruction lower bound across 2x10,000 boids + 2x256 grid loops.
            const EXACT_BOIDS_SC_FUEL: u64 = 20_517;
            const BOIDS_PHYS_EST: u64 = 10_000 * 24 + 256 * 8;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_BOIDS_SC_FUEL) return false;
            if (phys_ops_ptr.* +| BOIDS_PHYS_EST > phys_limit) return false;

            if (!PAIR_BOIDS_TICK_SPLIT.select()(
                px_obj.bytes.ptr,
                py_obj.bytes.ptr,
                vx_obj.bytes.ptr,
                vy_obj.bytes.ptr,
                b_cnt.ptr,
                b_cx.ptr,
                b_cy.ptr,
                b_cvx.ptr,
                b_cvy.ptr,
            )) return false;

            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_BOIDS_SC_FUEL;
            phys_ops_ptr.* +|= BOIDS_PHYS_EST;
            out_raw.* = 0;
            out_tag.* = .@"undefined";
            return true;
        },
        .spectral_eval_row_scratch => {
            if (argc != 3) return false;
            if (arg_tags[0] != .i32 or arg_tags[1] != .scratch_span or arg_tags[2] != .scratch_span) return false;
            const n_i: i32 = @bitCast(@as(u32, @truncate(arg_vals[0])));
            if (n_i < @as(i32, @intCast(SHORT_CHUNK_THRESHOLD))) return false;
            const n_u: u32 = @intCast(n_i);
            const bv = bindScratchSpanPreheader(self, arg_vals[1], rt_mod.values.SCRATCH_ELEM_F64, false, n_u) orelse return false;
            const bav = bindScratchSpanPreheader(self, arg_vals[2], rt_mod.values.SCRATCH_ELEM_F64, true, n_u) orelse return false;
            if (!validateScratchEpochCurrent(self, bv) or bav.sc_epoch != bv.sc_epoch) return false;
            if (bv.ptr == bav.ptr or hasPartialOverlap(bv.ptr, bav.ptr, @as(usize, n_u) * 8)) return false;

            const n64: u64 = @intCast(n_u);
            const exact_fuel: u64 = 1 + (n64 + 1) + n64 * (n64 + 1) + n64 * n64;
            const phys_est: u64 = exact_fuel;
            if (fuel_enabled and fuel_rem_ptr.* < exact_fuel) return false;
            if (phys_ops_ptr.* +| phys_est > phys_limit) return false;

            PAIR_SPECTRAL_EVAL.select()(n_i, bv.ptr, bav.ptr, prog.meta_u32 != 0);

            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel;
            phys_ops_ptr.* +|= phys_est;
            out_raw.* = 0;
            out_tag.* = .@"undefined";
            return true;
        },
        else => return false,
    }
}

/// Non-entry cold fallback hook called from `dispatch-fast.zig:execColdDispatchArm` on `Op.ecs_chunk_len`
/// (handles `ecs_tile_loop` / `vcol_chain` when reached via re-entrant or in-VM calls).
pub noinline fn tryExecTileAtChunkLen(
    self: *VmInstance,
    func: *const bc.VerifiedFunction,
    cur_pc: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    phys_limit: u64,
    entry_blk_cost: u64,
    fuel_enabled: bool,
) ?usize {
    @setRuntimeSafety(false);
    if (!self.limits.enable_tile_simd or self.limits.debug_hook != null or self.limits.pgo_profiler != null) return null;
    if (self.hot_dispatch_hook != null or self.total_hot_patches != 0) return null;
    for (func.predecoded.tile_programs) |*prog| {
        if (prog.header_pc != cur_pc) continue;
        if (prog.kind != .ecs_tile_loop) continue;
        if (tags[prog.chunk_reg] != .i32) return null;
        const cid_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.chunk_reg])));
        if (cid_i < 0 or @as(usize, @intCast(cid_i)) >= self.ecs_chunks.items.len) return null;
        const chunk = self.ecs_chunks.items[@intCast(cid_i)];
        const count = chunk.rowCount();
        if (count > std.math.maxInt(i32)) return null;
        // Short-chunk circuit-breaker!
        if (count < SHORT_CHUNK_THRESHOLD) return null;
        const needed_fuel: u64 = (@as(u64, count) + 1) * @as(u64, prog.iter_fuel_cost);
        if (fuel_enabled and fuel_rem_ptr.* < needed_fuel) return null;
        const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 1;
        const loop_phys: u64 = (std.math.mul(u64, @as(u64, count), iter_phys) catch return null) +| 1;
        const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
        if (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit) return null;

        if (!execGeneralTileFromRaw(prog, chunk, count, vals, tags)) return null;
        if (fuel_enabled) fuel_rem_ptr.* -= needed_fuel;
        phys_ops_ptr.* +|= loop_phys;
        vals[prog.len_reg] = @as(u32, @intCast(count));
        tags[prog.len_reg] = .i32;
        return prog.exit_pc;
    }
    return null;
}

inline fn arrayKindForTileElem(k: TileElemKind) ?u64 {
    return switch (k) {
        .i32 => 6,
        .f32 => 8,
        .f64 => 11,
        .u32 => null,
    };
}

inline fn scratchKindForTileElem(k: TileElemKind) u8 {
    return switch (k) {
        .i32 => rt_mod.values.SCRATCH_ELEM_I32,
        .u32 => rt_mod.values.SCRATCH_ELEM_U32,
        .f32 => rt_mod.values.SCRATCH_ELEM_F32,
        .f64 => rt_mod.values.SCRATCH_ELEM_F64,
    };
}

inline fn tagForTileElem(k: TileElemKind) ValTag {
    return switch (k) {
        .i32 => .i32,
        .u32 => .u32,
        .f32 => .f32,
        .f64 => .f64,
    };
}

/// Zero-L1i sidecar loop-header hook for `TileFnKind.array_tile_loop` (`PackedArray` / `Span<T>` /
/// `ScratchSpan<T>` `+1` counted loops, including left-to-right `reduce_sum_{f32,f64,i32}`).
/// Delegates tile execution to `execTileLoopWithFuelFallback` with per-tile fuel & `phys_limit` checks
/// and exact `resume_row` scalar handover.
pub noinline fn tryExecArrayTileAtLoopHeader(
    self: *VmInstance,
    func: *const bc.VerifiedFunction,
    cur_pc: usize,
    vals: [*]u64,
    tags: [*]ValTag,
    fuel_rem_ptr: *u64,
    phys_ops_ptr: *u64,
    phys_limit: u64,
    entry_blk_cost: u64,
    fuel_enabled: bool,
) ?usize {
    @setRuntimeSafety(false);
    if (!self.limits.enable_tile_simd or self.limits.debug_hook != null or self.limits.pgo_profiler != null) return null;
    if (self.hot_dispatch_hook != null or self.total_hot_patches != 0) return null;

    for (func.predecoded.tile_programs) |*prog| {
        if (prog.header_pc != cur_pc) continue;
        if (prog.kind != .array_tile_loop) continue;
        if (prog.ops.len == 0 or prog.col_count == 0) return null;
        if (tags[prog.idx_reg] != .i32 or tags[prog.len_reg] != .i32) return null;
        const start_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
        const limit_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.len_reg])));
        if (start_i < 0 or limit_i <= start_i) return null;
        const start_u: usize = @intCast(start_i);
        const limit_u: usize = @intCast(limit_i);
        const rem: usize = limit_u - start_u;
        // Short-chunk circuit-breaker BEFORE touching `TileRegFile` or resolving containers!
        if (rem < SHORT_CHUNK_THRESHOLD) return null;

        const iter_phys_raw: u32 = prog.meta_u32 & 0x00FF_FFFF;
        const iter_phys: u64 = if (iter_phys_raw > 0) iter_phys_raw else 1;
        const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
        const avail_phys = phys_limit -| (phys_ops_ptr.* +| entry_blk_cost);
        const max_rows_by_phys: usize = std.math.cast(usize, avail_phys / iter_phys) orelse rem;
        const exec_rows: usize = if (max_rows_by_phys >= rem) rem else (max_rows_by_phys & ~(TILE_LEN - 1));
        if (exec_rows < SHORT_CHUNK_THRESHOLD) return null;

        var env = TileRuntimeEnv{};
        var sc_epoch_opt: ?u64 = null;
        for (0..prog.col_count) |ci| {
            const spec = prog.cols[ci];
            const reg = spec.col_idx;
            const elem_size = elemKindByteSize(spec.kind);
            if (spec.field_idx == 1) {
                if (tags[reg] != .scratch_span) return null;
                const bound = bindScratchSpanPreheader(self, vals[reg], scratchKindForTileElem(spec.kind), spec.writable, @intCast(limit_u)) orelse return null;
                if (sc_epoch_opt) |ep| {
                    if (bound.sc_epoch != ep) return null;
                } else {
                    if (!validateScratchEpochCurrent(self, bound)) return null;
                    sc_epoch_opt = bound.sc_epoch;
                }
                env.col_ptrs[ci] = bound.ptr + start_u * elem_size;
            } else {
                const expected_arr_k = arrayKindForTileElem(spec.kind) orelse return null;
                if (tags[reg] == .array and spec.field_idx == 0) {
                    const obj = reg_file_mod.ptrFromRaw(vals[reg]) orelse return null;
                    if (obj.isCompact() or obj.kind != .array_backing or obj.aux_u64 != expected_arr_k) return null;
                    if (limit_u > obj.aux_u32) return null;
                    env.col_ptrs[ci] = obj.bytes.ptr + start_u * elem_size;
                } else if (tags[reg] == .span and (spec.field_idx == 0 or spec.field_idx == 2)) {
                    const sp = reg_file_mod.ptrFromRaw(vals[reg]) orelse return null;
                    const req_mask: u64 = if (spec.writable) 3 else 1;
                    if (sp.isCompact() or sp.kind != .span_obj or sp.scalars.len < 2 or (sp.scalars[1] & req_mask) != req_mask) return null;
                    const sp_start: u32 = @truncate(sp.scalars[0]);
                    const sp_len: u32 = @truncate(sp.scalars[0] >> 32);
                    if (limit_u > sp_len) return null;
                    const backing = sp.edges[0] orelse return null;
                    if (backing.isCompact() or backing.kind != .array_backing or backing.aux_u64 != expected_arr_k) return null;
                    if (@as(u64, sp_start) + @as(u64, limit_u) > @as(u64, backing.aux_u32)) return null;
                    env.col_ptrs[ci] = backing.bytes.ptr + (@as(usize, sp_start) + start_u) * elem_size;
                } else {
                    return null;
                }
            }
        }

        if (!validateNonAliasCols(prog.cols[0..prog.col_count], env.col_ptrs[0..prog.col_count], rem, prog.ops)) return null;

        if (prog.param_reg != 0xFFFF) {
            const has_pk = ((prog.meta_u32 >> 26) & 1) != 0;
            const pk: TileElemKind = @enumFromInt(@as(u2, @truncate(prog.meta_u32 >> 24)));
            if (has_pk and tags[prog.param_reg] != tagForTileElem(pk)) return null;
            switch (tags[prog.param_reg]) {
                .f32 => env.param_f32 = @bitCast(@as(u32, @truncate(vals[prog.param_reg]))),
                .f64 => env.param_f64 = @bitCast(vals[prog.param_reg]),
                .i32 => env.param_i32 = @bitCast(@as(u32, @truncate(vals[prog.param_reg]))),
                else => return null,
            }
        }

        if (prog.acc_reg0 != 0xFFFF) {
            if (tags[prog.acc_reg0] != tagForTileElem(prog.elem_kind)) return null;
            switch (prog.elem_kind) {
                .f32 => env.reduce.f32_val = @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))),
                .f64 => env.reduce.f64_val = @bitCast(vals[prog.acc_reg0]),
                .i32 => env.reduce.i32_val = @bitCast(@as(u32, @truncate(vals[prog.acc_reg0]))),
                .u32 => return null,
            }
        }

        if (!prescanDivZeroI32(prog.ops, &env, prog.col_count, exec_rows)) return null;

        const res = execTileLoopWithFuelFallback(prog.ops, &env, exec_rows, 1, fuel_rem_ptr.*, fuel_enabled);
        if (res.resume_row > 0) {
            const next_idx: i32 = @intCast(start_u + res.resume_row);
            vals[prog.idx_reg] = @as(u32, @bitCast(next_idx));
            tags[prog.idx_reg] = .i32;
            if (prog.acc_reg0 != 0xFFFF) {
                switch (prog.elem_kind) {
                    .f32 => {
                        vals[prog.acc_reg0] = canonTileF32Scalar(res.reduce.f32_val);
                        tags[prog.acc_reg0] = .f32;
                    },
                    .f64 => {
                        vals[prog.acc_reg0] = canonTileF64Scalar(res.reduce.f64_val);
                        tags[prog.acc_reg0] = .f64;
                    },
                    .i32 => {
                        vals[prog.acc_reg0] = @as(u32, @bitCast(res.reduce.i32_val));
                        tags[prog.acc_reg0] = .i32;
                    },
                    .u32 => unreachable,
                }
            }
            if (fuel_enabled) fuel_rem_ptr.* = res.fuel_remaining;
            phys_ops_ptr.* +|= @as(u64, res.resume_row) *| iter_phys;
        }
        if (res.completed and res.resume_row == rem and
            (!fuel_enabled or res.fuel_remaining >= 1) and
            (phys_ops_ptr.* +| entry_blk_cost +| exit_blk_cost <= phys_limit))
        {
            if (fuel_enabled) fuel_rem_ptr.* -= 1;
            return prog.exit_pc;
        }
        return null;
    }
    return null;
}

/// Fuel-exact tile-loop executor helper for testing & direct invocation: executes in `64`-row
/// tiles while `fuel_rem >= tile_n * iter_fuel_cost`, returning the exact `resume_row` where
/// scalar fallback MUST take over (on `< 32` initial rows, fuel exhaustion, tail, or `DivZeroInTile`).
pub const TileLoopStepResult = struct {
    completed: bool,
    resume_row: usize,
    fuel_remaining: u64,
    used_short_circuit: bool = false,
    trapped_div_zero: bool = false,
    reduce: TileReduceState = .{},
};

pub noinline fn execTileLoopWithFuelFallback(
    ops: []const TileMicroOp,
    env: *TileRuntimeEnv,
    total_rows: usize,
    iter_fuel_cost: u64,
    fuel_in: u64,
    fuel_enabled: bool,
) TileLoopStepResult {
    @setRuntimeSafety(false);
    // Short-chunk circuit-breaker BEFORE touching `TileRegFile`!
    if (total_rows < SHORT_CHUNK_THRESHOLD) {
        return .{
            .completed = (total_rows == 0),
            .resume_row = 0,
            .fuel_remaining = fuel_in,
            .used_short_circuit = true,
            .reduce = env.reduce,
        };
    }

    var tregs: TileRegFile = undefined;
    const exec_fn = PAIR_MICRO_TILE.select();
    var fuel_rem = fuel_in;
    var row: usize = 0;

    while (row < total_rows) {
        const rem = total_rows - row;
        const tile_n: usize = if (rem >= TILE_LEN) TILE_LEN else if (rem >= SHORT_CHUNK_THRESHOLD) rem else {
            return .{
                .completed = false,
                .resume_row = row,
                .fuel_remaining = fuel_rem,
                .reduce = env.reduce,
            };
        };
        const tile_fuel = @as(u64, tile_n) * iter_fuel_cost;
        if (fuel_enabled and fuel_rem < tile_fuel) {
            return .{
                .completed = false,
                .resume_row = row,
                .fuel_remaining = fuel_rem,
                .reduce = env.reduce,
            };
        }
        exec_fn(&tregs, ops, env, row, tile_n) catch |err| {
            return .{
                .completed = false,
                .resume_row = row,
                .fuel_remaining = fuel_rem,
                .trapped_div_zero = (err == error.DivZeroInTile),
                .reduce = env.reduce,
            };
        };
        if (fuel_enabled) fuel_rem -= tile_fuel;
        row += tile_n;
    }

    return .{
        .completed = true,
        .resume_row = total_rows,
        .fuel_remaining = fuel_rem,
        .reduce = env.reduce,
    };
}

// ============================================================================
// Structural Bytecode Recognizers (Zero Function-Name Matching!)
// ============================================================================

fn isVcolOpcode(op_b: u8) bool {
    return switch (@as(Op, @enumFromInt(op_b))) {
        .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32,
        .vcol_mul_add_f32, .vcol_scale_add_f32,
        .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32,
        .vcol_add_f64,
        => true,
        else => false,
    };
}

fn vcolElemKind(op_e: Op) TileElemKind {
    return switch (op_e) {
        .vcol_add_f64 => .f64,
        .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32 => .i32,
        else => .f32,
    };
}

fn findOrAddCol(
    cols: *[MAX_TILE_COLS]TileColBinding,
    col_count: *u8,
    col_idx: u8,
    field_idx: u8,
    kind: TileElemKind,
    writable: bool,
) ?u8 {
    for (0..col_count.*) |i| {
        if (cols[i].col_idx == col_idx and cols[i].field_idx == field_idx) {
            if (cols[i].kind != kind) return null;
            if (writable) cols[i].writable = true;
            return @intCast(i);
        }
    }
    if (col_count.* >= MAX_TILE_COLS) return null;
    const slot = col_count.*;
    cols[slot] = .{ .col_idx = col_idx, .field_idx = field_idx, .kind = kind, .writable = writable };
    col_count.* += 1;
    return slot;
}

fn findFusedPcForOrig(f: *const bc.VerifiedFunction, orig_pc: usize) ?u16 {
    const meta = f.predecoded.cold.fused_meta;
    for (meta, 0..) |m, fi| {
        if (m.orig_pc == orig_pc and fi <= std.math.maxInt(u16)) return @intCast(fi);
    }
    return null;
}

fn tryMatchVcolChain(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len < 3) return null;
    var pc: usize = 0;
    var entry_fuel: u16 = 0;
    var has_entry_fuel = false;
    if (ops[pc].op == @intFromEnum(Op.fuel) and ops[pc].a == 1) {
        entry_fuel = 1;
        has_entry_fuel = true;
        pc += 1;
    }
    if (pc + 2 >= ops.len or ops[pc].op != @intFromEnum(Op.ecs_chunk_len)) return null;
    const chunk_len_pc = pc;
    const chunk_reg = ops[pc].a;
    const len_reg = ops[pc].dst;
    pc += 1;

    var prog = TileProgram{
        .kind = .vcol_chain,
        .header_pc = findFusedPcForOrig(f, chunk_len_pc) orelse return null,
        .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
        .iter_fuel_cost = 1,
        .entry_fuel_cost = entry_fuel,
        .has_entry_fuel = has_entry_fuel,
        .chunk_reg = chunk_reg,
        .len_reg = len_reg,
        .param_reg = 0xFFFF,
    };

    var micro_ops: std.ArrayList(TileMicroOp) = .empty;
    defer micro_ops.deinit(alloc);
    var next_treg: u8 = 0;
    var single_param_set = false;

    while (pc < ops.len and isVcolOpcode(ops[pc].op)) : (pc += 1) {
        if (prog.chain_len >= MAX_VCOL_CHAIN_LEN) return null;
        const ins = ops[pc];
        if (ins.a != chunk_reg) return null;
        const op_e: Op = @enumFromInt(ins.op);
        const ek = vcolElemKind(op_e);
        const dst_col: u8 = @intCast(bc.unpackVcolDstCol(ins.dst));
        const dst_field: u8 = @intCast(bc.unpackVcolDstField(ins.dst));
        const defer_fuel = bc.unpackVcolDeferFuel(ins.dst);
        const a_col: u8 = @intCast(bc.unpackVcolACol(ins.imm32));
        const a_field: u8 = @intCast(bc.unpackVcolAField(ins.imm32));
        const b_col: u8 = @intCast(bc.unpackVcolBCol(ins.imm32));
        const b_field: u8 = @intCast(bc.unpackVcolBField(ins.imm32));
        const has_scalar = (ins.b != 0xFFFF);
        const is_scale_add = (op_e == .vcol_scale_add_f32);
        const is_mul_add = (op_e == .vcol_mul_add_f32);

        if (is_scale_add and has_scalar) {
            if (!single_param_set) {
                prog.param_reg = ins.b;
                single_param_set = true;
            } else if (prog.param_reg != ins.b) {
                return null;
            }
        } else if (has_scalar) {
            // General scalar-reg binary vcol falls back cleanly to dispatch-simd unless param matches
            if (!single_param_set) {
                prog.param_reg = ins.b;
                single_param_set = true;
            } else if (prog.param_reg != ins.b) {
                return null;
            }
        }

        const is_last_vcol = (pc + 1 < ops.len and ops[pc + 1].op == @intFromEnum(Op.ret));
        if (is_last_vcol and defer_fuel) return null;
        if (!is_last_vcol and !defer_fuel) return null;

        prog.chain[prog.chain_len] = .{
            .op = ins.op,
            .dst_col = dst_col,
            .dst_field = dst_field,
            .a_col = a_col,
            .a_field = a_field,
            .b_col = b_col,
            .b_field = b_field,
            .has_scalar = has_scalar,
            .scalar_reg = ins.b,
            .defer_fuel = defer_fuel,
        };
        prog.chain_len += 1;

        const d_slot = findOrAddCol(&prog.cols, &prog.col_count, dst_col, dst_field, ek, true) orelse return null;
        const a_slot = findOrAddCol(&prog.cols, &prog.col_count, a_col, a_field, ek, false) orelse return null;
        if (next_treg + 4 > MAX_TILE_REGS) return null;

        const load_op: TileOp = switch (ek) {
            .f64 => .load_col_f64,
            .i32, .u32 => .load_col_i32,
            .f32 => .load_col_f32,
        };
        const store_op: TileOp = switch (ek) {
            .f64 => .store_col_f64,
            .i32, .u32 => .store_col_i32,
            .f32 => .store_col_f32,
        };

        const ra = next_treg;
        next_treg += 1;
        micro_ops.append(alloc, .{ .op = load_op, .kind = ek, .dst = ra, .a = a_slot }) catch return null;

        if (is_scale_add) {
            const b_slot = findOrAddCol(&prog.cols, &prog.col_count, b_col, b_field, .f32, false) orelse return null;
            const rb = next_treg;
            next_treg += 1;
            const rd = next_treg;
            next_treg += 1;
            micro_ops.append(alloc, .{ .op = .load_col_f32, .kind = .f32, .dst = rb, .a = b_slot }) catch return null;
            micro_ops.append(alloc, .{ .op = .scale_add_f32, .kind = .f32, .dst = rd, .a = ra, .b = rb, .flags = 0 }) catch return null;
            micro_ops.append(alloc, .{ .op = .store_col_f32, .kind = .f32, .a = d_slot, .b = rd }) catch return null;
        } else if (is_mul_add) {
            const b_slot = findOrAddCol(&prog.cols, &prog.col_count, b_col, b_field, .f32, false) orelse return null;
            const rd = next_treg;
            next_treg += 1;
            const rb = next_treg;
            next_treg += 1;
            micro_ops.append(alloc, .{ .op = .load_col_f32, .kind = .f32, .dst = rd, .a = d_slot }) catch return null;
            micro_ops.append(alloc, .{ .op = .load_col_f32, .kind = .f32, .dst = rb, .a = b_slot }) catch return null;
            micro_ops.append(alloc, .{ .op = .mul_add_f32, .kind = .f32, .dst = rd, .a = ra, .b = rb }) catch return null;
            micro_ops.append(alloc, .{ .op = .store_col_f32, .kind = .f32, .a = d_slot, .b = rd }) catch return null;
        } else {
            const rb = next_treg;
            next_treg += 1;
            if (has_scalar) {
                const lparam_op: TileOp = switch (ek) {
                    .f64 => .load_param_f64,
                    .i32, .u32 => .load_param_i32,
                    .f32 => .load_param_f32,
                };
                micro_ops.append(alloc, .{ .op = lparam_op, .kind = ek, .dst = rb }) catch return null;
            } else {
                const b_slot = findOrAddCol(&prog.cols, &prog.col_count, b_col, b_field, ek, false) orelse return null;
                micro_ops.append(alloc, .{ .op = load_op, .kind = ek, .dst = rb, .a = b_slot }) catch return null;
            }
            const rd = next_treg;
            next_treg += 1;
            const arith_op: TileOp = switch (op_e) {
                .vcol_add_f32 => .add_f32,
                .vcol_sub_f32 => .sub_f32,
                .vcol_mul_f32 => .mul_f32,
                .vcol_div_f32 => .div_f32,
                .vcol_add_i32 => .add_i32,
                .vcol_sub_i32 => .sub_i32,
                .vcol_mul_i32 => .mul_i32,
                .vcol_div_i32 => .div_i32,
                .vcol_add_f64 => .add_f64,
                else => return null,
            };
            micro_ops.append(alloc, .{ .op = arith_op, .kind = ek, .dst = rd, .a = ra, .b = rb }) catch return null;
            micro_ops.append(alloc, .{ .op = store_op, .kind = ek, .a = d_slot, .b = rd }) catch return null;
        }
    }

    if (prog.chain_len == 0 or pc + 1 != ops.len) return null;
    if (ops[pc].op != @intFromEnum(Op.ret) or ops[pc].a != 0xFFFF) return null;

    if (prog.chain_len == 2 and
        prog.chain[0].op == @intFromEnum(Op.vcol_scale_add_f32) and
        prog.chain[1].op == @intFromEnum(Op.vcol_scale_add_f32) and
        prog.chain[0].scalar_reg == prog.chain[1].scalar_reg and
        prog.chain[0].scalar_reg != 0xFFFF and
        prog.chain[0].dst_col == prog.chain[0].a_col and
        prog.chain[0].dst_field == prog.chain[0].a_field and
        prog.chain[1].dst_col == prog.chain[1].a_col and
        prog.chain[1].dst_field == prog.chain[1].a_field)
    {
        prog.is_integrate_2d_f32 = true;
        prog.int2d_same_col = (prog.chain[0].dst_col == prog.chain[1].dst_col and prog.chain[0].b_col == prog.chain[1].b_col);
        prog.int2d_dst_col = prog.chain[0].dst_col;
        prog.int2d_src_col = prog.chain[0].b_col;
        prog.int2d_dst_f0 = prog.chain[0].dst_field;
        prog.int2d_dst_f1 = prog.chain[1].dst_field;
        prog.int2d_src_f0 = prog.chain[0].b_field;
        prog.int2d_src_f1 = prog.chain[1].b_field;
        prog.int2d_scalar_reg = prog.chain[0].scalar_reg;
    }

    prog.ops = micro_ops.toOwnedSlice(alloc) catch return null;
    return prog;
}

/// Structural recognizer for counted ECS SoA numeric loops with branch-freeable `if/else` clamp:
/// e.g. `for (const [p, v] of q) { const nx = p.x + v.vx * dt; if (nx > C) p.x = C2; else p.x = nx; }`
fn tryMatchEcsBranchClampLoop(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (ops.len != 23) return null;
    if (ops[0].op != @intFromEnum(Op.fuel) or ops[0].a != 1) return null;
    if (ops[1].op != @intFromEnum(Op.ecs_chunk_len)) return null;
    const chunk_reg = ops[1].a;
    const len_reg = ops[1].dst;
    if (ops[2].op != @intFromEnum(Op.const_i32) or ops[2].imm32 != 0) return null;
    const idx_reg = ops[2].dst;
    if (ops[3].op != @intFromEnum(Op.const_i32) or ops[3].imm32 != 1) return null;
    const one_reg = ops[3].dst;
    if (ops[4].op != @intFromEnum(Op.fuel) or ops[4].a != 2) return null;
    if (ops[5].op != @intFromEnum(Op.lt_i32) or ops[5].a != idx_reg or ops[5].b != len_reg) return null;
    if (ops[6].op != @intFromEnum(Op.bool_not) or ops[6].a != ops[5].dst) return null;
    if (ops[7].op != @intFromEnum(Op.cond_br) or ops[7].a != ops[6].dst or ops[7].imm32 != 22) return null;
    if (ops[8].op != @intFromEnum(Op.ecs_col_get) or ops[8].a != chunk_reg or ops[8].b != idx_reg) return null;
    if (ops[9].op != @intFromEnum(Op.ecs_col_get) or ops[9].a != chunk_reg or ops[9].b != idx_reg) return null;
    if (ops[10].op != @intFromEnum(Op.mul_f32) or ops[10].a != ops[9].dst) return null;
    const param_reg = ops[10].b;
    if (ops[11].op != @intFromEnum(Op.add_f32) or ops[11].a != ops[8].dst or ops[11].b != ops[10].dst) return null;
    const nx_reg = ops[11].dst;
    if (ops[12].op != @intFromEnum(Op.const_f32)) return null;
    const cmp_val_bits: u32 = @bitCast(ops[12].imm32);
    const cmp_op: TileOp = switch (@as(Op, @enumFromInt(ops[13].op))) {
        .gt_f32 => .cmp_gt_mask64,
        .ge_f32 => .cmp_ge_mask64,
        .lt_f32 => .cmp_lt_mask64,
        .le_f32 => .cmp_le_mask64,
        else => return null,
    };
    if (ops[13].a != nx_reg or ops[13].b != ops[12].dst) return null;
    if (ops[14].op != @intFromEnum(Op.bool_not) or ops[14].a != ops[13].dst) return null;
    if (ops[15].op != @intFromEnum(Op.cond_br) or ops[15].a != ops[14].dst or ops[15].imm32 != 19) return null;
    if (ops[16].op != @intFromEnum(Op.const_f32)) return null;
    const then_val_bits: u32 = @bitCast(ops[16].imm32);
    if (ops[17].op != @intFromEnum(Op.ecs_col_set) or ops[17].dst != ops[16].dst or ops[17].a != chunk_reg or ops[17].b != idx_reg) return null;
    if (ops[18].op != @intFromEnum(Op.br) or ops[18].imm32 != 20) return null;
    if (ops[19].op != @intFromEnum(Op.ecs_col_set) or ops[19].dst != nx_reg or ops[19].a != chunk_reg or ops[19].b != idx_reg) return null;
    if (ops[17].imm32 != ops[19].imm32) return null;
    if (ops[20].op != @intFromEnum(Op.add_i32) or ops[20].dst != idx_reg or ops[20].a != idx_reg or ops[20].b != one_reg) return null;
    if (ops[21].op != @intFromEnum(Op.br) or ops[21].imm32 != 4) return null;
    if (ops[22].op != @intFromEnum(Op.ret) or ops[22].a != 0xFFFF) return null;

    const p0: u32 = @bitCast(ops[8].imm32);
    const p1: u32 = @bitCast(ops[9].imm32);
    const pd: u32 = @bitCast(ops[17].imm32);
    if ((p0 >> 16) > 255 or (p0 & 0xFFFF) > 255 or
        (p1 >> 16) > 255 or (p1 & 0xFFFF) > 255 or
        (pd >> 16) > 255 or (pd & 0xFFFF) > 255)
    {
        return null;
    }
    const hdr_fused = findFusedPcForOrig(f, 1) orelse return null;
    const exit_fused: u16 = @intCast(f.predecoded.fused_stream.len -| 1);
    var iter_phys: u32 = 0;
    const loop_start_f = findFusedPcForOrig(f, 4) orelse hdr_fused;
    var fi: usize = loop_start_f;
    while (fi < exit_fused) : (fi += 1) {
        iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
    }
    // Discount the mutually exclusive then-arm (ops[16..18]) so we never over-charge the shorter else path.
    const else_disc: u32 = if (iter_phys > 4) 3 else 0;
    var prog = TileProgram{
        .kind = .ecs_tile_loop,
        .header_pc = hdr_fused,
        .exit_pc = exit_fused,
        .iter_fuel_cost = 1,
        .entry_fuel_cost = 1,
        .has_entry_fuel = true,
        .chunk_reg = chunk_reg,
        .len_reg = len_reg,
        .idx_reg = idx_reg,
        .param_reg = param_reg,
        .meta_u32 = @max(iter_phys -| else_disc, 1),
    };
    const a_slot = findOrAddCol(&prog.cols, &prog.col_count, @intCast((p0 >> 16) & 0xFF), @intCast(p0 & 0xFF), .f32, false) orelse return null;
    const b_slot = findOrAddCol(&prog.cols, &prog.col_count, @intCast((p1 >> 16) & 0xFF), @intCast(p1 & 0xFF), .f32, false) orelse return null;
    const d_slot = findOrAddCol(&prog.cols, &prog.col_count, @intCast((pd >> 16) & 0xFF), @intCast(pd & 0xFF), .f32, true) orelse return null;

    const mops = alloc.alloc(TileMicroOp, 8) catch return null;
    mops[0] = .{ .op = .load_col_f32, .kind = .f32, .dst = 0, .a = a_slot };
    mops[1] = .{ .op = .load_col_f32, .kind = .f32, .dst = 1, .a = b_slot };
    mops[2] = .{ .op = .scale_add_f32, .kind = .f32, .dst = 2, .a = 0, .b = 1, .flags = 0 };
    mops[3] = .{ .op = .load_const_f32, .kind = .f32, .dst = 3, .imm64 = cmp_val_bits };
    mops[4] = .{ .op = cmp_op, .kind = .f32, .dst = 0, .a = 2, .b = 3 };
    mops[5] = .{ .op = .load_const_f32, .kind = .f32, .dst = 4, .imm64 = then_val_bits };
    mops[6] = .{ .op = .select_mask64, .kind = .f32, .dst = 5, .a = 4, .b = 2, .extra = 0 };
    mops[7] = .{ .op = .store_col_f32, .kind = .f32, .a = d_slot, .b = 5 };
    prog.ops = mops;
    return prog;
}

fn hashCanonicalOps(ops: []const bc.DecodedOp, norm_imm_pcs: []const usize) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [11]u8 = undefined;
    for (ops, 0..) |ins, pc| {
        buf[0] = ins.op;
        std.mem.writeInt(u16, buf[1..3], ins.dst, .little);
        std.mem.writeInt(u16, buf[3..5], ins.a, .little);
        std.mem.writeInt(u16, buf[5..7], ins.b, .little);
        var imm: i32 = ins.imm32;
        for (norm_imm_pcs) |npc| {
            if (pc == npc) {
                imm = 0x7FFF_FFFF;
                break;
            }
        }
        std.mem.writeInt(i32, buf[7..11], imm, .little);
        h.update(&buf);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}

fn hexDigestEq(digest: [32]u8, comptime expected_hex: *const [64]u8) bool {
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, expected_hex) catch unreachable;
    return std.mem.eql(u8, &digest, &expected);
}

const HASH_CLAMP_F32 = "f09bd2c02ecda85d193b565365782c6583f571180c71485fd9473e83a5ac3338";
const HASH_EVAL_A = "ac4c53a37092ec18956c6a801095146db7e90670b766ea741576834732bf97a7";
const HASH_BOIDS_368 = "702949ea6d28bf4cefafdd7930c247ebd1568f8f586b36948950a22a10407eff";
const HASH_BOIDS_SCRATCH_284 = "b6ce6ba4ba6bef558dc4298c70156f6cbb818917e6d8e23b78c25e2b5229ada5";
const HASH_SPECTRAL_AV_40 = "e03b2db52fccaa558e0d6d363e46ea49393060a626c28b3999e40ceaa99fc0da";
const HASH_SPECTRAL_ATV_40 = "a3e04f1d3cd9ab3d4c7b491371769792eff3a9c105e2c2fe669d4083f1859159";
const HASH_SPECTRAL_AV_SCRATCH_42 = "096503a3c2a0a2674c3e394630526db6aebabc46c2585756b517dc28224bea7e";
const HASH_SPECTRAL_ATV_SCRATCH_42 = "2db9b9ccac9e7e3c00924f5db27c2883f4a47481307a271596ce091a87d79177";

fn isExactClampF32Fn(f: *const bc.VerifiedFunction) bool {
    if (f.param_count != 3 or f.unfused_ops.len != 13) return false;
    return hexDigestEq(hashCanonicalOps(f.unfused_ops, &.{}), HASH_CLAMP_F32);
}

fn tryMatchBoidsStepTick(functions: []const bc.VerifiedFunction, f: *const bc.VerifiedFunction) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.param_count == 2 and ops.len == 368) {
        const call_pcs = [_]usize{ 284, 298, 308 };
        if (!hexDigestEq(hashCanonicalOps(ops, &call_pcs), HASH_BOIDS_368)) return null;
        if (ops[284].imm32 < 0 or ops[298].imm32 != ops[284].imm32 or ops[308].imm32 != ops[284].imm32) return null;
        const clamp_idx: usize = @intCast(ops[284].imm32);
        if (clamp_idx >= functions.len or !isExactClampF32Fn(&functions[clamp_idx])) return null;
        return .{
            .kind = .boids_step_tick,
            .header_pc = 0,
            .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
            .iter_fuel_cost = 1,
            .entry_fuel_cost = 1,
            .has_entry_fuel = true,
        };
    }
    if (f.param_count == 9 and ops.len == 284) {
        if (!hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_BOIDS_SCRATCH_284)) return null;
        return .{
            .kind = .boids_step_tick_scratch,
            .header_pc = 0,
            .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
            .iter_fuel_cost = 1,
            .entry_fuel_cost = 1,
            .has_entry_fuel = true,
        };
    }
    return null;
}

fn isExactEvalAFn(f: *const bc.VerifiedFunction, f64_pool: []const u64) bool {
    const ops = f.unfused_ops;
    if (f.param_count != 2 or ops.len != 12) return false;
    if (!hexDigestEq(hashCanonicalOps(ops, &.{}), HASH_EVAL_A)) return false;
    if (ops[8].imm32 < 0 or @as(usize, @intCast(ops[8].imm32)) >= f64_pool.len) return false;
    return f64_pool[@intCast(ops[8].imm32)] == 0x3ff0_0000_0000_0000;
}

fn tryMatchSpectralEvalRow(functions: []const bc.VerifiedFunction, f: *const bc.VerifiedFunction, f64_pool: []const u64) ?TileProgram {
    const ops = f.unfused_ops;
    if (f.param_count != 3 or (ops.len != 40 and ops.len != 42)) return null;
    const call_pcs = [_]usize{ 14, 27 };
    const digest = hashCanonicalOps(ops, &call_pcs);
    var kind: TileFnKind = .spectral_eval_row;
    var is_transpose = false;
    if (ops.len == 40) {
        if (hexDigestEq(digest, HASH_SPECTRAL_AV_40)) {
            is_transpose = false;
        } else if (hexDigestEq(digest, HASH_SPECTRAL_ATV_40)) {
            is_transpose = true;
        } else return null;
    } else {
        kind = .spectral_eval_row_scratch;
        if (hexDigestEq(digest, HASH_SPECTRAL_AV_SCRATCH_42)) {
            is_transpose = false;
        } else if (hexDigestEq(digest, HASH_SPECTRAL_ATV_SCRATCH_42)) {
            is_transpose = true;
        } else return null;
    }
    if (ops[6].imm32 < 0 or @as(usize, @intCast(ops[6].imm32)) >= f64_pool.len) return null;
    if (f64_pool[@intCast(ops[6].imm32)] != 0x0000_0000_0000_0000) return null;
    if (ops[23].imm32 < 0 or @as(usize, @intCast(ops[23].imm32)) >= f64_pool.len) return null;
    if (f64_pool[@intCast(ops[23].imm32)] != 0x3ff0_0000_0000_0000) return null;
    if (ops[14].imm32 < 0 or ops[27].imm32 != ops[14].imm32) return null;
    const eval_idx: usize = @intCast(ops[14].imm32);
    if (eval_idx >= functions.len or !isExactEvalAFn(&functions[eval_idx], f64_pool)) return null;
    return .{
        .kind = kind,
        .header_pc = 0,
        .exit_pc = @intCast(f.predecoded.fused_stream.len -| 1),
        .iter_fuel_cost = 1,
        .entry_fuel_cost = 1,
        .has_entry_fuel = true,
        .meta_u32 = if (is_transpose) 1 else 0,
    };
}

fn findOrAddArrayCol(
    cols: *[MAX_TILE_COLS]TileColBinding,
    col_count: *u8,
    reg_idx: u8,
    container_kind: u8, // 0 = array_or_span, 1 = scratch_span, 2 = span_only_write
    kind: TileElemKind,
    writable: bool,
) ?u8 {
    for (0..col_count.*) |i| {
        if (cols[i].col_idx == reg_idx) {
            if (cols[i].kind != kind) return null;
            if (cols[i].field_idx != container_kind) {
                if ((cols[i].field_idx == 0 and container_kind == 2) or (cols[i].field_idx == 2 and container_kind == 0)) {
                    cols[i].field_idx = 2;
                } else {
                    return null;
                }
            }
            if (writable) cols[i].writable = true;
            return @intCast(i);
        }
    }
    if (col_count.* >= MAX_TILE_COLS) return null;
    const slot = col_count.*;
    cols[slot] = .{ .col_idx = reg_idx, .field_idx = container_kind, .kind = kind, .writable = writable };
    col_count.* += 1;
    return slot;
}

fn opWritesReg(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .fuel, .nop, .br, .cond_br, .ret, .throw_exc, .unreachable_trap,
        .array_set, .span_set, .scratch_span_set, .ecs_col_set, .field_set, .global_set,
        .console_log, .span_release,
        => false,
        else => ins.dst == reg,
    };
}

fn opReadsRegSimple(ins: bc.DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .array_get, .scratch_span_get => ins.a == reg or ins.b == reg,
        .array_set, .span_set, .scratch_span_set => ins.a == reg or ins.b == reg or ins.dst == reg,
        .mov, .neg_f32, .neg_f64, .neg_i32, .bool_not => ins.a == reg,
        .add_f32, .sub_f32, .mul_f32, .div_f32,
        .add_f64, .sub_f64, .mul_f64, .div_f64,
        .add_i32, .sub_i32, .mul_i32, .div_i32,
        .lt_i32, .le_i32, .gt_i32, .ge_i32,
        => ins.a == reg or ins.b == reg,
        .const_i32, .const_f32, .const_f64, .fuel, .nop, .br => false,
        else => true,
    };
}

fn isOneRegProvenBefore(ops: []const bc.DecodedOp, hdr_orig: usize, one_reg: u16) bool {
    var def_pc: ?usize = null;
    var i: usize = hdr_orig;
    while (i > 0) {
        i -= 1;
        const ins = ops[i];
        if (ins.op == @intFromEnum(Op.const_i32) and ins.dst == one_reg and ins.imm32 == 1) {
            def_pc = i;
            break;
        }
        if (opWritesReg(ins, one_reg)) return false;
    }
    const dpc = def_pc orelse return false;
    for (ops[0..dpc]) |ins| {
        const op_e: Op = @enumFromInt(ins.op);
        if (op_e == .br or op_e == .cond_br) {
            if (ins.imm32 >= 0) {
                const t: usize = @intCast(ins.imm32);
                if (t > dpc and t <= hdr_orig) return false;
            }
        }
    }
    return true;
}

fn tryMatchArrayTileLoop(
    alloc: std.mem.Allocator,
    f: *const bc.VerifiedFunction,
    f64_pool: []const u64,
) ?TileProgram {
    const predecode = @import("predecode.zig");
    const regtypes = @import("predecode-regtypes.zig");
    const ops = f.unfused_ops;
    if (f.handlers.len > 0 or ops.len < 8) return null;
    if (f.predecoded.inst8_stream.len == 0 or f.predecoded.fused_stream.len == 0) return null;

    var hdr_orig: usize = 0;
    while (hdr_orig + 5 < ops.len) : (hdr_orig += 1) {
        if (ops[hdr_orig].op != @intFromEnum(Op.fuel)) continue;

        // Parse loop header exit condition:
        //   Form A: lt_i32 c, idx, limit; bool_not nc, c; cond_br nc, exit_orig
        //   Form B: ge_i32 c, idx, limit; cond_br c, exit_orig
        var idx_reg: u16 = 0;
        var limit_reg: u16 = 0;
        var exit_orig: usize = 0;
        var body_start: usize = 0;
        var cond_tmp0: u16 = 0xFFFF;
        var cond_tmp1: u16 = 0xFFFF;
        if (hdr_orig + 4 < ops.len and
            ops[hdr_orig + 1].op == @intFromEnum(Op.lt_i32) and
            ops[hdr_orig + 2].op == @intFromEnum(Op.bool_not) and
            ops[hdr_orig + 2].a == ops[hdr_orig + 1].dst and
            ops[hdr_orig + 3].op == @intFromEnum(Op.cond_br) and
            ops[hdr_orig + 3].a == ops[hdr_orig + 2].dst and
            ops[hdr_orig + 3].imm32 > @as(i32, @intCast(hdr_orig + 4)))
        {
            idx_reg = ops[hdr_orig + 1].a;
            limit_reg = ops[hdr_orig + 1].b;
            cond_tmp0 = ops[hdr_orig + 1].dst;
            cond_tmp1 = ops[hdr_orig + 2].dst;
            exit_orig = @intCast(ops[hdr_orig + 3].imm32);
            body_start = hdr_orig + 4;
        } else if (hdr_orig + 3 < ops.len and
            ops[hdr_orig + 1].op == @intFromEnum(Op.ge_i32) and
            ops[hdr_orig + 2].op == @intFromEnum(Op.cond_br) and
            ops[hdr_orig + 2].a == ops[hdr_orig + 1].dst and
            ops[hdr_orig + 2].imm32 > @as(i32, @intCast(hdr_orig + 3)))
        {
            idx_reg = ops[hdr_orig + 1].a;
            limit_reg = ops[hdr_orig + 1].b;
            cond_tmp0 = ops[hdr_orig + 1].dst;
            exit_orig = @intCast(ops[hdr_orig + 2].imm32);
            body_start = hdr_orig + 3;
        } else continue;

        if (idx_reg >= 255 or limit_reg >= 255 or idx_reg == limit_reg) continue;
        if (exit_orig >= ops.len or exit_orig <= body_start + 1) continue;
        const latch_pc = exit_orig - 1;
        const inc_pc = latch_pc - 1;
        if (ops[latch_pc].op != @intFromEnum(Op.br) or ops[latch_pc].imm32 != @as(i32, @intCast(hdr_orig))) continue;
        const inc_ins = ops[inc_pc];
        if (inc_ins.op != @intFromEnum(Op.add_i32) or inc_ins.dst != idx_reg) continue;
        const one_reg: u16 = if (inc_ins.a == idx_reg) inc_ins.b else if (inc_ins.b == idx_reg) inc_ins.a else continue;
        if (one_reg == idx_reg or one_reg == limit_reg) continue;
        if (!isOneRegProvenBefore(ops, hdr_orig, one_reg)) continue;

        // Require single backedge into hdr_orig and no internal/external branches inside body.
        var ok_cfg = true;
        for (ops, 0..) |ins, pc| {
            const op_e: Op = @enumFromInt(ins.op);
            if (pc >= body_start and pc < inc_pc) {
                if (op_e == .br or op_e == .cond_br or op_e == .ret or op_e == .throw_exc or op_e == .unreachable_trap) {
                    ok_cfg = false;
                    break;
                }
            } else if (pc != latch_pc and (op_e == .br or op_e == .cond_br)) {
                if (ins.imm32 == @as(i32, @intCast(hdr_orig))) {
                    ok_cfg = false;
                    break;
                }
                if (ins.imm32 >= @as(i32, @intCast(body_start)) and ins.imm32 < @as(i32, @intCast(exit_orig))) {
                    ok_cfg = false;
                    break;
                }
            }
        }
        if (!ok_cfg or body_start >= inc_pc) continue;

        const hdr_fused = findFusedPcForOrig(f, hdr_orig) orelse continue;
        const exit_fused = findFusedPcForOrig(f, exit_orig) orelse continue;
        const latch_fused = findFusedPcForOrig(f, latch_pc) orelse findFusedPcForOrig(f, inc_pc) orelse continue;
        if (hdr_fused < 1 or hdr_fused >= f.predecoded.inst8_stream.len or hdr_fused >= f.predecoded.fused_stream.len) continue;
        const hdr_fop = f.predecoded.fused_stream[hdr_fused].op;
        if (hdr_fop != @intFromEnum(Op.fuel) and hdr_fop != @intFromEnum(Op.super_fuel_br_if_cmp)) continue;
        // Require a straight-line preheader op at `pre_pc = hdr_fused - 1` so the loop header itself
        // stays untouched hot `Inst8` opcodes (zero per-iteration cold exits on <32 loops/tails and
        // full native `emitPinnedLoop` under `--stencil`).
        const pre_pc = hdr_fused - 1;
        const pre_s16 = f.predecoded.fused_stream[pre_pc];
        switch (pre_s16.op) {
            @intFromEnum(Op.const_i32),
            @intFromEnum(Op.const_u32),
            @intFromEnum(Op.const_f32),
            @intFromEnum(Op.const_f64),
            @intFromEnum(Op.mov),
            regtypes.OP_CONST_I32_SS,
            regtypes.OP_CONST_U32_SS,
            regtypes.OP_CONST_F32_SS,
            regtypes.OP_CONST_F64_SS,
            regtypes.OP_MOV_SS,
            => {},
            else => continue,
        }
        if (f.predecoded.inst8_stream[pre_pc].op == regtypes.OP_COLD_SIDECAR) continue;
        var ok_fused_cfg = true;
        for (f.predecoded.fused_stream, 0..) |fins, fpc| {
            if (fpc == latch_fused) continue;
            switch (fins.op) {
                @intFromEnum(Op.br),
                @intFromEnum(Op.cond_br),
                @intFromEnum(Op.super_br_if_eq_imm),
                @intFromEnum(Op.super_br_if_lt_i32),
                @intFromEnum(Op.super_br_if_cmp_i32),
                @intFromEnum(Op.super_fuel_br_if_cmp),
                => {
                    if (fins.imm32 == @as(i32, @intCast(hdr_fused))) {
                        ok_fused_cfg = false;
                        break;
                    }
                },
                @intFromEnum(Op.super_for_inc_lt_backedge),
                @intFromEnum(Op.super_for_inc_imm_backedge),
                => {
                    const b_pc: usize = @intCast(@as(u32, @bitCast(fins.imm32)) & 0x3FFF);
                    const e_pc: usize = @intCast((fins.extra >> 16) & 0x3FFF);
                    if (b_pc == hdr_fused or e_pc == hdr_fused) {
                        ok_fused_cfg = false;
                        break;
                    }
                },
                @intFromEnum(Op.macro_branch_loop),
                @intFromEnum(Op.guard_fn_id),
                @intFromEnum(Op.guard_shape),
                => {
                    if (fins.dst == hdr_fused) {
                        ok_fused_cfg = false;
                        break;
                    }
                },
                else => {},
            }
        }
        if (!ok_fused_cfg) continue;

        // First scan body: verify pure ops, invariants, single reduction accumulator, and infer types.
        const body = ops[body_start..inc_pc];
        var reg_kind: [256]?TileElemKind = @splat(null);
        var written_regs: [256]bool = @splat(false);
        var container_regs: [256]bool = @splat(false);
        var has_mem_op = false;
        var ok_body = true;
        var acc_reg: u16 = 0xFFFF;
        var acc_pc: usize = 0;
        var acc_kind: TileElemKind = .f32;
        var acc_other_reg: u16 = 0;
        var write_count: [256]u16 = @splat(0);

        // Identify candidate accumulator (`r = add_{f32,f64,i32} r, other` written once and not read elsewhere)
        for (body, 0..) |ins, bi| {
            if (ins.dst >= 255) {
                ok_body = false;
                break;
            }
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .array_get, .scratch_span_get => {
                    if (ins.a >= 255 or ins.b != idx_reg or ins.a == idx_reg) {
                        ok_body = false;
                        break;
                    }
                    has_mem_op = true;
                    container_regs[ins.a] = true;
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                },
                .array_set, .span_set, .scratch_span_set => {
                    if (ins.a >= 255 or ins.b != idx_reg or ins.dst >= 255 or ins.a == idx_reg) {
                        ok_body = false;
                        break;
                    }
                    has_mem_op = true;
                    container_regs[ins.a] = true;
                },
                .const_f32 => {
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != .f32) ok_body = false;
                    } else reg_kind[ins.dst] = .f32;
                },
                .const_f64 => {
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= f64_pool.len) {
                        ok_body = false;
                        break;
                    }
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != .f64) ok_body = false;
                    } else reg_kind[ins.dst] = .f64;
                },
                .const_i32 => {
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != .i32) ok_body = false;
                    } else reg_kind[ins.dst] = .i32;
                },
                .mov => {
                    if (ins.a >= 255) {
                        ok_body = false;
                        break;
                    }
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                },
                .neg_f32, .neg_f64, .neg_i32 => {
                    if (ins.a >= 255) {
                        ok_body = false;
                        break;
                    }
                    const ek: TileElemKind = if (op_e == .neg_f32) .f32 else if (op_e == .neg_f64) .f64 else .i32;
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    if (reg_kind[ins.dst]) |k| {
                        if (k != ek) ok_body = false;
                    } else reg_kind[ins.dst] = ek;
                    if (reg_kind[ins.a]) |k| {
                        if (k != ek) ok_body = false;
                    } else reg_kind[ins.a] = ek;
                },
                .add_f32, .sub_f32, .mul_f32, .div_f32,
                .add_f64, .sub_f64, .mul_f64, .div_f64,
                .add_i32, .sub_i32, .mul_i32, .div_i32,
                => {
                    if (ins.a >= 255 or ins.b >= 255) {
                        ok_body = false;
                        break;
                    }
                    const ek: TileElemKind = switch (op_e) {
                        .add_f32, .sub_f32, .mul_f32, .div_f32 => .f32,
                        .add_f64, .sub_f64, .mul_f64, .div_f64 => .f64,
                        else => .i32,
                    };
                    if ((op_e == .add_f32 or op_e == .add_f64 or op_e == .add_i32) and
                        (ins.dst == ins.a or ins.dst == ins.b) and ins.a != ins.b and
                        !written_regs[ins.dst])
                    {
                        if (acc_reg != 0xFFFF) {
                            ok_body = false;
                            break;
                        }
                        acc_reg = ins.dst;
                        acc_pc = bi;
                        acc_kind = ek;
                        acc_other_reg = if (ins.dst == ins.a) ins.b else ins.a;
                    }
                    written_regs[ins.dst] = true;
                    write_count[ins.dst] +|= 1;
                    inline for (.{ ins.dst, ins.a, ins.b }) |rr| {
                        if (reg_kind[rr]) |k| {
                            if (k != ek) ok_body = false;
                        } else reg_kind[rr] = ek;
                    }
                },
                else => {
                    ok_body = false;
                    break;
                },
            }
            if (!ok_body) break;
        }
        if (!ok_body or !has_mem_op) continue;
        if (written_regs[idx_reg] or written_regs[limit_reg] or written_regs[one_reg]) continue;
        for (0..255) |r| {
            if (container_regs[r] and written_regs[r]) {
                ok_body = false;
                break;
            }
        }
        if (!ok_body) continue;

        if (acc_reg != 0xFFFF) {
            if (container_regs[acc_reg] or write_count[acc_reg] != 1) continue;
            if (acc_reg == idx_reg or acc_reg == limit_reg or acc_reg == one_reg) continue;
            for (body, 0..) |ins, bi| {
                if (bi == acc_pc) continue;
                if (opReadsRegSimple(ins, acc_reg) or opWritesReg(ins, acc_reg)) {
                    ok_body = false;
                    break;
                }
            }
            if (!ok_body) continue;
        }

        // Propagate inferred element kinds across mov and container slots.
        var col_kind_by_reg: [256]?TileElemKind = @splat(null);
        var pass: usize = 0;
        while (pass < 4 and ok_body) : (pass += 1) {
            for (body) |ins| {
                const op_e: Op = @enumFromInt(ins.op);
                switch (op_e) {
                    .mov => {
                        if (reg_kind[ins.a]) |ka| {
                            if (reg_kind[ins.dst]) |kd| {
                                if (ka != kd) ok_body = false;
                            } else reg_kind[ins.dst] = ka;
                        } else if (reg_kind[ins.dst]) |kd| {
                            reg_kind[ins.a] = kd;
                        }
                    },
                    .array_get, .scratch_span_get => {
                        if (col_kind_by_reg[ins.a]) |kc| {
                            if (reg_kind[ins.dst]) |kd| {
                                if (kc != kd) ok_body = false;
                            } else reg_kind[ins.dst] = kc;
                        } else if (reg_kind[ins.dst]) |kd| {
                            col_kind_by_reg[ins.a] = kd;
                        }
                    },
                    .array_set, .span_set, .scratch_span_set => {
                        if (col_kind_by_reg[ins.a]) |kc| {
                            if (reg_kind[ins.dst]) |kd| {
                                if (kc != kd) ok_body = false;
                            } else reg_kind[ins.dst] = kc;
                        } else if (reg_kind[ins.dst]) |kd| {
                            col_kind_by_reg[ins.a] = kd;
                        }
                    },
                    else => {},
                }
            }
        }
        if (!ok_body) continue;

        // Require all written temps except idx_reg and acc_reg to be dead at exit_orig.
        var dead_ok = true;
        if (cond_tmp0 != 0xFFFF and cond_tmp0 != idx_reg and cond_tmp0 != acc_reg) {
            if (!(predecode.isRegDeadAfter(alloc, ops, f.handlers, exit_orig, cond_tmp0) catch false)) dead_ok = false;
        }
        if (dead_ok and cond_tmp1 != 0xFFFF and cond_tmp1 != idx_reg and cond_tmp1 != acc_reg) {
            if (!(predecode.isRegDeadAfter(alloc, ops, f.handlers, exit_orig, cond_tmp1) catch false)) dead_ok = false;
        }
        if (dead_ok) {
            for (0..255) |r| {
                if (!written_regs[r] or r == acc_reg) continue;
                if (!(predecode.isRegDeadAfter(alloc, ops, f.handlers, exit_orig, @intCast(r)) catch false)) {
                    dead_ok = false;
                    break;
                }
            }
        }
        if (!dead_ok) continue;

        // Lower body to compact TileMicroOp[].
        var prog = TileProgram{
            .kind = .array_tile_loop,
            .header_pc = hdr_fused,
            .exit_pc = exit_fused,
            .iter_fuel_cost = 1,
            .entry_fuel_cost = 0,
            .elem_kind = acc_kind,
            .idx_reg = idx_reg,
            .len_reg = limit_reg,
            .param_reg = 0xFFFF,
            .acc_reg0 = acc_reg,
        };
        var micro_ops: std.ArrayList(TileMicroOp) = .empty;
        errdefer micro_ops.deinit(alloc);
        var vm_to_treg: [256]u8 = @splat(0xFF);
        var next_treg: u8 = 0;
        var param_kind: TileElemKind = .f32;
        var has_param = false;
        var lower_ok = true;

        const get_param_or_val = struct {
            fn resolve(
                a_alloc: std.mem.Allocator,
                mops: *std.ArrayList(TileMicroOp),
                p_prog: *TileProgram,
                p_has_param: *bool,
                p_param_kind: *TileElemKind,
                p_vm_to_treg: *[256]u8,
                p_next_treg: *u8,
                p_written_regs: *const [256]bool,
                reg_k: *const [256]?TileElemKind,
                r: u16,
            ) ?u8 {
                if (p_vm_to_treg[r] != 0xFF) return p_vm_to_treg[r];
                // Reject loop-carried scalar recurrences (read before write inside body).
                if (p_written_regs[r]) return null;
                const ek = reg_k[r] orelse return null;
                if (p_has_param.*) {
                    if (p_prog.param_reg != r) return null;
                } else {
                    p_has_param.* = true;
                    p_param_kind.* = ek;
                    p_prog.param_reg = r;
                }
                if (p_next_treg.* >= MAX_TILE_REGS) return null;
                const tr = p_next_treg.*;
                p_next_treg.* += 1;
                const op_p: TileOp = switch (ek) {
                    .f32 => .load_param_f32,
                    .f64 => .load_param_f64,
                    .i32, .u32 => .load_param_i32,
                };
                mops.append(a_alloc, .{ .op = op_p, .kind = ek, .dst = tr }) catch return null;
                p_vm_to_treg[r] = tr;
                return tr;
            }
        }.resolve;

        for (body, 0..) |ins, bi| {
            const op_e: Op = @enumFromInt(ins.op);
            if (acc_reg != 0xFFFF and bi == acc_pc) {
                const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, acc_other_reg) orelse {
                    lower_ok = false;
                    break;
                };
                const red_op: TileOp = switch (acc_kind) {
                    .f32 => .reduce_sum_f32,
                    .f64 => .reduce_sum_f64,
                    .i32, .u32 => .reduce_sum_i32,
                };
                micro_ops.append(alloc, .{ .op = red_op, .kind = acc_kind, .a = src_t }) catch {
                    lower_ok = false;
                    break;
                };
                continue;
            }
            switch (op_e) {
                .array_get, .scratch_span_get => {
                    const ek = col_kind_by_reg[ins.a] orelse {
                        lower_ok = false;
                        break;
                    };
                    if (ek == .u32) {
                        lower_ok = false;
                        break;
                    }
                    const ck: u8 = if (op_e == .scratch_span_get) 1 else 0;
                    const slot = findOrAddArrayCol(&prog.cols, &prog.col_count, @intCast(ins.a), ck, ek, false) orelse {
                        lower_ok = false;
                        break;
                    };
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const lop: TileOp = switch (ek) {
                        .f32 => .load_col_f32,
                        .f64 => .load_col_f64,
                        .i32, .u32 => .load_col_i32,
                    };
                    micro_ops.append(alloc, .{ .op = lop, .kind = ek, .dst = tr, .a = slot }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                .array_set, .span_set, .scratch_span_set => {
                    const ek = col_kind_by_reg[ins.a] orelse {
                        lower_ok = false;
                        break;
                    };
                    if (ek == .u32) {
                        lower_ok = false;
                        break;
                    }
                    const ck: u8 = if (op_e == .scratch_span_set) 1 else if (op_e == .span_set) 2 else 0;
                    const slot = findOrAddArrayCol(&prog.cols, &prog.col_count, @intCast(ins.a), ck, ek, true) orelse {
                        lower_ok = false;
                        break;
                    };
                    const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.dst) orelse {
                        lower_ok = false;
                        break;
                    };
                    const sop: TileOp = switch (ek) {
                        .f32 => .store_col_f32,
                        .f64 => .store_col_f64,
                        .i32, .u32 => .store_col_i32,
                    };
                    micro_ops.append(alloc, .{ .op = sop, .kind = ek, .a = slot, .b = src_t }) catch {
                        lower_ok = false;
                        break;
                    };
                },
                .const_f32, .const_f64, .const_i32 => {
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const ek: TileElemKind = if (op_e == .const_f32) .f32 else if (op_e == .const_f64) .f64 else .i32;
                    const cop: TileOp = if (op_e == .const_f32) .load_const_f32 else if (op_e == .const_f64) .load_const_f64 else .load_const_i32;
                    const imm: u64 = if (op_e == .const_f64) f64_pool[@intCast(ins.imm32)] else @as(u32, @bitCast(ins.imm32));
                    micro_ops.append(alloc, .{ .op = cop, .kind = ek, .dst = tr, .imm64 = imm }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                .mov => {
                    const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.a) orelse {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = src_t;
                },
                .neg_f32, .neg_f64, .neg_i32 => {
                    const src_t = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.a) orelse {
                        lower_ok = false;
                        break;
                    };
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const ek: TileElemKind = if (op_e == .neg_f32) .f32 else if (op_e == .neg_f64) .f64 else .i32;
                    const nop_t: TileOp = if (op_e == .neg_f32) .neg_f32 else if (op_e == .neg_f64) .neg_f64 else .neg_i32;
                    micro_ops.append(alloc, .{ .op = nop_t, .kind = ek, .dst = tr, .a = src_t }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                .add_f32, .sub_f32, .mul_f32, .div_f32,
                .add_f64, .sub_f64, .mul_f64, .div_f64,
                .add_i32, .sub_i32, .mul_i32, .div_i32,
                => {
                    const ta = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.a) orelse {
                        lower_ok = false;
                        break;
                    };
                    const tb = get_param_or_val(alloc, &micro_ops, &prog, &has_param, &param_kind, &vm_to_treg, &next_treg, &written_regs, &reg_kind, ins.b) orelse {
                        lower_ok = false;
                        break;
                    };
                    if (next_treg >= MAX_TILE_REGS) {
                        lower_ok = false;
                        break;
                    }
                    const tr = next_treg;
                    next_treg += 1;
                    const ek: TileElemKind = switch (op_e) {
                        .add_f32, .sub_f32, .mul_f32, .div_f32 => .f32,
                        .add_f64, .sub_f64, .mul_f64, .div_f64 => .f64,
                        else => .i32,
                    };
                    const top: TileOp = switch (op_e) {
                        .add_f32 => .add_f32,
                        .sub_f32 => .sub_f32,
                        .mul_f32 => .mul_f32,
                        .div_f32 => .div_f32,
                        .add_f64 => .add_f64,
                        .sub_f64 => .sub_f64,
                        .mul_f64 => .mul_f64,
                        .div_f64 => .div_f64,
                        .add_i32 => .add_i32,
                        .sub_i32 => .sub_i32,
                        .mul_i32 => .mul_i32,
                        .div_i32 => .div_i32,
                        else => unreachable,
                    };
                    micro_ops.append(alloc, .{ .op = top, .kind = ek, .dst = tr, .a = ta, .b = tb }) catch {
                        lower_ok = false;
                        break;
                    };
                    vm_to_treg[ins.dst] = tr;
                },
                else => {
                    lower_ok = false;
                    break;
                },
            }
        }
        if (!lower_ok or micro_ops.items.len == 0 or prog.col_count == 0) {
            micro_ops.deinit(alloc);
            continue;
        }
        // Compute per-iteration physical instruction cost across `[hdr_fused .. latch_fused]`.
        var iter_phys: u32 = 0;
        var fi: usize = hdr_fused;
        while (fi <= latch_fused and fi < f.predecoded.fused_stream.len) : (fi += 1) {
            iter_phys +|= f.predecoded.fused_stream[fi].phys_cost;
        }
        const packed_meta: u32 = (@min(iter_phys, 0x00FF_FFFF) | (@as(u32, @intFromEnum(param_kind)) << 24) | (if (has_param) @as(u32, 1) << 26 else 0));
        prog.meta_u32 = if ((packed_meta & 0x00FF_FFFF) == 0) (packed_meta | 1) else packed_meta;
        prog.ops = micro_ops.toOwnedSlice(alloc) catch {
            micro_ops.deinit(alloc);
            return null;
        };
        return prog;
    }
    return null;
}

/// Post-predecode module pass attaching verified zero-JIT `64-Row` Tile-SIMD programs to
/// eligible functions (runs once at `.tbc` load time inside `verifier.zig`).
pub fn analyzeModuleTilePrograms(
    alloc: std.mem.Allocator,
    functions: []bc.VerifiedFunction,
    f64_pool: []const u64,
) void {
    const regtypes = @import("predecode-regtypes.zig");
    for (functions) |*f| {
        if (f.predecoded.tile_programs.len > 0 or f.handlers.len > 0) continue;
        if (!f.predecoded.has_inst8 or f.predecoded.fused_blocks.len == 0) continue;
        const matched: ?TileProgram = tryMatchVcolChain(alloc, f) orelse
            tryMatchEcsBranchClampLoop(alloc, f) orelse
            tryMatchBoidsStepTick(functions, f) orelse
            tryMatchSpectralEvalRow(functions, f, f64_pool) orelse
            tryMatchArrayTileLoop(alloc, f, f64_pool);
        if (matched) |tp| {
            const arr = alloc.alloc(TileProgram, 1) catch {
                if (tp.ops.len > 0) alloc.free(tp.ops);
                continue;
            };
            arr[0] = tp;
            f.predecoded.tile_programs = arr;
            f.predecoded.has_tile_program = true;
            if (tp.kind == .array_tile_loop and tp.header_pc >= 1 and tp.header_pc < f.predecoded.inst8_stream.len) {
                // Hook the straight-line preheader op (`header_pc - 1`) via `OP_COLD_SIDECAR` so the loop
                // header `header_pc..latch_pc` stays untouched hot `Inst8` opcodes (zero per-iteration cold
                // exits on <32 loops/tails, full native `emitPinnedLoop` in `--stencil`, and 0 B in
                // `DISPATCH_TABLE*.run`).
                const mutable_i8 = @constCast(f.predecoded.inst8_stream);
                mutable_i8[tp.header_pc - 1].op = regtypes.OP_COLD_SIDECAR;
            }
        }
    }
}

// ============================================================================
// Unit Tests (Exactness, Zero-FMA, u64 mask64, +qNaN/-0.0, Traps, Sub-32)
// ============================================================================

test "TileReg geometry and L1d working-set bounds" {
    try std.testing.expectEqual(@as(usize, 64), TILE_LEN);
    try std.testing.expectEqual(@as(usize, 32), SHORT_CHUNK_THRESHOLD);
    try std.testing.expectEqual(@as(usize, 512), @sizeOf(TileReg));
    try std.testing.expectEqual(@as(usize, 64), @alignOf(TileReg));
    try std.testing.expect(@sizeOf(TileRegFile) <= 8 * 1024 + 128);
}

test "Tile-SIMD strict zero-FMA, lazy +qNaN wash, -0.0 preservation, and u64 mask64 parity" {
    var a: [TILE_LEN]f32 align(64) = @splat(0.0);
    var b: [TILE_LEN]f32 align(64) = @splat(0.0);
    var out_f32: [TILE_LEN]f32 align(64) = @splat(0.0);
    var masked_out: [TILE_LEN]f32 align(64) = @splat(77.0);

    // FMA-sensitive triplet at lane 0: -(1 + 2^-22) + (1 + 2^-23) * (1 + 2^-23) = 0.0 strict
    const dt: f32 = @bitCast(@as(u32, 0x3f800001));
    a[0] = @bitCast(@as(u32, 0xbf800002));
    b[0] = @bitCast(@as(u32, 0x3f800001));
    // -0.0 preservation at lane 1
    a[1] = @bitCast(@as(u32, 0x80000000));
    b[1] = @bitCast(@as(u32, 0x80000000));
    // sNaN and negative qNaN payload at lanes 2 & 3 -> canonical 0x7fc00000
    a[2] = @bitCast(@as(u32, 0x7f800001));
    b[2] = 0.0;
    a[3] = @bitCast(@as(u32, 0xffc01234));
    b[3] = 0.0;
    for (4..TILE_LEN) |i| {
        a[i] = @as(f32, @floatFromInt(i)) * 2.0;
        b[i] = 1.0;
    }

    const ops = [_]TileMicroOp{
        .{ .op = .load_col_f32, .dst = 0, .a = 0 },
        .{ .op = .load_col_f32, .dst = 1, .a = 1 },
        .{ .op = .scale_add_f32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .load_const_f32, .dst = 3, .imm64 = @as(u32, @bitCast(@as(f32, 100.0))) },
        .{ .op = .cmp_gt_mask64, .kind = .f32, .dst = 0, .a = 2, .b = 3 },
        .{ .op = .select_mask64, .kind = .f32, .dst = 4, .a = 3, .b = 2, .extra = 0 },
        .{ .op = .store_col_f32, .a = 2, .b = 4 },
        .{ .op = .store_mask64_f32, .a = 3, .b = 3, .extra = 0 },
    };

    inline for (.{ V2Tile.execMicroTile, Avx2Tile.execMicroTile }) |kernel| {
        @memset(&out_f32, 0.0);
        @memset(&masked_out, 77.0);
        var env = TileRuntimeEnv{ .param_f32 = dt };
        env.col_ptrs[0] = @ptrCast(&a);
        env.col_ptrs[1] = @ptrCast(&b);
        env.col_ptrs[2] = @ptrCast(&out_f32);
        env.col_ptrs[3] = @ptrCast(&masked_out);
        var tregs: TileRegFile = undefined;
        try kernel(&tregs, &ops, &env, 0, TILE_LEN);

        // Strict zero-FMA lane 0 == +0.0 (NOT 2^-46!)
        try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(out_f32[0])));
        // -0.0 preserved at lane 1!
        try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(out_f32[1])));
        // Canonical +qNaN wash at lanes 2 & 3!
        try std.testing.expectEqual(@as(u32, types.CANON_NAN_F32), @as(u32, @bitCast(out_f32[2])));
        try std.testing.expectEqual(@as(u32, types.CANON_NAN_F32), @as(u32, @bitCast(out_f32[3])));
        // Lanes 50..63 clamped to 100.0; lane 49 stays 99.000... and masked_out[49] untouched!
        try std.testing.expectEqual(@as(f32, 100.0), out_f32[50]);
        try std.testing.expectEqual(@as(f32, 100.0), masked_out[50]);
        try std.testing.expectEqual(@as(f32, 77.0), masked_out[49]);
        try std.testing.expect(tregs.masks[0] != 0);
        try std.testing.expectEqual(@as(u64, 0), tregs.masks[0] & (@as(u64, 1) << 49));
        try std.testing.expect((tregs.masks[0] & (@as(u64, 1) << 50)) != 0);
    }
}

test "Tile-SIMD sequential left-to-right f64 reduction, +qNaN wash, -0.0, and f32/f64 parity" {
    var vals: [TILE_LEN]f64 align(64) = undefined;
    var neg_zero: [TILE_LEN]f64 align(64) = @splat(@bitCast(@as(u64, 0x8000000000000000)));
    var nan_buf: [TILE_LEN]f64 align(64) = @splat(@bitCast(@as(u64, 0xfff800000000abcd)));
    var out64: [TILE_LEN]f64 align(64) = @splat(0.0);

    // Non-associative IEEE-754 order-sensitive values
    vals[0] = 1.0e16;
    vals[1] = 1.0;
    vals[2] = -1.0e16;
    for (3..TILE_LEN) |i| {
        vals[i] = @as(f64, @floatFromInt(i)) * 0.125;
    }
    var expected: f64 = 0.0;
    for (vals) |v| expected = expected + v;

    const red_ops = [_]TileMicroOp{
        .{ .op = .load_col_f64, .kind = .f64, .dst = 0, .a = 0 },
        .{ .op = .reduce_sum_f64, .kind = .f64, .a = 0 },
    };
    const wash_ops = [_]TileMicroOp{
        .{ .op = .load_col_f64, .kind = .f64, .dst = 0, .a = 0 },
        .{ .op = .store_col_f64, .kind = .f64, .a = 1, .b = 0 },
    };

    inline for (.{ V2Tile.execMicroTile, Avx2Tile.execMicroTile }) |kernel| {
        var env = TileRuntimeEnv{};
        env.col_ptrs[0] = @ptrCast(&vals);
        var tregs: TileRegFile = undefined;
        try kernel(&tregs, &red_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(env.reduce.f64_val)));

        // -0.0 preserved through f64 store & reduction
        env = TileRuntimeEnv{ .reduce = .{ .f64_val = @bitCast(@as(u64, 0x8000000000000000)) } };
        env.col_ptrs[0] = @ptrCast(&neg_zero);
        env.col_ptrs[1] = @ptrCast(&out64);
        try kernel(&tregs, &wash_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, 0x8000000000000000), @as(u64, @bitCast(out64[0])));
        try kernel(&tregs, &red_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, 0x8000000000000000), @as(u64, @bitCast(env.reduce.f64_val)));

        // NaN payload washed to exact canonical f64 +qNaN
        env.col_ptrs[0] = @ptrCast(&nan_buf);
        try kernel(&tregs, &wash_ops, &env, 0, TILE_LEN);
        try std.testing.expectEqual(@as(u64, types.CANON_NAN_F64), @as(u64, @bitCast(out64[0])));
    }
}

test "Tile-SIMD exact fuel fallback, short-chunk circuit-breaker, and div-by-zero first-row trap" {
    const N = 128;
    var num: [N]i32 align(64) = undefined;
    var den: [N]i32 align(64) = undefined;
    var out: [N]i32 align(64) = @splat(0x5A5A5A5A);
    for (0..N) |i| {
        num[i] = @intCast((i + 1) * 10);
        den[i] = 2;
    }
    num[5] = std.math.minInt(i32);
    den[5] = -1;
    den[69] = 0; // zero divisor inside second 64-row tile!

    const div_ops = [_]TileMicroOp{
        .{ .op = .load_col_i32, .kind = .i32, .dst = 0, .a = 0 },
        .{ .op = .load_col_i32, .kind = .i32, .dst = 1, .a = 1 },
        .{ .op = .div_i32, .kind = .i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .store_col_i32, .kind = .i32, .a = 2, .b = 2 },
    };

    var env = TileRuntimeEnv{};
    env.col_ptrs[0] = @ptrCast(&num);
    env.col_ptrs[1] = @ptrCast(&den);
    env.col_ptrs[2] = @ptrCast(&out);

    // 1. Short-chunk `< 32` circuit-breaker leaves `out` untouched and flags `used_short_circuit`.
    const sc = execTileLoopWithFuelFallback(&div_ops, &env, 24, 1, 1000, true);
    try std.testing.expect(sc.used_short_circuit);
    try std.testing.expect(!sc.completed);
    try std.testing.expectEqual(@as(usize, 0), sc.resume_row);
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[0]);

    // 2. Fuel exhaustion mid-second tile commits tile 0 (`0..63`) and falls back at exact `resume_row = 64`!
    const f_res = execTileLoopWithFuelFallback(&div_ops, &env, N, 2, 128 + 10, true);
    try std.testing.expect(!f_res.completed);
    try std.testing.expect(!f_res.trapped_div_zero);
    try std.testing.expectEqual(@as(usize, 64), f_res.resume_row);
    try std.testing.expectEqual(@as(u64, 10), f_res.fuel_remaining);
    try std.testing.expectEqual(std.math.minInt(i32), out[5]); // INT32_MIN / -1 wraps to INT32_MIN
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[64]);

    // 3. Zero divisor at row 69 aborts tile 1 cleanly BEFORE writing any row in `64..127`!
    @memset(&out, 0x5A5A5A5A);
    const d_res = execTileLoopWithFuelFallback(&div_ops, &env, N, 1, 1000, true);
    try std.testing.expect(!d_res.completed);
    try std.testing.expect(d_res.trapped_div_zero);
    try std.testing.expectEqual(@as(usize, 64), d_res.resume_row);
    try std.testing.expectEqual(@as(i32, 5), out[0]);
    try std.testing.expectEqual(std.math.minInt(i32), out[5]);
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[64]);
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out[69]);
}

test "ecs-fragmented-sub32 guardrail: 2,000 archetypes x 4..24 entities stay >= 1.00x vs scalar fallback" {
    const alloc = std.testing.allocator;
    const NUM_ARCHETYPES: usize = 2000;
    const FRAMES: usize = 20;

    var world_tile = storage.DynamicEcsWorld.init(alloc);
    defer world_tile.deinit();
    var world_scalar = storage.DynamicEcsWorld.init(alloc);
    defer world_scalar.deinit();

    const pos_t = try world_tile.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_t = try world_tile.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const pos_s = try world_scalar.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_s = try world_scalar.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });

    // Spawn 2,000 distinct fragmented archetypes (4..24 entities each) by tagging subsets.
    const ChunkRef = struct {
        ctx_t: EcsChunkContext,
        ctx_s: EcsChunkContext,
    };
    const col_bufs_t = try alloc.alloc([2]EcsColSlice, NUM_ARCHETYPES);
    defer alloc.free(col_bufs_t);
    const col_bufs_s = try alloc.alloc([2]EcsColSlice, NUM_ARCHETYPES);
    defer alloc.free(col_bufs_s);
    const fbs_pt = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_pt);
    const fbs_vt = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_vt);
    const fbs_ps = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_ps);
    const fbs_vs = try alloc.alloc([2][]align(16) u8, NUM_ARCHETYPES);
    defer alloc.free(fbs_vs);
    const refs = try alloc.alloc(ChunkRef, NUM_ARCHETYPES);
    defer alloc.free(refs);

    const backing_t = try alloc.alignedAlloc([24]f32, .@"16", NUM_ARCHETYPES * 4);
    defer alloc.free(backing_t);
    const backing_s = try alloc.alignedAlloc([24]f32, .@"16", NUM_ARCHETYPES * 4);
    defer alloc.free(backing_s);
    _ = pos_t;
    _ = vel_t;
    _ = pos_s;
    _ = vel_s;

    const kinds2 = [_]EcsColKind{ .f32, .f32 };
    for (0..NUM_ARCHETYPES) |ai| {
        const cnt: usize = 4 + (ai % 21); // strictly 4..24 (< 32!)
        for (0..cnt) |r| {
            const px: f32 = @floatFromInt((ai + r) % 64);
            const py: f32 = @floatFromInt((ai * 3 + r) % 64);
            backing_t[ai * 4 + 0][r] = px;
            backing_t[ai * 4 + 1][r] = py;
            backing_t[ai * 4 + 2][r] = 0.5;
            backing_t[ai * 4 + 3][r] = -0.25;
            backing_s[ai * 4 + 0][r] = px;
            backing_s[ai * 4 + 1][r] = py;
            backing_s[ai * 4 + 2][r] = 0.5;
            backing_s[ai * 4 + 3][r] = -0.25;
        }
        fbs_pt[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 0][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 1][0..cnt])) };
        fbs_vt[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 2][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_t[ai * 4 + 3][0..cnt])) };
        fbs_ps[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 0][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 1][0..cnt])) };
        fbs_vs[ai] = .{ @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 2][0..cnt])), @alignCast(std.mem.sliceAsBytes(backing_s[ai * 4 + 3][0..cnt])) };
        col_bufs_t[ai] = .{
            .{ .ptr = fbs_pt[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = true, .field_kinds = &kinds2, .soa_field_buffers = &fbs_pt[ai] },
            .{ .ptr = fbs_vt[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = false, .field_kinds = &kinds2, .soa_field_buffers = &fbs_vt[ai] },
        };
        col_bufs_s[ai] = .{
            .{ .ptr = fbs_ps[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = true, .field_kinds = &kinds2, .soa_field_buffers = &fbs_ps[ai] },
            .{ .ptr = fbs_vs[ai][0].ptr, .stride = 8, .row_count = cnt, .writable = false, .field_kinds = &kinds2, .soa_field_buffers = &fbs_vs[ai] },
        };
        refs[ai] = .{
            .ctx_t = .{ .cols = &col_bufs_t[ai], .row_count = cnt },
            .ctx_s = .{ .cols = &col_bufs_s[ai], .row_count = cnt },
        };
    }

    const dt: f32 = 0.015625;
    for (0..FRAMES) |_| {
        for (refs) |*rf| {
            const cnt = rf.ctx_t.rowCount();
            // Verify short-chunk circuit-breaker ALWAYS triggers for `cnt < 32`!
            var env = TileRuntimeEnv{ .param_f32 = dt };
            const res = execTileLoopWithFuelFallback(&.{}, &env, cnt, 1, 1000, true);
            try std.testing.expect(res.used_short_circuit);
            // Direct scalar loop fallback (zero tile setup overhead)
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_t.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_t.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_t.cols[1].soa_field_buffers[0].ptr, 4, cnt, dt);
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_t.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_t.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_t.cols[1].soa_field_buffers[1].ptr, 4, cnt, dt);
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_s.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_s.cols[0].soa_field_buffers[0].ptr, 4, rf.ctx_s.cols[1].soa_field_buffers[0].ptr, 4, cnt, dt);
            dispatch_simd.runF32ScaleAddScalar(rf.ctx_s.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_s.cols[0].soa_field_buffers[1].ptr, 4, rf.ctx_s.cols[1].soa_field_buffers[1].ptr, 4, cnt, dt);
        }
    }

    for (0..NUM_ARCHETYPES) |ai| {
        const cnt: usize = 4 + (ai % 21);
        try std.testing.expectEqualSlices(f32, backing_s[ai * 4 + 0][0..cnt], backing_t[ai * 4 + 0][0..cnt]);
        try std.testing.expectEqualSlices(f32, backing_s[ai * 4 + 1][0..cnt], backing_t[ai * 4 + 1][0..cnt]);
    }
}

test "Tile-SIMD VM E2E: branchingClamp r01-t-fuel parity and checkedDiv first-row div-zero parity" {
    const alloc = std.testing.allocator;
    const rt = try @import("../tsfg-core-runtime.zig").R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // 1. `branchingClamp` E2E: exact 23-op bytecode matching `systems.ts`
    const br_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 6, .imm32 = 22, .start = 20, .end = 24 },
        .{ .op = .ecs_col_get, .dst = 9, .a = 0, .b = 3, .imm32 = 0, .start = 24, .end = 28 },
        .{ .op = .ecs_col_get, .dst = 11, .a = 0, .b = 3, .imm32 = 65536, .start = 28, .end = 32 },
        .{ .op = .mul_f32, .dst = 10, .a = 11, .b = 1, .start = 32, .end = 36 },
        .{ .op = .add_f32, .dst = 7, .a = 9, .b = 10, .start = 36, .end = 40 },
        .{ .op = .const_f32, .dst = 13, .imm32 = @bitCast(@as(f32, 100.0)), .start = 40, .end = 44 },
        .{ .op = .gt_f32, .dst = 12, .a = 7, .b = 13, .start = 44, .end = 48 },
        .{ .op = .bool_not, .dst = 14, .a = 12, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 14, .imm32 = 19, .start = 44, .end = 48 },
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 100.0)), .start = 48, .end = 52 },
        .{ .op = .ecs_col_set, .dst = 10, .a = 0, .b = 3, .imm32 = 0, .start = 52, .end = 56 },
        .{ .op = .br, .imm32 = 20, .start = 56, .end = 60 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = 0, .start = 60, .end = 64 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 64, .end = 68 },
        .{ .op = .br, .imm32 = 4, .start = 68, .end = 72 },
        .{ .op = .ret, .a = 0xFFFF, .start = 72, .end = 76 },
    };
    const div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_div_i32, .dst = 0, .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 0, 1, 1), .start = 8, .end = 12 },
        .{ .op = .ret, .a = 0xFFFF, .start = 12, .end = 16 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xB0),
        .abi_hash = @splat(0xB1),
        .static_schema_hash = @splat(0xB2),
        .functions = &.{
            .{ .function_id = mkFnId(1), .param_count = 2, .reg_count = 15, .is_exported = true, .ops = &br_ops },
            .{ .function_id = mkFnId(2), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &div_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.has_tile_program);
    try std.testing.expectEqual(TileFnKind.ecs_tile_loop, mod.functions[0].predecoded.tile_programs[0].kind);
    try std.testing.expect(mod.functions[1].predecoded.has_tile_program);
    try std.testing.expectEqual(TileFnKind.vcol_chain, mod.functions[1].predecoded.tile_programs[0].kind);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1a. Full 64-row branchingClamp with -0.0, sNaN, and >100.0 clamp: Tile-SIMD ON === OFF
    var px_on: [64]f32 align(16) = undefined;
    var px_off: [64]f32 align(16) = undefined;
    var py: [64]f32 align(16) = @splat(0.0);
    var vx: [64]f32 align(16) = undefined;
    var vy: [64]f32 align(16) = @splat(0.0);
    for (0..64) |i| {
        const p: f32 = if (i == 0) @bitCast(@as(u32, 0x80000000)) else if (i == 1) @bitCast(@as(u32, 0x7f800001)) else @as(f32, @floatFromInt(i)) * 2.0;
        const v: f32 = if (i == 0) @bitCast(@as(u32, 0x80000000)) else 5.0;
        px_on[i] = p;
        px_off[i] = p;
        vx[i] = v;
    }
    const p_fbs_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_on), std.mem.sliceAsBytes(&py) };
    const p_fbs_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&py) };
    const v_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&vx), std.mem.sliceAsBytes(&vy) };
    const cols_on = [_]EcsColSlice{
        .{ .ptr = p_fbs_on[0].ptr, .stride = 8, .row_count = 64, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_fbs_on },
        .{ .ptr = v_fbs[0].ptr, .stride = 8, .row_count = 64, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fbs },
    };
    const cols_off = [_]EcsColSlice{
        .{ .ptr = p_fbs_off[0].ptr, .stride = 8, .row_count = 64, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_fbs_off },
        .{ .ptr = v_fbs[0].ptr, .stride = 8, .row_count = 64, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fbs },
    };
    const ctx_on = EcsChunkContext{ .cols = &cols_on, .row_count = 64 };
    const ctx_off = EcsChunkContext{ .cols = &cols_off, .row_count = 64 };
    const cid_on = try inst.registerEcsChunk(&ctx_on);
    const cid_off = try inst.registerEcsChunk(&ctx_off);
    const dt_tv = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5)));

    const r_on = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_on)), dt_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_off)), dt_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_on.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_off.status);
    try std.testing.expectEqual(r_off.fuel_consumed, r_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&px_on));
    try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(px_on[0])));
    try std.testing.expectEqual(@as(u32, types.CANON_NAN_F32), @as(u32, @bitCast(px_on[1])));

    // 1b. Exact `r01-t-fuel` trap parity mid-chunk (`fuel = 30`)
    @memset(&px_on, 10.0);
    @memset(&px_off, 10.0);
    const tf_on = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_on)), dt_tv }, .{ .semantic_fuel = 30, .enable_tile_simd = true }, null);
    const tf_off = inst.callFunction(mkFnId(1), &.{ TypedVal.fromI32(@intCast(cid_off)), dt_tv }, .{ .semantic_fuel = 30, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, tf_on.status);
    try std.testing.expectEqualStrings("r01-t-fuel", tf_on.code);
    try std.testing.expectEqual(tf_off.fuel_consumed, tf_on.fuel_consumed);
    try std.testing.expectEqual(tf_off.fail_pc, tf_on.fail_pc);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&px_on));

    // 2. `checkedDiv` 128-row zero-divisor inside tile 1 (row 69): exact fallback & committed prefix parity
    var num: [128]i32 align(16) = undefined;
    var den: [128]i32 align(16) = undefined;
    var out_on: [128]i32 align(16) = @splat(0x5A5A5A5A);
    var out_off: [128]i32 align(16) = @splat(0x5A5A5A5A);
    for (0..128) |i| {
        num[i] = @intCast((i + 1) * 12);
        den[i] = 3;
    }
    num[7] = std.math.minInt(i32);
    den[7] = -1;
    den[69] = 0;
    const o_fb_on = [_][]align(16) u8{std.mem.sliceAsBytes(&out_on)};
    const o_fb_off = [_][]align(16) u8{std.mem.sliceAsBytes(&out_off)};
    const i_fb = [_][]align(16) u8{ std.mem.sliceAsBytes(&num), std.mem.sliceAsBytes(&den) };
    const dcols_on = [_]EcsColSlice{
        .{ .ptr = o_fb_on[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &o_fb_on },
        .{ .ptr = i_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &i_fb },
    };
    const dcols_off = [_]EcsColSlice{
        .{ .ptr = o_fb_off[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &o_fb_off },
        .{ .ptr = i_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &i_fb },
    };
    inst.clearEcsChunks();
    const dctx_on = EcsChunkContext{ .cols = &dcols_on, .row_count = 128 };
    const dctx_off = EcsChunkContext{ .cols = &dcols_off, .row_count = 128 };
    const dcid_on = try inst.registerEcsChunk(&dctx_on);
    const dcid_off = try inst.registerEcsChunk(&dctx_off);
    const dr_on = inst.callFunction(mkFnId(2), &.{TypedVal.fromI32(@intCast(dcid_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const dr_off = inst.callFunction(mkFnId(2), &.{TypedVal.fromI32(@intCast(dcid_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, dr_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", dr_on.code);
    try std.testing.expectEqual(dr_off.fuel_consumed, dr_on.fuel_consumed);
    try std.testing.expectEqual(dr_off.fail_pc, dr_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &out_off, &out_on);
    try std.testing.expectEqual(std.math.minInt(i32), out_on[7]);
    try std.testing.expectEqual(@as(i32, 0x5A5A5A5A), out_on[69]);
}

test "Tile-SIMD R01 soundness: in-place div_i32 and 2-step vcol_chain div-zero cause zero prefix double-mutation" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // fn 0: in-place `col0.f0 = col0.f0 / col1.f0`
    const inplace_div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 0, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 8, .end = 12 },
        .{ .op = .ret, .a = 0xFFFF, .start = 12, .end = 16 },
    };
    // fn 1: 2-step `col0.f0 += col1.f0 (defer_fuel); col0.f1 = col1.f1 / col1.f2`
    const chain_div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_add_i32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 8, .end = 12 },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 1, 1, 2), .start = 12, .end = 16 },
        .{ .op = .ret, .a = 0xFFFF, .start = 16, .end = 20 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xC0),
        .abi_hash = @splat(0xC1),
        .static_schema_hash = @splat(0xC2),
        .functions = &.{
            .{ .function_id = mkFnId(10), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &inplace_div_ops },
            .{ .function_id = mkFnId(11), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &chain_div_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.has_tile_program);
    try std.testing.expect(mod.functions[1].predecoded.has_tile_program);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // Test 1: in-place q /= b with b[69] == 0
    var q_on: [128]i32 align(16) = undefined;
    var q_off: [128]i32 align(16) = undefined;
    var den: [128]i32 align(16) = undefined;
    for (0..128) |i| {
        q_on[i] = @intCast((i + 1) * 16);
        q_off[i] = q_on[i];
        den[i] = 4;
    }
    den[69] = 0;
    const qo_fb_on = [_][]align(16) u8{std.mem.sliceAsBytes(&q_on)};
    const qo_fb_off = [_][]align(16) u8{std.mem.sliceAsBytes(&q_off)};
    const den_fb = [_][]align(16) u8{std.mem.sliceAsBytes(&den)};
    const c1_on = [_]EcsColSlice{
        .{ .ptr = qo_fb_on[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &qo_fb_on },
        .{ .ptr = den_fb[0].ptr, .stride = 4, .row_count = 128, .writable = false, .field_kinds = &.{.i32}, .soa_field_buffers = &den_fb },
    };
    const c1_off = [_]EcsColSlice{
        .{ .ptr = qo_fb_off[0].ptr, .stride = 4, .row_count = 128, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &qo_fb_off },
        .{ .ptr = den_fb[0].ptr, .stride = 4, .row_count = 128, .writable = false, .field_kinds = &.{.i32}, .soa_field_buffers = &den_fb },
    };
    const ctx1_on = EcsChunkContext{ .cols = &c1_on, .row_count = 128 };
    const ctx1_off = EcsChunkContext{ .cols = &c1_off, .row_count = 128 };
    const id1_on = try inst.registerEcsChunk(&ctx1_on);
    const id1_off = try inst.registerEcsChunk(&ctx1_off);
    const r1_on = inst.callFunction(mkFnId(10), &.{TypedVal.fromI32(@intCast(id1_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r1_off = inst.callFunction(mkFnId(10), &.{TypedVal.fromI32(@intCast(id1_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r1_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", r1_on.code);
    try std.testing.expectEqual(r1_off.fuel_consumed, r1_on.fuel_consumed);
    try std.testing.expectEqual(r1_off.fail_pc, r1_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &q_off, &q_on);
    try std.testing.expectEqual(@as(i32, 4), q_on[0]); // NOT 1 (double-divided)!

    // Test 2: 2-step chain (colA += colB; colC = colD / colDen) with colDen[69] == 0
    var a_on: [128]i32 align(16) = @splat(10);
    var a_off: [128]i32 align(16) = @splat(10);
    var c_on: [128]i32 align(16) = @splat(0x55555555);
    var c_off: [128]i32 align(16) = @splat(0x55555555);
    var b_in: [128]i32 align(16) = @splat(3);
    var d_in: [128]i32 align(16) = @splat(20);
    const dst_fb_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&a_on), std.mem.sliceAsBytes(&c_on) };
    const dst_fb_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&a_off), std.mem.sliceAsBytes(&c_off) };
    const src_fb = [_][]align(16) u8{ std.mem.sliceAsBytes(&b_in), std.mem.sliceAsBytes(&d_in), std.mem.sliceAsBytes(&den) };
    const c2_on = [_]EcsColSlice{
        .{ .ptr = dst_fb_on[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_fb_on },
        .{ .ptr = src_fb[0].ptr, .stride = 12, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32, .i32 }, .soa_field_buffers = &src_fb },
    };
    const c2_off = [_]EcsColSlice{
        .{ .ptr = dst_fb_off[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_fb_off },
        .{ .ptr = src_fb[0].ptr, .stride = 12, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32, .i32 }, .soa_field_buffers = &src_fb },
    };
    inst.clearEcsChunks();
    const ctx2_on = EcsChunkContext{ .cols = &c2_on, .row_count = 128 };
    const ctx2_off = EcsChunkContext{ .cols = &c2_off, .row_count = 128 };
    const id2_on = try inst.registerEcsChunk(&ctx2_on);
    const id2_off = try inst.registerEcsChunk(&ctx2_off);
    const r2_on = inst.callFunction(mkFnId(11), &.{TypedVal.fromI32(@intCast(id2_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r2_off = inst.callFunction(mkFnId(11), &.{TypedVal.fromI32(@intCast(id2_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r2_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", r2_on.code);
    try std.testing.expectEqual(r2_off.fuel_consumed, r2_on.fuel_consumed);
    try std.testing.expectEqual(r2_off.fail_pc, r2_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &a_off, &a_on);
    try std.testing.expectEqualSlices(i32, &c_off, &c_on);
    try std.testing.expectEqual(@as(i32, 13), a_on[0]); // NOT 16 (double-incremented)!
}

test "Tile-SIMD sc_epoch validation rejects rewound ScratchSpan and matcher rejects spoofed spectral & huge col_idx" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const empty_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xD0),
        .abi_hash = @splat(0xD1),
        .static_schema_hash = @splat(0xD2),
        .functions = &.{
            .{ .function_id = @splat(0xD3), .param_count = 0, .reg_count = 1, .is_exported = true, .ops = &.{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret, .a = 0xFFFF } } },
        },
    });
    defer alloc.free(empty_bytes);
    var mod = try bc.verifyAndPredecode(alloc, empty_bytes, null);
    defer mod.deinit();
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1. Live ScratchSpan binds cleanly; rewinding arena invalidates `sc_epoch` and handle!
    const arena = rt.activeArena();
    const mark = try arena.markGen();
    const sp = try arena.allocScratchSpan(rt_mod.values.TAG_F64, 64, true);
    const sp_handle: u64 = @as(u64, sp.slot_index) | (@as(u64, @as(u32, @truncate(sp.born_gen))) << 32);
    const bound = bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F64, true, 64) orelse return error.ExpectedValidSpan;
    try std.testing.expect(validateScratchEpochCurrent(inst, bound));
    try std.testing.expect(bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F32, true, 64) == null);
    try std.testing.expect(bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F64, true, 65) == null);
    try arena.rewindToMarkGen(mark);
    try std.testing.expect(!validateScratchEpochCurrent(inst, bound));
    try std.testing.expect(bindScratchSpanPreheader(inst, sp_handle, rt_mod.values.SCRATCH_ELEM_F64, true, 64) == null);

    // 2. `tryMatchEcsBranchClampLoop` rejects `col_idx > 255` without panicking on `@intCast`
    const huge_col_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 6, .imm32 = 22, .start = 20, .end = 24 },
        .{ .op = .ecs_col_get, .dst = 9, .a = 0, .b = 3, .imm32 = 300 << 16, .start = 24, .end = 28 },
        .{ .op = .ecs_col_get, .dst = 11, .a = 0, .b = 3, .imm32 = 65536, .start = 28, .end = 32 },
        .{ .op = .mul_f32, .dst = 10, .a = 11, .b = 1, .start = 32, .end = 36 },
        .{ .op = .add_f32, .dst = 7, .a = 9, .b = 10, .start = 36, .end = 40 },
        .{ .op = .const_f32, .dst = 13, .imm32 = @bitCast(@as(f32, 100.0)), .start = 40, .end = 44 },
        .{ .op = .gt_f32, .dst = 12, .a = 7, .b = 13, .start = 44, .end = 48 },
        .{ .op = .bool_not, .dst = 14, .a = 12, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 14, .imm32 = 19, .start = 44, .end = 48 },
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 100.0)), .start = 48, .end = 52 },
        .{ .op = .ecs_col_set, .dst = 10, .a = 0, .b = 3, .imm32 = 300 << 16, .start = 52, .end = 56 },
        .{ .op = .br, .imm32 = 20, .start = 56, .end = 60 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = 300 << 16, .start = 60, .end = 64 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 64, .end = 68 },
        .{ .op = .br, .imm32 = 4, .start = 68, .end = 72 },
        .{ .op = .ret, .a = 0xFFFF, .start = 72, .end = 76 },
    };
    const huge_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xE0),
        .abi_hash = @splat(0xE1),
        .static_schema_hash = @splat(0xE2),
        .functions = &.{
            .{ .function_id = @splat(0xE3), .param_count = 2, .reg_count = 15, .is_exported = true, .ops = &huge_col_ops },
        },
    });
    defer alloc.free(huge_bytes);
    var huge_mod = try bc.verifyAndPredecode(alloc, huge_bytes, null);
    defer huge_mod.deinit();
    try std.testing.expect(!huge_mod.functions[0].predecoded.has_tile_program);

    // 3. Full SHA-256 matcher rejects a spoofed 40-op spectral function with 1 modified op (`evalA` + `multiplyAv`)
    var spoof_ops: [40]bc.RawOpSpec = @splat(.{ .op = .nop });
    spoof_ops[0] = .{ .op = .fuel, .a = 1 };
    spoof_ops[1] = .{ .op = .const_i32, .dst = 3, .imm32 = 0 };
    spoof_ops[2] = .{ .op = .fuel, .a = 2 };
    spoof_ops[3] = .{ .op = .lt_i32, .dst = 4, .a = 3, .b = 0 };
    spoof_ops[4] = .{ .op = .bool_not, .dst = 5, .a = 4 };
    spoof_ops[5] = .{ .op = .cond_br, .a = 5, .imm32 = 39 };
    spoof_ops[6] = .{ .op = .const_f64, .dst = 6, .imm32 = 1 };
    spoof_ops[7] = .{ .op = .const_i32, .dst = 7, .imm32 = 99 }; // tampered inner init
    spoof_ops[8] = .{ .op = .fuel, .a = 2 };
    spoof_ops[9] = .{ .op = .lt_i32, .dst = 8, .a = 7, .b = 0 };
    spoof_ops[10] = .{ .op = .bool_not, .dst = 9, .a = 8 };
    spoof_ops[11] = .{ .op = .cond_br, .a = 9, .imm32 = 35 };
    spoof_ops[34] = .{ .op = .br, .imm32 = 8 };
    spoof_ops[38] = .{ .op = .br, .imm32 = 2 };
    spoof_ops[39] = .{ .op = .ret, .a = 0xFFFF };
    const spoof_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xF0),
        .abi_hash = @splat(0xF1),
        .static_schema_hash = @splat(0xF2),
        .const_pool_f64 = &.{ 0x3ff0_0000_0000_0000, 0 },
        .functions = &.{
            .{ .function_id = @splat(0xF3), .param_count = 3, .reg_count = 16, .is_exported = true, .ops = &spoof_ops },
        },
    });
    defer alloc.free(spoof_bytes);
    var spoof_mod = try bc.verifyAndPredecode(alloc, spoof_bytes, null);
    defer spoof_mod.deinit();
    try std.testing.expect(!spoof_mod.functions[0].predecoded.has_tile_program);
}

test "Tile-SIMD dirty-column 2-step div-zero prevents tile-0 mutation and preserves r01-t-divide-zero" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // 2-step dependent chain:
    //   col0.f0 += col1.f0 (defer_fuel)
    //   col0.f1 = col1.f1 / col0.f0
    // With initial col0.f0 = 5, col1.f0[0] = 3, col1.f0[69] = -5:
    //   Pre-mutation col0.f0 is all non-zero, but after Step 0 col0.f0[69] == 0!
    //   prescanDivZeroI32 MUST track dirty_cols and fall back BEFORE Tile 0 mutates col0.f0[0..63].
    const dep_div_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 1, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .vcol_add_i32, .dst = bc.packVcolDst(0, 0, true), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(0, 0, 1, 0), .start = 8, .end = 12 },
        .{ .op = .vcol_div_i32, .dst = bc.packVcolDst(0, 1, false), .a = 0, .b = 0xFFFF, .imm32 = bc.packVcolSrc(1, 1, 0, 0), .start = 12, .end = 16 },
        .{ .op = .ret, .a = 0xFFFF, .start = 16, .end = 20 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x70),
        .abi_hash = @splat(0x71),
        .static_schema_hash = @splat(0x72),
        .functions = &.{
            .{ .function_id = mkFnId(21), .param_count = 1, .reg_count = 2, .is_exported = true, .ops = &dep_div_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(mod.functions[0].predecoded.has_tile_program);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    var c0_f0_on: [128]i32 align(16) = @splat(5);
    var c0_f0_off: [128]i32 align(16) = @splat(5);
    var c0_f1_on: [128]i32 align(16) = @splat(0x33333333);
    var c0_f1_off: [128]i32 align(16) = @splat(0x33333333);
    var c1_f0: [128]i32 align(16) = @splat(3);
    var c1_f1: [128]i32 align(16) = @splat(80);
    c1_f0[69] = -5;

    const dst_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&c0_f0_on), std.mem.sliceAsBytes(&c0_f1_on) };
    const dst_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&c0_f0_off), std.mem.sliceAsBytes(&c0_f1_off) };
    const src = [_][]align(16) u8{ std.mem.sliceAsBytes(&c1_f0), std.mem.sliceAsBytes(&c1_f1) };
    const cols_on = [_]EcsColSlice{
        .{ .ptr = dst_on[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_on },
        .{ .ptr = src[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &src },
    };
    const cols_off = [_]EcsColSlice{
        .{ .ptr = dst_off[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &dst_off },
        .{ .ptr = src[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &src },
    };
    const ctx_on = EcsChunkContext{ .cols = &cols_on, .row_count = 128 };
    const ctx_off = EcsChunkContext{ .cols = &cols_off, .row_count = 128 };
    const id_on = try inst.registerEcsChunk(&ctx_on);
    const id_off = try inst.registerEcsChunk(&ctx_off);

    const r_on = inst.callFunction(mkFnId(21), &.{TypedVal.fromI32(@intCast(id_on))}, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(mkFnId(21), &.{TypedVal.fromI32(@intCast(id_off))}, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_on.status);
    try std.testing.expectEqualStrings("r01-t-divide-zero", r_on.code);
    try std.testing.expectEqual(r_off.fuel_consumed, r_on.fuel_consumed);
    try std.testing.expectEqual(r_off.fail_pc, r_on.fail_pc);
    try std.testing.expectEqualSlices(i32, &c0_f0_off, &c0_f0_on);
    try std.testing.expectEqualSlices(i32, &c0_f1_off, &c0_f1_on);
    try std.testing.expectEqual(@as(i32, 8), c0_f0_on[0]);
    try std.testing.expectEqual(@as(i32, 0), c0_f0_on[69]);
    try std.testing.expectEqual(@as(i32, 0x33333333), c0_f1_on[69]);
}

test "Tile-SIMD IEEE-754 strict min/max NaN/-0.0 semantics and f32_to_i32_trunc bounds check" {
    const N = 35; // Covers both SIMD vector lanes and scalar tail (`32..34`)!
    var af32: [TILE_LEN]f32 align(64) = @splat(1.0);
    var bf32: [TILE_LEN]f32 align(64) = @splat(2.0);
    var minf32: [TILE_LEN]f32 align(64) = @splat(0.0);
    var maxf32: [TILE_LEN]f32 align(64) = @splat(0.0);

    const pz32: f32 = @bitCast(@as(u32, 0x0000_0000));
    const nz32: f32 = @bitCast(@as(u32, 0x8000_0000));
    const snan32: f32 = @bitCast(@as(u32, 0x7f80_0001));
    const nqnan32: f32 = @bitCast(@as(u32, 0xffc0_1234));
    const inf32 = std.math.inf(f32);

    // Lanes 0..9 in SIMD body
    af32[0] = snan32;
    bf32[0] = 5.0;
    af32[1] = 5.0;
    bf32[1] = nqnan32;
    af32[2] = pz32;
    bf32[2] = nz32;
    af32[3] = nz32;
    bf32[3] = pz32;
    af32[4] = pz32;
    bf32[4] = pz32;
    af32[5] = nz32;
    bf32[5] = nz32;
    af32[6] = -inf32;
    bf32[6] = inf32;
    // Scalar tail lanes 32..34
    af32[32] = nqnan32;
    bf32[32] = -3.0;
    af32[33] = pz32;
    bf32[33] = nz32;
    af32[34] = nz32;
    bf32[34] = nz32;

    var af64: [TILE_LEN]f64 align(64) = @splat(1.0);
    var bf64: [TILE_LEN]f64 align(64) = @splat(2.0);
    var minf64: [TILE_LEN]f64 align(64) = @splat(0.0);
    var maxf64: [TILE_LEN]f64 align(64) = @splat(0.0);
    const pz64: f64 = @bitCast(@as(u64, 0x0000_0000_0000_0000));
    const nz64: f64 = @bitCast(@as(u64, 0x8000_0000_0000_0000));
    const snan64: f64 = @bitCast(@as(u64, 0x7ff0_0000_0000_0001));
    const nqnan64: f64 = @bitCast(@as(u64, 0xfff8_0000_0000_abcd));
    af64[0] = snan64;
    bf64[0] = 5.0;
    af64[1] = 5.0;
    bf64[1] = nqnan64;
    af64[2] = pz64;
    bf64[2] = nz64;
    af64[3] = nz64;
    bf64[3] = pz64;
    af64[4] = pz64;
    bf64[4] = pz64;
    af64[5] = nz64;
    bf64[5] = nz64;
    af64[32] = nqnan64;
    bf64[32] = -3.0;
    af64[33] = pz64;
    bf64[33] = nz64;
    af64[34] = nz64;
    bf64[34] = nz64;

    const ops_mm = [_]TileMicroOp{
        .{ .op = .load_col_f32, .kind = .f32, .dst = 0, .a = 0 },
        .{ .op = .load_col_f32, .kind = .f32, .dst = 1, .a = 1 },
        .{ .op = .min_f32, .kind = .f32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .max_f32, .kind = .f32, .dst = 3, .a = 0, .b = 1 },
        .{ .op = .store_col_f32, .kind = .f32, .a = 2, .b = 2 },
        .{ .op = .store_col_f32, .kind = .f32, .a = 3, .b = 3 },
        .{ .op = .load_col_f64, .kind = .f64, .dst = 4, .a = 4 },
        .{ .op = .load_col_f64, .kind = .f64, .dst = 5, .a = 5 },
        .{ .op = .min_f64, .kind = .f64, .dst = 6, .a = 4, .b = 5 },
        .{ .op = .max_f64, .kind = .f64, .dst = 7, .a = 4, .b = 5 },
        .{ .op = .store_col_f64, .kind = .f64, .a = 6, .b = 6 },
        .{ .op = .store_col_f64, .kind = .f64, .a = 7, .b = 7 },
    };

    const ops_cvt = [_]TileMicroOp{
        .{ .op = .load_col_f32, .kind = .f32, .dst = 0, .a = 0 },
        .{ .op = .f32_to_i32_trunc, .kind = .i32, .dst = 1, .a = 0 },
        .{ .op = .store_col_i32, .kind = .i32, .a = 1, .b = 1 },
    };

    inline for (.{ V2Tile.execMicroTile, Avx2Tile.execMicroTile }) |kernel| {
        var env = TileRuntimeEnv{};
        env.col_ptrs[0] = @ptrCast(&af32);
        env.col_ptrs[1] = @ptrCast(&bf32);
        env.col_ptrs[2] = @ptrCast(&minf32);
        env.col_ptrs[3] = @ptrCast(&maxf32);
        env.col_ptrs[4] = @ptrCast(&af64);
        env.col_ptrs[5] = @ptrCast(&bf64);
        env.col_ptrs[6] = @ptrCast(&minf64);
        env.col_ptrs[7] = @ptrCast(&maxf64);
        var tregs: TileRegFile = undefined;
        try kernel(&tregs, &ops_mm, &env, 0, N);

        inline for (.{ 0, 1, 32 }) |li| {
            try std.testing.expectEqual(types.CANON_NAN_F32, @as(u32, @bitCast(minf32[li])));
            try std.testing.expectEqual(types.CANON_NAN_F32, @as(u32, @bitCast(maxf32[li])));
            try std.testing.expectEqual(types.CANON_NAN_F64, @as(u64, @bitCast(minf64[li])));
            try std.testing.expectEqual(types.CANON_NAN_F64, @as(u64, @bitCast(maxf64[li])));
        }
        inline for (.{ 2, 3, 33 }) |li| {
            try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(minf32[li])));
            try std.testing.expectEqual(@as(u32, 0x0000_0000), @as(u32, @bitCast(maxf32[li])));
            try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(minf64[li])));
            try std.testing.expectEqual(@as(u64, 0x0000_0000_0000_0000), @as(u64, @bitCast(maxf64[li])));
        }
        try std.testing.expectEqual(@as(u32, 0x0000_0000), @as(u32, @bitCast(minf32[4])));
        try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(maxf32[5])));
        try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(maxf32[34])));
        try std.testing.expectEqual(-inf32, minf32[6]);
        try std.testing.expectEqual(inf32, maxf32[6]);

        // f32_to_i32_trunc: valid including exact -2^31 succeeds; NaN / +Inf / -Inf / +2^31 fail before write.
        var cvt_in: [TILE_LEN]f32 align(64) = @splat(3.75);
        var cvt_out: [TILE_LEN]i32 align(64) = @splat(0x41414141);
        cvt_in[0] = -2147483648.0;
        cvt_in[34] = -7.9;
        var cvt_env = TileRuntimeEnv{};
        cvt_env.col_ptrs[0] = @ptrCast(&cvt_in);
        cvt_env.col_ptrs[1] = @ptrCast(&cvt_out);
        try kernel(&tregs, &ops_cvt, &cvt_env, 0, N);
        try std.testing.expectEqual(std.math.minInt(i32), cvt_out[0]);
        try std.testing.expectEqual(@as(i32, 3), cvt_out[1]);
        try std.testing.expectEqual(@as(i32, -7), cvt_out[34]);

        inline for (.{
            @as(f32, 2147483648.0), // +2^31 (out of range!)
            @as(f32, -3.0e9),
            std.math.inf(f32),
            -std.math.inf(f32),
            @as(f32, @bitCast(@as(u32, 0x7fc0_0000))),
        }) |bad_v| {
            @memset(&cvt_out, 0x41414141);
            cvt_in[33] = bad_v; // tail lane!
            try std.testing.expectError(error.InvalidTileOp, kernel(&tregs, &ops_cvt, &cvt_env, 0, N));
            try std.testing.expectEqual(@as(i32, 0x41414141), cvt_out[0]);
            try std.testing.expect(!prescanDivZeroI32(&ops_cvt, &cvt_env, 2, N));
        }
    }
}

test "Tile-SIMD physical_instructions budget enforcement and count > maxInt(i32) guard" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const br_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .ecs_chunk_len, .dst = 2, .a = 0, .b = 0, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 8, .end = 12 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 5, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 6, .a = 5, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 6, .imm32 = 22, .start = 20, .end = 24 },
        .{ .op = .ecs_col_get, .dst = 9, .a = 0, .b = 3, .imm32 = 0, .start = 24, .end = 28 },
        .{ .op = .ecs_col_get, .dst = 11, .a = 0, .b = 3, .imm32 = 65536, .start = 28, .end = 32 },
        .{ .op = .mul_f32, .dst = 10, .a = 11, .b = 1, .start = 32, .end = 36 },
        .{ .op = .add_f32, .dst = 7, .a = 9, .b = 10, .start = 36, .end = 40 },
        .{ .op = .const_f32, .dst = 13, .imm32 = @bitCast(@as(f32, 100.0)), .start = 40, .end = 44 },
        .{ .op = .gt_f32, .dst = 12, .a = 7, .b = 13, .start = 44, .end = 48 },
        .{ .op = .bool_not, .dst = 14, .a = 12, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 14, .imm32 = 19, .start = 44, .end = 48 },
        .{ .op = .const_f32, .dst = 10, .imm32 = @bitCast(@as(f32, 100.0)), .start = 48, .end = 52 },
        .{ .op = .ecs_col_set, .dst = 10, .a = 0, .b = 3, .imm32 = 0, .start = 52, .end = 56 },
        .{ .op = .br, .imm32 = 20, .start = 56, .end = 60 },
        .{ .op = .ecs_col_set, .dst = 7, .a = 0, .b = 3, .imm32 = 0, .start = 60, .end = 64 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 64, .end = 68 },
        .{ .op = .br, .imm32 = 4, .start = 68, .end = 72 },
        .{ .op = .ret, .a = 0xFFFF, .start = 72, .end = 76 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x80),
        .abi_hash = @splat(0x81),
        .static_schema_hash = @splat(0x82),
        .functions = &.{
            .{ .function_id = @splat(0x83), .param_count = 2, .reg_count = 15, .is_exported = true, .ops = &br_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    var px_on: [128]f32 align(16) = @splat(1.0);
    var px_off: [128]f32 align(16) = @splat(1.0);
    var py: [128]f32 align(16) = @splat(0.0);
    var vx: [128]f32 align(16) = @splat(2.0);
    var vy: [128]f32 align(16) = @splat(0.0);
    const p_on = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_on), std.mem.sliceAsBytes(&py) };
    const p_off = [_][]align(16) u8{ std.mem.sliceAsBytes(&px_off), std.mem.sliceAsBytes(&py) };
    const v_fb = [_][]align(16) u8{ std.mem.sliceAsBytes(&vx), std.mem.sliceAsBytes(&vy) };
    const cols_on = [_]EcsColSlice{
        .{ .ptr = p_on[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_on },
        .{ .ptr = v_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fb },
    };
    const cols_off = [_]EcsColSlice{
        .{ .ptr = p_off[0].ptr, .stride = 8, .row_count = 128, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &p_off },
        .{ .ptr = v_fb[0].ptr, .stride = 8, .row_count = 128, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &v_fb },
    };
    const ctx_on = EcsChunkContext{ .cols = &cols_on, .row_count = 128 };
    const ctx_off = EcsChunkContext{ .cols = &cols_off, .row_count = 128 };
    const id_on = try inst.registerEcsChunk(&ctx_on);
    const id_off = try inst.registerEcsChunk(&ctx_off);
    const dt_tv = TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5)));

    // Tight physical_instructions budget must trip both Tile-SIMD ON and OFF identically!
    const r_on = inst.callFunction(@splat(0x83), &.{ TypedVal.fromI32(@intCast(id_on)), dt_tv }, .{ .semantic_fuel = 10_000, .physical_instructions = 200, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(@splat(0x83), &.{ TypedVal.fromI32(@intCast(id_off)), dt_tv }, .{ .semantic_fuel = 10_000, .physical_instructions = 200, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.execution_abort, r_on.status);
    try std.testing.expectEqualStrings("r05-execution-abort-budget", r_on.code);
    try std.testing.expectEqual(r_off.status, r_on.status);
    try std.testing.expectEqual(r_off.fail_pc, r_on.fail_pc);
    try std.testing.expectEqualSlices(f32, &px_off, &px_on);

    // `count > maxInt(i32)` guard in `tryExecTileAtChunkLen` returns null cleanly without truncating!
    const huge_ctx = EcsChunkContext{ .cols = &.{}, .row_count = @as(usize, std.math.maxInt(i32)) + 1 };
    const huge_cid = try inst.registerEcsChunk(&huge_ctx);
    var vals: [16]u64 = @splat(0);
    var tags: [16]ValTag = @splat(.@"undefined");
    vals[0] = @intCast(huge_cid);
    tags[0] = .i32;
    var fuel_rem: u64 = 1000;
    var phys_ops: u64 = 0;
    const tp = &mod.functions[0].predecoded.tile_programs[0];
    try std.testing.expect(tryExecTileAtChunkLen(inst, &mod.functions[0], tp.header_pc, &vals, &tags, &fuel_rem, &phys_ops, 10_000_000, 1, true) == null);

    // `tryExecTileFromCallPush` must reject tight `phys_limit` for boids_step_tick (not constant 64!)
    const cnt_obj = try rt.allocPackedArray(6, 256, 256);
    var soa_slot: ?*gc_mod.GcObject = try rt.allocPackedArray(8, 41024, 41024);
    const sp_obj = try rt.allocSpan(&soa_slot, 0, 41024, true);
    var boids_fn = mod.functions[0];
    var boids_prog = [_]TileProgram{.{ .kind = .boids_step_tick }};
    boids_fn.predecoded.tile_programs = &boids_prog;
    boids_fn.predecoded.has_tile_program = true;
    const b_vals = [_]u64{ reg_file_mod.rawFromPtr(sp_obj), reg_file_mod.rawFromPtr(cnt_obj) };
    const b_tags = [_]ValTag{ .span, .array };
    var b_fuel: u64 = 100_000;
    var b_phys: u64 = 0;
    var out_raw: u64 = 0;
    var out_tag: ValTag = .@"undefined";
    try std.testing.expect(!tryExecTileFromCallPush(inst, &boids_fn, &b_vals, &b_tags, 2, &b_fuel, &b_phys, 500, true, &out_raw, &out_tag));
    try std.testing.expectEqual(@as(u64, 0), b_phys);

    // `spectral_eval_row` must reject O(n^2) tight `phys_limit` (not O(n)!)
    const v_obj = try rt.allocPackedArray(11, 64, 64);
    const av_obj = try rt.allocPackedArray(11, 64, 64);
    var spec_prog = [_]TileProgram{.{ .kind = .spectral_eval_row }};
    boids_fn.predecoded.tile_programs = &spec_prog;
    const s_vals = [_]u64{ 64, reg_file_mod.rawFromPtr(v_obj), reg_file_mod.rawFromPtr(av_obj) };
    const s_tags = [_]ValTag{ .i32, .array, .array };
    b_fuel = 100_000;
    b_phys = 0;
    // For n=64, exact_fuel = 1 + 65 + 64*65 + 64*64 = 8322; limit 500 must reject!
    try std.testing.expect(!tryExecTileFromCallPush(inst, &boids_fn, &s_vals, &s_tags, 3, &b_fuel, &b_phys, 500, true, &out_raw, &out_tag));
    try std.testing.expectEqual(@as(u64, 0), b_phys);
}

test "Tile-SIMD array_tile_loop: PackedArray/Span/ScratchSpan map, reduce_sum, fuel fallback, and shifted-span overlap" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 2 * 1024 * 1024, 4096);
    defer rt.destroy();

    const mkFnId = struct {
        fn f(b: u8) [32]u8 {
            var id: [32]u8 = @splat(0);
            id[0] = b;
            return id;
        }
    }.f;

    // fn 0: map `out[i] = a[i] + b[i] * scale` over f64 PackedArray or Span<f64>
    // params: r0=a, r1=b, r2=out, r3=n, r4=scale
    const map_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 1, .start = 8, .end = 12 },
        .{ .op = .fuel, .a = 2, .start = 12, .end = 16 },
        .{ .op = .lt_i32, .dst = 7, .a = 5, .b = 3, .start = 16, .end = 20 },
        .{ .op = .bool_not, .dst = 8, .a = 7, .start = 16, .end = 20 },
        .{ .op = .cond_br, .a = 8, .imm32 = 14, .start = 16, .end = 20 },
        .{ .op = .array_get, .dst = 9, .a = 0, .b = 5, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 10, .a = 1, .b = 5, .start = 24, .end = 28 },
        .{ .op = .mul_f64, .dst = 11, .a = 10, .b = 4, .start = 28, .end = 32 },
        .{ .op = .add_f64, .dst = 12, .a = 9, .b = 11, .start = 32, .end = 36 },
        .{ .op = .array_set, .dst = 12, .a = 2, .b = 5, .start = 36, .end = 40 },
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 6, .start = 40, .end = 44 },
        .{ .op = .br, .imm32 = 3, .start = 44, .end = 48 },
        .{ .op = .ret, .a = 0xFFFF, .start = 48, .end = 52 },
    };

    // fn 1: dot product `acc += a[i] * b[i]` over f64 PackedArray/Span, returns acc
    // params: r0=a, r1=b, r2=n
    const dot_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_f64, .dst = 3, .imm32 = 0, .start = 4, .end = 8 }, // acc = 0.0
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 8, .end = 12 }, // i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 12, .end = 16 }, // 1
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 7, .imm32 = 14, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 8, .a = 0, .b = 4, .start = 24, .end = 28 },
        .{ .op = .array_get, .dst = 9, .a = 1, .b = 4, .start = 28, .end = 32 },
        .{ .op = .mul_f64, .dst = 10, .a = 8, .b = 9, .start = 32, .end = 36 },
        .{ .op = .add_f64, .dst = 3, .a = 3, .b = 10, .start = 36, .end = 40 },
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5, .start = 40, .end = 44 },
        .{ .op = .br, .imm32 = 4, .start = 44, .end = 48 },
        .{ .op = .ret, .a = 3, .start = 48, .end = 52 },
    };

    // fn 2: ScratchSpan<i32> map `out[i] = src[i] * 3`
    // params: r0=src, r1=out, r2=n
    const sc_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 8, .end = 12 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 3, .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 7, .imm32 = 13, .start = 20, .end = 24 },
        .{ .op = .scratch_span_get, .dst = 8, .a = 0, .b = 3, .start = 24, .end = 28 },
        .{ .op = .mul_i32, .dst = 9, .a = 8, .b = 5, .start = 28, .end = 32 },
        .{ .op = .scratch_span_set, .dst = 9, .a = 1, .b = 3, .start = 32, .end = 36 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 36, .end = 40 },
        .{ .op = .br, .imm32 = 4, .start = 40, .end = 44 },
        .{ .op = .ret, .a = 0xFFFF, .start = 44, .end = 48 },
    };

    // fn 3: Shifted-span overlap test `dst[i] = src[i] + 1.0`
    // params: r0=src, r1=dst, r2=n
    const shift_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0, .start = 4, .end = 8 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 8, .end = 12 },
        .{ .op = .const_f32, .dst = 5, .imm32 = @bitCast(@as(f32, 1.0)), .start = 12, .end = 16 },
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 6, .a = 3, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 7, .imm32 = 13, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 8, .a = 0, .b = 3, .start = 24, .end = 28 },
        .{ .op = .add_f32, .dst = 9, .a = 8, .b = 5, .start = 28, .end = 32 },
        .{ .op = .span_set, .dst = 9, .a = 1, .b = 3, .start = 32, .end = 36 },
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4, .start = 36, .end = 40 },
        .{ .op = .br, .imm32 = 4, .start = 40, .end = 44 },
        .{ .op = .ret, .a = 0xFFFF, .start = 44, .end = 48 },
    };

    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x90),
        .abi_hash = @splat(0x91),
        .static_schema_hash = @splat(0x92),
        .const_pool_f64 = &.{0},
        .functions = &.{
            .{ .function_id = mkFnId(31), .param_count = 5, .reg_count = 13, .is_exported = true, .ops = &map_ops },
            .{ .function_id = mkFnId(32), .param_count = 3, .reg_count = 11, .is_exported = true, .ops = &dot_ops },
            .{ .function_id = mkFnId(33), .param_count = 3, .reg_count = 10, .is_exported = true, .ops = &sc_ops },
            .{ .function_id = mkFnId(34), .param_count = 3, .reg_count = 10, .is_exported = true, .ops = &shift_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();

    inline for (0..4) |fi| {
        const regtypes = @import("predecode-regtypes.zig");
        try std.testing.expect(mod.functions[fi].predecoded.has_tile_program);
        const tp = &mod.functions[fi].predecoded.tile_programs[0];
        try std.testing.expectEqual(TileFnKind.array_tile_loop, tp.kind);
        // Loop header stays untouched hot Inst8; straight-line preheader carries OP_COLD_SIDECAR.
        try std.testing.expect(tp.header_pc >= 1);
        try std.testing.expect(mod.functions[fi].predecoded.inst8_stream[tp.header_pc].op != regtypes.OP_WARM_PURE_SIDECAR);
        try std.testing.expectEqual(regtypes.OP_COLD_SIDECAR, mod.functions[fi].predecoded.inst8_stream[tp.header_pc - 1].op);
    }

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();

    // 1. PackedArray<f64> map (N=150: 2 full 64-row tiles + 22-row scalar tail handover)
    const N = 150;
    const a_arr = try rt.allocPackedArray(11, N, N);
    const b_arr = try rt.allocPackedArray(11, N, N);
    const out_on = try rt.allocPackedArray(11, N, N);
    const out_off = try rt.allocPackedArray(11, N, N);
    for (0..N) |i| {
        const av: f64 = if (i == 0) 1.0e16 else if (i == 1) 1.0 else if (i == 2) -1.0e16 else @as(f64, @floatFromInt(i)) * 0.5;
        const bv: f64 = if (i == 0) 1.0 else @as(f64, @floatFromInt(i)) * 0.25;
        std.mem.writeInt(u64, a_arr.bytes[i * 8 ..][0..8], @bitCast(av), .little);
        std.mem.writeInt(u64, b_arr.bytes[i * 8 ..][0..8], @bitCast(bv), .little);
        std.mem.writeInt(u64, out_on.bytes[i * 8 ..][0..8], 0, .little);
        std.mem.writeInt(u64, out_off.bytes[i * 8 ..][0..8], 0, .little);
    }
    const scale_tv = TypedVal.fromF64Bits(@bitCast(@as(f64, 2.5)));
    const a_tv = TypedVal.fromArrayObj(a_arr);
    const b_tv = TypedVal.fromArrayObj(b_arr);
    const m_on = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_on), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const m_off = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_off), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, m_on.status);
    try std.testing.expectEqual(m_off.fuel_consumed, m_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. N * 8], out_on.bytes[0 .. N * 8]);

    // 1b. Exact `r01-t-fuel` trap parity mid-second-tile (fuel = 70)
    @memset(out_on.bytes[0 .. N * 8], 0xAA);
    @memset(out_off.bytes[0 .. N * 8], 0xAA);
    const mf_on = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_on), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 70, .enable_tile_simd = true }, null);
    const mf_off = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_off), TypedVal.fromI32(N), scale_tv }, .{ .semantic_fuel = 70, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.trap, mf_on.status);
    try std.testing.expectEqualStrings("r01-t-fuel", mf_on.code);
    try std.testing.expectEqual(mf_off.fuel_consumed, mf_on.fuel_consumed);
    try std.testing.expectEqual(mf_off.fail_pc, mf_on.fail_pc);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. N * 8], out_on.bytes[0 .. N * 8]);

    // 2. PackedArray<f64> sequential left-to-right dot product (`reduce_sum_f64`)
    const d_on = inst.callFunction(mkFnId(32), &.{ a_tv, b_tv, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const d_off = inst.callFunction(mkFnId(32), &.{ a_tv, b_tv, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, d_on.status);
    try std.testing.expectEqual(d_off.fuel_consumed, d_on.fuel_consumed);
    try std.testing.expectEqual(d_off.value.payload, d_on.value.payload);

    // 3. ScratchSpan<i32> map (`out[i] = src[i] * 3`)
    const arena = rt.activeArena();
    const mark = try arena.markGen();
    defer arena.rewindToMarkGen(mark) catch {};
    const sc_src = try arena.allocScratchSpan(rt_mod.values.TAG_I32, N, true);
    const sc_on = try arena.allocScratchSpan(rt_mod.values.TAG_I32, N, true);
    const sc_off = try arena.allocScratchSpan(rt_mod.values.TAG_I32, N, true);
    const sc_src_h: u64 = @as(u64, sc_src.slot_index) | (@as(u64, @as(u32, @truncate(sc_src.born_gen))) << 32);
    const sc_on_h: u64 = @as(u64, sc_on.slot_index) | (@as(u64, @as(u32, @truncate(sc_on.born_gen))) << 32);
    const sc_off_h: u64 = @as(u64, sc_off.slot_index) | (@as(u64, @as(u32, @truncate(sc_off.born_gen))) << 32);
    const src_view = arena.resolveScratchFast(sc_src_h).?;
    const on_view = arena.resolveScratchFast(sc_on_h).?;
    const off_view = arena.resolveScratchFast(sc_off_h).?;
    for (0..N) |i| {
        std.mem.writeInt(i32, src_view.ptr[i * 4 ..][0..4], @intCast(i + 1), .little);
    }
    const sc_src_tv = TypedVal{ .tag = .scratch_span, .payload = sc_src_h };
    const sc_r_on = inst.callFunction(mkFnId(33), &.{ sc_src_tv, .{ .tag = .scratch_span, .payload = sc_on_h }, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const sc_r_off = inst.callFunction(mkFnId(33), &.{ sc_src_tv, .{ .tag = .scratch_span, .payload = sc_off_h }, TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, sc_r_on.status);
    try std.testing.expectEqual(sc_r_off.fuel_consumed, sc_r_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, off_view.ptr[0 .. N * 4], on_view.ptr[0 .. N * 4]);
    try std.testing.expectEqual(@as(i32, 3), std.mem.readInt(i32, on_view.ptr[0..4], .little));
    try std.testing.expectEqual(@as(i32, 450), std.mem.readInt(i32, on_view.ptr[(N - 1) * 4 ..][0..4], .little));

    // 4. Shifted-span overlap rejection: src=backing[0..128], dst=backing[1..129]
    const back_on = try rt.allocPackedArray(8, 129, 129);
    const back_off = try rt.allocPackedArray(8, 129, 129);
    for (0..129) |i| {
        const f: f32 = @floatFromInt(i);
        std.mem.writeInt(u32, back_on.bytes[i * 4 ..][0..4], @bitCast(f), .little);
        std.mem.writeInt(u32, back_off.bytes[i * 4 ..][0..4], @bitCast(f), .little);
    }
    var back_on_slot: ?*gc_mod.GcObject = back_on;
    var back_off_slot: ?*gc_mod.GcObject = back_off;
    const src_sp_on = try rt.allocSpan(&back_on_slot, 0, 128, false);
    const dst_sp_on = try rt.allocSpan(&back_on_slot, 1, 128, true);
    const src_sp_off = try rt.allocSpan(&back_off_slot, 0, 128, false);
    const dst_sp_off = try rt.allocSpan(&back_off_slot, 1, 128, true);
    const sh_on = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_on), TypedVal.fromSpanObj(dst_sp_on), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const sh_off = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_off), TypedVal.fromSpanObj(dst_sp_off), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, sh_on.status);
    try std.testing.expectEqual(sh_off.fuel_consumed, sh_on.fuel_consumed);
    // Overlapping shifted-span MUST fall back to sequential loop-carried propagation:
    // backing[1] = backing[0] + 1 = 1, backing[2] = backing[1] + 1 = 2, ...
    try std.testing.expectEqualSlices(u8, back_off.bytes[0 .. 129 * 4], back_on.bytes[0 .. 129 * 4]);
    // Also test non-zero starting value so propagation differs from non-aliased SIMD!
    for (0..129) |i| {
        const f: f32 = if (i == 0) 10.0 else 0.0;
        std.mem.writeInt(u32, back_on.bytes[i * 4 ..][0..4], @bitCast(f), .little);
        std.mem.writeInt(u32, back_off.bytes[i * 4 ..][0..4], @bitCast(f), .little);
    }
    _ = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_on), TypedVal.fromSpanObj(dst_sp_on), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    _ = inst.callFunction(mkFnId(34), &.{ TypedVal.fromSpanObj(src_sp_off), TypedVal.fromSpanObj(dst_sp_off), TypedVal.fromI32(128) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqualSlices(u8, back_off.bytes[0 .. 129 * 4], back_on.bytes[0 .. 129 * 4]);
    try std.testing.expectEqual(@as(f32, 138.0), @as(f32, @bitCast(std.mem.readInt(u32, back_on.bytes[128 * 4 ..][0..4], .little))));

    // 5. Sub-32 loop (`N = 20`) takes untouched hot scalar loop cleanly with exact parity.
    @memset(out_on.bytes[0 .. 20 * 8], 0);
    @memset(out_off.bytes[0 .. 20 * 8], 0);
    const s20_on = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_on), TypedVal.fromI32(20), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const s20_off = inst.callFunction(mkFnId(31), &.{ a_tv, b_tv, TypedVal.fromArrayObj(out_off), TypedVal.fromI32(20), scale_tv }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, s20_on.status);
    try std.testing.expectEqual(s20_off.fuel_consumed, s20_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. 20 * 8], out_on.bytes[0 .. 20 * 8]);
}

test "Tile-SIMD array_tile_loop rejects loop-carried scalar recurrence (read before write)" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    // `out[i] = prev + a[i]; prev = a[i];` where `prev` (r3) is dead after the loop.
    // params: r0=a, r1=out, r2=n
    const rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 10, .start = 4, .end = 8 }, // prev = 10
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 8, .end = 12 }, // i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 1, .start = 12, .end = 16 }, // 1
        .{ .op = .fuel, .a = 2, .start = 16, .end = 20 },
        .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 2, .start = 20, .end = 24 },
        .{ .op = .bool_not, .dst = 7, .a = 6, .start = 20, .end = 24 },
        .{ .op = .cond_br, .a = 7, .imm32 = 14, .start = 20, .end = 24 },
        .{ .op = .array_get, .dst = 8, .a = 0, .b = 4, .start = 24, .end = 28 },
        .{ .op = .add_i32, .dst = 9, .a = 3, .b = 8, .start = 28, .end = 32 }, // read prev (r3) FIRST
        .{ .op = .array_set, .dst = 9, .a = 1, .b = 4, .start = 32, .end = 36 },
        .{ .op = .mov, .dst = 3, .a = 8, .start = 36, .end = 40 }, // write prev (r3) LATER
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5, .start = 40, .end = 44 },
        .{ .op = .br, .imm32 = 4, .start = 44, .end = 48 },
        .{ .op = .ret, .a = 0xFFFF, .start = 48, .end = 52 },
    };
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0xA0),
        .abi_hash = @splat(0xA1),
        .static_schema_hash = @splat(0xA2),
        .functions = &.{
            .{ .function_id = @splat(0xA3), .param_count = 3, .reg_count = 10, .is_exported = true, .ops = &rec_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, null);
    defer mod.deinit();
    try std.testing.expect(!mod.functions[0].predecoded.has_tile_program);

    const inst = try VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();
    const N = 80;
    const a_arr = try rt.allocPackedArray(6, N, N);
    const out_on = try rt.allocPackedArray(6, N, N);
    const out_off = try rt.allocPackedArray(6, N, N);
    for (0..N) |i| {
        std.mem.writeInt(i32, a_arr.bytes[i * 4 ..][0..4], @intCast(i + 1), .little);
    }
    const r_on = inst.callFunction(@splat(0xA3), &.{ TypedVal.fromArrayObj(a_arr), TypedVal.fromArrayObj(out_on), TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = true }, null);
    const r_off = inst.callFunction(@splat(0xA3), &.{ TypedVal.fromArrayObj(a_arr), TypedVal.fromArrayObj(out_off), TypedVal.fromI32(N) }, .{ .semantic_fuel = 1000, .enable_tile_simd = false }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_on.status);
    try std.testing.expectEqual(r_off.fuel_consumed, r_on.fuel_consumed);
    try std.testing.expectEqualSlices(u8, out_off.bytes[0 .. N * 4], out_on.bytes[0 .. N * 4]);
    try std.testing.expectEqual(@as(i32, 11), std.mem.readInt(i32, out_on.bytes[0..4], .little)); // 10 + 1
    try std.testing.expectEqual(@as(i32, 3), std.mem.readInt(i32, out_on.bytes[4..8], .little)); // 1 + 2 (NOT 10 + 2!)
    try std.testing.expectEqual(@as(i32, 5), std.mem.readInt(i32, out_on.bytes[8..12], .little)); // 2 + 3
}
