<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0019: Function-Level Semantic Hash Hybrid AOT Dispatch and Unboxed Cross-Tier Bridge

Status: accepted
Owner: @xuelongling
Affected boundaries: compatibility-window, contract-schema, durable-decision

## Context

`tsfg` (`dev` baseline `6dd9c5934cad10f4eb00f94c1be8d82cefe81c94`) has completed Phases 0–4 of the next-generation VM execution plan: Zig `0.17.1` (LLVM `22.1.8`) baseline (`ECP 2026-0018`, `ADR-0029`), `preserve_none` tail-call dispatch under `22 KiB`, the dedicated 16-byte-aligned `vregs[]` vector register plane with lazy `VecStore` escape materialization, `StencilCodeBuf 2.0` (x86-64 and ARM64), and zero-JIT 64-row L1d Tile-SIMD micro-kernels.

Production live-patching and mod hosting still face two gaps between full native AOT execution (`0.75 ms` GM22 anchor) and hot-reloaded script execution:

1. **Whole-module fallback on small edits**: Existing `HotPatchSlot` (`runtime/vm/types.zig`) tracks interface contracts (`signatureHash`, `effectHash`, `captureLayoutHash`) rather than normalized function-body semantics and transitive record layouts. When a verified bytecode module or signed `.tpak` patch updates a small subset of logic functions, the runtime cannot prove which remaining functions have byte-identical semantics to already-compiled native AOT code.
2. **Boxed cross-tier invocation overhead**: `HotValVmBridge` (`runtime/hot-reload/cross-tier.zig`) marshals cross-tier arguments and returns through `TsfgVal[64]` buffers on the slow path even when both caller and callee share static fixed-width scalar layouts and the 16-byte-aligned `vregs[]` vector plane.

This proposal specifies the additive `tsfg.tmeta` `1.5.0` contract extension (`functionHashes`) and the unboxed `__tsfg_ub_*` entrypoint contract for differential `--hybrid-aot` execution, recorded in `docs/adr/0030-hybrid-aot-semantic-hash-and-unboxed-bridge.md`. `tsfg.r05-bytecode` (`3.1.0`), `tsfg.hir` (`0.15.0`), `tsfg.abi` (`1.4.0`), and the public boxed C-ABI in `include/tsfg_runtime.h` remain unchanged.

## Goals

1. **Optional `functionHashes` table in `tsfg.tmeta` `1.5.0`**:
   - Add an optional `functionHashes` array to the canonical `tsfg.tmeta` v1 payload and RF-01 `reflectionDigest` projection.
   - Define each entry with required fields `fnIndex` (non-negative integer matching the R05 bytecode payload function index), `name` (string), and `semanticHash` (exactly 16 lowercase hexadecimal characters encoding a 64-bit normalized hash), plus optional unboxed bridge descriptors `unboxedSymbol` (string, `__tsfg_ub_*` symbol name), `scalarArgCount` (non-negative integer), `vregArgCount` (non-negative integer), and `vregRetSlots` (`0`, `1`, or `4`).
   - Enforce deterministic ordering by `fnIndex`, uniqueness of `fnIndex`, strict field validation across JS (`compiler/protocols.mjs`) and Zig (`runtime/protocols.zig`), and canonical JCS serialization in `tooling/tsfgc/pkg-tmeta-policy.zig`.
2. **Normalized 64-bit `fnSemanticHash` computation**:
   - Compute a read-only 64-bit `fnSemanticHash` in `compiler/core-ir/` over each normalized `HirFunction` body, including its signature, normalized instruction/operand sequence, literal constants, and transitive `layoutHash` digests of referenced fixed-layout `@value`/`@component` records.
   - Emit matching `semanticHash` entries into `tsfg.tmeta` `1.5.0` and into AOT symbol descriptor metadata so producers and loaders compare identical 64-bit digests.
3. **Differential `--hybrid-aot` binding**:
   - When loading a verified bytecode module or signed `.tpak` alongside statically linked or dynamically loaded AOT code, compare `semanticHash` per function: matching functions stay bound to native AOT code in `FunctionCell`, while modified functions route selectively to VM, `--stencil`, or Tile-SIMD execution.
   - Fail closed to boxed adapter or interpreter execution whenever a `semanticHash` is absent, differs, or fails ABI signature/`layoutHash` verification.
