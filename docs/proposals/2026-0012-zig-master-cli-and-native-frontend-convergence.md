<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0012: Zig Master CLI and Native Frontend-Backend Convergence

Status: accepted
Owner: @ifeuille
Affected boundaries: toolchain-major-minor, contract-schema, compatibility-window, durable-decision

## Context

`tsfg` currently pairs a native Go TypeScript 7.0.2 compiler frontend (`typescript/tsc/cmd/tsfg-frontend` and `typescript/tsc/internal/tsfg/`, `65,506` production lines of Go with minimal upstream hooks across five files) and a native C++20/MLIR/LLVM unified middle-end and backend (`compiler/core-ir/`, `20,506` lines of C++) with a `24,102`-line Node.js orchestration and developer-tooling layer (`compiler/*.mjs` and `tooling/**/*.mjs`).

Primary-source and empirical codebase auditing identified four concrete architectural bottlenecks in this hybrid arrangement while confirming that the official `typescript-go` 7.0.2 engine itself remains the only production-grade implementation of full TypeScript 7 structural subtyping, control-flow narrowing, generic inference, mapped/conditional types, and fault-tolerant Language Service semantics:

1. **Multi-process cold-spawn and triple JSON serialization overhead**: a single compilation through `compiler/ts-driver.mjs` spawns up to four processes (`node` -> `tsfg-frontend --tsfg-module-graph-v1` -> `tsfg-frontend --tsfg-hir-v1` -> `tsfg-core-ir --tsfg-unified-v1`), marshaling and parsing full-program JSON three times and writing temporary metadata files to disk (`~176-185 ms` cold latency even on a two-function module).
2. **Dormant upstream incremental caching and multi-core checking**: `tsc/internal/tsfg/hir/session.go` and `tsc/internal/tsfg/lsp/server.go` rebuild a fresh in-memory `vfstest.FromMap` filesystem with an uncached `CompilerHost` and `SingleThreaded: core.TSTrue` on every invocation, leaving `tsc/internal/project` (`ParseCache`, copy-on-write `SnapshotFS`, and multi-core `checkerPool`) unused.
3. **Node.js LSP bridge ceiling**: `tooling/lsp/tsfg-lsp.mjs` relays stdio JSON-RPC through a Node `Worker` and a fixed `8 MiB` `SharedArrayBuffer`, re-transmitting the entire map of open documents and `.tpkg` declarations on every keystroke, hover, and completion request.
4. **Dual-runtime and dual-TypeScript distribution tax**: shipping `.mjs` compiler drivers and CLI tools forces Windows and Linux Binary SDK bundles to redistribute a portable `toolchain/node/` runtime (`~70-90 MiB`) and binds repository verification to both `npm typescript@5.9.2` and Go TypeScript `7.0.2`.

## Goals

1. **Stage A — Native Incremental Go Frontend and Direct LSP**:
   - Activate `ParseCache`, immutable built-in `tsfg.d.ts` prelude AST reuse, incremental `OverlayFS`/`Snapshot` document updates, and deterministic multi-core `checkerPool` execution inside `typescript/tsc/internal/tsfg/`.
   - Unify disk/overlay module-graph discovery and HIR emission into a single frontend request and expose a persistent length-prefixed binary/IPC server mode (`--serve-native`) plus a direct standard JSON-RPC 2.0 `Content-Length` stdio LSP mode (`--lsp`).
2. **Stage B1 — Binary HIR v2 (`TSFGHIR2`) and In-Process `libtsfg_core_ir` C-ABI**:
   - Introduce a deterministic, dense binary HIR framing (`TSFGHIR2`: interned UTF-8 string pool, indexed type table, flat statement/expression records, and embedded SHA-256 identity) alongside `tsfg.hir.v1` JSON, eliminating text JSON marshaling and parsing on the hot compilation path.
   - Expose `compiler/core-ir/` through a narrow, versioned C-ABI (`include/tsfg_core_ir.h`, built as `tsfg_core_ir` library) with reusable `TsfgCoreIrContext` state (`MLIRContext` and LLVM targets), returning in-memory `TSFGR05B` v3 bytecode, canonical `.tmeta` bytes, native AOT `.obj` payloads (including native C-ABI entry stubs without spawning `clang-cl` on temporary C files), and SPIR-V modules in one call.
