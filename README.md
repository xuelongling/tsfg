<!-- SPDX-License-Identifier: MIT -->

# tsfg

**tsfg (TypeScript for Games)** is a statically compiled language, toolchain, and embeddable runtime built for game engines and real-time simulations.

Writing in a strict, deterministic TypeScript 7.0.2 subset, you compile a single `.ts` codebase into both verified register bytecode (`.tbc`) and native `x86-64` machine code (`.exe` / `.dll` / `.so`) with identical semantics, zero-marshaling C-ABI memory layout, live three-phase hot-reload, built-in data-oriented ECS, and Vulkan 1.3 GPU compute.

`tsfg` is not a JavaScript runtime and does not execute `.js`, `any`, `eval`, dynamic prototype mutation, or implicit boxing. Its shippable runtime is pure Zig with zero dependencies on Node.js, Go, MLIR, or LLVM.

---

## Features

- **Dual-Tier Execution (`VM === AOT`)**: A single C++20/MLIR/LLVM Core IR lowers `.ts` modules to both load-time predecoded bytecode (with 11 superinstruction fusion classes) and native `x86-64-v2` / runtime-dispatched zero-FMA `AVX2` binaries with bit-exact IEEE-754 equivalence.
- **Dual Memory Planes & Static Effect Gates**:
  - *Value plane*: Fixed-layout `@value` structs, borrow-checked `ReadSpan<T>` / `Span<T>`, epoch-guarded per-frame scratch allocation (`withScratch` / `ScratchSpan<T>`), SIMD value math (`Vec2f..Mat4f`), and explicit-endian zero-allocation binary codecs (`ByteReader` / `ByteWriter`).
  - *Reference plane*: Incremental generational moving GC (`Handle<T>` / shadow frames) isolated from native pointers, backed by compile-time `@no_alloc`, `@no_gc`, and `@no_host_io` call-graph verification.
- **Native Data-Oriented ECS**: Built-in `@component` and `@system` primitives with dual-layer (`SoA` + `AoS`) archetype storage, `Query` filters (`Read`, `Write`, `With`, `Without`, `Changed`), work-stealing parallel waves, and deterministic `(system_idx, chunk_id, row_idx, local_seq)` `CommandBuffer` replay.
- **Vulkan 1.3 GPU Compute**: `@gpu_kernel` functions compile directly from Core IR to SPIR-V (1D/2D/3D workgroups, `WorkgroupShared` memory, barriers, 32-bit integer atomics, and zero-glue ECS `SoA` <-> Vulkan multi-pass buffer bridging) with automatic Mesa Lavapipe software fallback.
- **Three-Phase Live Hot-Reload & Parameter Tweaking**: Per-function `FunctionCell` transitions (`old native -> bytecode VM -> new native`) patch live logic without unwinding active frames, alongside atomic `.tweak.json` dual-column ECS parameter updates.
- **Embeddable C-ABI Runtime**: Link `tsfg_runtime` statically or dynamically via `include/tsfg_runtime.h` (ABI v1) from C, C++, or Zig hosts with deterministic fuel/depth budgets and zero compiler bloat.
- **Zero-Node Native SDK & IDE Tooling**: Standalone Windows x64 and Linux x64 Binary SDKs ship the native Zig master CLI (`tsfgc`) and a zero-dependency VS Code extension (`tooling/vscode-tsfg/`) featuring persistent LSP, inferred-effect CodeLens, DAP debugging, virtual `.tbc`/`.tmeta` disassembly, and live tweak panels.

---

## Quick Start

Extract a standalone `tsfg-windows-x64-sdk` or `tsfg-linux-x64-sdk` archive (or build one from source via `npm run sdk:windows` / `npm run sdk:linux`) and add `bin/` to your `PATH`:

```sh
# 1. Scaffold a new project (templates: minimal | ecs-game | c-host)
tsfgc init ./my-game --template ecs-game

# 2. Build verified bytecode (.tbc), metadata (.tmeta), ABI (.tsfgabi), and package (.tpkg)
tsfgc build ./my-game --out ./my-game/dist --timings

# 3. Execute immediately on the in-process Zig Bytecode VM
tsfgc run ./my-game/src/main.ts --entry main

# 4. Compile to a native executable (with detached debug symbols) and run
tsfgc aot ./my-game/src/main.ts --entry main --mode exe --profile release --run
```

### Example: Zero-GC Scratch Compute

```ts
@no_alloc
@no_gc
@no_host_io
export function histogramSum(src: ReadSpan<u32>): u32 {
  return withScratch((arena: ScratchArena): u32 => {
    const counts: ScratchSpan<u32> = arena.allocSpan<u32>(16);
    for (let i: u32 = 0; i < src.length; i++) {
      const bucket: u32 = src[i] & 15;
      counts[bucket] = counts[bucket] + 1;
    }
    let acc: u32 = 0;
    for (let i: u32 = 0; i < counts.length; i++) {
      acc = acc + counts[i] * (i + 1);
    }
    return acc;
  });
}
```