4. **Unboxed `__tsfg_ub_*` cross-tier bridge contract**:
   - Reuse the existing internal `__tsfg_ub_*` AOT symbol naming convention for direct cross-tier register/pointer thunks (`runtime/cross-tier/thunks.zig` and `aot-entry-emit.cpp`) passing `&scalars[arg_base]` and 16-byte-aligned `&vregs[v_arg_base]` without temporary `TsfgVal` boxing allocations.
   - Distinguish integer versus floating-point and `vregRetSlots` (`0`, `1`, or `4` 16-byte slots) return shapes strictly in thunk dispatch signatures to prevent ABI register mismatches across Windows x64, Linux x86-64, ARM64, and WebAssembly targets.
5. **Minimal contract scope**:
   - Bump only `tsfg.tmeta` (`1.4.0` -> `1.5.0`) in `contracts/` and `contracts/registry.json`, updating `CURRENT_CONTRACT_SET_ID` and `SCHEMA_TMETA` mirrors while leaving all 11 other registered contract families unchanged.

## Non-goals

1. **Bytecode format or opcode modifications**: `tsfg.r05-bytecode` stays at `3.1.0`, `TSFGR05B` disk encoding and opcodes `0..195` remain byte-identical, and no new opcodes or trap codes are added.
2. **HIR, ABI, or `TsfgVal` layout changes**: `tsfg.hir` stays at `0.15.0`, `tsfg.abi` stays at `1.4.0`, and `include/tsfg_runtime.h` boxed C-ABI structs and 16-byte `TsfgVal` representation remain unchanged.
3. **Dynamic runtime JIT code generation**: `--hybrid-aot` executes precompiled AOT functions on platforms that forbid `PROT_EXEC` (such as iOS and consoles) and routes only changed functions to existing VM/Tile-SIMD or permitted `--stencil` tiers.
4. **Whole-program optimization pass rewrites**: `fnSemanticHash` is a read-only digest over normalized `HirFunction` state and does not alter optimization passes, floating-point strictness, or fuel semantics.
5. **Breaking removal of boxed `TsfgHotNativeFn` fallbacks**: Boxed `TsfgVal` adapters remain intact as the safety fallback for dynamic signatures, unannotated imports, and mismatched layouts.

## Affected contracts

1. **`contracts/tmeta.schema.json` & `contracts/tmeta.md` (`tsfg.tmeta` `1.4.0` -> `1.5.0`)**:
   - Adds optional payload field `functionHashes` to `optionalPayload` (`["coroutines","functionHashes"]`), includes `[functionHashes]` in `reflectionDigestAlgorithm`, adds `functionHashLayout` (`entryProperties`, `optionalEntryProperties`, `semanticHashPattern`, `vregRetSlotValues`), and adds `limits.maxFunctionHashes` (`65536`).
   - Preserves envelope `version: 1`, `family: "tsfg.tmeta"`, existing payload keys, `coroutines`, `fixedBlobFieldKind`, target/ISA models, and RF-01 determinism.
2. **`contracts/registry.json`, mirrors, fixtures, and ADR-0030**:
   - Updates `tsfg.tmeta` `semver` to `1.5.0` and updates its canonical RFC 8785 JCS `schemaHash`.
   - Synchronizes `CURRENT_CONTRACT_SET_ID` and `SCHEMA_TMETA` across `runtime/identity.zig`, `compiler/tsfg-identity.mjs`, `compiler/protocols.mjs`, `runtime/protocols.zig`, `tooling/tsfgc/pkg-tmeta-policy.zig`, `tests/fixtures/r04/valid.tmeta`, and `tests/r00/contract-compatibility-fixtures.mjs`.
   - Documents the durable contract decision in `docs/adr/0030-hybrid-aot-semantic-hash-and-unboxed-bridge.md`.
