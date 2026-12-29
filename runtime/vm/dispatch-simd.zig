// SPDX-License-Identifier: MIT
//! Phase 5 S10: `OP_ECS_CHUNK_LEN` (`184`) & Dual-ISA Strict Zero-FMA `vcol_*` SIMD Opcodes (`185..195`).
//!
//! Operates directly on 16-byte-aligned contiguous SoA `DynamicColumn.field_buffers` (with automatic
//! strided AoS & partial-overlap aliasing scalar fallback), dispatching 4-wide SSE2 / 2-wide f64
//! (`x86-64-v2` baseline) and 8-wide AVX2 / 4-wide f64 (`avx2`) kernels via `isa_dispatch.activeIsa()`.
//!
//! Determinism & Safety Invariants:
//!   - `@setFloatMode(.strict)` on every floating-point kernel; ZERO FMA contraction (`vcol_mul_add_f32`
//!     and `vcol_scale_add_f32` strictly perform IEEE-754 multiply rounding THEN add rounding).
//!   - Cold-branch Canonical Quiet NaN normalization (`@reduce(.Or, res != res)`) to exact
//!     `0x7fc00000` (`f32`) / `0x7ff8000000000000` (`f64`).
//!   - `vcol_div_i32` pre-checks `b == 0` and `(INT32_MIN / -1)` vector-wide and steps lane-by-lane:
//!     trapping ONLY on `b == 0` at the exact first trapping row `k` (preserving `0..k-1`, leaving `k..len-1`
//!     untouched) while producing `INT32_MIN` for `INT32_MIN / -1` matching scalar R01 `div_i32`.
//!   - Exact `N + 1` Semantic Fuel debiting (and `defer_fuel` support for multi-op chunk loops) matching
//!     scalar `ecs_for_query` `r01-t-fuel` row-for-row.
//!   - `!col.writable` triggers `r01-t-borrow-conflict` before mutating any column data.

const std = @import("std");
const platform = @import("../tsfg-platform.zig");
const bc = @import("../tsfg-bytecode.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const isa_dispatch = @import("../ecs/isa-dispatch.zig");
const storage = @import("../ecs/archetype-storage.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");

const VmInstance = interp.VmInstance;
const Op = bc.Op;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;
const EcsColKind = types.EcsColKind;
const EcsColSlice = types.EcsColSlice;
const EcsChunkContext = types.EcsChunkContext;

pub const SimdExecTier = enum(u8) {
    scalar = 0,
    sse2_v4 = 1,
    avx2_v8 = 2,
    wasm_simd128_v4 = 3,
    arm64_neon_v4 = 4,
};

pub inline fn activeSimdTier() SimdExecTier {
    if (comptime platform.IS_WASM) return .wasm_simd128_v4;
    if (comptime platform.IS_AARCH64) return .arm64_neon_v4;
    return if (isa_dispatch.activeIsa() == .avx2) .avx2_v8 else .sse2_v4;
}

pub const DivResult = struct {
    trapped: bool = false,
    first_trap_row: usize = 0,
};

pub const VcolBinOp = enum(u8) {
    add = 0,
    sub = 1,
    mul = 2,
    div = 3,
};

pub const DynamicColBindSpec = struct {
    comp_id: u32,
    writable: bool,
};

/// Zero-allocation stack binder exposing a `DynamicChunk`'s 16B-aligned SoA `DynamicColumn.field_buffers`
/// (and optional AoS `DynamicColumn.data` mirror) as an `EcsChunkContext` for VM `184..195` execution.
pub const DynamicChunkBinding = struct {
    pub const MAX_COLS = 16;
    pub const MAX_FIELDS = 16;

    cols: [MAX_COLS]EcsColSlice = undefined,
    offsets: [MAX_COLS][MAX_FIELDS]u32 = undefined,
    kinds: [MAX_COLS][MAX_FIELDS]EcsColKind = undefined,
    dyn_cols: [MAX_COLS]*storage.DynamicColumn = undefined,
    col_count: usize = 0,
    row_count: usize = 0,
    ctx: EcsChunkContext = .{ .cols = &.{}, .row_count = 0 },

    fn mapFieldKind(k: storage.ComponentFieldKind) !EcsColKind {
        return switch (k) {
            .f32 => .f32,
            .f64 => .f64,
            .i32 => .i32,
            .u32 => .u32,
            .i64 => .i64,
            .u64 => .u64,
            .bool => .bool,
            .i8 => .i8,
            .u8 => .u8,
            .i16 => .i16,
            .u16 => .u16,
            .fixed_blob => error.FieldTypeMismatch,
        };
    }

    pub fn bind(
        self: *DynamicChunkBinding,
        chunk: *storage.DynamicChunk,
        specs: []const DynamicColBindSpec,
        sync_aos_on_write: bool,
    ) !*const EcsChunkContext {
        if (specs.len > MAX_COLS) return error.InvalidSystemKernel;
        self.col_count = specs.len;
        self.row_count = chunk.len;
        for (specs, 0..) |sp, ci| {
            const dcol = chunk.findColumn(sp.comp_id) orelse return error.ComponentMissing;
            self.dyn_cols[ci] = dcol;
            const nf = @min(dcol.field_specs.len, MAX_FIELDS);
            const nsoa = @min(dcol.field_buffers.len, nf);
            for (0..nf) |fi| {
                self.offsets[ci][fi] = @intCast(dcol.field_specs[fi].offset);
                self.kinds[ci][fi] = try mapFieldKind(dcol.field_specs[fi].kind);
            }
            self.cols[ci] = .{
                .ptr = dcol.data.ptr,
                .stride = dcol.stride,
                .row_count = chunk.len,
                .writable = sp.writable,
                .field_offsets = self.offsets[ci][0..nf],
                .field_kinds = self.kinds[ci][0..nf],
                .soa_field_buffers = dcol.field_buffers[0..nsoa],
                .sync_aos_on_write = sync_aos_on_write,
            };
        }
        self.ctx = .{
            .cols = self.cols[0..self.col_count],
            .row_count = chunk.len,
        };
        return &self.ctx;
    }

    pub fn syncAllWrittenToPacked(self: *const DynamicChunkBinding) void {
        for (0..self.col_count) |ci| {
            if (self.cols[ci].writable) {
                self.dyn_cols[ci].syncAllToPacked(self.row_count);
            }
        }
    }
};

// ============================================================================
// Low-level Unaligned / 16B-Aligned Load/Store & Strict Canonical NaN Helpers
// ============================================================================
inline fn readF32At(ptr: [*]const u8, byte_off: usize) f32 {
    return @bitCast(std.mem.readInt(u32, ptr[byte_off..][0..4], .little));
}

inline fn writeF32BitsAt(ptr: [*]u8, byte_off: usize, bits: u32) void {
    std.mem.writeInt(u32, ptr[byte_off..][0..4], bits, .little);
}

inline fn readF64At(ptr: [*]const u8, byte_off: usize) f64 {
    return @bitCast(std.mem.readInt(u64, ptr[byte_off..][0..8], .little));
}

inline fn writeF64BitsAt(ptr: [*]u8, byte_off: usize, bits: u64) void {
    std.mem.writeInt(u64, ptr[byte_off..][0..8], bits, .little);
}

inline fn readI32At(ptr: [*]const u8, byte_off: usize) i32 {
    return std.mem.readInt(i32, ptr[byte_off..][0..4], .little);
}

inline fn writeI32At(ptr: [*]u8, byte_off: usize, v: i32) void {
    std.mem.writeInt(i32, ptr[byte_off..][0..4], v, .little);
}

inline fn loadVec(comptime T: type, comptime N: comptime_int, base: [*]const u8, elem_idx: usize) @Vector(N, T) {
    const p: *align(1) const [N]T = @ptrCast(base + elem_idx * @sizeOf(T));
    return @as(@Vector(N, T), p.*);
}

inline fn storeVec(comptime T: type, comptime N: comptime_int, base: [*]u8, elem_idx: usize, v: @Vector(N, T)) void {
    const p: *align(1) [N]T = @ptrCast(base + elem_idx * @sizeOf(T));
    p.* = @as([N]T, v);
}

inline fn canonVecF32(comptime N: comptime_int, v: @Vector(N, f32)) @Vector(N, f32) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(N, f32) = @splat(@as(f32, @bitCast(@as(u32, types.CANON_NAN_F32))));
        return @select(f32, is_nan, qnan, v);
    }
    return v;
}