3. **Stage B2 — Zig Master CLI (`tsfgc`) Convergence and Zero-Node Binary SDK**:
   - Build a unified native Zig 0.16 Master CLI executable (`tooling/tsfgc/`, producing `bin/tsfgc.exe` on Windows and `bin/tsfgc` on Linux) that links `libtsfg_core_ir` via C-ABI, communicates directly with persistent or one-shot `tsfg-frontend`, embeds `runtime/` bytecode verification/execution/profiling/hot-reload tooling, and drives `lld-link` / `ld.lld` directly.
   - Migrate all user-facing subcommands (`init`, `check`, `build`, `run`, `aot`, `pkg`, `lsp`, `dap`, `watch`, `bench`, `trace`, `audit`) into `tooling/tsfgc/` while strictly enforcing the `<= 1,200` LOC per-file ceiling.
   - Remove `toolchain/node/`, `compiler/*.mjs`, and `tooling/**/*.mjs` from Windows and Linux Binary SDK distributions, and record the architectural decision in `ADR-0023`.

## Non-goals

1. Replacing Microsoft's Go TypeScript 7.0.2 type-checking kernel with a clean-room C++20, Zig, or experimental Rust type-checker rewrite.
2. Linking `libtsfg_core_ir`, MLIR, LLVM, or the Go frontend into the shipping game execution runtime (`tsfg_runtime`, `tsfg-runtime`, `tsfg-vm`), which remains 100% pure Zig with zero compiler dependencies.
3. Changing any `tsfg` language rule (`docs/r01-language-contract.md`), dual-memory-plane invariant, `VM === AOT` bitwise execution equivalence rule, `TSFGR05B` v3 bytecode semantics, or public `include/tsfg_runtime.h` host C-ABI symbols.
4. Adding or removing top-level directories in `tcfg` (the Zig Master CLI resides under existing `tooling/tsfgc/`, and the Core IR C-ABI header resides under existing `include/tsfg_core_ir.h`).

## Affected contracts

1. **`tsfg.hir` (`contracts/hir.md`, `contracts/hir.schema.json`, `contracts/registry.json`)**:
   - Retain canonical `tsfg.hir.v1` JSON schema (`0.13.0`) as the human-readable inspection and conformance oracle during Stage A and Stage B1 dual- verification, then register the exact-match `TSFGHIR2` binary envelope specification and advance `tsfg.hir` minor version and `schemaHash` atomically during Stage B2 cutover in accordance with `docs/r00-engineering-charter.md` Section 7 development-format rules.
   - Update `consumer` metadata in `contracts/registry.json` from `compiler/core-ir/unified-pipeline.cpp` JSON CLI intake to the unified C-ABI / binary HIR pipeline entrypoint.
2. **Producer and consumer metadata refresh across `contracts/registry.json`**:
   - Update `producer` and `consumer` pointers on `tsfg.abi`, `tsfg.compiler-service`, `tsfg.core-ir-exchange`, `tsfg.frontend-snapshot`, `tsfg.module-reload`, `tsfg.native-patch`, and `tsfg.tmeta` when retiring `compiler/*.mjs` in favor of `tooling/tsfgc/` Zig modules, while preserving their registered wire schemas (`tsfg.bytecode`, `tsfg.tmeta`, `tsfg.abi`, `tsfg.native-patch`, `tsfg.module-reload`, `tsfg.compiler-service`, `tsfg.core-ir-exchange`) verbatim.
3. **Toolchain Closure and Engineering Charter (`eng/toolchains.lock.json`, `docs/r00-engineering-charter.md`)**:
   - Remove portable `node` from the packaged end-user Binary SDK layout (`eng/build-windows-sdk.mjs` / native packager) and decouple product compilation, LSP, DAP, and SDK smoke verification from Node.js and `npm typescript@5.9.2`. If engineering control scripts under `eng/` retain Node.js during R00/R13 governance transition, scope Node.js strictly to repository-only CI control scripts outside the product Binary SDK closure.
4. **Durable Architecture Decision (`docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md`)**:
   - Record the durable architectural boundary uniting the Zig Master CLI, persistent incremental Go TypeScript 7.0.2 frontend, Binary HIR v2 framing, and in-process C-ABI `libtsfg_core_ir` backend.

## Alternatives

1. **Keep the current four-process Node.js + Go + C++ JSON pipeline (`Status Quo`)**:
   - Rejected because every cold compile pays multi-process spawn and triple JSON text serialization latency, the LSP bridge hits a hard `8 MiB` `SharedArrayBuffer` limit with full-workspace re-transmission on every edit, and the end-user Binary SDK carries an unnecessary `~70-90 MiB` Node.js runtime plus dual TypeScript versions (`5.9.2` and `7.0.2`).
