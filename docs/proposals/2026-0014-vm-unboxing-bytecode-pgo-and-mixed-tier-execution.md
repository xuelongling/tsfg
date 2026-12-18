<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0014: Split-Plane VM Unboxing, Profile-Guided Bytecode Optimization, Chunk SIMD Opcodes, and First-Launch Mixed-Tier Execution

Status: accepted
Owner: @ifeuille
Affected boundaries: contract-schema, compatibility-window, durable-decision

## Context

With `ECP 2026-0013` establishing signed `TSFGR05B` bytecode `.tpak` archives as `tsfg`'s `W^X`-compliant commercial live-patching mechanism across iOS, consoles, PC, and mobile—and with large game workspaces needing first-launch `AOT + VM` mixed-tier packaging to avoid `5x-10x` native code + debug metadata bloat on cold/long-tail gameplay scripts—the pure Zig register VM (`runtime/vm/`) transitions from a transient development-time shim into a permanent production execution tier.

Primary-source auditing of `tcfg` (`dev` @ `8e98f4b0`) and `typescript` (`dev` @ `e1c870e8de`) identified two groups of concrete architectural bottlenecks:

1. **Interpreter (`runtime/vm/`) structural overhead**:
   - **24-byte fat AoS register slots**: `VmInstance.reg_stack` (`runtime/vm/types.zig`) stores `TypedVal { tag: ValTag, payload: u64, obj_ptr: ?*GcObject }` (`24 B`, `< 3` registers per `64 B` cache line), reading/writing `ValTag` on statically typed arithmetic and forcing `GenGc` (`visitVmRoots` in `runtime/vm/interpreter.zig`) to linearly inspect every live register slot's `tag` during young-generation moving evacuations. Meanwhile, `FnCompiler` (`compiler/core-ir/unified/bytecode/bc-builder.cpp`) reuses virtual register indices across incompatible types via untyped scope watermarks and hardcodes `refRegMask = ~0ULL` (`bc-lower-stmt.cpp:573`).
   - **Per-instruction cold-table pollution and budget checks**: `execFunctionInModule` (`runtime/vm/interpreter.zig:777,786`) touches `ColdSideTable.origPcAt(pc)` to update `self.cur_pc` and checks `self.phys_ops + phys_cost > limits.physical_instructions` on every single instruction dispatch.
   - **Short static superinstruction ceiling and scalar ECS loops**: `runtime/vm/superinstructions.zig` fuses 11 short intra-block patterns (`opcodes 200..212`) without profile-guided cross-function inlining or long macro sequences, while `DynamicColumn` (`runtime/ecs/archetype-storage.zig`) already maintains 16-byte-aligned contiguous `field_buffers` that VM `@system` functions cannot yet drive through chunk-vectorized SIMD opcodes (and `bc-lower-stmt.cpp:318` currently emits `OP_ARRAY_LEN` on integer `chunkCtx` handles).
2. **First-launch `AOT + VM` mixed-tier packaging and cross-tier bridge limitations**:
   - **No tier selection markers**: `compiler/stdlib/tsfg-prelude.d.ts` and `typescript/tsc/internal/tsfg/prelude/prelude.go` (`IsOwnedTsfgFunctionDecorator` in `internal/compiler/program.go:2245`) lack an `@interpreted` function marker, and `.tpkg` / `tsfg.project.json` (`tooling/tsfgc/pkg-manager.zig`, `workspace-build.zig`) lack package-level `executionTier: "aot" | "vm"` selection.
   - **Three concrete split-brain bugs and narrow marshaling in current cross-tier coexistence**:
     1. `runtime/hot-reload/cross-tier.zig` is tightly coupled to `HotReloadRuntime.attached_vm`, `hrCbCallHotI32` supports only `(i32) -> i32`, and legacy `invokeAotModuleDirect` rejects `.ref`, `.array`, `.span`, and `.closure` with `r09-native-abi-unsupported`;
     2. Module globals are split between `vm_inst.globals[slot]` and a single flat `eng.aot.globals[slot]` (causing both VM/AOT divergence and multi-`hot-dll` global slot collisions on the same `TsfgEngineHandle`);
     3. `tsfg_engine_load_module_ex` never allocates a unique engine `cell_base` range for VM modules, causing VM closures passed into AOT `call_indirect` to fail with `TRAP_INVALID_HANDLE`—even though `VmInstance` and `TsfgRt` AOT already share the exact same `R06Runtime` (`GenGc` + `ValueArena`) and identical heap `GcObject` layouts for WTF-8 strings, packed `Array<u8>`, `@value` boxes, `Span<T>`, and closures.

