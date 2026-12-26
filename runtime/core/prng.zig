// SPDX-License-Identifier: MIT
// Inline 16-byte value-plane deterministic PRNGs (`Pcg32` and `Xoroshiro128Plus`).
// Designed to embed directly inside `@component` rows for zero-overhead rollback snapshots.

const std = @import("std");

const PCG32_MULT: u64 = 6364136223846793005;
const XORO_DEFAULT_S0: u64 = 0x9E37_79B9_7F4A_7C15;
const XORO_DEFAULT_S1: u64 = 0xBF58_476D_1CE4_E5B9;

/// O'Neill PCG-XSH-RR-32 generator (16-byte `@value` state).
pub const Pcg32 = extern struct {
    state: u64,
    inc: u64,

    pub fn seed(init_state: u64, stream: u64) Pcg32 {
        var rng = Pcg32{
            .state = 0,
            .inc = (stream << 1) | 1,
        };
        _ = rng.nextU32();
        rng.state +%= init_state;
        _ = rng.nextU32();
        return rng;
    }

    pub fn nextU32(self: *Pcg32) u32 {
        const oldstate = self.state;
        self.state = oldstate *% PCG32_MULT +% self.inc;
        const xorshifted: u32 = @truncate(((oldstate >> 18) ^ oldstate) >> 27);
        const rot: u5 = @truncate(oldstate >> 59);
        return std.math.rotr(u32, xorshifted, rot);
    }

    pub fn nextBounded(self: *Pcg32, bound: u32) u32 {
        if (bound == 0) return 0;
        const threshold: u32 = (0 -% bound) % bound;
        while (true) {
            const r = self.nextU32();
            if (r >= threshold) return r % bound;
        }
    }
};

/// Blackman & Vigna `xoroshiro128+` 1.0 generator (16-byte `@value` state).
pub const Xoroshiro128Plus = extern struct {
    s0: u64,
    s1: u64,

    pub fn seed(s0_in: u64, s1_in: u64) Xoroshiro128Plus {
        if (s0_in == 0 and s1_in == 0) {
            return .{ .s0 = XORO_DEFAULT_S0, .s1 = XORO_DEFAULT_S1 };
        }
        return .{ .s0 = s0_in, .s1 = s1_in };
    }

    pub fn nextU64(self: *Xoroshiro128Plus) u64 {
        const s0 = self.s0;
        var s1 = self.s1;
        const result = s0 +% s1;
        s1 ^= s0;
        self.s0 = std.math.rotl(u64, s0, 24) ^ s1 ^ (s1 << 16);
        self.s1 = std.math.rotl(u64, s1, 37);
        return result;
    }
};

comptime {
    if (@sizeOf(Pcg32) != 16) @compileError("Pcg32 must be exactly 16 bytes");
    if (@sizeOf(Xoroshiro128Plus) != 16) @compileError("Xoroshiro128Plus must be exactly 16 bytes");
}

test "Pcg32: exact O'Neill reference sequence for seed(42, 54)" {
    var rng = Pcg32.seed(42, 54);
    const expected = [_]u32{
        0xA15C_02B7,
        0x7B47_F409,
        0xBA1D_3330,
        0x83D2_F293,
        0xBFA4_784B,
        0xCBED_606E,
    };
    for (expected) |exp| {
        try std.testing.expectEqual(exp, rng.nextU32());
    }

    // Rollback snapshot restore replays the identical stream
    const snap = rng;
    const a0 = rng.nextU32();
    const a1 = rng.nextU32();
    rng = snap;
    try std.testing.expectEqual(a0, rng.nextU32());
    try std.testing.expectEqual(a1, rng.nextU32());
}

test "Xoroshiro128Plus: deterministic transition vectors and zero-seed escape" {
    var rng = Xoroshiro128Plus.seed(1, 2);
    try std.testing.expectEqual(@as(u64, 3), rng.nextU64());
    // After step 1: s0 = rotl(1, 24) ^ 3 ^ (3 << 16) = 0x01030003, s1 = rotl(3, 37) = 0x6000000000
    try std.testing.expectEqual(@as(u64, 0x0103_0003), rng.s0);
    try std.testing.expectEqual(@as(u64, 0x0000_0060_0000_0000), rng.s1);
    try std.testing.expectEqual(@as(u64, 0x0000_0060_0103_0003), rng.nextU64());

    var z = Xoroshiro128Plus.seed(0, 0);
    try std.testing.expect(z.s0 != 0 or z.s1 != 0);
    try std.testing.expect(z.nextU64() != 0);
}
