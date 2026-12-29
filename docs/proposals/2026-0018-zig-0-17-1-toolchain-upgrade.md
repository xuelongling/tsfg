<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0018: Upgrade Locked Zig Runtime and CLI Toolchain from 0.16.0 to 0.17.1

Status: accepted
Owner: @xuelongling
Affected boundaries: durable-decision, tier-1, toolchain-major-minor

## Context

`tsfg` (`dev` baseline `92c10dc17c32573464d30d709ed253fe1ee56976`) locks Zig `0.16.0` (bundled LLVM `21.1.0`) in `eng/toolchains.lock.json` while `tsfg-aot` and `compiler/core-ir` lock LLVM/Clang `22.1.6`. Following the completion of `ECP 2026-0017` and `ADR-0028` (stackless coroutines, ECS v3, value-plane closure, rollback math, and UGC compartments) on `dev`, this upgrade receives the next available identifiers: `ECP 2026-0018` and `ADR-0029`.

Two structural bottlenecks motivate upgrading the locked Zig runtime and CLI toolchain to official stable `0.17.1` (bundled LLVM `22.1.8`) as an isolated Phase 0 baseline step before subsequent VM optimization work:

1. **Missing native `preserve_none` calling convention**: Zig `0.16.0` lacks `std.lang.CallingConvention` tags for `.{ .x86_64_preserve_none = .{} }` and `.{ .aarch64_preserve_none = .{} }`. Zig `0.17.1` ships native `preserve_none` support for both x86-64 and AArch64, removing the need for custom assembly trampolines in future VM dispatch work.
2. **LLVM 21 vs LLVM 22 generation split**: Zig `0.16.0` bundles LLVM `21.1.0`, whereas `tsfg-aot` and `compiler/core-ir` use LLVM/Clang `22.1.6`. LLVM 22 cannot consume LLVM 21 bitcode directly (LLVM Issue `#176634`). Upgrading to Zig `0.17.1` (LLVM `22.1.8`, `glibc 2.44`, `musl 1.2.5`, updated self-hosted COFF linker) aligns the Zig runtime static libraries and `tsfg-aot` on the LLVM `22.1.x` backend generation.

Under `eng/ecp-gate.mjs` (`classifyToolchainChange`), changing `tools.zig.version` in `eng/toolchains.lock.json` from `0.16.0` to `0.17.1` crosses the `toolchain-major-minor` boundary, updating `docs/r00-engineering-charter.md` sections 6 and 9 touches `tier-1` and `toolchain-major-minor`, and recording `docs/adr/0029-zig-0-17-1-runtime-baseline.md` touches `durable-decision`. This proposal establishes the accepted base record required before the Phase 0 implementation pull request.

## Goals

1. **Upgrade locked Zig in `eng/toolchains.lock.json` only**: Advance `tools.zig` from `0.16.0` (LLVM `21.1.0`) to official stable `0.17.1` (LLVM `22.1.8`) for both `linux-x86_64-gnu` and `windows-x86_64-msvc` artifacts, recording official archive URLs, minisign verification URLs, byte sizes, `archiveSha256`, and empirically computed `unpackedTreeSha256` values via `eng/build-toolchain.mjs:hashTree(root)`:
   - `linux-x86_64-gnu`: `https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz` (`57411036` bytes, `sha256:3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a`, verification `.minisig`).
   - `windows-x86_64-msvc`: `https://ziglang.org/download/0.17.1/zig-x86_64-windows-0.17.1.zip` (`100343666` bytes, `sha256:b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e`, verification `.minisig`).
2. **Isolate Phase 0 strictly to toolchain migration**: Keep `TAIL_CC` at `.{ .x86_64_sysv = .{} }` and keep `StencilCodeBuf` register assignments and emitted machine code completely unchanged so toolchain behavior is verified independently of VM ABI or optimization changes.
3. **Complete repository-wide Zig `0.17.1` compatibility updates**:
   - Update build definitions (`runtime/build.zig`, `tooling/tsfgc/build.zig`, and `tests/r00/smoke/zig/build.zig`) to `std.lang.Optimize` with lowercase `.debug`, `.safe`, `.fast`, and `.small` literals.
   - Migrate Zig syntax and standard-library breaking changes across `.zig` sources: array repeat syntax `[_]T{v} ** N` to `@splat(0)`, `std.fmt.allocPrint(alloc, ...)` to `alloc.print(...)`, `@typeInfo(T).@"struct".fields` in `runtime/abi-export.zig` to SoA `field_names` / `field_types`, any compiler-flagged `extern struct/union` `@bitCast` sites, `@hasDecl` `pub` visibility checks (`runtime/gpu/ecs-gpu-bridge.zig`, `tooling/tsfgc/cmd-tpak.zig`), and `0.17` deprecation cleanups (`std.builtin` to `std.lang`, `builtin.cpu/os` to `builtin.target.cpu/os`, `StaticBitSet` to `Static`, `DebugAllocator` to `SafeAllocator`).
   - Update external build and packaging couplings: lowercase `-Doptimize=debug`/`safe`/`fast`/`small` in `eng/build-policy.mjs`, `eng/build-windows.mjs`, `eng/build-web.mjs`, `eng/build-linux.mjs`, `eng/build-linux-sdk.mjs`, `eng/build-windows-sdk.mjs`, and `tests/vm/` drivers; calibrate reproducible-build cache normalization regexes in `eng/build-command.mjs` and `eng/build-web.mjs` for Zig `0.17.1` Configurer/Maker output; refresh Zig `0.17.1` helper references in `eng/sdk-descriptors.mjs`, `eng/build-linux-sdk.mjs`, `eng/build-macos-sdk.mjs`, and `eng/build-apple-xcframework.mjs`.