inline fn canonVecF64(comptime N: comptime_int, v: @Vector(N, f64)) @Vector(N, f64) {
    @setFloatMode(.strict);
    const is_nan = v != v;
    if (@reduce(.Or, is_nan)) {
        @branchHint(.cold);
        const qnan: @Vector(N, f64) = @splat(@as(f64, @bitCast(@as(u64, types.CANON_NAN_F64))));
        return @select(f64, is_nan, qnan, v);
    }
    return v;
}

// ============================================================================
// Scalar Strict IEEE-754 Reference Kernels (Handles Contiguous + Strided AoS)
// ============================================================================
pub fn runF32BinScalar(
    dst_ptr: [*]u8,
    dst_stride: usize,
    a_ptr: [*]const u8,
    a_stride: usize,
    b_ptr: [*]const u8,
    b_stride: usize,
    n: usize,
    op: VcolBinOp,
    has_scalar: bool,
    scalar_b: f32,
) void {
    @setFloatMode(.strict);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const av = readF32At(a_ptr, i * a_stride);
        const bv = if (has_scalar) scalar_b else readF32At(b_ptr, i * b_stride);
        const bits: u32 = switch (op) {
            .add => numeric_ops.strictAddF32(av, bv),
            .sub => numeric_ops.strictSubF32(av, bv),
            .mul => numeric_ops.strictMulF32(av, bv),
            .div => numeric_ops.strictDivF32(av, bv),
        };
        writeF32BitsAt(dst_ptr, i * dst_stride, bits);
    }
}

pub fn runF32MulAddScalar(
    dst_ptr: [*]u8,
    dst_stride: usize,
    a_ptr: [*]const u8,
    a_stride: usize,
    b_ptr: [*]const u8,
    b_stride: usize,
    n: usize,
) void {
    @setFloatMode(.strict);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const dv = readF32At(dst_ptr, i * dst_stride);
        const av = readF32At(a_ptr, i * a_stride);
        const bv = readF32At(b_ptr, i * b_stride);
        const prod: f32 = @bitCast(numeric_ops.strictMulF32(av, bv));
        const res = numeric_ops.strictAddF32(dv, prod);
        writeF32BitsAt(dst_ptr, i * dst_stride, res);
    }
}

pub fn runF32ScaleAddScalar(
    dst_ptr: [*]u8,
    dst_stride: usize,
    a_ptr: [*]const u8,
    a_stride: usize,
    b_ptr: [*]const u8,
    b_stride: usize,
    n: usize,
    scale: f32,
) void {
    @setFloatMode(.strict);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const av = readF32At(a_ptr, i * a_stride);
        const bv = readF32At(b_ptr, i * b_stride);
        const prod: f32 = @bitCast(numeric_ops.strictMulF32(bv, scale));
        const res = numeric_ops.strictAddF32(av, prod);
        writeF32BitsAt(dst_ptr, i * dst_stride, res);
    }
}