3. **Unchanged registered contract families (11 of 12)**:
   - `tsfg.abi`: `1.4.0` (`exact`, `sha256:83f9245411a14fbc8a6924c677ae51b23f76fe96e36b8600d6bba839ee78cb41`) — unchanged.
   - `tsfg.bytecode`: `0.12.0` (`exact`, `sha256:fec456a47f509480d96f65e5c03d465c7c204d60f09630e71b19c714d4aaafa7`) — unchanged.
   - `tsfg.compiler-service`: `1.1.0` (`exact`, `sha256:5bae069488b608e440de05c6b1f67590f38c13e3d66a8b355eaa7cc5377c3f0f`) — unchanged.
   - `tsfg.core-ir-exchange`: `1.0.0` (`exact`, `sha256:f62ad55e4b8879de91097bb1a4824f076e165d1278c9a0cf1f1cf0e668c19f5c`) — unchanged.
   - `tsfg.frontend-snapshot`: `0.10.0` (`exact`, `sha256:0e3c00251aee18dafe09074ce50634a2f8f5e3143a03afa91d24310f4f3cdcd9`) — unchanged.
   - `tsfg.hir`: `0.15.0` (`exact`, `sha256:e9bb96850052241521904f7c64184e078a73ef808ef2527c60e8bde92a0e7cb5`) — unchanged.
   - `tsfg.module-reload`: `1.1.0` (`exact`, `sha256:21005e9dabd89e08a350f18c820f4991bc3d768a6d8cf6b4f5e8b71551883eed`) — unchanged.
   - `tsfg.native-patch`: `1.3.0` (`exact`, `sha256:46cd1fcad1780111f77c6fa15e50283ccc837fb9d89fbcf0e1a571735faa0bcd`) — unchanged.
   - `tsfg.package`: `1.3.0` (`backward`, `sha256:eb9850249c63dfde5d148beb4b7846cbfead998c427ef4ce5455fd46693c824e`) — unchanged.
   - `tsfg.patch-package`: `1.0.0` (`exact`, `sha256:0be1acf454d9a5775c91c8d7d58a32c9ffe7f15c70101096a0cf14c3f7195ea6`) — unchanged.
   - `tsfg.r05-bytecode`: `3.1.0` (`backward`, `sha256:00275ea64709f40285819c9c97f9051711f73f0bbf54bb71c0e512ff269e990b`) — unchanged.

## Alternatives

1. **Embedding `fnSemanticHash` inside the R05 bytecode payload header or function table**:
   - Rejected because modifying the verified bytecode module wire layout would force a `tsfg.r05-bytecode` contract bump and invalidate existing verified bytecode payloads and verifier tests. Keeping `functionHashes` in optional `tsfg.tmeta` metadata keeps `tsfg.r05-bytecode` at `3.1.0`.
2. **Hashing raw TypeScript source text per function**:
   - Rejected because formatting, comments, and unrelated whitespace would cause false AOT cache misses, whereas ignoring transitive `layoutHash` changes on `@value`/`@component` types would produce unsound stale AOT bindings. Hashing normalized `HirFunction` state plus transitive `layoutHash` avoids both defects.
3. **Keeping only boxed `TsfgVal[64]` cross-tier thunks**:
   - Rejected because repeated boxing/unboxing of scalars and 16-byte vectors across high-frequency VM-to-AOT boundaries incurs tens of nanoseconds and materializes `VecStore` handles, negating hybrid AOT speedups.
4. **Using module-wide checksums for AOT reuse**:
   - Rejected because editing a single gameplay function invalidates the entire module checksum and drops 95%+ unchanged ECS/math code back to interpreted execution.

## Compatibility

1. **Exact-match contract advancement for `tsfg.tmeta`**: `tsfg.tmeta` remains an `exact` development-format family; `contracts/tmeta.schema.json`, `contracts/registry.json`, `runtime/identity.zig`, `compiler/tsfg-identity.mjs`, `tests/r00/contract-compatibility-fixtures.mjs`, and `tests/fixtures/r04/valid.tmeta` advance together to `1.5.0` and the new `Contract Set ID`.
2. **Optional `functionHashes` payload section**: Envelopes emitted without `functionHashes` remain valid `tsfg.tmeta` `1.5.0` payloads and retain unchanged `reflectionDigest` computation over `{abiHash,components,[coroutines],functions,queries,target,types}`. When `functionHashes` is present and non-empty, it enters canonical payload bytes and `reflectionDigest` deterministically.
3. **Envelope-level backward safety in tooling policy**: `tooling/tsfgc/pkg-tmeta-policy.zig` continues emitting envelope `version: 1` and accepts existing type/coroutine payloads without requiring `functionHashes`; unboxed AOT dispatch activates only when both producer and loaded AOT descriptor match `semanticHash` and signature layout.
4. **Unchanged bytecode and public C-ABI**: Existing verified bytecode modules targeting `tsfg.r05-bytecode` `3.1.0`, `tsfg.hir` `0.15.0`, `tsfg.abi` `1.4.0`, and `include/tsfg_runtime.h` boxed entrypoints require zero migration.

## Migration and rollback