4. **Update charter and ADR records**: Synchronize Zig version references in `docs/r00-engineering-charter.md` sections 6 and 9 and record the durable baseline decision in `docs/adr/0029-zig-0-17-1-runtime-baseline.md`.
5. **Re-baseline performance and L1i budgets on LLVM `22.1.8`**: Verify `DISPATCH_TABLE.run` remains within `32,768 B` with zero unexpected calls, audit for any scalar loop regressions caused by Zig `0.17.1` temporarily disabling the LLVM Loop Vectorizer, and capture the clean `V4-Zig0171` baseline snapshot.

## Non-goals

1. **Adopting `0.18.0-dev` nightlies or `0.17.0`**: Nightly `0.18.0-dev` builds tracking LLVM 23 violate reproducible-build governance, and `0.17.0` omits 57+ stability fixes delivered in `0.17.1`.
2. **Switching `TAIL_CC` to `preserve_none` or changing `StencilCodeBuf`**: Changing `TAIL_CC` alters the first five integer argument registers from `%rdi, %rsi, %rdx, %rcx, %r8` (`x86_64_sysv`) to `%r12, %r13, %r14, %r15, %rdi` (`x86_64_preserve_none`), requiring coordinated `StencilCodeBuf` SIB/REX remapping and strict adherence to `<= 8` integer parameters without stack-clash protection (avoiding LLVM Issues `#232957` and `#239045`). That change is deferred to Phase 1.
3. **Modifying contracts, build-input manifests, or auxiliary lock files**: `contracts/**`, `eng/build-inputs.json`, `compiler/core-ir/sources.json`, `eng/frontend-toolchains.lock.json`, `eng/go-ast-toolchains.lock.json`, and `eng/go-toolchains.lock.json` remain unchanged during Phase 0.
4. **Modifying VM architecture, vector planes, or tile kernels**: Removing `rt.vec_store` handles, introducing a `vregs[]` vector plane, rewriting `StencilCodeBuf`, adding tile SIMD kernels, and adding `fnSemanticHash` hybrid execution are out of scope for Phase 0.
5. **Upgrading non-Zig tools in `eng/toolchains.lock.json`**: `llvm` (`22.1.6`), `node` (`24.20.0`), `pnpm` (`11.25.0`), `cmake` (`4.4.3`), `ninja` (`1.13.2`), `msvc-tools` (`14.44.35207`), `windows-sdk` (`10.0.26100.9169`), `debian-sysroot` (`12.15`), `archive-extractor`, and `archive-extractor-windows` remain pinned at their current versions.

## Affected contracts

All 12 registered contract families in `contracts/registry.json` remain unchanged at their current SemVer and Schema Hash during Phase 0; `contracts/**` receives zero edits and existing `TSFGR05B bytecode` packages, compiled bytecode packages, `.tmeta`, `.tsfgabi`, and `.tpak` formats remain byte-identical:

1. `tsfg.abi`: `1.4.0` (`exact`, `sha256:83f9245411a14fbc8a6924c677ae51b23f76fe96e36b8600d6bba839ee78cb41`) — unchanged.
2. `tsfg.bytecode`: `0.12.0` (`exact`, `sha256:fec456a47f509480d96f65e5c03d465c7c204d60f09630e71b19c714d4aaafa7`) — unchanged.
3. `tsfg.compiler-service`: `1.1.0` (`exact`, `sha256:5bae069488b608e440de05c6b1f67590f38c13e3d66a8b355eaa7cc5377c3f0f`) — unchanged.
4. `tsfg.core-ir-exchange`: `1.0.0` (`exact`, `sha256:f62ad55e4b8879de91097bb1a4824f076e165d1278c9a0cf1f1cf0e668c19f5c`) — unchanged.
5. `tsfg.frontend-snapshot`: `0.10.0` (`exact`, `sha256:0e3c00251aee18dafe09074ce50634a2f8f5e3143a03afa91d24310f4f3cdcd9`) — unchanged.
6. `tsfg.hir`: `0.15.0` (`exact`, `sha256:e9bb96850052241521904f7c64184e078a73ef808ef2527c60e8bde92a0e7cb5`) — unchanged.
7. `tsfg.module-reload`: `1.1.0` (`exact`, `sha256:21005e9dabd89e08a350f18c820f4991bc3d768a6d8cf6b4f5e8b71551883eed`) — unchanged.
8. `tsfg.native-patch`: `1.3.0` (`exact`, `sha256:46cd1fcad1780111f77c6fa15e50283ccc837fb9d89fbcf0e1a571735faa0bcd`) — unchanged.
9. `tsfg.package`: `1.3.0` (`backward`, `sha256:eb9850249c63dfde5d148beb4b7846cbfead998c427ef4ce5455fd46693c824e`) — unchanged.
10. `tsfg.patch-package`: `1.0.0` (`exact`, `sha256:0be1acf454d9a5775c91c8d7d58a32c9ffe7f15c70101096a0cf14c3f7195ea6`) — unchanged.
11. `tsfg.r05-bytecode`: `3.1.0` (`backward`, `sha256:00275ea64709f40285819c9c97f9051711f73f0bbf54bb71c0e512ff269e990b`) — unchanged.
12. `tsfg.tmeta`: `1.4.0` (`exact`, `sha256:3c11359a9a7fe8fe428fa943161217fd7030d13884d26bfd7068ac79c0ceff92`) — unchanged.

## Alternatives

1. **Stay on Zig `0.16.0` and maintain hand-written assembly dispatch stubs**: Rejected because maintaining platform-specific assembly stubs across x86-64 Windows/Linux and ARM64 duplicates calling-convention logic and preserves the LLVM 21 vs LLVM 22 bitcode split.
2. **Upgrade to Zig `0.17.0` instead of `0.17.1`**: Rejected because `0.17.0` introduced Configurer/Maker build-system and `compiler-rt` regressions that are fixed across 57+ patches in `0.17.1`.
3. **Adopt `0.18.0-dev` nightlies to retain LLVM Loop Vectorizer**: Rejected because unstable nightly toolchains tracking LLVM 23 violate deterministic reproducible-build guarantees and lack stable release signatures. Explicit `@Vector` SIMD loops in hot paths are unaffected by Zig `0.17.1` disabling automatic loop vectorization.
4. **Bundle Zig `0.17.1` migration and `TAIL_CC = preserve_none` into a single commit**: Rejected because combining a toolchain major/minor change with a VM calling-convention and `StencilCodeBuf` register remapping makes regressions ambiguous to bisect and rollback.

## Compatibility

1. **Contract and artifact compatibility**: Zero changes occur to `contracts/registry.json`, `Contract Set ID`, `TSFGR05B bytecode` encoding, `.tmeta`, `.tsfgabi`, or `.tpak`. Existing compiled bytecode packages remain directly executable by the Zig `0.17.1`-built runtime.
2. **Calling convention and `StencilCodeBuf` compatibility**: Keeping `TAIL_CC` on `.{ .x86_64_sysv = .{} }` preserves identical register bindings (`%rdi, %rsi, %rdx, %rcx, %r8`) with existing `StencilCodeBuf` emitted code.
3. **LLVM Loop Vectorizer caveat**: Zig `0.17.1` temporarily disables LLVM automatic loop vectorization due to an upstream LLVM 22 miscompile. Explicit `@Vector` code remains fully vectorized; Phase 0 benchmark verification checks scalar helper loops for measurable regression so affected loops can be upgraded to explicit `@Vector` slices if needed.
4. **Cross-target glibc and platform compatibility**: The build matrix continues targeting Debian 12 (`glibc 2.36`) for Linux x86-64/ARM64 plus Windows x64, `wasm32-web`, `macos-arm64`, `android-arm64`, `ios-arm64`, and `ios-arm64-sim`. External consumer smoke verification checks for symbol drift against Debian 12 `glibc 2.36` with Zig `0.17.1`.
5. **Reproducible-build identity**: Updating `tools.zig` intentionally changes the Toolchain Closure digest in `eng/toolchains.lock.json` and invalidates prior Zig `0.16.0` build caches. `eng/frontend-toolchains.lock.json`, `eng/go-ast-toolchains.lock.json`, and `eng/go-toolchains.lock.json` remain unchanged and unaffected in Phase 0.

## Migration and rollback