pub fn runI32BinScalar(
    dst_ptr: [*]u8,
    dst_stride: usize,
    a_ptr: [*]const u8,
    a_stride: usize,
    b_ptr: [*]const u8,
    b_stride: usize,
    n: usize,
    op: VcolBinOp,
    has_scalar: bool,
    scalar_b: i32,
) void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const av = readI32At(a_ptr, i * a_stride);
        const bv = if (has_scalar) scalar_b else readI32At(b_ptr, i * b_stride);
        const res: i32 = switch (op) {
            .add => av +% bv,
            .sub => av -% bv,
            .mul => av *% bv,
            .div => unreachable,
        };
        writeI32At(dst_ptr, i * dst_stride, res);
    }
}

pub fn runI32DivScalar(
    dst_ptr: [*]u8,
    dst_stride: usize,
    a_ptr: [*]const u8,
    a_stride: usize,
    b_ptr: [*]const u8,
    b_stride: usize,
    n: usize,
    has_scalar: bool,
    scalar_b: i32,
) DivResult {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const av = readI32At(a_ptr, i * a_stride);
        const bv = if (has_scalar) scalar_b else readI32At(b_ptr, i * b_stride);
        if (bv == 0) {
            return .{ .trapped = true, .first_trap_row = i };
        }
        const q: i32 = if (av == std.math.minInt(i32) and bv == -1) std.math.minInt(i32) else @divTrunc(av, bv);
        writeI32At(dst_ptr, i * dst_stride, q);
    }
    return .{};
}

pub fn runF64AddScalar(
    dst_ptr: [*]u8,
    dst_stride: usize,
    a_ptr: [*]const u8,
    a_stride: usize,
    b_ptr: [*]const u8,
    b_stride: usize,
    n: usize,
    has_scalar: bool,
    scalar_b: f64,
) void {
    @setFloatMode(.strict);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const av = readF64At(a_ptr, i * a_stride);
        const bv = if (has_scalar) scalar_b else readF64At(b_ptr, i * b_stride);
        writeF64BitsAt(dst_ptr, i * dst_stride, numeric_ops.strictAddF64(av, bv));
    }
}

