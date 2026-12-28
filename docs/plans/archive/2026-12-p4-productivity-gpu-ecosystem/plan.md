<!-- SPDX-License-Identifier: MIT -->

# tsfg v1.x Next-Gen Productivity, Cross-Platform GPU & Engine Ecosystem Plan (P4)

- **Effort ID**: `2026-12-p4-productivity-gpu-ecosystem`
- **Status**: Active (`Wave P4-0` baseline synced & toolchains qualified)
- **Baseline Anchors** (`origin/dev`, fast-forward verified):
  - `tcfg`: `956fe7a85191d00cfa96ffac9c111ab786a2e9e4`
  - `typescript`: `8d7e9433bf269c55b7cc77b7ce4cd2a70f3f3120`
  - `.agents`: `4606f02f801a267ad9051ac1959ba8fe70250aa1`
  - `dong` (downstream validation host): `562e731713f9c14fc9d20989361c73d763189111`
- **Predecessor Foundations**:
  - P0–P1 coroutines, ECS v3, value plane, rollback math, and compartments (`archive/2026-12-p0-p1-coroutines-ecs-v3/`, `ADR-0028`)
  - Zig `0.17.1` runtime & CLI baseline (`archive/2026-12-zig-0-17-1-upgrade/`, `ADR-0029`)
  - Wave V5–V10 pure-VM daScript parity (`archive/2026-12-vm-nextgen-v5-v7/`, `archive/2026-12-vm-dascript-parity/`, `ADR-0030`)
  - Current `v1.0.0` P2–P3 production SDK effort remains tracked separately in `active/2026-12-v1-p2-p3-roadmap/`.

## 1. Strategic Objective

With deterministic gameplay primitives, pure `.tbc` VM parity, and production SDK packaging in place, P4 (`v1.1`–`v1.3`) upgrades `tsfg` from a high-performance deterministic gameplay core into a full commercial game-language toolchain and cross-engine ecosystem across six locked architecture decisions (`D1`–`D6`).

## 2. Locked Architecture Decisions (`D1`–`D6`)