## Goals

1. **Three-Plane SoA Register File, Static Register Classification, and Backedge Budget Hoisting (`N1`)**:
   - Split `VmInstance` register storage (`runtime/vm/reg-file.zig`) from 24-byte `[]TypedVal` into three contiguous SoA planes: `scalar_regs: []align(16) u64` (`8 B`/slot, `8` registers per `64 B` cache line), `ref_regs: []?*GcObject` (`8 B`/slot), and `tag_regs: []ValTag` (`1 B`/slot, preserving 100% compatibility with `TSFGR05B` v3 unions and polymorphic opcodes), paired with typed scalar/reference register bank allocation in `FnCompiler` (`bc-builder.cpp`) and predecode-time `may_hold_ref` bitsets so pure-scalar frames skip `GenGc` stack scanning in O(1) while enforcing zero-UAF `ref_regs` nulling invariants.
   - Eliminate per-instruction `ColdSideTable.origPcAt(pc)` lookups from the hot dispatch loop, split `DebugHook` stepping into a dedicated cold loop, hoist `phys_ops` checks to basic-block headers and loop backedges (deoptimizing to `unfused_stream` when remaining budget `< block_phys_cost` for exact `instructions_executed` parity), and support benchmark-gated `r0..r3` hot scalar register pinning (`>= 2.2x` baseline scalar/mixed speedup and `>= 50%` VM GC root-scan reduction).
2. **Unified Zero-Copy Cross-Tier Engine Substrate and First-Launch `.tpkg` / `@interpreted` Mixed Execution (`N2`)**:
   - Promote cross-tier execution to a first-class runtime subsystem (`runtime/cross-tier/`) directly owned by `TsfgEngine`: unify per-module `ModuleGlobalBlock` tables and global `cell_base` ID ranges across all static AOT `.obj`, `hot-dll`/`hot-so`, and `TSFGR05B` bytecode modules, and provide zero-copy `aot_to_vm_thunk` / `vm_to_aot_thunk` adapters over the shared `GenGc` + `ValueArena` (handling `env_obj <-> r0` lexical environment shifts, all managed/value-plane types, shared semantic fuel, and alternating `AOT -> VM -> AOT` moving-GC root chains and `TsfgTrapInfo` backtraces).
   - Add package-level `"executionTier": "aot" | "vm"` to `tsfg.project.json` and `.tpkg` (`tooling/tsfgc/pkg-manager.zig`, `workspace-build.zig`) with Caller-Tier Monomorphization for unmarked generics, plus controlled function-level `@interpreted({ reason?, allowInHotLoop? })` in `tsfg-prelude.d.ts` and `typescript/tsc/internal/tsfg/` (emitting `TSFG-ERR-CONFLICTING-TIER` on `@gpu_kernel` and `TSFG-WARN-HOT-TIER-CROSSING` when called inside AOT `@system` or `@no_gc` hot loops).