// ============================================================================
// Dual-ISA Zero-FMA Contiguous SoA Vector Kernels:
//   - `V2Kernels`   = `SimdKernels(4, 2)` (4-wide f32/i32, 2-wide f64 SSE2/NEON baseline)
//   - `Avx2Kernels` = `SimdKernels(8, 4)` (8-wide f32/i32, 4-wide f64 AVX2, strict zero-FMA)
// ============================================================================
fn SimdKernels(comptime W32: comptime_int, comptime W64: comptime_int) type {
    return struct {
        const VF32 = @Vector(W32, f32);
        const VI32 = @Vector(W32, i32);
        const VF64 = @Vector(W64, f64);

        pub noinline fn runF32Bin(
            dst_ptr: [*]u8,
            a_ptr: [*]const u8,
            b_ptr: [*]const u8,
            n: usize,
            op: VcolBinOp,
            has_scalar: bool,
            scalar_b: f32,
        ) void {
            @setFloatMode(.strict);
            const sb_v: VF32 = @splat(scalar_b);
            var i: usize = 0;
            while (i + W32 <= n) : (i += W32) {
                const av = loadVec(f32, W32, a_ptr, i);
                const bv = if (has_scalar) sb_v else loadVec(f32, W32, b_ptr, i);
                const raw: VF32 = switch (op) {
                    .add => av + bv,
                    .sub => av - bv,
                    .mul => av * bv,
                    .div => av / bv,
                };
                storeVec(f32, W32, dst_ptr, i, canonVecF32(W32, raw));
            }
            if (W32 == 8 and i + 4 <= n) {
                const sb4: @Vector(4, f32) = @splat(scalar_b);
                const av = loadVec(f32, 4, a_ptr, i);
                const bv = if (has_scalar) sb4 else loadVec(f32, 4, b_ptr, i);
                const raw: @Vector(4, f32) = switch (op) {
                    .add => av + bv,
                    .sub => av - bv,
                    .mul => av * bv,
                    .div => av / bv,
                };
                storeVec(f32, 4, dst_ptr, i, canonVecF32(4, raw));
                i += 4;
            }
            if (i < n) {
                runF32BinScalar(dst_ptr + i * 4, 4, a_ptr + i * 4, 4, b_ptr + i * 4, 4, n - i, op, has_scalar, scalar_b);
            }
        }

        pub noinline fn runF32MulAdd(
            dst_ptr: [*]u8,
            a_ptr: [*]const u8,
            b_ptr: [*]const u8,
            n: usize,
        ) void {
            @setFloatMode(.strict);
            var i: usize = 0;
            while (i + W32 <= n) : (i += W32) {
                const dv = loadVec(f32, W32, dst_ptr, i);
                const av = loadVec(f32, W32, a_ptr, i);
                const bv = loadVec(f32, W32, b_ptr, i);
                // Strictly two-step IEEE-754 multiply rounding THEN add rounding (ZERO FMA!)
                const prod: VF32 = av * bv;
                const res: VF32 = canonVecF32(W32, dv + prod);
                storeVec(f32, W32, dst_ptr, i, res);
            }
            if (W32 == 8 and i + 4 <= n) {
                const dv = loadVec(f32, 4, dst_ptr, i);
                const av = loadVec(f32, 4, a_ptr, i);
                const bv = loadVec(f32, 4, b_ptr, i);
                const prod: @Vector(4, f32) = av * bv;
                const res = canonVecF32(4, dv + prod);
                storeVec(f32, 4, dst_ptr, i, res);
                i += 4;
            }
            if (i < n) {
                runF32MulAddScalar(dst_ptr + i * 4, 4, a_ptr + i * 4, 4, b_ptr + i * 4, 4, n - i);
            }
        }

        pub noinline fn runF32ScaleAdd(
            dst_ptr: [*]u8,
            a_ptr: [*]const u8,
            b_ptr: [*]const u8,
            n: usize,
            scale: f32,
        ) void {
            @setFloatMode(.strict);
            const sv: VF32 = @splat(scale);
            var i: usize = 0;
            while (i + W32 <= n) : (i += W32) {
                const av = loadVec(f32, W32, a_ptr, i);
                const bv = loadVec(f32, W32, b_ptr, i);
                // Strictly two-step IEEE-754 multiply rounding THEN add rounding (ZERO FMA!)
                const prod: VF32 = bv * sv;
                const res: VF32 = canonVecF32(W32, av + prod);
                storeVec(f32, W32, dst_ptr, i, res);
            }
            if (W32 == 8 and i + 4 <= n) {
                const sv4: @Vector(4, f32) = @splat(scale);
                const av = loadVec(f32, 4, a_ptr, i);
                const bv = loadVec(f32, 4, b_ptr, i);
                const prod: @Vector(4, f32) = bv * sv4;
                const res = canonVecF32(4, av + prod);
                storeVec(f32, 4, dst_ptr, i, res);
                i += 4;
            }
            if (i < n) {
                runF32ScaleAddScalar(dst_ptr + i * 4, 4, a_ptr + i * 4, 4, b_ptr + i * 4, 4, n - i, scale);
            }
        }

        pub noinline fn runI32Bin(
            dst_ptr: [*]u8,
            a_ptr: [*]const u8,
            b_ptr: [*]const u8,
            n: usize,
            op: VcolBinOp,
            has_scalar: bool,
            scalar_b: i32,
        ) void {
            const sb_v: VI32 = @splat(scalar_b);
            var i: usize = 0;
            while (i + W32 <= n) : (i += W32) {
                const av = loadVec(i32, W32, a_ptr, i);
                const bv = if (has_scalar) sb_v else loadVec(i32, W32, b_ptr, i);
                const res: VI32 = switch (op) {
                    .add => av +% bv,
                    .sub => av -% bv,
                    .mul => av *% bv,
                    .div => unreachable,
                };
                storeVec(i32, W32, dst_ptr, i, res);
            }
            if (W32 == 8 and i + 4 <= n) {
                const sb4: @Vector(4, i32) = @splat(scalar_b);
                const av = loadVec(i32, 4, a_ptr, i);
                const bv = if (has_scalar) sb4 else loadVec(i32, 4, b_ptr, i);
                const res: @Vector(4, i32) = switch (op) {
                    .add => av +% bv,
                    .sub => av -% bv,
                    .mul => av *% bv,
                    .div => unreachable,
                };
                storeVec(i32, 4, dst_ptr, i, res);
                i += 4;
            }
            if (i < n) {
                runI32BinScalar(dst_ptr + i * 4, 4, a_ptr + i * 4, 4, b_ptr + i * 4, 4, n - i, op, has_scalar, scalar_b);
            }
        }

        pub noinline fn runI32Div(
            dst_ptr: [*]u8,
            a_ptr: [*]const u8,
            b_ptr: [*]const u8,
            n: usize,
            has_scalar: bool,
            scalar_b: i32,
        ) DivResult {
            const zero_v: VI32 = @splat(0);
            const min_v: VI32 = @splat(std.math.minInt(i32));
            const neg1_v: VI32 = @splat(-1);
            const sb_v: VI32 = @splat(scalar_b);
            var i: usize = 0;
            while (i + W32 <= n) : (i += W32) {
                const av = loadVec(i32, W32, a_ptr, i);
                const bv = if (has_scalar) sb_v else loadVec(i32, W32, b_ptr, i);
                const bad = (bv == zero_v) | ((av == min_v) & (bv == neg1_v));
                if (@reduce(.Or, bad)) {
                    @branchHint(.cold);
                    for (0..W32) |lane| {
                        const row = i + lane;
                        const a_s = readI32At(a_ptr, row * 4);
                        const b_s = if (has_scalar) scalar_b else readI32At(b_ptr, row * 4);
                        if (b_s == 0) {
                            return .{ .trapped = true, .first_trap_row = row };
                        }
                        const q: i32 = if (a_s == std.math.minInt(i32) and b_s == -1) std.math.minInt(i32) else @divTrunc(a_s, b_s);
                        writeI32At(dst_ptr, row * 4, q);
                    }
                    continue;
                }
                storeVec(i32, W32, dst_ptr, i, @divTrunc(av, bv));
            }
            if (i < n) {
                const tail = runI32DivScalar(dst_ptr + i * 4, 4, a_ptr + i * 4, 4, b_ptr + i * 4, 4, n - i, has_scalar, scalar_b);
                if (tail.trapped) return .{ .trapped = true, .first_trap_row = i + tail.first_trap_row };
            }
            return .{};
        }

        pub noinline fn runF64Add(
            dst_ptr: [*]u8,
            a_ptr: [*]const u8,
            b_ptr: [*]const u8,
            n: usize,
            has_scalar: bool,
            scalar_b: f64,
        ) void {
            @setFloatMode(.strict);
            const sb_v: VF64 = @splat(scalar_b);
            var i: usize = 0;
            while (i + W64 <= n) : (i += W64) {
                const av = loadVec(f64, W64, a_ptr, i);
                const bv = if (has_scalar) sb_v else loadVec(f64, W64, b_ptr, i);
                storeVec(f64, W64, dst_ptr, i, canonVecF64(W64, av + bv));
            }
            if (W64 == 4 and i + 2 <= n) {
                const sb2: @Vector(2, f64) = @splat(scalar_b);
                const av = loadVec(f64, 2, a_ptr, i);
                const bv = if (has_scalar) sb2 else loadVec(f64, 2, b_ptr, i);
                storeVec(f64, 2, dst_ptr, i, canonVecF64(2, av + bv));
                i += 2;
            }
            if (i < n) {
                runF64AddScalar(dst_ptr + i * 8, 8, a_ptr + i * 8, 8, b_ptr + i * 8, 8, n - i, has_scalar, scalar_b);
            }
        }
    };
}