1. **Two-step governed landing**:
   - **Commit 1 (this base commit)**: Commit `docs/proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md` (`Status: accepted`), the active Vibecoding plan directory `docs/plans/active/2026-12-zig-0-17-1-upgrade/`, and its registration entry in `docs/plans/README.md` onto `dev`. Once accepted here, this proposal file stays frozen and unmodified in subsequent commits.
   - **Commit 2 (Phase 0 implementation)**: Reference `ECP: docs/proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md`; fetch and verify official Zig `0.17.1` archives, compute `unpackedTreeSha256` with `eng/build-toolchain.mjs:hashTree(root)`, update `eng/toolchains.lock.json`, `docs/r00-engineering-charter.md` sections 6 and 9, and add `docs/adr/0029-zig-0-17-1-runtime-baseline.md`; apply the `.zig` and `eng/*.mjs` migrations while keeping `TAIL_CC` on `.x86_64_sysv`; run full verification and record the `V4-Zig0171` baseline.
2. **Rollback**: Because `contracts/**`, `eng/build-inputs.json`, `compiler/core-ir/sources.json`, and auxiliary frontend/Go toolchain locks are untouched and `TAIL_CC` remains `.x86_64_sysv`, reverting Commit 2 cleanly restores the Zig `0.16.0` toolchain pin and source compatibility at `92c10dc17c32573464d30d709ed253fe1ee56976` without migrating serialized artifacts or contract caches.

## Security and licensing

1. **Provenance and cryptographic pinning**: Zig `0.17.1` retains the MIT license and Zig Software Foundation release minisign signature verification (`https://ziglang.org/download/index.json` and per-archive `.minisig` files). Both `archiveSha256` and empirically computed `unpackedTreeSha256` are pinned in `eng/toolchains.lock.json` under `tsfg-tree-sha256-v1`, rejecting unverified archives or system `PATH` fallback.
2. **Zero new third-party dependencies**: Phase 0 introduces zero new packages, libraries, or runtime privileges.
3. **Policy compliance**: All added and modified repository files comply with `eng/workspace-policy.json`: UTF-8 without BOM, LF line endings, line-1 MIT SPDX headers on annotatable sources, ASCII lowercase kebab-case paths (except whitelisted names), relative path length at most 180 characters, and zero local absolute paths.
4. **Deferred LLVM 22 `preserve_none` safety constraints**: Future Phase 1 adoption of `preserve_none` will cap `TAIL_CC` integer/pointer parameters at `<= 8` and disable stack-clash protection to remain clear of LLVM Issues `#232957` and `#239045`.

## Verification evidence

The Phase 0 implementation referencing this accepted ECP must record passing automated evidence for:

1. **ECP and lock governance**: `node eng/ecp-gate.mjs` reports `status: "passed"` referencing this frozen commit; `eng/toolchains.lock.json` parses as canonical RFC 8785 JCS with verified Zig `0.17.1` archive digests, byte sizes, and `hashTree(root)` `unpackedTreeSha256` values; `contracts/**`, `eng/build-inputs.json`, `compiler/core-ir/sources.json`, and the three auxiliary lock files show empty diffs.
2. **Runtime, CLI, and cross-target builds**: `runtime` and `tooling/tsfgc` `zig build test` pass with zero leaks; `wasm-single` and `wasm-shared` compile cleanly; external consumer `build.zig` + `tsfg_sdk.zig` cross-link smoke against Debian 12 `glibc 2.36` `libtsfg_runtime.a` passes without missing symbol drift.
3. **Differential semantics, GC stress, and policy checks**: `200/200` AOT-vs-VM parity checks pass, 500-round `--gc-stress` passes with zero dangling references, and `eng/build-repro.mjs` reproducible-build comparison passes after cache-path regex calibration.
4. **LLVM `22.1.8` baseline snapshot**: `DISPATCH_TABLE.run` `.text` size stays `<= 32,768 B` with zero unexpected calls, `TAIL_CC` remains `.{ .x86_64_sysv = .{} }`, and the 22-benchmark + 100k ECS suite records the clean `V4-Zig0171` baseline with any loop-vectorizer regression documented or remediated.

## Decision

Accepted by owner `@xuelongling` on 2026-12-26 onto the `dev` baseline (`92c10dc17c32573464d30d709ed253fe1ee56976`). Authorized strictly for Phase 0: upgrade `tools.zig` in `eng/toolchains.lock.json` from `0.16.0` (LLVM `21.1.0`) to official stable `0.17.1` (LLVM `22.1.8`), migrate `.zig` and `eng/*.mjs` build couplings, synchronize `docs/r00-engineering-charter.md` sections 6 and 9, and record `docs/adr/0029-zig-0-17-1-runtime-baseline.md` while keeping `TAIL_CC` (`.x86_64_sysv`), `StencilCodeBuf`, `contracts/**`, `eng/build-inputs.json`, `compiler/core-ir/sources.json`, and all auxiliary lock files unchanged.