1. **Two-commit governed sequence**:
   - **Commit 1 (this base commit)**: Commit `docs/proposals/2026-0019-hybrid-aot-fn-semantic-hash.md` (`Status: accepted`) alone onto `dev`. This proposal stays frozen in subsequent commits.
   - **Commit 2 (contract bump and mirrors)**: Reference `ECP: docs/proposals/2026-0019-hybrid-aot-fn-semantic-hash.md`; update `contracts/tmeta.schema.json`, `contracts/tmeta.md`, `contracts/registry.json`, `docs/adr/0030-hybrid-aot-semantic-hash-and-unboxed-bridge.md`, `compiler/tsfg-identity.mjs`, `compiler/protocols.mjs`, `runtime/identity.zig`, `runtime/protocols.zig`, `tooling/tsfgc/pkg-tmeta-policy.zig`, `tests/fixtures/r04/valid.tmeta`, and `tests/r00/contract-compatibility-fixtures.mjs`.
   - **Subsequent Phase 5 implementation steps**: Implement `fnSemanticHash` emission in `compiler/core-ir/`, unboxed `__tsfg_ub_*` thunk generation and runtime dispatch in `aot-entry-emit.cpp` and `runtime/cross-tier/thunks.zig`, differential `--hybrid-aot` binding in `runtime/hot-reload/cross-tier.zig`, and guardrail benchmarks (`cross-tier-vec-pingpong` and 95%/5% hybrid integration benchmark).
2. **Rollback**:
   - Reverting the subsequent implementation commits disables `--hybrid-aot` and restores full boxed fallback routing with zero bytecode or C-ABI impact. Reverting Commit 2 cleanly restores `tsfg.tmeta` `1.4.0` and the prior `Contract Set ID` at `6dd9c5934cad10f4eb00f94c1be8d82cefe81c94`.

## Security and licensing

1. **Zero new third-party dependencies**: All schema, validator, compiler, and runtime changes are first-party MIT code built with the locked Zig `0.17.1`, LLVM `22.1.6`, and Node.js `24.20.0` toolchain closure.
2. **Fail-closed ABI type safety**: Unboxed `__tsfg_ub_*` dispatch requires exact equality across `semanticHash` (including transitive record `layoutHash`), `scalarArgCount`, `vregArgCount`, `vregRetSlots`, and target calling-convention class; any missing, malformed, duplicate, or mismatched descriptor rejects unboxed binding and falls back to the boxed or interpreted path.
3. **Strict metadata validation**: Both JS and Zig validators reject non-canonical JCS envelopes, non-integer or negative `fnIndex`/`scalarArgCount`/`vregArgCount`, invalid `vregRetSlots` values outside `{0, 1, 4}`, duplicate `fnIndex` entries, empty `name` or `unboxedSymbol` strings, and `semanticHash` strings deviating from `^[0-9a-f]{16}$`.
4. **Repository policy compliance**: All created and modified files use UTF-8 without BOM, LF line endings, line-1 MIT SPDX headers on annotatable files, ASCII lowercase kebab-case paths, and stay within length and absolute-path limits enforced by `eng/workspace-policy.json`.

## Verification evidence

Commits referencing this accepted ECP must provide passing automated evidence for:

1. **Commit 1 governance gate**: `node eng/ecp-gate.mjs` exits `0` (`status: "passed"`, `issues: []`) against `6dd9c5934cad10f4eb00f94c1be8d82cefe81c94`, and `tests/r00/workspace-policy-cli.test.mjs` passes.
2. **Commit 2 contract bump and mirrors**: `node eng/ecp-gate.mjs` exits `0` (`status: "passed"`, `issues: []`) against the Commit 1 base with `ECP: docs/proposals/2026-0019-hybrid-aot-fn-semantic-hash.md`; `tests/r00/contract-compatibility-cli.test.mjs` and `tests/r00/workspace-policy-cli.test.mjs` pass; `runtime` and `tooling/tsfgc` `zig build test` pass confirming `identity.zig`, `protocols.zig`, and `pkg-tmeta-policy.zig` parity and `functionHashes` validation.
3. **Phase 5 implementation acceptance**: `fnSemanticHash` determinism and `layoutHash` invalidation tests, `cross-tier-vec-pingpong` (~2 ns round-trip with `0` `TsfgVal` boxing allocations), 95% unchanged / 5% hot-edited hybrid integration benchmark (`<= 1.15x` full native AOT), `200/200` AOT-vs-VM differential checks, and 500-round `--gc-stress` pass.

## Decision

Accepted by owner `@xuelongling` on 2026-12-27 onto the `dev` baseline (`6dd9c5934cad10f4eb00f94c1be8d82cefe81c94`). Authorized for Phase 5 Steps 5A and 5B (additive `tsfg.tmeta` `1.4.0` -> `1.5.0` contract bump for optional `functionHashes`, `ADR-0030`, and JS/Zig/tooling mirror synchronization) followed by `--hybrid-aot` and unboxed `__tsfg_ub_*` bridge implementation, leaving `tsfg.r05-bytecode` (`3.1.0`), `tsfg.hir` (`0.15.0`), `tsfg.abi` (`1.4.0`), and `include/tsfg_runtime.h` boxed C-ABI unchanged.