const V2Kernels = SimdKernels(4, 2);
const USE_SINGLE_128BIT_SIMD = platform.IS_WASM or platform.IS_AARCH64;
const Avx2Kernels = if (USE_SINGLE_128BIT_SIMD) V2Kernels else SimdKernels(8, 4);

const F32BinFn = *const fn ([*]u8, [*]const u8, [*]const u8, usize, VcolBinOp, bool, f32) void;
const F32MulAddFn = *const fn ([*]u8, [*]const u8, [*]const u8, usize) void;
const F32ScaleAddFn = *const fn ([*]u8, [*]const u8, [*]const u8, usize, f32) void;
const I32BinFn = *const fn ([*]u8, [*]const u8, [*]const u8, usize, VcolBinOp, bool, i32) void;
const I32DivFn = *const fn ([*]u8, [*]const u8, [*]const u8, usize, bool, i32) DivResult;
const F64AddFn = *const fn ([*]u8, [*]const u8, [*]const u8, usize, bool, f64) void;

const PAIR_F32_BIN = isa_dispatch.DualIsaKernelPair(F32BinFn){ .v2 = &V2Kernels.runF32Bin, .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Kernels.runF32Bin, .neon = &V2Kernels.runF32Bin };
const PAIR_F32_MUL_ADD = isa_dispatch.DualIsaKernelPair(F32MulAddFn){ .v2 = &V2Kernels.runF32MulAdd, .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Kernels.runF32MulAdd, .neon = &V2Kernels.runF32MulAdd };
const PAIR_F32_SCALE_ADD = isa_dispatch.DualIsaKernelPair(F32ScaleAddFn){ .v2 = &V2Kernels.runF32ScaleAdd, .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Kernels.runF32ScaleAdd, .neon = &V2Kernels.runF32ScaleAdd };
const PAIR_I32_BIN = isa_dispatch.DualIsaKernelPair(I32BinFn){ .v2 = &V2Kernels.runI32Bin, .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Kernels.runI32Bin, .neon = &V2Kernels.runI32Bin };
const PAIR_I32_DIV = isa_dispatch.DualIsaKernelPair(I32DivFn){ .v2 = &V2Kernels.runI32Div, .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Kernels.runI32Div, .neon = &V2Kernels.runI32Div };
const PAIR_F64_ADD = isa_dispatch.DualIsaKernelPair(F64AddFn){ .v2 = &V2Kernels.runF64Add, .avx2 = if (USE_SINGLE_128BIT_SIMD) null else &Avx2Kernels.runF64Add, .neon = &V2Kernels.runF64Add };

// ============================================================================
// Column Resolution, Aliasing Check, and AoS Synchronization
// ============================================================================
const ResolvedField = struct {
    ptr: [*]u8,
    stride: usize,
    is_contiguous: bool,
    aos_ptr: ?[*]u8 = null,
    aos_stride: usize = 0,
    aos_field_off: usize = 0,
};

inline fn expectedFieldKind(op_e: Op) EcsColKind {
    return switch (op_e) {
        .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32 => .f32,
        .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32 => .i32,
        .vcol_add_f64 => .f64,
        else => unreachable,
    };
}

inline fn resolveColField(
    col: EcsColSlice,
    field_idx: usize,
    expected_kind: EcsColKind,
    count: usize,
) ?ResolvedField {
    const elem_size: usize = if (expected_kind == .f64) 8 else 4;
    if (count > col.row_count) return null;
    if (col.field_kinds.len > 0) {
        if (field_idx >= col.field_kinds.len or col.field_kinds[field_idx] != expected_kind) return null;
    }
    const field_off: usize = if (field_idx < col.field_offsets.len) col.field_offsets[field_idx] else field_idx * elem_size;
    if (field_idx < col.soa_field_buffers.len) {
        const fb = col.soa_field_buffers[field_idx];
        if (count * elem_size > fb.len) return null;
        return .{
            .ptr = fb.ptr,
            .stride = elem_size,
            .is_contiguous = true,
            .aos_ptr = if (col.sync_aos_on_write and field_off + elem_size <= col.stride) col.ptr else null,
            .aos_stride = col.stride,
            .aos_field_off = field_off,
        };
    }
    if (field_off + elem_size > col.stride) return null;
    return .{
        .ptr = col.ptr + field_off,
        .stride = col.stride,
        .is_contiguous = (col.stride == elem_size),
    };
}

inline fn hasPartialOverlap(dst_ptr: [*]const u8, src_ptr: [*]const u8, byte_len: usize) bool {
    const d0 = @intFromPtr(dst_ptr);
    const s0 = @intFromPtr(src_ptr);
    if (d0 == s0 or byte_len == 0) return false;
    const d1 = d0 +| byte_len;
    const s1 = s0 +| byte_len;
    return (d0 < s1) and (s0 < d1);
}

