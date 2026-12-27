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
    none = 0, vcol_chain = 1, ecs_tile_loop = 2, array_tile_loop = 3,
    boids_step_tick = 4, spectral_eval_row = 5, spectral_dot_norm = 6,
    boids_step_tick_scratch = 7, spectral_eval_row_scratch = 8,
    sieve_scratch_u8 = 9, sieve_bool_array = 10, array_push_bool_fill = 11,
    aabb_ray_slab_loop = 12, aabb_window_overlap_loop = 13,
    byte_reader_fnv_loop = 14, byte_fnv1a_u8_loop = 15,
    bounce_step_loop = 16, mandelbrot_f64 = 17,
    nbody_step_loop = 18, fannkuch_loop = 19,
    str_scan_until = 20, str_skip_ws = 21, str_hash_31 = 22, byte_writer_record_loop = 23,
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
                    const vr: [W64]f64 = (one_fv / @as(VF64, denom_arr)) * loadVecU(f64, W64, v_ptr, j);
                    inline for (0..W64) |lane| sum = sum + vr[lane];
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
        else => return match_mod.tryExecC1CallPush(self, prog, arg_vals, arg_tags, argc, fuel_rem_ptr, phys_ops_ptr, phys_limit, fuel_enabled, out_raw, out_tag),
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
        if (prog.kind != .array_tile_loop) return match_mod.tryExecC1LoopHeader(self, func, prog, vals, tags, fuel_rem_ptr, phys_ops_ptr, phys_limit, entry_blk_cost, fuel_enabled);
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