3. **Gameplay-Driven Bytecode Profiling (`.tprof`) and Offline Bytecode PGO Rewriter (`N3`)**:
   - Add zero-default-overhead execution profiling (`runtime/vm/profiler-pgo.zig`, `tsfgc run --collect-profile=<file.tprof>`, and `tsfg_engine_enable_bytecode_pgo_capture`) capturing basic-block N-gram frequencies, branch bias, call/closure `FunctionId` and object-shape IC distributions, and `@system` chunk iteration weights into deterministic `.tprof` (`TSFGTPRF`) artifacts.
   - Build the offline PGO bytecode optimizer (`tooling/tsfgc/` `optimize-bytecode` subcommand) performing guarded small-function/monomorphic inlining (`guard_fn_id` / `guard_shape` with `ColdSideTable` zero-risk fallback to `unfused_stream` and polymorphic anti-thrash tripwires), mapping onto ~64 pre-baked `W^X`-safe runtime macro superinstructions (`runtime/vm/dispatch-macro.zig`), branch-bias block linearization, and local register compaction (`param_count .. reg_count - 1`) with full `ExceptionHandler` and ascending `TSFGDBG1` debug-line remapping.
4. **`DynamicChunk` Chunk-Vectorized SIMD Bytecode Opcodes (`vcol_*`, `N4`)**:
   - Lower eligible `@system` inner loops (free of cross-row dependencies and managed heap allocations) to chunk-vectorized `TSFGR05B` disk opcodes (`174..195`: `vcol_add/sub/mul/mad/min/max/clamp_f32`, `vcol_integrate_2d/3d_f32`, `vcol_dampen_vel_f32`, `vcol_cmp_mask`, `vcol_select_f32`, checked `vcol_div_i32`) operating directly on 16-byte-aligned `DynamicColumn.field_buffers` (`runtime/vm/dispatch-simd.zig`) with `isa_dispatch.activeIsa()` (`x86-64-v2` 4-wide SSE2 / `avx2` 8-wide AVX2), strict `@setFloatMode(.strict)` non-FMA two-step rounding, cold-branch Canonical Quiet NaN normalization, exact first-trap lane stepping, and exact `N + 1` Semantic Fuel parity (`1.1x-1.5x` of native AOT throughput on 100,000-entity ECS workloads while remaining 100% `W^X`-compliant inside `.tpak`).

## Non-goals

1. **Runtime dynamic machine-code generation (No Runtime JIT)**: `tsfg_runtime` never allocates `PROT_EXEC` / `PAGE_EXECUTE_READWRITE` pages at runtime; all PGO specialization and `vcol_*` lowering produce verified static `TSFGR05B` bytecode consuming pre-compiled handlers inside the signed base binary.
2. **Relaxing `VM === AOT` IEEE-754 bitwise determinism or Trap observation order**: fused superinstructions, PGO macro ops, and `vcol_*` vector kernels strictly forbid hardware FMA contraction, associative parallel reduction reordering, FTZ/DAZ flushing, or speculative execution of trapping integer divisions past earlier rows.
3. **Unrestricted per-function `@interpreted` inside tight AOT inner loops without diagnostics**: fine-grained cross-tier transitions inside `@system` / `@no_gc` loops are explicitly warned against (`TSFG-WARN-HOT-TIER-CROSSING`) unless `allowInHotLoop: true` is declared for targeted emergency AOT bug isolation.
4. **Shipping `libtsfg_core_ir`, LLVM, MLIR, or Go inside `tsfg_runtime`**: offline PGO rewriting lives strictly in `tooling/tsfgc/`, keeping the shipping runtime binary 100% pure Zig.

## Affected contracts

1. **Language Prelude & HIR Markers (`compiler/stdlib/tsfg-prelude.d.ts`, `typescript/tsc/internal/tsfg/`, `contracts/hir.*`)**:
   - Declare `@interpreted(options?: { readonly reason?: string; readonly allowInHotLoop?: boolean })` in both `tsfg-prelude.d.ts` and `prelude.go`, whitelist `"interpreted"` in `IsOwnedTsfgFunctionDecorator`, and serialize `"interpreted"` / `"interpreted:allow_hot_loop"` through `Function.Markers` (already supported by `TSFGHIR2` `SECT_STR_REFS` and `contracts/hir.schema.json` `0.14.0` without changing `sizeof(FunctionRec) == 116`).