### 100,000-Entity End-to-End Showcase

See [`examples/flagship-swarm-sim/`](examples/flagship-swarm-sim/README.md) for a multi-module 100k-entity swarm and projectile simulation combining `withScratch` spatial hashing, `Vec2f` steering, `ByteWriter`/`ByteReader` binary snapshots, parallel ECS `CommandBuffer` waves, two-pass Vulkan `@gpu_kernel` pipelines, live hot-reload, and a C11 host (`host/host-main.c`):

```sh
tsfgc build examples/flagship-swarm-sim
tsfgc run examples/flagship-swarm-sim/src/main.ts --entry runZeroGcTileSimulation --args 256,10
tsfgc aot examples/flagship-swarm-sim/src/main.ts --entry runSwarmSimulation --args 4096,20 --run
```

---

## CLI Reference (`tsfgc` & `tsfg-runtime`)

`tsfgc` is the native Zig developer CLI driving the persistent Go frontend (`tsfg-frontend --serve-native`), in-process `libtsfg_core_ir`, the Zig bytecode verifier/VM, and `lld`:

| Command | Description |
| :--- | :--- |
| `tsfgc init <dir> [--template minimal\|ecs-game\|c-host]` | Generate a ready-to-run project with `tsfg.project.json`, `tsconfig.json`, and VS Code configs |
| `tsfgc check <file.ts>` | Run static type, borrow, effect, and Core IR verification without emitting artifacts |
| `tsfgc run <file.ts\|.tbc> [--entry fn] [--args ...]` | Compile (if `.ts`), verify, and execute in the in-process Zig VM (`--unfused`, `--fuel`, `--profile-trace`) |
| `tsfgc aot <file.ts> [--mode exe\|dll\|so] [--profile debug\|release]` | Compile to a native executable or shared library (`--target`, `--entries`, `--fast-dev`, `--run`) |
| `tsfgc build <project-dir> [--aot] [--strip-reflection]` | Build multi-module project artifacts (`.tbc`, `.tmeta`, `.tsfgabi`, `.tpkg`, bindings, optional native binary) |
| `tsfgc pkg verify <file.tpkg>` | Verify precompiled `.tpkg` package integrity, contract schemas, and exported effect summaries |
| `tsfgc bench [filter\|path] [--json] [--report out.json]` | Run standard workloads and assert 3-way `VM(fused) === VM(unfused) === AOT` bit-exact equivalence |
| `tsfgc trace <entry.ts> [--tier vm\|aot] [--gpu] --out trace.json` | Export unified Chrome Tracing / Perfetto timelines across `compile`, `exec`, `gc`, `ecs`, and `gpu` domains |
| `tsfgc inspect <artifact>` | Dump structured JSON summaries for `.tbc`, `.tmeta`, `.tsfgabi`, `.tpkg`, or `.d.ts` artifacts |
| `tsfgc service --watch <entry.ts> [--tier three_phase]` | Run the live file-watching hot-reload and `--tweak-file` ECS parameter tuning service |
| `tsfgc lsp` / `tsfgc dap` | Launch the stdio JSON-RPC 2.0 Language Server or in-process VM Debug Adapter Protocol server |
| `tsfgc audit --sdk <dir> [--skip-isa]` | Audit a Binary SDK for manifest hashes, zero-Node isolation, PE32+/ELF64 imports, and `x86-64-v2` ISA bounds |

For production deployment without compiler dependencies, `tsfg-runtime` executes verified `.tbc` modules directly or hosts a persistent JSON-RPC session:

```sh
tsfg-runtime --info
tsfg-runtime --verify ./dist/game.tbc
tsfg-runtime --run ./dist/game.tbc main --args 6,4
tsfg-runtime --serve ./dist/game.tbc --tmeta ./dist/game.tmeta
```

---

## Architecture

```text
.ts / .d.ts Source
  │
  ▼  tsfg-frontend (TypeScript 7.0.2 Go fork, --serve-native TSFGIPC1 / --lsp)
TSFGHIR2 Binary HIR
  │
  ▼  libtsfg_core_ir (C++20 / MLIR / LLVM unified backend, include/tsfg_core_ir.h)
  ├──► Verified .tbc Bytecode + .tmeta ──► Zig Predecoded VM (runtime/vm/)
  ├──► MLIR -> LLVM (-O2, zero-FMA)    ──► Native x86-64-v2 / AVX2 .exe, .dll, .so
  └──► SPIR-V Compute v2               ──► Vulkan 1.3 / Lavapipe GPU Backend (runtime/gpu/)
                                                  │
                                                  ▼
                         Unified Zig Runtime (tsfg_runtime, include/tsfg_runtime.h)
                   [Shared Core Ops | GenGC | FunctionCell Hot-Reload | ECS & Job Pool]
```

### Repository Layout