fn syncSoaFieldToAos(dst_f: ResolvedField, rows: usize, elem_size: usize) void {
    const aos = dst_f.aos_ptr orelse return;
    var r: usize = 0;
    while (r < rows) : (r += 1) {
        const src_off = r * elem_size;
        const dst_off = r * dst_f.aos_stride + dst_f.aos_field_off;
        @memcpy(aos[dst_off..][0..elem_size], dst_f.ptr[src_off..][0..elem_size]);
    }
}

/// Direct tier-selectable kernel execution (used by `execSimdOp` with `activeSimdTier()` AND
/// by `tests-simd.zig` to verify bit-exact parity across Scalar, SSE2/NEON/Wasm SIMD128 4-wide, and AVX2 8-wide).
pub fn dispatchVcolKernel(
    op_e: Op,
    tier: SimdExecTier,
    dst_f: ResolvedField,
    a_f: ResolvedField,
    b_f: ResolvedField,
    exec_rows: usize,
    has_scalar: bool,
    scalar_f32: f32,
    scalar_i32: i32,
    scalar_f64: f64,
) DivResult {
    if (exec_rows == 0) return .{};
    const elem_size: usize = if (op_e == .vcol_add_f64) 8 else 4;
    const byte_len = exec_rows * elem_size;
    const all_contig = dst_f.is_contiguous and a_f.is_contiguous and (has_scalar or b_f.is_contiguous);
    const aliased = all_contig and (hasPartialOverlap(dst_f.ptr, a_f.ptr, byte_len) or
        (!has_scalar and hasPartialOverlap(dst_f.ptr, b_f.ptr, byte_len)));
    const min_vec: usize = if (op_e == .vcol_add_f64) 2 else 4;
    const use_vec = (tier != .scalar) and all_contig and !aliased and (exec_rows >= min_vec);

    if (!use_vec) {
        switch (op_e) {
            .vcol_add_f32 => runF32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .add, has_scalar, scalar_f32),
            .vcol_sub_f32 => runF32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .sub, has_scalar, scalar_f32),
            .vcol_mul_f32 => runF32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .mul, has_scalar, scalar_f32),
            .vcol_div_f32 => runF32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .div, has_scalar, scalar_f32),
            .vcol_mul_add_f32 => runF32MulAddScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows),
            .vcol_scale_add_f32 => runF32ScaleAddScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, scalar_f32),
            .vcol_add_i32 => runI32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .add, has_scalar, scalar_i32),
            .vcol_sub_i32 => runI32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .sub, has_scalar, scalar_i32),
            .vcol_mul_i32 => runI32BinScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, .mul, has_scalar, scalar_i32),
            .vcol_div_i32 => return runI32DivScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, has_scalar, scalar_i32),
            .vcol_add_f64 => runF64AddScalar(dst_f.ptr, dst_f.stride, a_f.ptr, a_f.stride, b_f.ptr, b_f.stride, exec_rows, has_scalar, scalar_f64),
            else => unreachable,
        }
        return .{};
    }

    if (comptime USE_SINGLE_128BIT_SIMD) {
        switch (op_e) {
            .vcol_add_f32 => V2Kernels.runF32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .add, has_scalar, scalar_f32),
            .vcol_sub_f32 => V2Kernels.runF32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .sub, has_scalar, scalar_f32),
            .vcol_mul_f32 => V2Kernels.runF32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .mul, has_scalar, scalar_f32),
            .vcol_div_f32 => V2Kernels.runF32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .div, has_scalar, scalar_f32),
            .vcol_mul_add_f32 => V2Kernels.runF32MulAdd(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows),
            .vcol_scale_add_f32 => V2Kernels.runF32ScaleAdd(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, scalar_f32),
            .vcol_add_i32 => V2Kernels.runI32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .add, has_scalar, scalar_i32),
            .vcol_sub_i32 => V2Kernels.runI32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .sub, has_scalar, scalar_i32),
            .vcol_mul_i32 => V2Kernels.runI32Bin(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .mul, has_scalar, scalar_i32),
            .vcol_div_i32 => return V2Kernels.runI32Div(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, has_scalar, scalar_i32),
            .vcol_add_f64 => V2Kernels.runF64Add(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, has_scalar, scalar_f64),
            else => unreachable,
        }
        return .{};
    }

    const isa_tier: isa_dispatch.IsaTier = switch (tier) {
        .avx2_v8 => .avx2,
        .arm64_neon_v4 => .arm64_neon,
        .wasm_simd128_v4 => .wasm_simd128,
        .scalar, .sse2_v4 => .x86_64_v2,
    };
    switch (op_e) {
        .vcol_add_f32 => PAIR_F32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .add, has_scalar, scalar_f32),
        .vcol_sub_f32 => PAIR_F32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .sub, has_scalar, scalar_f32),
        .vcol_mul_f32 => PAIR_F32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .mul, has_scalar, scalar_f32),
        .vcol_div_f32 => PAIR_F32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .div, has_scalar, scalar_f32),
        .vcol_mul_add_f32 => PAIR_F32_MUL_ADD.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows),
        .vcol_scale_add_f32 => PAIR_F32_SCALE_ADD.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, scalar_f32),
        .vcol_add_i32 => PAIR_I32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .add, has_scalar, scalar_i32),
        .vcol_sub_i32 => PAIR_I32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .sub, has_scalar, scalar_i32),
        .vcol_mul_i32 => PAIR_I32_BIN.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, .mul, has_scalar, scalar_i32),
        .vcol_div_i32 => return PAIR_I32_DIV.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, has_scalar, scalar_i32),
        .vcol_add_f64 => PAIR_F64_ADD.selectForIsa(isa_tier)(dst_f.ptr, a_f.ptr, b_f.ptr, exec_rows, has_scalar, scalar_f64),
        else => unreachable,
    }
    return .{};
}