2. **Package Envelope & Project Manifest (`contracts/package.md`, `contracts/package.schema.json`, `tooling/tsfgc/pkg-manager.zig`)**:
   - Extend `tsfg.package` (`formatVersion: 1`, backward-compatible optional fields) and `tsfg.project.json` with `executionTier: "aot" | "vm"` and cross-tier import/export thunk descriptors.
3. **Bytecode Opcode Set & PGO Profile Specification (`contracts/bytecode.md`, `contracts/tsfg-bytecode.*`, `contracts/registry.json`)**:
   - Assign `TSFGR05B` v3 disk opcode range `174..195` to PGO guards (`guard_fn_id`, `guard_shape`), pre-baked macro superinstructions, `ecs_chunk_len`, and `vcol_*` chunk-vectorized operators (preserving 20-byte disk instruction framing, 48-byte SHA-256 header, fuel-stripped 3-color DFS acyclicity, and 100% backward compatibility with existing v1/v2/v3 bytecode modules), and specify the `.tprof` (`TSFGTPRF` v1) deterministic profile format. If `contracts/bytecode.schema.json` or `contracts/registry.json` is updated for new formal opcode enumerations, advance SemVer, JCS `schemaHash`, and `CURRENT_CONTRACT_SET_ID` in lockstep.
4. **Host Runtime & Core IR C-ABI (`include/tsfg_runtime.h`, `include/tsfg_core_ir.h`, `docs/adr/`)**:
   - Add `tsfg_engine_enable_bytecode_pgo_capture` / `tsfg_engine_flush_bytecode_pgo_profile` to `include/tsfg_runtime.h`, add mixed-tier compilation options to `include/tsfg_core_ir.h`, and record an ADR documenting the split-plane register VM, offline bytecode PGO, `vcol_*` chunk vectorization, and zero-copy mixed-tier architecture.

## Alternatives

1. **Add a platform-specific runtime baseline JIT (e.g., Cranelift, SLJIT, or custom x86-64/ARM64 emitter)**:
   - Rejected because runtime JIT violates `W^X` code-signing policy on iOS, PlayStation, Xbox, and Switch—the exact platforms where `.tpak` bytecode live patching and `executionTier: "vm"` DLC/script packages are required most—while bloating binary size and cross-platform maintenance.
2. **Drop `ValTag` completely from the VM and break `TSFGR05B` v3 union/polymorphic semantics**:
   - Rejected because TypeScript unions (`T | null | undefined`, `i32 | string`), `strict_eq`, `typeof`, and polymorphic container ops (`ScratchSpan<T>` vs `Array<T>` vs `Span<T>`) require runtime tag discrimination. A 3-plane SoA split (`8 B` `scalar_regs` + `8 B` `ref_regs` + `1 B` `tag_regs`) achieves identical `8`-register-per-cache-line L1d density on hot scalar loops and O(1) pure-scalar GC frame skipping while keeping 100% `TSFGR05B` v3 compatibility.
3. **Keep marshaling strings (UTF-16 copy) and copying scalar globals at every `AOT <-> VM` boundary**:
   - Rejected because `VmInstance` and `TsfgRt` AOT already execute against the same `R06Runtime` (`GenGc` + `ValueArena`). Sharing per-module `ModuleGlobalBlock` tables and passing `*GcObject` / `ValueArena` handles directly eliminates O(N) marshaling overhead and removes the `r09-native-abi-unsupported` restriction on objects, arrays, spans, and closures.
4. **Rely solely on scalar PGO without chunk-vectorized `vcol_*` opcodes**:
   - Rejected because scalar interpretation hits a physical dispatch floor around `2.5x-4x` slower than native SIMD AOT on dense ECS `SoA` math, whereas `vcol_*` amortizes bytecode dispatch across `64`-entity `DynamicChunk` columns to reach `1.1x-1.5x` of native AOT without violating `W^X`.

## Compatibility