| ID | Domain | Selected Route (What We Do) | Rejected Alternatives (What We Reject) | Governance Boundary |
| :--- | :--- | :--- | :--- | :--- |
| **D1** | Debugging & Desync Forensics | Reuse 318 ns paged CoW `SnapshotRing`, deterministic PRNG, and `TSFGDBG1` for `tsfgc dap` time-travel debugging (step back N frames + edit-and-replay from past frame + `.treplay` flight recorder), `tsfgc replay-diff` binary-search desync locator, and Perfetto / Tracy optional hooks (`TsfgProfilerHooks`). | OS `ptrace` / full memory-page dumps; always-on per-instruction production logging. | Toolchain & opt-in hooks; **0%** production hot-path overhead; `0` contract diff in Wave P4-1. |
| **D2** | Language Ergonomics & Zero-GC Containers | Keep 100% official TypeScript 7.0.2 syntax & Checker compatibility. Add `tsfg-prelude.d.ts` chained vector/fixed-point methods and `.xy`/`.xyz` swizzles, unambiguous contextual `f32`/`fx32` literals, compile-time zero-closure `using` cleanup, value-plane `SmallVec<T, Cap>`, `FixedMap<K, V, Cap>`, `FixedSet<K, Cap>`, `BitSet<N>`, and zero-alloc `arena.format`. | Custom lexer operator overloading; GC-heap `Map` or implicit string concatenation inside `@no_gc`. | Lowered 1:1 in HIR / Core IR to existing opcodes `0..195` (**zero new bytecode opcodes**). |
| **D3** | Versioned Saves & Multi-Host `bindgen` | Build `VersionedCodec<T>` reusing `.tmeta` field evolution rules (direct read, lossless widening, `defaultVal` backfill, unknown-field skip). Expand `tsfgc bindgen` (including `--exports`) to `Vec3f..Mat4f`, `Quatf`, `FixedArray<T, N>`, unboxed `@value` tagged unions, `Handle<T>`, and `TsfgCompartmentHandle`. Add `--lang zig` / `--lang rust` and Godot 4 Stage B / Unreal 5 batched transform column bridges. | External IDL duplication (Protobuf / FlatBuffers); per-entity C-ABI transform sync loops. | `.ts` + `.tmeta` remain single source of truth; zero GC allocations on read-only column views. |
| **D4** | Cross-Platform GPU Compute v3 | Zero embedded RHI inside `libtsfg_runtime`. Three-layer decoupling: (1) offline `tsfgc build --gpu-targets spirv,msl,wgsl,hlsl` + `.tmeta` `KernelLayoutSpec`; (2) stateless 7-function host delegation vtable `TsfgComputeBackendDesc` (including `dispatch_indirect`) + GPU-resident dirty-tracked mirror columns (`GPU_AUTHORITATIVE`) + subgroup ops; (3) header-only reference adapters (`include/extras/`, ~120 lines each) with built-in dynamic Vulkan/Lavapipe retained solely as default self-test backend (compiled out on `ios-arm64` / `wasm32-web`). Typed `u32`-indexed `BindlessBuffers<T>` / `BindlessTextures2D<F>` / `PushConstants<P>` with automatic compiler-emitted `NonUniform` / `NonUniformResourceIndex`, plus WebGPU 1.0 Mega-Buffer virtual page-table fallback and `IndirectDispatchArgs`. | Embedding a custom RHI or statically bundling MoltenVK / Dawn / DXC / Tint / SPIRV-Cross; raw 64-bit GPU virtual pointers (BDA pointer arithmetic); manual `NonUniformResourceIndex` annotations; mandatory per-frame `CPU -> GPU -> CPU` copies. | Single controlled ECP window in Wave P4-4; `libtsfg_runtime` keeps `0` graphics DLL dependencies and `W^X` compliance. |
| **D5** | Parallel ECS v4 & Spatial Acceleration | Thread-local `Accumulate<C>` deferred delta write channel merged deterministically by 4-tuple sort key `(system_idx, worker_chunk_order, local_seq, target_entity)`. Built-in SIMD Zig `ResMut<SpatialGrid2D/3D>` and `Res<StaticBVH>` with CoW snapshot integration and counting-sort rebuild. Compile-time structured concurrency combinators `yield* race(...)` / `yield* all(...)` for form-B value coroutines with lexical-reverse `ACTION_CANCEL`. | Runtime atomic locks or non-deterministic CAS on `Lookup<Write<C>>`; stackful behavior trees or heap-allocated coroutine nodes. | Bit-exact 1-thread == 16-thread `world.stateHash()` and `VM === Stencil === AOT`. |
| **D6** | Team-Scale IDE Productivity | Workspace Find All References, Rename Symbol, Call Hierarchy, and semantic tokens inside `tsfg-frontend --lsp`. Real-time DOD layout Inlay Hints (size, alignment, padding, rows per 64 B cache line, SoA column count, reorder QuickFix when padding > 8 B) for `@component` / `@value` / `@abi` / `@coroutine`. `@stage` parallel Wave & conflict-edge topology panel in `vscode-tsfg`. | Maintaining a second standalone TS analysis plugin decoupled from `tsfg-frontend`. | 100% backed by Go frontend type graph and authoritative `.tmeta` DataLayout output. |

## 3. Five Inviolable Architectural Red Lines