2. **Rewrite the entire TypeScript parser, type checker, borrow checker, and LSP in C++20 or Zig from scratch**:
   - Rejected based on primary-source industry evidence (`dudykr/stc` abandonment, AssemblyScript's loss of unions/mapped/conditional types and official LSP, Luau and Carbon requiring `110,000-200,000+` lines of C++). A clean-room rewrite would discard `65,506` lines of verified Go frontend code and `32,801` lines of frontend tests while degrading TypeScript 7 type parity.
3. **Adopt third-party Rust frontends immediately (`oxc_semantic`, Biome 2.0, or `oxc-project/tsrs`)**:
   - Rejected for immediate production cutover because `oxc_semantic` has zero type checking, Biome 2.0 implements only partial lint heuristics (~75% promise-rule recall), and `oxc-project/tsrs` (announced November 2026) remains experimental without a stable public embedding API for custom scalar, borrow, and HIR passes. Keeping a clean binary HIR + C-ABI seam between the frontend and Zig/`libtsfg_core_ir` preserves future optionality to swap in a C-ABI Rust frontend in 2027+ without touching the Zig Master CLI or MLIR backend.
4. **Implement the Master CLI in Go instead of Zig**:
   - Rejected because `tcfg` already owns the Zig 0.16 runtime, `TSFGR05B` bytecode verifier, register VM, DAP `DebugHook`, profiler, `FunctionCell` hot-reload host, and ABI layout engine (`36,590` lines of Zig). Making Zig the Master CLI allows direct compile-time module sharing with `runtime/bytecode/` and `runtime/vm/`, native C-ABI linking against `libtsfg_core_ir`, zero Go runtime presence in pure bytecode/VM inspection flows, and crisp repository separation (`typescript` remains strictly the Go TS 7 frontend producer; `tcfg` owns the Zig Master CLI, C++/MLIR `core-ir`, and Zig `runtime`).

## Compatibility

1. **Language, Runtime, and Host C-ABI**: 100% compatible. User `.ts` / `.d.ts` source programs, `tsfg.project.json` manifests, `.tpkg` precompiled packages, `.tmeta` reflection envelopes, `.tsfgabi` bindings, `.tpatch` hot-reload bundles, `TSFGR05B` v3 bytecode files, and `include/tsfg_runtime.h` C/C++/Zig host integrations require zero changes.
2. **CLI Surface**: `tsfgc` preserves all existing subcommands, flags, exit codes, and JSON `--report` / `--json` telemetry schemas (`timingsMs` five-stage breakdown), replacing `bin/tsfgc.cmd` + `node.exe` with native `bin/tsfgc.exe` (Windows) and `bin/tsfgc` (Linux).
3. **VS Code Extension (`tooling/vscode-tsfg/`)**: Connects directly to `tsfgc lsp` (which launches/supervises `tsfg-frontend --lsp`) and `tsfgc dap` over standard stdio JSON-RPC 2.0 without requiring Node.js in the target SDK.

## Migration and rollback

Migration proceeds in three gated phases after `E1-E10` completion, separating non-governed additive work from governed contract/SDK cutover:

1. **Phase 1 (Stage A — Additive Go Frontend Incremental Engine & Native `--lsp`, `ECP: none`)**:
   - Land `ParseCache`, `OverlayFS`, multi-core `checkerPool`, single-pass module-graph+HIR intake, `--serve-native`, and `--lsp` in `typescript` `dev` while keeping `--tsfg-hir-v1`, `--tsfg-lsp-v1`, and `--tsfg-module-graph-v1` 100% operational for existing callers.
2. **Phase 2 (Stage B1 — Additive `TSFGHIR2` Binary HIR & `libtsfg_core_ir` C-ABI, `ECP: none`)**:
   - Add `internal/tsfg/binhir` in `typescript` and `include/tsfg_core_ir.h` + `compiler/core-ir/c-abi/` in `tcfg` alongside existing `tsfg-core-ir.exe` CLI; prove 100% round-trip and `VM === AOT` equivalence between JSON `tsfg.hir.v1` and binary `TSFGHIR2` across the full conformance and official TS suites.
3. **Phase 3 (Stage B2 — Zig Master CLI Cutover & Node-Free SDK, gated on `Status: accepted` of `ECP 2026-0012`)**:
   - Build `tooling/tsfgc/` Zig Master CLI, reach 100% parity across all CLI/LSP/DAP/hot-reload/package/fuzz suites, then atomically switch Windows/Linux SDK packagers to native `tsfgc`, remove `toolchain/node/` from SDK bundles, retire superseded `compiler/*.mjs` / `tooling/**/*.mjs` drivers, refresh `contracts/registry.json` and `ADR-0023`, and verify RF-01 two-directory bit-for-bit reproducibility.

**Rollback**: Phases 1 and 2 are strictly additive and reversible via single-commit `git revert` without affecting existing `.mjs` drivers. During Phase 3, if any platform certification or RF-01 reproducibility gate regresses, reverting the Phase 3 cutover commit cleanly restores the prior SDK packaging and registry pointers while preserving all verified Phase 1/2 native libraries.

## Security and licensing

1. **Zero new third-party dependencies**: Stage A reuses existing `Apache-2.0` packages already audited inside the `typescript` fork (`tsc/internal/project`, `tsc/internal/lsp`); Stage B1 and Stage B2 are 100% first-party `MIT` C++20 and Zig 0.16 code inside `tcfg` (`Apache-2.0` in `typescript`), introducing zero new upstream repositories or external crates/modules.
2. **Attack-surface and SBOM reduction**: Removing portable `node.exe` and npm runtime scripts from the shipping Binary SDK eliminates the V8 JIT/JS runtime surface from developer distributions and shrinks the shipped third-party SBOM closure.
3. **Bounds-checked binary framing and memory safety**: `TSFGHIR2` binary decoding enforces strict magic/version/digest headers, checked section offsets, maximum table cardinalities, and UTF-8 validation before constructing Core IR, verified by adversarial mutation fuzzing (`E9` harness extended to `TSFGHIR2`).
4. **Runtime isolation**: `release-audit` static PE32+/ELF64 import and symbol auditing enforces that `tsfg_runtime.dll`/`libtsfg_runtime.so`, `tsfg-runtime`, and `tsfg-vm` contain zero dependency on `tsfg_core_ir`, LLVM, MLIR, or Go binaries.

## Verification evidence

Implementation pull requests referencing this ECP must provide green execution evidence for:

1. **Go Frontend Incremental & LSP Equivalence (`typescript/tsc`)**:
   - `go vet ./cmd/tsfg-frontend/... ./internal/tsfg/...` and `go test -count=1 -race ./cmd/tsfg-frontend/... ./internal/tsfg/...` proving bit-for-bit identical HIR and diagnostics between cold uncached single-threaded runs and warm `ParseCache` + `OverlayFS` + multi-core `checkerPool` runs, plus `> 8 MiB` workspace LSP stress tests.
2. **Binary HIR v2 & `libtsfg_core_ir` C-ABI Equivalence (`tcfg`)**:
   - Bit-for-bit `TSFGR05B` bytecode, `.tmeta`, AOT `.obj`, and SPIR-V output identity between `tsfg.hir.v1` JSON CLI intake and `TSFGHIR2` + `libtsfg_core_ir` C-ABI intake across all R01 conformance, official TypeScript non-JS corpus, and `flagship-swarm-sim` modules, plus 250+ adversarial `TSFGHIR2` binary mutation fuzz rounds with zero crashes or UB.
3. **Zig Master CLI (`tsfgc`) End-to-End & Performance Gates (`tcfg`)**:
   - `zig build test` across `runtime/` and `tooling/tsfgc/`, full R00/R01/Core-IR/VM/AOT/ECS/GPU/Hot-Reload/DAP/Package/Fuzz verification, warm incremental compile latency `< 15 ms` on single-module edits (`>= 10x` speedup over the `~180 ms` 4-process Node+JSON baseline), and zero `node.exe` files in unpacked Windows x64 and Linux x64 Binary SDK bundles.
4. **Governance & Reproducibility Gates**:
   - `eng/ecp-gate.mjs` pass referencing `ECP: docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md`, `workspace-policy` SPDX/LF/kebab-case audit 100% green, all `tcfg` production files `<= 1,200` LOC (`typescript` `.go` files `<= 1,500` LOC), and RF-01 two-directory clean-path SDK build bit-for-bit identity.

## Decision

Accepted by human owner `@ifeuille` on 2026-12-10 following completion of the `E1-E10` full-product evolution baseline and compiler frontend alternatives investigation. Authorized for immediate execution of Phase 1 (Stage A), Phase 2 (Stage B1), and Phase 3 (Stage B2) convergence under `docs/spec/zig-cli-and-native-frontend-convergence.md`, including Stage B2 zero-Node Binary SDK cutover, contract registry refresh, and `ADR-0023` publication.