1. **Existing `TSFGR05B` v1/v2/v3 Bytecode Artifacts**: 100% backward compatible. All existing compiled bytecode modules and `.tpkg` packages verify, predecode, and execute identically on the 3-plane SoA VM without recompilation, automatically gaining the `2.2x+` `N1` speedup.
2. **Build Workflow Without `.tprof` Profiles**: `.tprof` PGO is strictly optional; unprofiled builds default to `N1` (3-plane SoA + backedge budget hoisting + baseline 11-family superinstructions) + compiler-proven `N4` `vcol_*` lowering with zero extra build steps.
3. **Convergence with `ECP 2026-0013` Live Patching**: The unified `runtime/cross-tier/` zero-copy thunks, shared `ModuleGlobalBlock`, and global `cell_base` registry directly power `ECP 2026-0013` `BatchReloadTx` cross-tier patching and `release-patchable` `PatchRedirectTable` `.tpak` redirects for arbitrary parameter/return types.

## Migration and rollback

Implementation proceeds in four bounded milestones while respecting the `<= 1,200` LOC production file ceiling (`runtime/vm/interpreter.zig` at `1,181` LOC and `bc-lower-expr.cpp` at `1,198` LOC are split first into `reg-file.zig`, `debug-exec.zig`, `dispatch-macro.zig`, `dispatch-simd.zig`, `profiler-pgo.zig`, and `bc-lower-calls.cpp`):

1. **Milestone N1 (3-Plane SoA Register File & Backedge Budget Hoisting, `ECP: none`)**:
   - Land `reg-file.zig`, `debug-exec.zig`, typed register bank allocation in `bc-builder.cpp`, `may_hold_ref` predecode analysis, lazy `cur_pc` reconstruction, and basic-block `phys_ops` hoisting; verify 100% exact `ExecutionOutcome` (`value`, `instructions_executed`, `fuel_remaining`, `TSFGDBG1` trap frames) across all R01/R05/DAP tests.
2. **Milestone N2 (Unified `runtime/cross-tier/`, `.tpkg` `executionTier`, and `@interpreted`, `ECP: none` for internal runtime/frontend markers; `ECP: accepted` before any governed `contracts/` schema cutover)**:
   - Unify `ModuleGlobalBlock` and engine `cell_base` allocation across VM and AOT, land zero-copy `aot_to_vm_thunk` / `vm_to_aot_thunk`, add `@interpreted` in `typescript` + `tsfg-prelude.d.ts`, and support `executionTier: "aot" | "vm"` in `tooling/tsfgc/`.
3. **Milestone N3 (`.tprof` Capture & Offline PGO Optimizer)**:
   - Land `profiler-pgo.zig`, `dispatch-macro.zig`, and `tooling/tsfgc/` PGO bytecode rewriter with `ColdSideTable` guard deoptimization and `TSFGDBG1` remapping.
4. **Milestone N4 (`DynamicChunk` `vcol_*` SIMD Opcodes)**:
   - Fix `ecs_for_query` bytecode chunk-length lowering, add `vcol_*` lowering in `compiler/core-ir/unified/bytecode/`, and land dual-ISA zero-FMA `dispatch-simd.zig` handlers.

**Rollback**:
- At runtime, any PGO `guard_fn_id` / `guard_shape` miss or mid-block physical-budget exhaustion immediately deoptimizes in-place to the unmodified `unfused_stream` via `ColdSideTable.origPcAt(pc)`; passing `--no-pgo` or `limits.use_superinstructions = false` disables all fused/PGO/SIMD fast paths cleanly.
- Each milestone is independently revertible on `dev` without invalidating prior `TSFGR05B` v3 artifacts.

## Security and licensing

1. **Zero new third-party dependencies**: 100% first-party `MIT` code in `tcfg` and `Apache-2.0` code in `typescript`.
2. **Verifier-enforced PGO & SIMD memory safety**: Offline PGO-rewritten bytecode is never trusted implicitly; `verifyAndPredecode` re-verifies SHA-256 integrity, register bounds (`< reg_count`), guard target PCs, `TSFGDBG1` monotonicity, and 3-color DFS fuel-stripped CFG acyclicity at load time. Every `vcol_*` handler validates `!col.writable` (`r01-t-borrow-conflict`), `row_count` bounds, and slice aliasing before issuing SIMD stores.
3. **Moving-GC memory safety**: `getManagedObj` enforces `tag.isManagedRef()`, non-ref writes to `may_hold_ref` slots zero `ref_regs[dst] = null`, and `LocalRootSliceHook` / `TsfgAotShadowFrame` root all live pointers across alternating `AOT <-> VM` moving-GC safepoints.

