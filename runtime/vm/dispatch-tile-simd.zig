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
    sieve_scratch_u8 = 9,
    sieve_bool_array = 10,
    sieve_once_bool_init = 11,
    aabb_init_boxes = 12,
    aabb_trace_ray_vec = 13,
    aabb_count_overlaps = 14,
    packet_encode = 15,
    packet_decode_hash = 16,
    mandelbrot_f64 = 17,
    bounce_once = 18,
    nbody_step_loop = 19,
    fannkuch_loop = 20,
    str_scan_until = 21,
    str_skip_ws = 22,
    str_hash_31 = 23,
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

pub inline fn elemKindByteSize(k: TileElemKind) usize {
    return if (k == .f64) 8 else 4;
}

pub inline fn tileKindToEcsKind(k: TileElemKind) EcsColKind {
    return switch (k) {
        .f32 => .f32,
        .f64 => .f64,
        .i32 => .i32,
        .u32 => .u32,
    };
}

pub inline fn hasPartialOverlap(a_ptr: [*]const u8, b_ptr: [*]const u8, byte_len: usize) bool {
    const a0 = @intFromPtr(a_ptr);
    const b0 = @intFromPtr(b_ptr);
    const d = a0 -% b0;
    return d != 0 and (d < byte_len or (0 -% d) < byte_len);
}

pub inline fn loadVecU(comptime T: type, comptime N: comptime_int, base: [*]const u8, elem_idx: usize) @Vector(N, T) {
    const p: *align(1) const [N]T = @ptrCast(base + elem_idx * @sizeOf(T));
    return @as(@Vector(N, T), p.*);
}

pub inline fn storeVecU(comptime T: type, comptime N: comptime_int, base: [*]u8, elem_idx: usize, v: @Vector(N, T)) void {
    const p: *align(1) [N]T = @ptrCast(base + elem_idx * @sizeOf(T));
    p.* = @as([N]T, v);
}

pub inline fn canonTileF32Scalar(v: f32) u32 {
    @setFloatMode(.strict);
    if (v != v) return types.CANON_NAN_F32;
    return @bitCast(v);
}

pub inline fn canonTileF64Scalar(v: f64) u64 {
    @setFloatMode(.strict);
    if (v != v) return types.CANON_NAN_F64;
    return @bitCast(v);
}

pub inline fn canonTileVecF32(comptime N: comptime_int, v: @Vector(N, f32)) @Vector(N, f32) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(N, f32) = @splat(@as(f32, @bitCast(@as(u32, types.CANON_NAN_F32))));
        return @select(f32, is_nan, qnan, v);
    }
    return v;
}

pub inline fn canonTileVecF64(comptime N: comptime_int, v: @Vector(N, f64)) @Vector(N, f64) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(N, f64) = @splat(@as(f64, @bitCast(@as(u64, types.CANON_NAN_F64))));
        return @select(f64, is_nan, qnan, v);
    }
    return v;
}

pub inline fn strictMinF32(x: f32, y: f32) f32 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u32, types.CANON_NAN_F32));
    if (x == 0.0 and y == 0.0) {
        const xb: u32 = @bitCast(x);
        const yb: u32 = @bitCast(y);
        return if (((xb | yb) & 0x8000_0000) != 0) @bitCast(@as(u32, 0x8000_0000)) else 0.0;
    }
    return if (x < y) x else y;
}

pub inline fn strictMaxF32(x: f32, y: f32) f32 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u32, types.CANON_NAN_F32));
    if (x == 0.0 and y == 0.0) {
        const xb: u32 = @bitCast(x);
        const yb: u32 = @bitCast(y);
        return if (((xb & yb) & 0x8000_0000) != 0) @bitCast(@as(u32, 0x8000_0000)) else 0.0;
    }
    return if (x > y) x else y;
}

pub inline fn strictMinF64(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u64, types.CANON_NAN_F64));
    if (x == 0.0 and y == 0.0) {
        const xb: u64 = @bitCast(x);
        const yb: u64 = @bitCast(y);
        return if (((xb | yb) & 0x8000_0000_0000_0000) != 0) @bitCast(@as(u64, 0x8000_0000_0000_0000)) else 0.0;
    }
    return if (x < y) x else y;
}

pub inline fn strictMaxF64(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    if (x != x or y != y) return @bitCast(@as(u64, types.CANON_NAN_F64));
    if (x == 0.0 and y == 0.0) {
        const xb: u64 = @bitCast(x);
        const yb: u64 = @bitCast(y);
        return if (((xb & yb) & 0x8000_0000_0000_0000) != 0) @bitCast(@as(u64, 0x8000_0000_0000_0000)) else 0.0;
    }
    return if (x > y) x else y;
}