1. **Zero Background Event Loops & Zero Implicit Threads**: All time-travel replay, GPU delegation, profiling hooks, and coroutine `race`/`all` combinators are explicitly frame-stepped.
2. **Bit-Exact `VM === Stencil === AOT` Determinism**: Strict IEEE float mode (`@setFloatMode(.strict)`), `0` FMA, `0` unguarded AVX on `x86-64-v2`, `DISPATCH_TABLE*.run <= 32,768 B`, `0` non-cold `callq`, and bit-exact 1-thread == 16-thread `world.stateHash()`.
3. **100% Official TypeScript 7.0.2 Compatibility & Bytecode Freeze**: Zero custom lexer hacks; **zero new disk bytecode opcodes** — `TSFGR05B 3.1.0` opcodes `0..195` remain frozen across all of P4.
4. **Lightweight Runtime & `W^X` Compliance**: Zero embedded cross-platform RHI, shader compiler, DXC/Tint/SPIRV-Cross, MoltenVK, or LLVM in `libtsfg_runtime`; zero graphics DLL imports in `tsfg_runtime`; default `0` `PROT_EXEC`; split SDK size budgets intact (`< 30 MB` core SDK).
5. **Governance, Policy & Hygiene**:
   - Waves `P4-0`, `P4-1`, `P4-2`, `P4-3`: `0` diff under `contracts/**` (`ECP: none`).
   - Wave `P4-4`: single Two-Stage ECP window (`ECP 2026-0020` committed alone first, followed by contract bump + `ADR-0031`).
   - Repository hygiene: UTF-8 no BOM, LF (`\n`), line-1 SPDX MIT header, ASCII lowercase kebab-case paths, new modules `<= 1,200` lines (`runtime/vm/stencil-*.zig <= 2,500`), canonical sorted RFC 8785 JCS `eng/build-inputs.json`, synced `compiler/core-ir/sources.json` (`0` `libLLVMipo`), `0` local drive paths in `docs/**`, and `docs/benchmarks.md` Round 11 byte-exact (`9,798 B`, SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`).

## 4. Contract Baseline (`contracts/registry.json`)

| Contract Family | Baseline Semver | P4 Policy |
| :--- | :--- | :--- |
| `tsfg.r05-bytecode` | `3.1.0` | **FROZEN** across all P4 waves (opcodes `0..195`, zero additions) |
| `tsfg.tmeta` | `1.5.0` | Unchanged in P4-1..P4-3; Wave P4-4 bump (`1.6.0+`) via `ECP 2026-0020` |
| `tsfg.abi` | `1.4.0` | Unchanged in P4-1..P4-3; Wave P4-4 incremental `struct_size` bump (`1.5.0+`) via `ECP 2026-0020` |
| `tsfg.hir` | `0.15.0` | Unchanged in P4-1..P4-3; Wave P4-4 bump (`0.16.0+`) only if needed for `@gpu_kernel` / `Accumulate` / `race` |
| `tsfg.bytecode` | `0.12.0` | Frozen unless unified Core IR metadata requires non-breaking increment in Wave P4-4 |
| `tsfg.compiler-service` | `1.1.0` | Unchanged in P4-1..P4-3 |
| `tsfg.core-ir-exchange` | `1.0.0` | Unchanged in P4-1..P4-3 |
| `tsfg.frontend-snapshot` | `0.10.0` | Unchanged in P4-1..P4-3 |
| `tsfg.module-reload` | `1.1.0` | Unchanged in P4-1..P4-3 |
| `tsfg.native-patch` | `1.3.0` | Unchanged in P4-1..P4-3 |
| `tsfg.package` | `1.3.0` | Unchanged in P4-1..P4-3 |
| `tsfg.patch-package` | `1.0.0` | Unchanged in P4-1..P4-3 |

## 5. Wave Roadmap & Blast Radius (`P4-0`..`P4-5`)

| Wave | Phase Sheet | Scope | Contract Gate | Target ROI |
| :--- | :--- | :--- | :--- | :--- |
| **Wave P4-0** | [progress.md](progress.md) | Sync `origin/dev` across all repos, qualify 5 toolchains, commit Git-tracked plan & phase sheets | `ECP: none` | Init |
| **Wave P4-1** | [phase-1-wave-p4-1-dap-replay-telemetry.md](phases/phase-1-wave-p4-1-dap-replay-telemetry.md) | Time-travel DAP (`SnapshotRing` + edit-and-replay + `.treplay`), `tsfgc replay-diff`, Perfetto/Tracy opt-in hooks | `ECP: none` | S++ |
| **Wave P4-2** | [phase-2-wave-p4-2-ergonomics-value-containers.md](phases/phase-2-wave-p4-2-ergonomics-value-containers.md) | Vector/fixed chained methods & swizzles, contextual `f32`/`fx32` literals, zero-closure `using`, `SmallVec`/`FixedMap`/`FixedSet`/`BitSet`, `arena.format` | `ECP: none` | S+ |
| **Wave P4-3** | [phase-3-wave-p4-3-versioned-codec-bindgen-render-bridge.md](phases/phase-3-wave-p4-3-versioned-codec-bindgen-render-bridge.md) | `VersionedCodec<T>`, full value-domain `bindgen` + `--lang zig`/`--lang rust`, Godot 4 Stage B & Unreal 5 batched transform bridge | `ECP: none` | S+ |
| **Wave P4-4** | [phase-4-wave-p4-4-gpu-v3-ecs-v4-ide.md](phases/phase-4-wave-p4-4-gpu-v3-ecs-v4-ide.md) | GPU Compute v3 (`spirv,msl,wgsl,hlsl`, 7-fn host vtable, GPU-resident columns, Bindless + auto-`NonUniform` + `DispatchIndirect` + Mega-Buffer fallback), ECS v4 (`Accumulate<C>`, `SpatialGrid`/`FlatBVH`, `race`/`all`), LSP references/rename/DOD hints/Wave topology | Single Two-Stage `ECP 2026-0020` + `ADR-0031` | S / A+ |
| **Wave P4-5** | Final closeout (appended on entry) | Full cross-repo acceptance matrix, SDK audit, benchmark & architecture doc refresh, `git mv` archival to `docs/plans/archive/` | `ECP: none` | Closeout |

## 6. Section 8.3 Acceptance Gates

- **Wave P4-1 Gate**: 100k-entity combat scene with 600-frame time-travel recording adds `< 50 us/frame` overhead; injecting a single 1-bit single-field divergence between two runs yields 100% exact frame, `@system`, `EntityHandle`, and field identification in `tsfgc replay-diff`; production build (DAP off) exhibits `0.0%` frame-time and binary regression.
- **Wave P4-2 Gate**: Rewriting `vec3d-trs-skinning` and combat HUD workloads with chained methods, swizzles, `using`, `FixedMap`/`SmallVec`, and `arena.format` produces zero-allocation instruction streams matching hand-written prefix forms (`gcAllocs == 0`, `200/200` `AOT === VM` bit-exact).
- **Wave P4-3 Gate**: V1 -> V2 -> V3 historical save corpus (added, removed, reordered fields, `i16 -> i32` widening, nested `FixedArray`) decodes 100% losslessly with exact defaults via `VersionedCodec.decode`; C99, C++20, Zig, and Rust `bindgen` hosts pass 500 `--gc-stress` rounds with zero dangling pointers.
- **Wave P4-4 Gate**: Single `@gpu_kernel` particle/Boids source compiles offline and runs end-to-end across Vulkan, Metal, WebGPU, and D3D12 (or validated offline target + reference adapter conformance where physical hardware is absent, logged accurately), with `0` intermediate PCIe copy bytes across 60 GPU-resident frames; Bindless + `DispatchIndirect` two-pass culling across 256+ discrete ECS `DynamicChunk` slots performs `0 B` CPU pre-pack copy and `0 B` inter-frame CPU readback wait, with 100% compiler-emitted `NonUniform` / `NonUniformResourceIndex` on divergent thread indices verified by disassembly; 16-thread parallel `Accumulate<Health>` matches 1-thread `world.stateHash()` bit-for-bit after 60 frames.

## 7. Qualified Toolchain Matrix (Abstract Placeholders)

| Toolchain | Version | Logical Location | Key Build / Test Invocation |
| :--- | :--- | :--- | :--- |
| Go (`tsfg-frontend`) | `go1.26.8 windows/amd64` | `<go-closure-2ae2a692>/go/bin/go.exe` | In `typescript/tsc`: `go test ./internal/tsfg/... ./cmd/tsfg-frontend/...` and `go build ./cmd/tsfg-frontend` (with `GOCACHE`, `GOMODCACHE`, offline file `GOPROXY`) |
| C++20 / MLIR / Core IR | `clang-cl 22.1.6`, `cmake 4.4.3`, `ninja 1.13.2` | `<win-closure-a3936599>` (referenced by `<core-ir-unified-build>/CMakeCache.txt`) + `<mlir-sdk-build>` | `cmake --build <core-ir-unified-build> --target tsfg-core-ir tsfg_core_ir` |
| Zig Runtime & CLI | `0.17.1` | `<win-closure-12ca761a>/zig/zig.exe` | In `runtime/`: `zig build test` / `zig build -Drelease-fast=true` (via `--release=fast`); in `tooling/tsfgc/`: `zig build test` / `zig build` |
| Node (gates & JS tests) | `v24.20.0` | `<win-closure-12ca761a>/node/node.exe` | `node eng/ecp-gate.mjs ...`, `node --test ...` |
| Rust (bindgen host verification) | `rustc 1.100.1` / `cargo 1.100.1` (`stable-x86_64-pc-windows-gnu`) | `<cargo-bin>/rustc.exe`, `<cargo-bin>/cargo.exe` (with `RUSTUP_HOME`, `CARGO_HOME`) | `cargo test` / `rustc` verification for Wave P4-3 `--lang rust` |

### Core IR `sources.json` -> CMake Wiring

`compiler/core-ir/CMakeLists.txt` reads `compiler/core-ir/sources.json` via `string(JSON ...)` and registers it in `CMAKE_CONFIGURE_DEPENDS`, so any source edit automatically reconfigures Ninja/CMake across three groups:
- `common`: OBJECT library `tsfg-core-common` (PIC, linked into DLL, static lib, and CLI)
- `cabi`: SHARED `tsfg_core_ir.dll` (and `tsfg_core_ir_static.lib` combined with `tsfg-core-common`)
- `native`: executable `tsfg-core-ir.exe`

When adding or removing files in `compiler/core-ir/`, update `compiler/core-ir/sources.json`, `eng/core-ir-inputs.mjs` (if applicable), and canonical sorted `eng/build-inputs.json` together, and keep `libLLVMipo` absent.