## Verification evidence

Implementation pull requests referencing this ECP must provide green automated evidence for:

1. **N1 — Split-Plane VM Throughput & GC Root-Scan Reduction (`runtime/vm/`, `runtime/gen-gc.zig`)**:
   - 100% pass across all R01/R05 conformance, exact `instructions_executed` / `r01-t-fuel` / `r05-execution-abort-budget` deopt tests, and DAP `DebugHook` inspection tests; `>= 2.2x` single-core VM throughput gain over the 24-byte `TypedVal` baseline on scalar/mixed benchmarks; and `>= 50%` reduction in `GenGc` VM stack root-scan time.
2. **N2 — Mixed-Tier `AOT -> VM -> AOT` Zero-Copy & Moving-GC Stress (`runtime/cross-tier/`, `typescript/`, `tooling/tsfgc/`)**:
   - Three-package alternating `AOT .tpkg -> VM .tpkg -> AOT .tpkg` and `@interpreted` test suite passing `@value` structs, `Span<f32>`, packed `Array<u8>`, `Handle<T>`, closures with lexical `env_obj`, and WTF-8 strings under 64+ forced young-gen moving-GC cycles with zero UAF/leaks, bit-identical CRC32 vs pure AOT, and verified `TSFG-ERR-CONFLICTING-TIER` / `TSFG-WARN-HOT-TIER-CROSSING` compiler diagnostics.
3. **N3 — `.tprof` PGO Speedup & 100% Guard-Miss Deoptimization (`tooling/tsfgc/`, `runtime/vm/`)**:
   - Gameplay state-machine and business-logic suite reaching `2.5x-4x` of native AOT time after `.tprof` PGO optimization, plus adversarial unprofiled input tests triggering 100% `guard_fn_id` / `guard_shape` misses with zero-error fallback to `unfused_stream`, anti-thrash tripwire stabilization, and exact `TSFGDBG1` trap line/column preservation.
4. **N4 — `DynamicChunk` `vcol_*` SIMD Throughput & Bitwise Determinism (`runtime/vm/dispatch-simd.zig`)**:
   - `flagship-swarm-sim` integration and spatial-grid `@system` modules executed under `"executionTier": "vm"` on 100,000 entities for 60 frames reaching `1.1x-1.5x` of native AOT frame time, with 60-frame binary world digest matching `AOT(x86-64-v2)`, `AOT(avx2)`, and `TSFG_FORCE_ISA=x86-64-v2` 100% bit-for-bit (including Canonical Quiet NaN and first-row integer divide-by-zero trap tests).
5. **Governance & Policy Gates**:
   - `go vet` + `go test -count=1 -race ./cmd/tsfg-frontend/... ./internal/tsfg/...` 100% green (`<= 1,500` LOC per `.go` file), `zig build test` across `runtime/` and `tooling/tsfgc/` 100% green (`<= 1,200` LOC per modified `tcfg` production file), and 250+ binary mutation fuzz rounds over `.tprof` and `vcol_*` bytecode with zero crashes.

## Decision

Accepted by human owner `@ifeuille` on 2026-12-14 onto the `dev` baseline (`tcfg@01d09bf8`, `typescript@e1c870e8de`, paired with `ECP 2026-0013`). Authorized for execution of `N1`-`N4` under `docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md`, including split-plane SoA register unboxing, unified zero-copy `runtime/cross-tier/`, `.tpkg` `executionTier` and `@interpreted` mixed-tier support, `.tprof` offline bytecode PGO, `vcol_*` chunk SIMD opcodes, governed `contracts/` schema updates, and ADR publication.