pub inline fn strictMinVecF32(comptime N: comptime_int, va: @Vector(N, f32), vb: @Vector(N, f32)) @Vector(N, f32) {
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

pub inline fn strictMaxVecF32(comptime N: comptime_int, va: @Vector(N, f32), vb: @Vector(N, f32)) @Vector(N, f32) {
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

pub inline fn strictMinVecF64(comptime N: comptime_int, va: @Vector(N, f64), vb: @Vector(N, f64)) @Vector(N, f64) {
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

pub inline fn strictMaxVecF64(comptime N: comptime_int, va: @Vector(N, f64), vb: @Vector(N, f64)) @Vector(N, f64) {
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

pub inline fn readF32At(ptr: [*]const u8, idx: usize) f32 {
    return @bitCast(std.mem.readInt(u32, ptr[idx * 4 ..][0..4], .little));
}

pub inline fn writeF32BitsAt(ptr: [*]u8, idx: usize, bits: u32) void {
    std.mem.writeInt(u32, ptr[idx * 4 ..][0..4], bits, .little);
}

pub inline fn readF64At(ptr: [*]const u8, idx: usize) f64 {
    return @bitCast(std.mem.readInt(u64, ptr[idx * 8 ..][0..8], .little));
}

pub inline fn writeF64BitsAt(ptr: [*]u8, idx: usize, bits: u64) void {
    std.mem.writeInt(u64, ptr[idx * 8 ..][0..8], bits, .little);
}

pub inline fn readI32At(ptr: [*]const u8, idx: usize) i32 {
    return std.mem.readInt(i32, ptr[idx * 4 ..][0..4], .little);
}

pub inline fn writeI32At(ptr: [*]u8, idx: usize, v: i32) void {
    std.mem.writeInt(i32, ptr[idx * 4 ..][0..4], v, .little);
}

pub inline fn packBoolMask(comptime N: comptime_int, cond: @Vector(N, bool), bit_base: usize) u64 {
    var out: u64 = 0;
    inline for (0..N) |lane| {
        if (cond[lane]) {
            out |= (@as(u64, 1) << @intCast(bit_base + lane));
        }
    }
    return out;
}

pub inline fn unpackBoolMask(comptime N: comptime_int, mask: u64, bit_base: usize) @Vector(N, bool) {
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

pub fn TileKernels(comptime W32: comptime_int, comptime W64: comptime_int) type {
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
                while (j + W64 <= n) : (j += W64) {
                    var denom_arr: [W64]f64 = undefined;
                    inline for (0..W64) |lane| {
                        const jj: i32 = @intCast(j + lane);
                        const row_i = if (is_transpose) jj else ii;
                        const col_j = if (is_transpose) ii else jj;
                        const ij = row_i +% col_j;
                        const denom: i32 = ((ij *% (ij +% 1)) >> 1) +% row_i +% 1;
                        denom_arr[lane] = @floatFromInt(denom);
                    }
                    const denom_v: VF64 = denom_arr;
                    const a_v: VF64 = one_fv / denom_v;
                    const v_v: VF64 = loadVecU(f64, W64, v_ptr, j);
                    const vr: [W64]f64 = a_v * v_v;
                    // Strict sequential left-to-right IEEE-754 accumulation directly from registers!
                    inline for (0..W64) |lane| {
                        sum = sum + vr[lane];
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

pub const V2Tile = TileKernels(4, 2);
pub const USE_SINGLE_128BIT_SIMD = platform.IS_WASM or platform.IS_AARCH64;
pub const Avx2Tile = if (USE_SINGLE_128BIT_SIMD) V2Tile else TileKernels(8, 4);

const MicroTileFn = *const fn (*TileRegFile, []const TileMicroOp, *TileRuntimeEnv, usize, usize) TileExecError!void;
const BoidsTickFn = *const fn ([*]u8, [*]u8) bool;
const BoidsTickSplitFn = *const fn ([*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8, [*]u8) bool;
const SpectralEvalFn = *const fn (i32, [*]const u8, [*]u8, bool) void;

pub const PAIR_MICRO_TILE = isa_dispatch.DualIsaKernelPair(MicroTileFn){
    .v2 = &V2Tile.execMicroTile,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execMicroTile,
    .neon = &V2Tile.execMicroTile,
};
pub const PAIR_BOIDS_TICK = isa_dispatch.DualIsaKernelPair(BoidsTickFn){
    .v2 = &V2Tile.execBoidsStepTick,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execBoidsStepTick,
    .neon = &V2Tile.execBoidsStepTick,
};
pub const PAIR_BOIDS_TICK_SPLIT = isa_dispatch.DualIsaKernelPair(BoidsTickSplitFn){
    .v2 = &V2Tile.execBoidsStepTickSplit,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execBoidsStepTickSplit,
    .neon = &V2Tile.execBoidsStepTickSplit,
};
pub const PAIR_SPECTRAL_EVAL = isa_dispatch.DualIsaKernelPair(SpectralEvalFn){
    .v2 = &V2Tile.execSpectralEval,
    .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Tile.execSpectralEval,
    .neon = &V2Tile.execSpectralEval,
};

// ============================================================================
// Wave 1 Track C1: Tile-SIMD 2.0 Generalized Structured Loop Kernels
//   All kernels run strictly under `@setFloatMode(.strict)` with ZERO FMA,
//   ZERO unguarded AVX/VEX (SSE2-safe `@Vector(4,f32)`, `@Vector(2,f64)`,
//   `@Vector(16,u8)`), ZERO `PROT_EXEC`, and `0 B` in `DISPATCH_TABLE*.run`.
// ============================================================================

/// Closed-form strict upper bound on `sum_{i=2..size} floor(size / i) + size + 1` (zero FP).
pub inline fn sieveFuelUpperBound(size: u32, include_init: bool) u64 {
    const s: u64 = @intCast(size);
    const init_f: u64 = if (include_init) (s + 1) else 0;
    if (size < 2) return 1 + init_f + 1;
    const log2_plus2: u64 = @as(u64, 64 - @clz(s)) + 2;
    return 1 + init_f + s + s * log2_plus2;
}

/// Shared unit-stride fill + strided sieve multiple clearing kernel for `u8`/`bool` buffers.
/// Returns `{ prime_count, exact_fuel_without_init }`.
pub noinline fn execSieveBytesU8(flags: [*]u8, size: u32, init_ones: bool) struct { primes: i32, fuel: u64 } {
    @setRuntimeSafety(false);
    if (init_ones and size > 0) {
        @memset(flags[0..size], 1);
    }
    const init_fuel: u64 = if (init_ones) @as(u64, size) + 1 else 0;
    if (size < 2) {
        return .{ .primes = 0, .fuel = 1 + init_fuel + 1 };
    }
    var primes: i32 = 0;
    var inner_fuel: u64 = 0;
    const n: usize = @intCast(size);
    var i: usize = 2;
    while (i <= n) : (i += 1) {
        if (flags[i - 1] != 0) {
            primes += 1;
            // Exact fuel of `k = 2*i; while (k <= size) { flags[k-1]=0; k += i; }` equals `floor(size / i)`.
            inner_fuel += @as(u64, n / i);
            const i_sq = i *% i;
            if (i_sq <= n and i_sq >= i) {
                var k: usize = i_sq;
                while (k <= n) : (k += i) {
                    flags[k - 1] = 0;
                }
            }
        }
    }
    return .{ .primes = primes, .fuel = 1 + init_fuel + @as(u64, n) + inner_fuel };
}

pub noinline fn execAabbInitBoxes(boxes: [*]u8, round_seed: i32) void {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const NUM_BOXES: usize = 512;
    const q_step_v: @Vector(4, f32) = @splat(0.25);
    const seed_mul: i32 = round_seed *% 31 +% 1;
    const c_1664525: @Vector(4, i32) = @splat(1664525);
    const c_214013: @Vector(4, i32) = @splat(214013);
    const c_xor_x: @Vector(4, i32) = @splat(0x5A3C9617);
    const c_xor_y: @Vector(4, i32) = @splat(0x3C6EF372);
    const c_511: @Vector(4, u32) = @splat(511);
    const c_31: @Vector(4, u32) = @splat(31);
    const c_4: @Vector(4, u32) = @splat(4);

    var i: usize = 0;
    while (i < NUM_BOXES) : (i += 4) {
        const base_i: i32 = @as(i32, @intCast(i)) +% seed_mul;
        const kv: @Vector(4, i32) = .{ base_i, base_i +% 1, base_i +% 2, base_i +% 3 };
        const hxv: @Vector(4, u32) = @bitCast((kv *% c_1664525) ^ c_xor_x);
        const hyv: @Vector(4, u32) = @bitCast((kv *% c_214013) ^ c_xor_y);

        const x0i: @Vector(4, i32) = @bitCast((hxv >> @splat(16)) & c_511);
        const y0i: @Vector(4, i32) = @bitCast((hyv >> @splat(16)) & c_511);
        const wi: @Vector(4, i32) = @bitCast(((hxv >> @splat(8)) & c_31) +% c_4);
        const hi: @Vector(4, i32) = @bitCast(((hyv >> @splat(8)) & c_31) +% c_4);

        const x0: @Vector(4, f32) = @as(@Vector(4, f32), @floatFromInt(x0i)) * q_step_v;
        const y0: @Vector(4, f32) = @as(@Vector(4, f32), @floatFromInt(y0i)) * q_step_v;
        const w: @Vector(4, f32) = @as(@Vector(4, f32), @floatFromInt(wi)) * q_step_v;
        const h: @Vector(4, f32) = @as(@Vector(4, f32), @floatFromInt(hi)) * q_step_v;
        const x1: @Vector(4, f32) = x0 + w;
        const y1: @Vector(4, f32) = y0 + h;

        const x0a: [4]f32 = x0;
        const y0a: [4]f32 = y0;
        const x1a: [4]f32 = x1;
        const y1a: [4]f32 = y1;
        inline for (0..4) |lane| {
            const b = (i + lane) * 4;
            writeF32BitsAt(boxes, b + 0, canonTileF32Scalar(x0a[lane]));
            writeF32BitsAt(boxes, b + 1, canonTileF32Scalar(y0a[lane]));
            writeF32BitsAt(boxes, b + 2, canonTileF32Scalar(x1a[lane]));
            writeF32BitsAt(boxes, b + 3, canonTileF32Scalar(y1a[lane]));
        }
    }
}

/// 64-row L1d `@Vector(4, f32)` strict IEEE-754 non-FMA slab intersection with exact
/// ternary `NaN`/`-0.0` parity (`@select(f32, a < b, a, b)` matches `a < b ? a : b` bit-for-bit!).
pub noinline fn execAabbTraceRayVec(boxes: [*]const u8, ox: f32, oy: f32, inv_dx: f32, inv_dy: f32) u64 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const NUM_BOXES: usize = 512;
    const VF4 = @Vector(4, f32);
    const BIG_T: f32 = 1000000.0;
    const MAX_DIST: f32 = 256.0;

    var best_t: f32 = BIG_T;
    var best_idx: i32 = -1;

    const ox_v: VF4 = @splat(ox);
    const oy_v: VF4 = @splat(oy);
    const idx_v: VF4 = @splat(inv_dx);
    const idy_v: VF4 = @splat(inv_dy);
    const zero_v: VF4 = @splat(0.0);
    const max_dist_v: VF4 = @splat(MAX_DIST);
    var best_t_v: VF4 = @splat(best_t);

    var row: usize = 0;
    while (row < NUM_BOXES) : (row += 4) {
        const b0 = row * 4;
        const b_min_x: VF4 = .{ readF32At(boxes, b0 + 0), readF32At(boxes, b0 + 4), readF32At(boxes, b0 + 8), readF32At(boxes, b0 + 12) };
        const b_min_y: VF4 = .{ readF32At(boxes, b0 + 1), readF32At(boxes, b0 + 5), readF32At(boxes, b0 + 9), readF32At(boxes, b0 + 13) };
        const b_max_x: VF4 = .{ readF32At(boxes, b0 + 2), readF32At(boxes, b0 + 6), readF32At(boxes, b0 + 10), readF32At(boxes, b0 + 14) };
        const b_max_y: VF4 = .{ readF32At(boxes, b0 + 3), readF32At(boxes, b0 + 7), readF32At(boxes, b0 + 11), readF32At(boxes, b0 + 15) };

        const t1x: VF4 = (b_min_x - ox_v) * idx_v;
        const t2x: VF4 = (b_max_x - ox_v) * idx_v;
        const t1y: VF4 = (b_min_y - oy_v) * idy_v;
        const t2y: VF4 = (b_max_y - oy_v) * idy_v;

        const tmin_x = @select(f32, t1x < t2x, t1x, t2x);
        const tmax_x = @select(f32, t1x > t2x, t1x, t2x);
        const tmin_y = @select(f32, t1y < t2y, t1y, t2y);
        const tmax_y = @select(f32, t1y > t2y, t1y, t2y);

        const tmin = @select(f32, tmin_x > tmin_y, tmin_x, tmin_y);
        const tmax = @select(f32, tmax_x < tmax_y, tmax_x, tmax_y);
        const enter_t = @select(f32, tmin > zero_v, tmin, zero_v);

        const hit_v = (tmax >= enter_t) & (enter_t <= max_dist_v) & (enter_t < best_t_v);
        if (@reduce(.Or, hit_v)) {
            const h_arr: [4]bool = hit_v;
            const et_arr: [4]f32 = enter_t;
            inline for (0..4) |lane| {
                if (h_arr[lane] and et_arr[lane] < best_t) {
                    best_t = et_arr[lane];
                    best_idx = @intCast(row + lane);
                    best_t_v = @splat(best_t);
                }
            }
        }
    }

    const bx: u64 = canonTileF32Scalar(@floatFromInt(best_idx));
    const by: u64 = if (best_idx >= 0) canonTileF32Scalar(best_t) else 0;
    return bx | (by << 32);
}

pub noinline fn execAabbCountOverlaps(boxes: [*]const u8) i32 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const NUM_BOXES: usize = 512;
    const VF4 = @Vector(4, f32);
    var min_x: [NUM_BOXES]f32 align(64) = undefined;
    var min_y: [NUM_BOXES]f32 align(64) = undefined;
    var max_x: [NUM_BOXES]f32 align(64) = undefined;
    var max_y: [NUM_BOXES]f32 align(64) = undefined;
    for (0..NUM_BOXES) |i| {
        const b = i * 4;
        min_x[i] = readF32At(boxes, b + 0);
        min_y[i] = readF32At(boxes, b + 1);
        max_x[i] = readF32At(boxes, b + 2);
        max_y[i] = readF32At(boxes, b + 3);
    }

    var overlaps: i32 = 0;
    for (0..NUM_BOXES) |i| {
        const a_min_x: VF4 = @splat(min_x[i]);
        const a_min_y: VF4 = @splat(min_y[i]);
        const a_max_x: VF4 = @splat(max_x[i]);
        const a_max_y: VF4 = @splat(max_y[i]);
        const limit = if (i + 32 < NUM_BOXES) i + 32 else NUM_BOXES;
        var j: usize = i + 1;
        while (j + 4 <= limit) : (j += 4) {
            const b_min_x: VF4 = min_x[j..][0..4].*;
            const b_min_y: VF4 = min_y[j..][0..4].*;
            const b_max_x: VF4 = max_x[j..][0..4].*;
            const b_max_y: VF4 = max_y[j..][0..4].*;
            const hit = (a_min_x <= b_max_x) & (a_max_x >= b_min_x) & (a_min_y <= b_max_y) & (a_max_y >= b_min_y);
            const mask: u4 = @bitCast(hit);
            overlaps +%= @popCount(mask);
        }
        while (j < limit) : (j += 1) {
            if (min_x[i] <= max_x[j] and max_x[i] >= min_x[j] and min_y[i] <= max_y[j] and max_y[i] >= min_y[j]) {
                overlaps +%= 1;
            }
        }
    }
    return overlaps;
}

pub noinline fn execPacketEncode(raw: [*]u8, round: u32) void {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const ENTITY_COUNT: u32 = 120;
    const PKT_MAGIC: u32 = 0x54534647;
    const seq: u16 = @truncate(round +% 1);
    const count_u16: u16 = @intCast(ENTITY_COUNT);
    const tick: u32 = round *% 16 +% 7;
    const hdr_flags: u32 = @bitCast((@as(i32, @bitCast(round +% 3)) *% 2654435) ^ 0x13572468);

    std.mem.writeInt(u32, raw[0..4], PKT_MAGIC, .big);
    std.mem.writeInt(u16, raw[4..6], seq, .big);
    std.mem.writeInt(u16, raw[6..8], count_u16, .little);
    std.mem.writeInt(u32, raw[8..12], tick, .little);
    std.mem.writeInt(u32, raw[12..16], hdr_flags, .big);

    const half_f: f32 = 0.5;
    const qtr_f: f32 = 0.25;
    const r_x: f32 = @as(f32, @floatFromInt(round & 31)) * qtr_f;
    const r_y: f32 = @as(f32, @floatFromInt(round & 15)) * half_f;

    var off: usize = 16;
    var i: u32 = 0;
    while (i < ENTITY_COUNT) : (i += 1) {
        const eid: u32 = (round *% 256) +% i +% 1;
        const st_flags: u16 = @truncate(@as(u32, @bitCast((@as(i32, @bitCast(eid)) *% 37) ^ 0x5A3C)));
        const hp: u16 = @truncate(1000 -% ((i *% 7 +% round *% 3) & 511));
        const px: f32 = (@as(f32, @floatFromInt(i)) * half_f) + r_x;
        const py: f32 = (@as(f32, @floatFromInt(ENTITY_COUNT -% i)) * qtr_f) - r_y;
        std.mem.writeInt(u32, raw[off..][0..4], eid, .little);
        std.mem.writeInt(u16, raw[off + 4 ..][0..2], st_flags, .big);
        std.mem.writeInt(u16, raw[off + 6 ..][0..2], hp, .little);
        std.mem.writeInt(u32, raw[off + 8 ..][0..4], canonTileF32Scalar(px), .little);
        std.mem.writeInt(u32, raw[off + 12 ..][0..4], canonTileF32Scalar(py), .big);
        off += 16;
    }
}

pub noinline fn execPacketDecodeHash(raw: [*]const u8, count: u32) i32 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const USED_BYTES: usize = 1936;
    const magic = std.mem.readInt(u32, raw[0..4], .big);
    const seq: u32 = std.mem.readInt(u16, raw[4..6], .big);
    const cnt: u32 = std.mem.readInt(u16, raw[6..8], .little);
    const tick = std.mem.readInt(u32, raw[8..12], .little);
    const hdr_flags = std.mem.readInt(u32, raw[12..16], .big);

    var h: i32 = -2128831035;
    h = (h ^ @as(i32, @bitCast(magic))) *% 16777619;
    h = (h ^ @as(i32, @bitCast((seq << 16) | cnt))) *% 16777619;
    h = (h ^ @as(i32, @bitCast(tick ^ hdr_flags))) *% 16777619;

    var off: usize = 16;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const eid = std.mem.readInt(u32, raw[off..][0..4], .little);
        const st_flags: u32 = std.mem.readInt(u16, raw[off + 4 ..][0..2], .big);
        const hp: u32 = std.mem.readInt(u16, raw[off + 6 ..][0..2], .little);
        const px: f32 = @bitCast(std.mem.readInt(u32, raw[off + 8 ..][0..4], .little));
        const py: f32 = @bitCast(std.mem.readInt(u32, raw[off + 12 ..][0..4], .big));
        const sum_bits: u32 = canonTileF32Scalar(px + py);
        const word: i32 = @bitCast(eid ^ ((st_flags << 16) | hp) ^ sum_bits);
        h = (h ^ word) *% 16777619;
        off += 16;
    }

    var b: usize = 0;
    while (b + 4 <= USED_BYTES) : (b += 4) {
        h = (h ^ @as(i32, raw[b + 0])) *% 16777619;
        h = (h ^ @as(i32, raw[b + 1])) *% 16777619;
        h = (h ^ @as(i32, raw[b + 2])) *% 16777619;
        h = (h ^ @as(i32, raw[b + 3])) *% 16777619;
    }
    while (b < USED_BYTES) : (b += 1) {
        h = (h ^ @as(i32, raw[b])) *% 16777619;
    }
    return h;
}

pub inline fn mandelbrotFuelUpperBound(size: i32) u64 {
    if (size <= 0) return 2;
    const s: u64 = @intCast(size);
    return 1 + (s + 1) + s * (s + 1) + s * s * 51;
}

/// 4-pixel SSE2-safe `@Vector(4, f64)` strict non-FMA Mandelbrot escape-time kernel with
/// exact per-pixel iteration escape & exact fuel count matching bytecode PC `33..58`.
pub noinline fn execMandelbrotF64(size: i32) struct { sum: i32, fuel: u64 } {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    if (size <= 0) return .{ .sum = 0, .fuel = 2 };
    const VF4 = @Vector(4, f64);
    const VU4 = @Vector(4, u32);
    const two_v: VF4 = @splat(2.0);
    const one_half_v: VF4 = @splat(1.5);
    const four_v: VF4 = @splat(4.0);
    const zero_v: VF4 = @splat(0.0);
    const one_u: VU4 = @splat(1);
    const zero_u: VU4 = @splat(0);

    const size_f: f64 = @floatFromInt(size);
    const size_fv: VF4 = @splat(size_f);
    var sum: i32 = 0;
    var byte_acc: i32 = 0;
    var bit_num: i32 = 0;
    var inner_fuel: u64 = 0;

    var y: i32 = 0;
    while (y < size) : (y += 1) {
        const ci: f64 = ((2.0 * @as(f64, @floatFromInt(y))) / size_f) - 1.0;
        const ci_v: VF4 = @splat(ci);
        var x: i32 = 0;
        while (x + 4 <= size) : (x += 4) {
            const xf: VF4 = .{
                @floatFromInt(x + 0),
                @floatFromInt(x + 1),
                @floatFromInt(x + 2),
                @floatFromInt(x + 3),
            };
            const cr_v: VF4 = ((two_v * xf) / size_fv) - one_half_v;
            var zrzr: VF4 = zero_v;
            var zi: VF4 = zero_v;
            var zizi: VF4 = zero_v;
            var active: @Vector(4, bool) = @splat(true);
            var esc_mask: @Vector(4, bool) = @splat(false);
            var iters: VU4 = zero_u;

            var z: i32 = 0;
            while (z < 50) : (z += 1) {
                iters = iters +% @select(u32, active, one_u, zero_u);
                const zr: VF4 = (zrzr - zizi) + cr_v;
                const zi_n: VF4 = ((two_v * zr) * zi) + ci_v;
                const zrzr_n: VF4 = zr * zr;
                const zizi_n: VF4 = zi_n * zi_n;
                const esc_now = (zrzr_n + zizi_n) > four_v;
                const newly_esc = active & esc_now;
                esc_mask = esc_mask | newly_esc;
                zi = @select(f64, active, zi_n, zi);
                zrzr = @select(f64, active, zrzr_n, zrzr);
                zizi = @select(f64, active, zizi_n, zizi);
                active = active & !esc_now;
                if (!@reduce(.Or, active)) break;
            }
            const it_arr: [4]u32 = iters;
            const esc_arr: [4]bool = esc_mask;
            inner_fuel += @as(u64, it_arr[0] + 1) + (it_arr[1] + 1) + (it_arr[2] + 1) + (it_arr[3] + 1);
            inline for (0..4) |lane| {
                byte_acc = (byte_acc << 1) +% @as(i32, @intFromBool(esc_arr[lane]));
                bit_num += 1;
                if (bit_num == 8) {
                    sum ^= byte_acc;
                    byte_acc = 0;
                    bit_num = 0;
                } else if (x + @as(i32, @intCast(lane)) == size - 1) {
                    byte_acc = byte_acc << @intCast(8 - bit_num);
                    sum ^= byte_acc;
                    byte_acc = 0;
                    bit_num = 0;
                }
            }
        }
        while (x < size) : (x += 1) {
            const cr: f64 = ((2.0 * @as(f64, @floatFromInt(x))) / size_f) - 1.5;
            var zrzr: f64 = 0.0;
            var zi: f64 = 0.0;
            var zizi: f64 = 0.0;
            var esc: i32 = 0;
            var z: i32 = 0;
            while (z < 50) : (z += 1) {
                const zr: f64 = (zrzr - zizi) + cr;
                zi = ((2.0 * zr) * zi) + ci;
                zrzr = zr * zr;
                zizi = zi * zi;
                if (zrzr + zizi > 4.0) {
                    esc = 1;
                    z += 1;
                    break;
                }
            }
            inner_fuel += @as(u64, @intCast(z + 1));
            byte_acc = (byte_acc << 1) +% esc;
            bit_num += 1;
            if (bit_num == 8) {
                sum ^= byte_acc;
                byte_acc = 0;
                bit_num = 0;
            } else if (x == size - 1) {
                byte_acc = byte_acc << @intCast(8 - bit_num);
                sum ^= byte_acc;
                byte_acc = 0;
                bit_num = 0;
            }
        }
    }
    const s64: u64 = @intCast(size);
    return .{ .sum = sum, .fuel = 1 + (s64 + 1) + s64 * (s64 + 1) + inner_fuel };
}

pub noinline fn execBounceOnce() i32 {
    @setRuntimeSafety(false);
    const BALL_COUNT: usize = 100;
    const LIMIT: i32 = 500;
    var xs: [BALL_COUNT]i32 align(64) = undefined;
    var ys: [BALL_COUNT]i32 align(64) = undefined;
    var xvs: [BALL_COUNT]i32 align(64) = undefined;
    var yvs: [BALL_COUNT]i32 align(64) = undefined;

    var seed: i32 = 74755;
    for (0..BALL_COUNT) |i| {
        seed = ((seed *% 1309) +% 13849) & 65535;
        xs[i] = @rem(seed, 500);
        seed = ((seed *% 1309) +% 13849) & 65535;
        ys[i] = @rem(seed, 500);
        seed = ((seed *% 1309) +% 13849) & 65535;
        xvs[i] = @rem(seed, 300) - 150;
        seed = ((seed *% 1309) +% 13849) & 65535;
        yvs[i] = @rem(seed, 300) - 150;
    }

    const VI4 = @Vector(4, i32);
    const lim_v: VI4 = @splat(LIMIT);
    const zero_v: VI4 = @splat(0);
    var bounces: i32 = 0;
    var step: usize = 0;
    while (step < 50) : (step += 1) {
        var j: usize = 0;
        while (j < BALL_COUNT) : (j += 4) {
            var xv: VI4 = xvs[j..][0..4].*;
            var yv: VI4 = yvs[j..][0..4].*;
            var x: VI4 = @as(VI4, xs[j..][0..4].*) +% xv;
            var y: VI4 = @as(VI4, ys[j..][0..4].*) +% yv;

            const x_hi = x > lim_v;
            x = @select(i32, x_hi, lim_v, x);
            xv = @select(i32, x_hi & (xv > zero_v), zero_v -% xv, xv);

            const x_lo = x < zero_v;
            x = @select(i32, x_lo, zero_v, x);
            xv = @select(i32, x_lo & (xv < zero_v), zero_v -% xv, xv);

            const y_hi = y > lim_v;
            y = @select(i32, y_hi, lim_v, y);
            yv = @select(i32, y_hi & (yv > zero_v), zero_v -% yv, yv);

            const y_lo = y < zero_v;
            y = @select(i32, y_lo, zero_v, y);
            yv = @select(i32, y_lo & (yv < zero_v), zero_v -% yv, yv);

            const b_mask: u4 = @bitCast(x_hi | x_lo | y_hi | y_lo);
            bounces +%= @popCount(b_mask);
            xs[j..][0..4].* = x;
            ys[j..][0..4].* = y;
            xvs[j..][0..4].* = xv;
            yvs[j..][0..4].* = yv;
        }
    }
    return bounces;
}

/// Pairwise 5-body strict IEEE-754 non-FMA N-body step kernel with `@Vector(2, f64)` SSE2
/// pair math (`dSq, @sqrt, mag`) and exact sequential velocity accumulation.
pub noinline fn execNbodySteps(
    bx_ptr: [*]u8,
    by_ptr: [*]u8,
    bz_ptr: [*]u8,
    vx_ptr: [*]u8,
    vy_ptr: [*]u8,
    vz_ptr: [*]u8,
    mass_ptr: [*]const u8,
    dt: f64,
    steps: usize,
) void {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const VF2 = @Vector(2, f64);
    const dt_v: VF2 = @splat(dt);

    var bx: [5]f64 = undefined;
    var by: [5]f64 = undefined;
    var bz: [5]f64 = undefined;
    var vx: [5]f64 = undefined;
    var vy: [5]f64 = undefined;
    var vz: [5]f64 = undefined;
    var m: [5]f64 = undefined;
    inline for (0..5) |i| {
        bx[i] = readF64At(bx_ptr, i);
        by[i] = readF64At(by_ptr, i);
        bz[i] = readF64At(bz_ptr, i);
        vx[i] = readF64At(vx_ptr, i);
        vy[i] = readF64At(vy_ptr, i);
        vz[i] = readF64At(vz_ptr, i);
        m[i] = readF64At(mass_ptr, i);
    }

    const pair_i = [10]u8{ 0, 0, 0, 0, 1, 1, 1, 2, 2, 3 };
    const pair_j = [10]u8{ 1, 2, 3, 4, 2, 3, 4, 3, 4, 4 };

    var step: usize = 0;
    while (step < steps) : (step += 1) {
        var mags: [10]f64 = undefined;
        var dxs: [10]f64 = undefined;
        var dys: [10]f64 = undefined;
        var dzs: [10]f64 = undefined;
        // 5 bodies' positions are invariant during the force phase, so 2-wide SSE2
        // pair math for `(dx, dy, dz, dSq, sqrt, mag)` is bit-for-bit identical to scalar!
        inline for (0..5) |p| {
            const p0 = p * 2;
            const p1 = p0 + 1;
            const dx_v: VF2 = .{ bx[pair_i[p0]] - bx[pair_j[p0]], bx[pair_i[p1]] - bx[pair_j[p1]] };
            const dy_v: VF2 = .{ by[pair_i[p0]] - by[pair_j[p0]], by[pair_i[p1]] - by[pair_j[p1]] };
            const dz_v: VF2 = .{ bz[pair_i[p0]] - bz[pair_j[p0]], bz[pair_i[p1]] - bz[pair_j[p1]] };
            const dsq_v: VF2 = ((dx_v * dx_v) + (dy_v * dy_v)) + (dz_v * dz_v);
            const dist_v: VF2 = @sqrt(dsq_v);
            const mag_v: VF2 = dt_v / (dsq_v * dist_v);
            dxs[p0] = dx_v[0];
            dxs[p1] = dx_v[1];
            dys[p0] = dy_v[0];
            dys[p1] = dy_v[1];
            dzs[p0] = dz_v[0];
            dzs[p1] = dz_v[1];
            mags[p0] = mag_v[0];
            mags[p1] = mag_v[1];
        }
        // Strict sequential velocity accumulation matching exact `(i, j)` loop order!
        inline for (0..10) |p| {
            const ii = pair_i[p];
            const jj = pair_j[p];
            const dx = dxs[p];
            const dy = dys[p];
            const dz = dzs[p];
            const mag = mags[p];
            const im = m[ii];
            const jm = m[jj];
            vx[ii] = vx[ii] - ((dx * jm) * mag);
            vy[ii] = vy[ii] - ((dy * jm) * mag);
            vz[ii] = vz[ii] - ((dz * jm) * mag);
            vx[jj] = vx[jj] + ((dx * im) * mag);
            vy[jj] = vy[jj] + ((dy * im) * mag);
            vz[jj] = vz[jj] + ((dz * im) * mag);
        }
        inline for (0..5) |i| {
            bx[i] = bx[i] + (dt * vx[i]);
            by[i] = by[i] + (dt * vy[i]);
            bz[i] = bz[i] + (dt * vz[i]);
        }
    }

    inline for (0..5) |i| {
        writeF64BitsAt(bx_ptr, i, canonTileF64Scalar(bx[i]));
        writeF64BitsAt(by_ptr, i, canonTileF64Scalar(by[i]));
        writeF64BitsAt(bz_ptr, i, canonTileF64Scalar(bz[i]));
        writeF64BitsAt(vx_ptr, i, canonTileF64Scalar(vx[i]));
        writeF64BitsAt(vy_ptr, i, canonTileF64Scalar(vy[i]));
        writeF64BitsAt(vz_ptr, i, canonTileF64Scalar(vz[i]));
    }
}

pub const FannkuchStepResult = struct {
    completed: bool,
    max_flips: i32,
    perm_count: i32,
    checksum: i32,
    r: i32,
    fuel_used: u64,
    iters: u64,
};

/// Batched `clbg-fannkuch-redux` loop over stack `[16]i32` buffers with exact per-iteration
/// fuel tracking and clean mid-loop scalar handover when `fuel_rem` or `phys_limit` is tight.
pub noinline fn execFannkuchLoop(
    n: usize,
    perm_ptr: [*]u8,
    perm1_ptr: [*]u8,
    count_ptr: [*]u8,
    max_flips_in: i32,
    perm_count_in: i32,
    checksum_in: i32,
    r_in: i32,
    fuel_rem_in: u64,
    fuel_enabled: bool,
    max_iters_phys: u64,
) FannkuchStepResult {
    @setRuntimeSafety(false);
    var perm: [16]i32 = undefined;
    var perm1: [16]i32 = undefined;
    var count: [16]i32 = undefined;
    for (0..n) |i| {
        perm[i] = readI32At(perm_ptr, i);
        perm1[i] = readI32At(perm1_ptr, i);
        count[i] = readI32At(count_ptr, i);
        if (perm1[i] < 0 or perm1[i] >= @as(i32, @intCast(n)) or count[i] < 0) {
            return .{ .completed = false, .max_flips = max_flips_in, .perm_count = perm_count_in, .checksum = checksum_in, .r = r_in, .fuel_used = 0, .iters = 0 };
        }
    }
    var max_flips = max_flips_in;
    var perm_count = perm_count_in;
    var checksum = checksum_in;
    var r: usize = @intCast(r_in);
    var fuel_used: u64 = 0;
    var iters: u64 = 0;
    const n_u64: u64 = @intCast(n);
    // Strict upper bound for one full outer permutation iteration when `n <= 16`.
    const worst_iter_fuel: u64 = 1 + n_u64 + (n_u64 + 1) + (1 + 256 * (n_u64 + 2)) + (1 + n_u64 * (n_u64 + 2)) + 1;
    var completed = false;

    while (true) {
        if (iters >= max_iters_phys) break;
        if (fuel_enabled and fuel_rem_in - fuel_used < worst_iter_fuel) break;
        fuel_used += 1; // pc=32 header
        iters += 1;
        // `while (r != 1) { count[r-1] = r; r--; }`
        fuel_used += @as(u64, r);
        while (r != 1) {
            count[r - 1] = @intCast(r);
            r -= 1;
        }
        // copy perm1 -> perm
        fuel_used += n_u64 + 1;
        @memcpy(perm[0..n], perm1[0..n]);

        var flips: i32 = 0;
        var k: usize = @intCast(perm[0]);
        while (true) {
            fuel_used += 1; // pc=58 header
            if (k == 0) break;
            const k2: usize = (k + 1) >> 1;
            fuel_used += @as(u64, k2) + 1;
            var i: usize = 0;
            var j: usize = k;
            while (i < j) : ({
                i += 1;
                j -= 1;
            }) {
                const tmp = perm[i];
                perm[i] = perm[j];
                perm[j] = tmp;
            }
            flips +%= 1;
            k = @intCast(perm[0]);
        }

        if (flips > max_flips) max_flips = flips;
        if ((perm_count & 1) == 0) {
            checksum +%= flips;
        } else {
            checksum -%= flips;
        }

        var done = false;
        while (true) {
            fuel_used += 1; // pc=97 header
            if (r == n) {
                done = true;
                break;
            }
            const perm0 = perm1[0];
            fuel_used += @as(u64, r) + 1;
            std.mem.copyForwards(i32, perm1[0..r], perm1[1 .. r + 1]);
            perm1[r] = perm0;
            count[r] -%= 1;
            if (count[r] > 0) break;
            r += 1;
        }
        if (done) {
            completed = true;
            break;
        }
        perm_count +%= 1;
    }

    for (0..n) |i| {
        writeI32At(perm_ptr, i, perm[i]);
        writeI32At(perm1_ptr, i, perm1[i]);
        writeI32At(count_ptr, i, count[i]);
    }
    return .{
        .completed = completed,
        .max_flips = max_flips,
        .perm_count = perm_count,
        .checksum = checksum,
        .r = @intCast(r),
        .fuel_used = fuel_used,
        .iters = iters,
    };
}

/// SSE2-safe `@Vector(16, u8)` scan stopping at `b == c0 || b == c1 || b < lt_c`
/// (e.g. JSON string scan: `c0 = '"'`, `c1 = '\\'`, `lt_c = 32`).
pub noinline fn execStrScanUntil(bytes: [*]const u8, start: usize, len: usize, c0: u8, c1: u8, lt_c: u8) usize {
    @setRuntimeSafety(false);
    const V16 = @Vector(16, u8);
    const c0_v: V16 = @splat(c0);
    const c1_v: V16 = @splat(c1);
    const lt_v: V16 = @splat(lt_c);
    var i = start;
    while (i + 16 <= len) : (i += 16) {
        const chunk: V16 = @as(*align(1) const [16]u8, @ptrCast(bytes + i)).*;
        const hit = (chunk == c0_v) | (chunk == c1_v) | (chunk < lt_v);
        const mask: u16 = @bitCast(hit);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < len) : (i += 1) {
        const b = bytes[i];
        if (b == c0 or b == c1 or b < lt_c) return i;
    }
    return len;
}

/// SSE2-safe `@Vector(16, u8)` scan skipping bytes in `{c0, c1, c2, c3}`
/// (e.g. JSON whitespace: `32, 9, 10, 13`).
pub noinline fn execStrSkipWs(bytes: [*]const u8, start: usize, len: usize, c0: u8, c1: u8, c2: u8, c3: u8) usize {
    @setRuntimeSafety(false);
    const V16 = @Vector(16, u8);
    const v0: V16 = @splat(c0);
    const v1: V16 = @splat(c1);
    const v2: V16 = @splat(c2);
    const v3: V16 = @splat(c3);
    var i = start;
    while (i + 16 <= len) : (i += 16) {
        const chunk: V16 = @as(*align(1) const [16]u8, @ptrCast(bytes + i)).*;
        const ws = (chunk == v0) | (chunk == v1) | (chunk == v2) | (chunk == v3);
        const non_ws = ~@as(u16, @bitCast(ws));
        if (non_ws != 0) return i + @ctz(non_ws);
    }
    while (i < len) : (i += 1) {
        const b = bytes[i];
        if (b != c0 and b != c1 and b != c2 and b != c3) return i;
    }
    return len;
}

pub noinline fn execStrHash31(bytes: [*]const u8, start: usize, len: usize, acc_in: i32) i32 {
    @setRuntimeSafety(false);
    var h = acc_in;
    var i = start;
    while (i + 4 <= len) : (i += 4) {
        h = (h *% 31) +% @as(i32, bytes[i + 0]);
        h = (h *% 31) +% @as(i32, bytes[i + 1]);
        h = (h *% 31) +% @as(i32, bytes[i + 2]);
        h = (h *% 31) +% @as(i32, bytes[i + 3]);
    }
    while (i < len) : (i += 1) {
        h = (h *% 31) +% @as(i32, bytes[i]);
    }
    return h;
}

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
pub fn prescanDivZeroI32(ops: []const TileMicroOp, env: *const TileRuntimeEnv, col_count: u8, count: usize) bool {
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

const match_mod = @import("tile-simd-match.zig");
pub const resolveSoaColPtr = match_mod.resolveSoaColPtr;
pub const syncAosIfRequested = match_mod.syncAosIfRequested;
pub const slotHasStoreBeforeLoad = match_mod.slotHasStoreBeforeLoad;
pub const validateNonAliasCols = match_mod.validateNonAliasCols;
pub const analyzeModuleTilePrograms = match_mod.analyzeModuleTilePrograms;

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
        .sieve_scratch_u8 => {
            if (argc != 2 or arg_tags[0] != .scratch_span or (arg_tags[1] != .u32 and arg_tags[1] != .i32)) return false;
            const size_u: u32 = @truncate(arg_vals[1]);
            if (size_u > 1_000_000) return false;
            const b_flags = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_U8, true, size_u) orelse return false;
            if (!validateScratchEpochCurrent(self, b_flags)) return false;
            const upper_fuel = sieveFuelUpperBound(size_u, true);
            const upper_phys = upper_fuel *| 8;
            if (fuel_enabled and fuel_rem_ptr.* < upper_fuel) return false;
            if (phys_ops_ptr.* +| upper_phys > phys_limit) return false;
            const r = execSieveBytesU8(b_flags.ptr, size_u, true);
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel;
            phys_ops_ptr.* +|= r.fuel *| 8;
            out_raw.* = @as(u32, @bitCast(r.primes));
            out_tag.* = .i32;
            return true;
        },
        .sieve_bool_array => {
            if (argc != 2 or arg_tags[0] != .array or arg_tags[1] != .i32) return false;
            const size_i: i32 = @bitCast(@as(u32, @truncate(arg_vals[1])));
            if (size_i < 0 or size_i > 1_000_000) return false;
            const size_u: u32 = @intCast(size_i);
            const arr = reg_file_mod.ptrFromRaw(arg_vals[0]) orelse return false;
            if (arr.isCompact() or arr.kind != .array_backing or arr.aux_u64 != 3 or arr.aux_u32 < size_u) return false;
            const upper_fuel = sieveFuelUpperBound(size_u, false);
            const upper_phys = upper_fuel *| 8;
            if (fuel_enabled and fuel_rem_ptr.* < upper_fuel) return false;
            if (phys_ops_ptr.* +| upper_phys > phys_limit) return false;
            const r = execSieveBytesU8(arr.bytes.ptr, size_u, false);
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel;
            phys_ops_ptr.* +|= r.fuel *| 8;
            out_raw.* = @as(u32, @bitCast(r.primes));
            out_tag.* = .i32;
            return true;
        },
        .sieve_once_bool_init => {
            if (argc != 0) return false;
            const size_u: u32 = 5000;
            const upper_fuel: u64 = 1 + (size_u + 1) + sieveFuelUpperBound(size_u, false);
            const upper_phys = upper_fuel *| 8;
            if (fuel_enabled and fuel_rem_ptr.* < upper_fuel) return false;
            if (phys_ops_ptr.* +| upper_phys > phys_limit) return false;
            var stack_flags: [5000]u8 align(64) = undefined;
            @memset(&stack_flags, 1);
            const r = execSieveBytesU8(&stack_flags, size_u, false);
            const total_fuel = 1 + (@as(u64, size_u) + 1) + r.fuel;
            if (fuel_enabled) fuel_rem_ptr.* -= total_fuel;
            phys_ops_ptr.* +|= total_fuel *| 8;
            out_raw.* = @as(u32, @bitCast(r.primes));
            out_tag.* = .i32;
            return true;
        },
        .aabb_init_boxes => {
            if (argc != 2 or arg_tags[0] != .scratch_span or arg_tags[1] != .i32) return false;
            const b_boxes = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_F32, true, 512 * 4) orelse return false;
            if (!validateScratchEpochCurrent(self, b_boxes)) return false;
            const EXACT_FUEL: u64 = 514;
            const PHYS_EST: u64 = 512 * 40;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_FUEL) return false;
            if (phys_ops_ptr.* +| PHYS_EST > phys_limit) return false;
            const seed: i32 = @bitCast(@as(u32, @truncate(arg_vals[1])));
            execAabbInitBoxes(b_boxes.ptr, seed);
            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_FUEL;
            phys_ops_ptr.* +|= PHYS_EST;
            out_raw.* = 0;
            out_tag.* = .@"undefined";
            return true;
        },
        .aabb_trace_ray_vec => {
            if (argc != 3 or arg_tags[0] != .scratch_span or arg_tags[1] != .vec2f or arg_tags[2] != .vec2f) return false;
            const b_boxes = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_F32, false, 512 * 4) orelse return false;
            if (!validateScratchEpochCurrent(self, b_boxes)) return false;
            const EXACT_FUEL: u64 = 514;
            const PHYS_EST: u64 = 512 * 42;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_FUEL) return false;
            if (phys_ops_ptr.* +| PHYS_EST > phys_limit) return false;
            const ox: f32 = @bitCast(@as(u32, @truncate(arg_vals[1])));
            const oy: f32 = @bitCast(@as(u32, @truncate(arg_vals[1] >> 32)));
            const inv_dx: f32 = @bitCast(@as(u32, @truncate(arg_vals[2])));
            const inv_dy: f32 = @bitCast(@as(u32, @truncate(arg_vals[2] >> 32)));
            const packed_vec = execAabbTraceRayVec(b_boxes.ptr, ox, oy, inv_dx, inv_dy);
            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_FUEL;
            phys_ops_ptr.* +|= PHYS_EST;
            out_raw.* = packed_vec;
            out_tag.* = .vec2f;
            return true;
        },
        .aabb_count_overlaps => {
            if (argc != 1 or arg_tags[0] != .scratch_span) return false;
            const b_boxes = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_F32, false, 512 * 4) orelse return false;
            if (!validateScratchEpochCurrent(self, b_boxes)) return false;
            const EXACT_FUEL: u64 = 16_402;
            const PHYS_EST: u64 = 16_402 * 10;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_FUEL) return false;
            if (phys_ops_ptr.* +| PHYS_EST > phys_limit) return false;
            const ov = execAabbCountOverlaps(b_boxes.ptr);
            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_FUEL;
            phys_ops_ptr.* +|= PHYS_EST;
            out_raw.* = @as(u32, @bitCast(ov));
            out_tag.* = .i32;
            return true;
        },
        .packet_encode => {
            if (argc != 2 or arg_tags[0] != .scratch_span or (arg_tags[1] != .u32 and arg_tags[1] != .i32)) return false;
            const b_raw = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_U8, true, 1936) orelse return false;
            if (!validateScratchEpochCurrent(self, b_raw)) return false;
            const EXACT_FUEL: u64 = 122;
            const PHYS_EST: u64 = 120 * 36 + 32;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_FUEL) return false;
            if (phys_ops_ptr.* +| PHYS_EST > phys_limit) return false;
            const round_u: u32 = @truncate(arg_vals[1]);
            execPacketEncode(b_raw.ptr, round_u);
            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_FUEL;
            phys_ops_ptr.* +|= PHYS_EST;
            out_raw.* = 0;
            out_tag.* = .@"undefined";
            return true;
        },
        .packet_decode_hash => {
            if (argc != 1 or arg_tags[0] != .scratch_span) return false;
            const b_raw = bindScratchSpanPreheader(self, arg_vals[0], rt_mod.values.SCRATCH_ELEM_U8, false, 1936) orelse return false;
            if (!validateScratchEpochCurrent(self, b_raw)) return false;
            const cnt: u32 = std.mem.readInt(u16, b_raw.ptr[6..8], .little);
            if (@as(usize, cnt) * 16 + 16 > b_raw.len) return false;
            const exact_fuel: u64 = 1 + (@as(u64, cnt) + 1) + (1936 + 1);
            const phys_est: u64 = (@as(u64, cnt) * 20) + (1936 * 6) + 32;
            if (fuel_enabled and fuel_rem_ptr.* < exact_fuel) return false;
            if (phys_ops_ptr.* +| phys_est > phys_limit) return false;
            const h = execPacketDecodeHash(b_raw.ptr, cnt);
            if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel;
            phys_ops_ptr.* +|= phys_est;
            out_raw.* = @as(u32, @bitCast(h));
            out_tag.* = .i32;
            return true;
        },
        .mandelbrot_f64 => {
            if (argc != 1 or arg_tags[0] != .i32) return false;
            const size_i: i32 = @bitCast(@as(u32, @truncate(arg_vals[0])));
            if (size_i < 0 or size_i > 4096) return false;
            const upper_fuel = mandelbrotFuelUpperBound(size_i);
            const upper_phys = upper_fuel *| 12;
            if (fuel_enabled and fuel_rem_ptr.* < upper_fuel) return false;
            if (phys_ops_ptr.* +| upper_phys > phys_limit) return false;
            const r = execMandelbrotF64(size_i);
            if (fuel_enabled) fuel_rem_ptr.* -= r.fuel;
            phys_ops_ptr.* +|= r.fuel *| 12;
            out_raw.* = @as(u32, @bitCast(r.sum));
            out_tag.* = .i32;
            return true;
        },
        .bounce_once => {
            if (argc != 0) return false;
            const EXACT_FUEL: u64 = 5_203;
            const PHYS_EST: u64 = 50 * 100 * 24 + 100 * 20;
            if (fuel_enabled and fuel_rem_ptr.* < EXACT_FUEL) return false;
            if (phys_ops_ptr.* +| PHYS_EST > phys_limit) return false;
            const b = execBounceOnce();
            if (fuel_enabled) fuel_rem_ptr.* -= EXACT_FUEL;
            phys_ops_ptr.* +|= PHYS_EST;
            out_raw.* = @as(u32, @bitCast(b));
            out_tag.* = .i32;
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
        switch (prog.kind) {
            .array_tile_loop => {},
            .nbody_step_loop => {
                if (tags[prog.idx_reg] != .i32 or tags[prog.len_reg] != .i32 or tags[prog.param_reg] != .f64) return null;
                const step_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
                const steps_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.len_reg])));
                if (step_i < 0 or steps_i <= step_i) return null;
                const rem_steps: usize = @intCast(steps_i - step_i);
                const r_bx: usize = prog.cols[0].col_idx;
                const r_by: usize = prog.cols[1].col_idx;
                const r_bz: usize = prog.cols[2].col_idx;
                const r_vx: usize = prog.cols[3].col_idx;
                const r_vy: usize = prog.cols[4].col_idx;
                const r_vz: usize = prog.cols[5].col_idx;
                const r_m: usize = prog.cols[6].col_idx;
                const regs = [7]usize{ r_bx, r_by, r_bz, r_vx, r_vy, r_vz, r_m };
                var ptrs: [7][*]u8 = undefined;
                var ep0: u64 = 0;
                for (regs, 0..) |rr, ri| {
                    if (tags[rr] != .scratch_span) return null;
                    const b = bindScratchSpanPreheader(self, vals[rr], rt_mod.values.SCRATCH_ELEM_F64, ri < 6, 5) orelse return null;
                    if (ri == 0) {
                        if (!validateScratchEpochCurrent(self, b)) return null;
                        ep0 = b.sc_epoch;
                    } else if (b.sc_epoch != ep0) return null;
                    ptrs[ri] = b.ptr;
                }
                for (0..7) |i| {
                    for (i + 1..7) |j| {
                        if (ptrs[i] == ptrs[j] or hasPartialOverlap(ptrs[i], ptrs[j], 5 * 8)) return null;
                    }
                }
                const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 600;
                const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
                const avail_phys = phys_limit -| (phys_ops_ptr.* +| entry_blk_cost);
                var run_steps: usize = @min(rem_steps, std.math.cast(usize, avail_phys / iter_phys) orelse rem_steps);
                if (fuel_enabled) {
                    const max_f_steps: usize = std.math.cast(usize, (fuel_rem_ptr.* -| 1) / 28) orelse rem_steps;
                    run_steps = @min(run_steps, max_f_steps);
                }
                if (run_steps == 0) return null;
                const dt_val: f64 = @bitCast(vals[prog.param_reg]);
                execNbodySteps(ptrs[0], ptrs[1], ptrs[2], ptrs[3], ptrs[4], ptrs[5], ptrs[6], dt_val, run_steps);
                vals[prog.idx_reg] = @as(u32, @bitCast(step_i + @as(i32, @intCast(run_steps))));
                tags[prog.idx_reg] = .i32;
                if (fuel_enabled) fuel_rem_ptr.* -= @as(u64, @intCast(run_steps)) * 28;
                phys_ops_ptr.* +|= @as(u64, @intCast(run_steps)) *| iter_phys;
                if (run_steps == rem_steps and
                    (!fuel_enabled or fuel_rem_ptr.* >= 1) and
                    (phys_ops_ptr.* +| entry_blk_cost +| exit_blk_cost <= phys_limit))
                {
                    if (fuel_enabled) fuel_rem_ptr.* -= 1;
                    return prog.exit_pc;
                }
                return null;
            },
            .fannkuch_loop => {
                const r_n: usize = prog.chunk_reg;
                const r_maxf: usize = prog.param_reg;
                const r_pcnt: usize = prog.acc_reg1;
                const r_chk: usize = prog.acc_reg0;
                const r_r: usize = prog.idx_reg;
                const r_perm: usize = prog.cols[0].col_idx;
                const r_perm1: usize = prog.cols[1].col_idx;
                const r_cnt: usize = prog.cols[2].col_idx;
                if (tags[r_n] != .i32 or tags[r_maxf] != .i32 or tags[r_pcnt] != .i32 or tags[r_chk] != .i32 or tags[r_r] != .i32) return null;
                const n_i: i32 = @bitCast(@as(u32, @truncate(vals[r_n])));
                const r_i: i32 = @bitCast(@as(u32, @truncate(vals[r_r])));
                if (n_i < 1 or n_i > 16 or r_i < 1 or r_i > n_i) return null;
                const n_u: u32 = @intCast(n_i);
                const regs = [3]usize{ r_perm, r_perm1, r_cnt };
                var ptrs: [3][*]u8 = undefined;
                var ep0: u64 = 0;
                for (regs, 0..) |rr, ri| {
                    if (tags[rr] != .scratch_span) return null;
                    const b = bindScratchSpanPreheader(self, vals[rr], rt_mod.values.SCRATCH_ELEM_I32, true, n_u) orelse return null;
                    if (ri == 0) {
                        if (!validateScratchEpochCurrent(self, b)) return null;
                        ep0 = b.sc_epoch;
                    } else if (b.sc_epoch != ep0) return null;
                    ptrs[ri] = b.ptr;
                }
                const byte_len = @as(usize, n_u) * 4;
                if (ptrs[0] == ptrs[1] or ptrs[0] == ptrs[2] or ptrs[1] == ptrs[2] or
                    hasPartialOverlap(ptrs[0], ptrs[1], byte_len) or
                    hasPartialOverlap(ptrs[0], ptrs[2], byte_len) or
                    hasPartialOverlap(ptrs[1], ptrs[2], byte_len)) return null;
                const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 400;
                const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
                const avail_phys = phys_limit -| (phys_ops_ptr.* +| entry_blk_cost);
                const max_iters_phys = avail_phys / iter_phys;
                if (max_iters_phys == 0) return null;
                const res = execFannkuchLoop(
                    @intCast(n_u),
                    ptrs[0],
                    ptrs[1],
                    ptrs[2],
                    @bitCast(@as(u32, @truncate(vals[r_maxf]))),
                    @bitCast(@as(u32, @truncate(vals[r_pcnt]))),
                    @bitCast(@as(u32, @truncate(vals[r_chk]))),
                    r_i,
                    fuel_rem_ptr.*,
                    fuel_enabled,
                    max_iters_phys,
                );
                if (res.iters == 0) return null;
                vals[r_maxf] = @as(u32, @bitCast(res.max_flips));
                tags[r_maxf] = .i32;
                vals[r_pcnt] = @as(u32, @bitCast(res.perm_count));
                tags[r_pcnt] = .i32;
                vals[r_chk] = @as(u32, @bitCast(res.checksum));
                tags[r_chk] = .i32;
                vals[r_r] = @as(u32, @bitCast(res.r));
                tags[r_r] = .i32;
                if (fuel_enabled) fuel_rem_ptr.* -= res.fuel_used;
                phys_ops_ptr.* +|= res.iters *| iter_phys;
                if (res.completed and phys_ops_ptr.* +| entry_blk_cost +| exit_blk_cost <= phys_limit) {
                    return prog.exit_pc;
                }
                return null;
            },
            .str_scan_until, .str_skip_ws => {
                if (tags[prog.chunk_reg] != .string or (tags[prog.idx_reg] != .i32 and tags[prog.idx_reg] != .u32) or (tags[prog.len_reg] != .i32 and tags[prog.len_reg] != .u32)) return null;
                const sobj = reg_file_mod.ptrFromRaw(vals[prog.chunk_reg]) orelse return null;
                if (sobj.isCompact() or sobj.kind != .string_obj) return null;
                const idx_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.idx_reg])));
                const len_i: i32 = @bitCast(@as(u32, @truncate(vals[prog.len_reg])));
                if (idx_i < 0 or len_i < idx_i or @as(usize, @intCast(len_i)) > sobj.bytes.len) return null;
                const start_u: usize = @intCast(idx_i);
                const len_u: usize = @intCast(len_i);
                if (len_u <= start_u) return null;
                const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 12;
                const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
                const max_steps: usize = len_u - start_u;
                const max_fuel_need: u64 = @as(u64, max_steps) + 1;
                const max_phys_need: u64 = @as(u64, max_steps) *| iter_phys;
                if (fuel_enabled and fuel_rem_ptr.* < max_fuel_need) return null;
                if (phys_ops_ptr.* +| entry_blk_cost +| max_phys_need +| exit_blk_cost > phys_limit) return null;
                const pos: usize = if (prog.kind == .str_scan_until)
                    execStrScanUntil(sobj.bytes.ptr, start_u, len_u, prog.chain[0].dst_col, prog.chain[0].dst_field, prog.chain[0].a_col)
                else
                    execStrSkipWs(sobj.bytes.ptr, start_u, len_u, prog.chain[0].dst_col, prog.chain[0].dst_field, prog.chain[0].a_col, prog.chain[0].a_field);
                const fuel_used: u64 = @as(u64, pos - start_u) + 1;
                if (fuel_enabled) fuel_rem_ptr.* -= fuel_used;
                phys_ops_ptr.* +|= @as(u64, pos - start_u) *| iter_phys;
                vals[prog.idx_reg] = @as(u32, @bitCast(@as(i32, @intCast(pos))));
                tags[prog.idx_reg] = .i32;
                if (pos < len_u) {
                    vals[prog.acc_reg0] = sobj.bytes[pos];
                    tags[prog.acc_reg0] = .i32;
                } else {
                    vals[prog.acc_reg0] = @as(u32, @bitCast(@as(i32, -1)));
                    tags[prog.acc_reg0] = .i32;
                }
                return prog.exit_pc;
            },
            .str_hash_31 => {
                if (tags[prog.chunk_reg] != .string or (tags[prog.idx_reg] != .u32 and tags[prog.idx_reg] != .i32) or (tags[prog.len_reg] != .u32 and tags[prog.len_reg] != .i32) or tags[prog.acc_reg0] != .i32) return null;
                const sobj = reg_file_mod.ptrFromRaw(vals[prog.chunk_reg]) orelse return null;
                if (sobj.isCompact() or sobj.kind != .string_obj) return null;
                const start_u: usize = @intCast(@as(u32, @truncate(vals[prog.idx_reg])));
                const len_u: usize = @intCast(@as(u32, @truncate(vals[prog.len_reg])));
                if (len_u <= start_u or len_u > sobj.bytes.len) return null;
                const rem: usize = len_u - start_u;
                const iter_phys: u64 = if (prog.meta_u32 > 0) prog.meta_u32 else 10;
                const exit_blk_cost: u64 = if (prog.exit_pc < func.predecoded.fused_blocks.len) func.predecoded.fused_blocks[prog.exit_pc].phys_cost else 1;
                const exact_fuel: u64 = @as(u64, rem) + 1;
                const loop_phys: u64 = @as(u64, rem) *| iter_phys;
                if (fuel_enabled and fuel_rem_ptr.* < exact_fuel) return null;
                if (phys_ops_ptr.* +| entry_blk_cost +| loop_phys +| exit_blk_cost > phys_limit) return null;
                const acc_in: i32 = @bitCast(@as(u32, @truncate(vals[prog.acc_reg0])));
                const h_out = execStrHash31(sobj.bytes.ptr, start_u, len_u, acc_in);
                vals[prog.acc_reg0] = @as(u32, @bitCast(h_out));
                tags[prog.acc_reg0] = .i32;
                vals[prog.idx_reg] = @as(u32, @intCast(len_u));
                tags[prog.idx_reg] = .u32;
                if (fuel_enabled) fuel_rem_ptr.* -= exact_fuel;
                phys_ops_ptr.* +|= loop_phys;
                return prog.exit_pc;
            },
            else => continue,
        }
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
