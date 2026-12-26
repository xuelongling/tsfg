// SPDX-License-Identifier: MIT
//! Top-level Zig 0.17.1 test root for `runtime/cross-tier/` (keeps `runtime/` as module root).

test {
    _ = @import("cross-tier/tests-cross-tier.zig");
}
