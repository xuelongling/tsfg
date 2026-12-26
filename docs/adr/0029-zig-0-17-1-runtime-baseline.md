<!-- SPDX-License-Identifier: MIT -->

# ADR-0029: Upgrade Locked Zig Runtime and CLI Toolchain Baseline to 0.17.1 (LLVM 22.1.8)

Status: accepted
Date: 2026-12-26
Owner: @xuelongling
ECP: [ECP 2026-0018](../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md)

## Context

`tsfg` previously locked Zig `0.16.0` (bundled LLVM `21.1.0`) in `eng/toolchains.lock.json` while `tsfg-aot` and `compiler/core-ir` locked LLVM/Clang `22.1.6`. That split left two structural limitations:

1. **Missing native `preserve_none` calling convention**: Zig `0.16.0` lacked `std.lang.CallingConvention` tags for `.{ .x86_64_preserve_none = .{} }` and `.{ .aarch64_preserve_none = .{} }`.
2. **LLVM 21 vs LLVM 22 generation split**: Zig `0.16.0` bundled LLVM `21.1.0`, whereas `tsfg-aot` and `compiler/core-ir` emit LLVM 22 IR/bitcode, preventing direct bitcode compatibility (LLVM Issue `#176634`).

## Decision

Owner `@xuelongling` accepts [ECP 2026-0018](../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md) and establishes official stable **Zig `0.17.1`** (bundled **LLVM `22.1.8`**, `glibc 2.44`, `musl 1.2.5`) as the locked runtime and CLI toolchain baseline under three Phase 0 invariants:

1. **Hermetic Lockfile Pinning (`eng/toolchains.lock.json`)**:
   - Only `tools.zig` advances from `0.16.0` to `0.17.1` using official ZSF archives, minisign verification URLs, exact byte sizes, `archiveSha256`, and empirically computed `unpackedTreeSha256` values under `tsfg-tree-sha256-v1`:
     - `linux-x86_64-gnu`: `zig-x86_64-linux-0.17.1.tar.xz` (`57411036` bytes, archive `sha256:3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a`, tree `sha256:eac3c07fe2c5b8edfe7fc94d1b48b7239888e283cde6eeb20f7c0253f0096f54`).
     - `windows-x86_64-msvc`: `zig-x86_64-windows-0.17.1.zip` (`100343666` bytes, archive `sha256:b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e`, tree `sha256:aaa9ca9abde76b51ce24adc99c51f25a338ecd45f585ef3cc90f9935c9506389`).
   - All other locked tools (`llvm` `22.1.6`, `node` `24.20.0`, `pnpm` `11.25.0`, `cmake` `4.4.3`, `ninja` `1.13.2`, `msvc-tools` `14.44.35207`, `windows-sdk` `10.0.26100.9169`, `debian-sysroot` `12.15`, archive extractors) and auxiliary frontend/Go locks remain unchanged.

2. **Phase 0 ABI, Contract, and Dispatch Invariance**:
   - All 12 registered contract families in `contracts/registry.json`, `eng/build-inputs.json`, and `compiler/core-ir/sources.json` remain unchanged. Existing `TSFGR05B` bytecode, `.tmeta`, `.tsfgabi`, and `.tpak` formats stay byte-identical.
   - `runtime/vm/dispatch-fast.zig` keeps `TAIL_CC` on `.{ .x86_64_sysv = .{} }` and keeps `StencilCodeBuf` register bindings (`%rdi, %rsi, %rdx, %rcx, %r8`) unchanged. Any future migration to `preserve_none` belongs to a separate Phase 1 change that also caps integer/pointer parameters at `<= 8` and disables stack-clash protection (avoiding LLVM Issues `#232957` and `#239045`).
   - Build control-plane scripts standardize on canonical lowercase Zig `0.17.1` optimization tags (`debug`, `safe`, `fast`, `small`): `buildPolicy.zig.optimization` maps `debug -> "debug"` and `release -> "safe"` across native and `wasm32-web` targets, and `eng/*.mjs` uses `-Doptimize=debug`/`safe`, `-Odebug`/`safe`, and `--release=safe`.
   - Zig `0.17.1` sources adopt canonical APIs (`std.lang`, `std.lang.Optimize`, `builtin.target.*`, `builtin.optimize`, `std.bit_set.Static`, `std.heap.SafeAllocator`, `@typeInfo` SoA fields, typed `@splat`, and `alloc.print`).

3. **Explicit `@Vector` Governance Under Disabled LLVM Loop Vectorizer**:
   - Zig `0.17.1` temporarily disables the LLVM automatic Loop Vectorizer to avoid an upstream LLVM 22 miscompile.
   - Performance-critical SIMD loops in `tsfg` runtime and ECS kernels must rely on explicit `@Vector` operations (`@Vector(4, f32)`, `@Vector(4, i32)`, `@Vector(2, f64)`, and fixed-width `simd128`/`neon` primitives) rather than assuming LLVM auto-vectorization of scalar loops.
   - Adopting unstable `0.18.0-dev` nightlies (LLVM 23) to regain auto-vectorization is prohibited under reproducible-build governance; any measurable scalar loop regression surfaced by Phase 0 LLVM `22.1.8` re-baselining is remediated via explicit `@Vector` slices or algorithmic updates.

## Consequences

- `tsfg` runtime static libraries and `tsfg-aot` / `compiler/core-ir` converge on the LLVM `22.1.x` backend generation while pinning an official signed stable Zig release.
- Updating `tools.zig` intentionally changes the Toolchain Closure digest and invalidates prior Zig `0.16.0` build caches.
- `eng/build-command.mjs` cache-path PDB normalization widens the temporary object directory pattern to `[0-9a-f]{1,16}` to match Zig `0.17.1` `Maker.zig` hex formatting (`tmp/{x}` on `u64`).
- `eng/build-web.mjs` updates the embedded `MINIMAL_SMOKE_ZIG` probe to discard unused parameters explicitly as required by Zig `0.17.1`.
- Rollback requires only reverting the Phase 0 implementation commit because contracts, serialized artifacts, and `TAIL_CC` ABI bindings remain invariant.