| Directory | Responsibility |
| :--- | :--- |
| [`compiler/`](compiler/README.md) | `libtsfg_core_ir` C++20/MLIR/LLVM unified Core IR, bytecode/AOT/SPIR-V lowering, and `stdlib/tsfg-prelude.d.ts` |
| [`runtime/`](runtime/README.md) | Pure Zig runtime (`build.zig`), bytecode verifier, predecoded VM, generational GC, hot-reload, ECS, and Vulkan 1.3 backend |
| [`tooling/`](tooling/README.md) | Native Zig master CLI (`tooling/tsfgc/`), VS Code extension (`tooling/vscode-tsfg/`), conformance, diff, fuzz, and release auditors |
| `include/` | Public C-ABI headers: `tsfg_runtime.h` (game host & AOT runtime ABI v1) and `tsfg_core_ir.h` (compiler embedding ABI v1) |
| `contracts/` | Versioned cross-layer schemas, opcodes, diagnostics, traps, and `contracts/registry.json` |
| `examples/` | End-to-end sample projects including [`examples/flagship-swarm-sim/`](examples/flagship-swarm-sim/README.md) |
| [`docs/`](docs/README.md) | User SDK documentation (`docs/sdk/`), architecture specs, ADRs (`docs/adr/`), and ECPs (`docs/proposals/`) |
| `tests/` | Unit, compiler, VM/AOT differential, hot-reload, ECS, GPU, conformance, and release hardening test suites |
| `eng/` | Hermetic build control plane (`tsfg-build`), content-locked toolchains (`toolchains.lock.json`), SDK packagers, and CI gates |

---

## Building & Testing from Source

`tsfg` supports two Tier-1 targets (`windows-x86_64-msvc` and `linux-x86_64-gnu`, baseline ISA `x86-64-v2` with runtime-detected `AVX2` dispatch for pure `@system` SoA kernels).

### Packaging Standalone Binary SDKs & Running Tests

From a materialized workspace with the locked toolchains available:

```sh
# Package self-contained zero-Node Binary SDKs (includes SBOM, SHA-256 manifest, and Ed25519 provenance signature)
npm run sdk:windows
npm run sdk:linux

# Run engineering control-plane, contract, and language oracle tests
npm test
npm run typecheck

# Run full compiler, VM, AOT, differential, hot-reload, ECS, GPU, and acceptance suites
npm run test:product
npm run test:acceptance
```

### Hermetic Build Control Plane

Reproducible builds and CI verification run through `eng/tsfg-build` (Linux) and `eng/tsfg-build.cmd` (Windows) against content-locked tool closures in `eng/toolchains.lock.json`:

- `prefetch` — the only network-enabled step; downloads and hash-verifies the pinned toolchain closure into `TSFG_CACHE_DIR`.
- `verify-workspace` — offline verification of multi-repo manifest identities, clean worktrees, and workspace policy.
- `build` / `test` / `package` — offline sandboxed compilation, runtime/compatibility verification, and deterministic archive packaging with detached debug symbols (`.pdb` / `.debug`); pass `--dev` on `build`/`test` for uncommitted local iteration.
- `repro-check` — build-free comparator asserting byte-for-byte Reproducibility Set identity across two independent producer workspaces.

For local Windows host check workflows, see [Windows host development checks](docs/windows-development.md).

---

## Documentation

- **SDK User Documentation** ([`docs/sdk/README.md`](docs/sdk/README.md))
  - [Getting Started](docs/sdk/getting-started.md)
  - [Language & Type Guide](docs/sdk/language-guide.md)
  - [CLI & Project Workflow](docs/sdk/cli-and-project.md)
  - [C/C++ Embedding & ABI Reference](docs/sdk/embedding-c-abi.md)
  - [GPU Compute, Deployment & Verification](docs/sdk/gpu-and-deployment.md)
- **Engineering & Architecture** ([`docs/README.md`](docs/README.md))
  - [System Architecture](docs/tsfg-architecture.md)
  - [Language Contract (R01)](docs/r01-language-contract.md)
  - [Interpreter Execution Design](docs/interpreter-execution-design.md)
  - [Engineering Charter (R00)](docs/r00-engineering-charter.md) & [Roadmap](docs/tsfg-roadmap.md)

---

## Contributing & Governance

Repository files must comply with `eng/workspace-policy.json` (UTF-8 without BOM, LF line endings, SPDX license headers, and approved path casing).

Changes to governed engineering boundaries (contract schemas, compatibility windows, build inputs/identity, locked toolchain major/minor versions, Tier-1 targets, repository topology, ADRs, or governed charter sections) follow the two-stage **Engineering Change Proposal (ECP)** process in [`docs/proposals/README.md`](docs/proposals/README.md):

1. Land and accept the proposal under `docs/proposals/<year>-<sequence>-<slug>.md` first.
2. Reference the accepted base-commit proposal in the implementation pull request body:
   ```text
   ECP: docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md
   ```
   Ordinary implementation, bug-fix, and documentation pull requests that do not cross a governed boundary use `ECP: none`.

---

## License

Licensed under the [MIT License](LICENSE). Third-party notices and toolchain attributions are recorded in [NOTICE](NOTICE) and `third_party/notices/`.