/// Public test hook to execute a single `vcol_*` op against an `EcsChunkContext` at an explicit tier.
pub fn execVcolDirectForTest(
    op_e: Op,
    tier: SimdExecTier,
    chunk: *const EcsChunkContext,
    dst_col_idx: usize,
    dst_field_idx: usize,
    a_col_idx: usize,
    a_field_idx: usize,
    b_col_idx: usize,
    b_field_idx: usize,
    has_scalar: bool,
    scalar_f32: f32,
    scalar_i32: i32,
    scalar_f64: f64,
) !DivResult {
    const count = chunk.rowCount();
    const kind = expectedFieldKind(op_e);
    const elem_size: usize = if (kind == .f64) 8 else 4;
    const is_scale_add = (op_e == .vcol_scale_add_f32);
    const b_is_col = is_scale_add or !has_scalar;
    if (dst_col_idx >= chunk.cols.len or a_col_idx >= chunk.cols.len or (b_is_col and b_col_idx >= chunk.cols.len)) {
        return error.Bounds;
    }
    if (!chunk.cols[dst_col_idx].writable) return error.BorrowConflict;
    const dst_f = resolveColField(chunk.cols[dst_col_idx], dst_field_idx, kind, count) orelse return error.Bounds;
    const a_f = resolveColField(chunk.cols[a_col_idx], a_field_idx, kind, count) orelse return error.Bounds;
    const b_f = if (b_is_col)
        (resolveColField(chunk.cols[b_col_idx], b_field_idx, kind, count) orelse return error.Bounds)
    else
        a_f;
    const div_res = dispatchVcolKernel(
        op_e,
        tier,
        dst_f,
        a_f,
        b_f,
        count,
        if (is_scale_add) false else has_scalar,
        scalar_f32,
        scalar_i32,
        scalar_f64,
    );
    const written = if (div_res.trapped) div_res.first_trap_row else count;
    if (written > 0) syncSoaFieldToAos(dst_f, written, elem_size);
    return div_res;
}

/// Fast-path non-trapping execution of `vcol_*` (`185..195`) directly from `dispatch-fast.zig`
/// without dropping out to `STATE_SLOW_OP`. Returns `false` (mutating ZERO state) on any out-of-bounds,
/// borrow conflict, divide-by-zero, or fuel exhaustion so `STATE_SLOW_OP` handles exact trap reporting.
pub fn tryExecVcolFast(
    self: *VmInstance,
    cur_func: *const bc.VerifiedFunction,
    scalars: [*]const u64,
    tags: [*]const types.ValTag,
    ins: predecode.PredecodedInst,
    op_e: Op,
    fuel_rem_ptr: *u64,
) bool {
    const chunk_idx_i: i32 = @bitCast(@as(u32, @truncate(scalars[ins.a])));
    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) return false;
    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
    const count = chunk.rowCount();

    const dst_col_idx = bc.unpackVcolDstCol(ins.dst);
    const dst_field_idx = bc.unpackVcolDstField(ins.dst);
    const defer_fuel = bc.unpackVcolDeferFuel(ins.dst);
    const a_col_idx = bc.unpackVcolACol(ins.imm32);
    const a_field_idx = bc.unpackVcolAField(ins.imm32);
    const b_col_idx = bc.unpackVcolBCol(ins.imm32);
    const b_field_idx = bc.unpackVcolBField(ins.imm32);
    const is_scale_add = (op_e == .vcol_scale_add_f32);
    const has_scalar_reg = (ins.b != 0xFFFF);
    const b_is_col = is_scale_add or !has_scalar_reg;

    if (dst_col_idx >= chunk.cols.len or a_col_idx >= chunk.cols.len or (b_is_col and b_col_idx >= chunk.cols.len)) {
        return false;
    }

    const kind = expectedFieldKind(op_e);
    const elem_size: usize = if (kind == .f64) 8 else 4;
    const dst_col = chunk.cols[dst_col_idx];
    const dst_f = resolveColField(dst_col, dst_field_idx, kind, count) orelse return false;
    const a_f = resolveColField(chunk.cols[a_col_idx], a_field_idx, kind, count) orelse return false;
    const b_f = if (b_is_col)
        (resolveColField(chunk.cols[b_col_idx], b_field_idx, kind, count) orelse return false)
    else
        a_f;

    const needed_fuel: u64 = @as(u64, count) + 1;
    if (fuel_rem_ptr.* < needed_fuel) return false;

    if (count > 0) {
        if (!dst_col.writable) return false;

        const scalar_f32: f32 = if (has_scalar_reg and kind == .f32) @bitCast(@as(u32, @truncate(scalars[ins.b]))) else 0.0;
        const scalar_i32: i32 = if (has_scalar_reg and kind == .i32) @bitCast(@as(u32, @truncate(scalars[ins.b]))) else 0;
        const scalar_f64: f64 = if (has_scalar_reg and kind == .f64) blk: {
            const entry_tags = cur_func.predecoded.entry_tags;
            const is_ss = cur_func.predecoded.is_static_scalar;
            if (tags[ins.b] == .f64 or (ins.b < entry_tags.len and is_ss.isSet(ins.b) and entry_tags[ins.b] == .f64)) {
                break :blk @bitCast(scalars[ins.b]);
            }
            break :blk dispatch_fast.helpersForSuper.rF64(@constCast(scalars), @constCast(tags), ins.b);
        } else 0.0;

        if (op_e == .vcol_div_i32) {
            if (has_scalar_reg) {
                if (scalar_i32 == 0) return false;
            } else {
                var r: usize = 0;
                while (r < count) : (r += 1) {
                    if (readI32At(b_f.ptr, r * b_f.stride) == 0) return false;
                }
            }
        }

        const div_res = dispatchVcolKernel(
            op_e,
            activeSimdTier(),
            dst_f,
            a_f,
            b_f,
            count,
            if (is_scale_add) false else has_scalar_reg,
            scalar_f32,
            scalar_i32,
            scalar_f64,
        );
        if (div_res.trapped) return false;
        syncSoaFieldToAos(dst_f, count, elem_size);
    }

    if (!defer_fuel) {
        fuel_rem_ptr.* -= needed_fuel;
    }
    return true;
}

/// Unified VM dispatcher for Phase 5 S10 opcodes `184..195` (`ecs_chunk_len` and `vcol_*`).
pub fn execSimdOp(
    self: *VmInstance,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    const chunk_idx_i = frame.readI32(ins.a);
    if (chunk_idx_i < 0 or @as(usize, @intCast(chunk_idx_i)) >= self.ecs_chunks.items.len) {
        self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r10-ecs");
        return .{ .ret = TypedVal.undef() };
    }
    const chunk = self.ecs_chunks.items[@intCast(chunk_idx_i)];
    const count = chunk.rowCount();

    if (op_e == .ecs_chunk_len) {
        if (count > std.math.maxInt(i32)) {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return .{ .ret = TypedVal.undef() };
        }
        frame.writeI32(ins.dst, @intCast(count));
        return .next;
    }

    const dst_col_idx = bc.unpackVcolDstCol(ins.dst);
    const dst_field_idx = bc.unpackVcolDstField(ins.dst);
    const defer_fuel = bc.unpackVcolDeferFuel(ins.dst);
    const a_col_idx = bc.unpackVcolACol(ins.imm32);
    const a_field_idx = bc.unpackVcolAField(ins.imm32);
    const b_col_idx = bc.unpackVcolBCol(ins.imm32);
    const b_field_idx = bc.unpackVcolBField(ins.imm32);
    const is_scale_add = (op_e == .vcol_scale_add_f32);
    const has_scalar_reg = (ins.b != 0xFFFF);
    const b_is_col = is_scale_add or !has_scalar_reg;

    if (dst_col_idx >= chunk.cols.len or a_col_idx >= chunk.cols.len or (b_is_col and b_col_idx >= chunk.cols.len)) {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return .{ .ret = TypedVal.undef() };
    }

    const kind = expectedFieldKind(op_e);
    const elem_size: usize = if (kind == .f64) 8 else 4;
    const dst_col = chunk.cols[dst_col_idx];
    const dst_f = resolveColField(dst_col, dst_field_idx, kind, count) orelse {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return .{ .ret = TypedVal.undef() };
    };
    const a_f = resolveColField(chunk.cols[a_col_idx], a_field_idx, kind, count) orelse {
        self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
        return .{ .ret = TypedVal.undef() };
    };
    const b_f = if (b_is_col)
        (resolveColField(chunk.cols[b_col_idx], b_field_idx, kind, count) orelse {
            self.trapAt(tctx, 0, 1, "r01-t-bounds", "r10-ecs");
            return .{ .ret = TypedVal.undef() };
        })
    else
        a_f;

    // Exact N + 1 Semantic Fuel accounting matching scalar `ecs_for_query` header metering.
    const needed_fuel: u64 = @as(u64, count) + 1;
    const fuel_exhausted = self.fuel < needed_fuel;
    const exec_rows: usize = if (fuel_exhausted) @intCast(@min(@as(u64, count), self.fuel)) else count;

    if (exec_rows > 0) {
        if (!dst_col.writable) {
            if (self.fuel > 0) {
                self.fuel -= 1;
                self.fuel_consumed += 1;
                self.rt.total_fuel_consumed +|= 1;
            }
            self.trapAt(tctx, 0, 1, "r01-t-borrow-conflict", "r10-ecs");
            return .{ .ret = TypedVal.undef() };
        }

        const scalar_f32: f32 = if (has_scalar_reg and kind == .f32) frame.readF32(ins.b) else 0.0;
        const scalar_i32: i32 = if (has_scalar_reg and kind == .i32) frame.readI32(ins.b) else 0;
        const scalar_f64: f64 = if (has_scalar_reg and kind == .f64) frame.readF64(ins.b) else 0.0;

        const div_res = dispatchVcolKernel(
            op_e,
            activeSimdTier(),
            dst_f,
            a_f,
            b_f,
            exec_rows,
            if (is_scale_add) false else has_scalar_reg,
            scalar_f32,
            scalar_i32,
            scalar_f64,
        );

        if (div_res.trapped) {
            if (div_res.first_trap_row > 0) syncSoaFieldToAos(dst_f, div_res.first_trap_row, elem_size);
            if (!defer_fuel) {
                const consumed: u64 = @as(u64, div_res.first_trap_row) + 1;
                self.fuel -|= consumed;
                self.fuel_consumed += consumed;
                self.rt.total_fuel_consumed +|= consumed;
            }
            self.trapAt(tctx, 0, 1, "r01-t-divide-zero", "r01-division");
            return .{ .ret = TypedVal.undef() };
        }
        syncSoaFieldToAos(dst_f, exec_rows, elem_size);
    }

    if (!defer_fuel) {
        if (fuel_exhausted) {
            const consumed: u64 = @intCast(exec_rows);
            self.fuel -|= consumed;
            self.fuel_consumed += consumed;
            self.rt.total_fuel_consumed +|= consumed;
            self.trapAt(tctx, 0, 1, "r01-t-fuel", "r01-fuel");
            return .{ .ret = TypedVal.undef() };
        }
        self.fuel -= needed_fuel;
        self.fuel_consumed += needed_fuel;
        self.rt.total_fuel_consumed +|= needed_fuel;
    }

    return .next;
}
