<!-- SPDX-License-Identifier: MIT -->

# tsfg

**Static TypeScript for Games & Real-Time Engines.**

`tsfg` compiles a strict, deterministic TypeScript 7.0.2 subset into **verified register bytecode (`.tbc`)**, **native AOT machine code** (`x86-64` & `ARM64`), **WebAssembly (`wasm32-web`)**, and **Vulkan 1.3 SPIR-V compute shaders** — all sharing a single pure-Zig embeddable runtime with bit-exact `VM === AOT` semantics and zero Node.js, Go, or LLVM runtime dependencies.

[Why tsfg](#why-tsfg) · [Platform Matrix](#platform-support) · [Benchmarks](#benchmarks) · [Quick Start](#quick-start) · [Architecture](#architecture) · [CLI](#cli-reference) · [Documentation](#documentation)

---

## Why tsfg

- **Bit-Exact `VM === AOT` Determinism**: One C++20/MLIR/LLVM Core IR lowers `.ts` modules to both predecoded bytecode (`.tbc`) and zero-FMA native/Wasm AOT (`x86-64-v2`/`AVX2`, `ARMv8.0-A`+`NEON`, `Wasm32 SIMD128`) with canonical `+qNaN` normalization and 0-ULP deterministic math.
- **Desktop, Mobile (App Store Safe), and Web/Minigames**: Ships standalone Binary SDKs for Desktop (`Windows x64`, `Linux x64/ARM64`), a 9-target cross-platform runtime matrix, Apple `TsfgRuntime.xcframework` (zero JIT, zero `dlopen` on iOS), Android 16 KB page-aligned artifacts, and `wasm32-web` packages for browsers and WeChat/Douyin Minigames.
- **Live Hot-Reload & Signed `.tpak` Live-Patching**: Develop with three-phase `FunctionCell` live hot-reload (`old native -> VM -> new native`) and `.tweak.json` ECS parameter tuning; ship multi-module static AOT `.o`, `@interpreted` mixed-tier fallback, and Ed25519-signed `.tpak` quiescent frame-end live patching with atomic rollback.
- **Zero-GC Value Plane, Native ECS & GPU Compute**: Fixed-layout `@value` structs, borrow-checked `Span<T>`, epoch-guarded `withScratch` frame arenas, compile-time `@no_alloc`/`@no_gc`/`@no_host_io` effect gates, built-in SoA/AoS `@component`/`@system` ECS, and `@gpu_kernel` SPIR-V compute.
- **Embeddable Pure-Zig C-ABI Runtime**: Link `tsfg_runtime` statically or dynamically via [`include/tsfg_runtime.h`](include/tsfg_runtime.h) (ABI v1, 209 exported `tsfg_*` symbols) from C, C++, Zig, CMake, or Swift/ObjC with custom host allocator delegation and fuel/memory quotas.

> `tsfg` is a statically compiled language and runtime, not a JavaScript engine. It rejects `.js`, `any`, `eval`, dynamic prototype mutation, and implicit boxing at compile time.

---

## Platform Support

| Platform | Target ID | Tier | Baseline & Compliance | Execution Modes | Distribution Artifact |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Windows x64** | `windows-x86_64-msvc` | Tier 1 | `x86-64-v2` + runtime `AVX2` (0-FMA) | `.tbc`, `exe`, `dll`, `hot-dll`, `static-obj`, `.tpak` | Windows SDK (`sdk:windows`) |
| **Linux x64** | `linux-x86_64-gnu` | Tier 1 | `glibc 2.36`, `x86-64-v2` + `AVX2` (0-FMA) | `.tbc`, `exe`, `so`, `hot-so`, `static-obj`, `.tpak` | `tsfg-sdk-linux-x64.tar.gz` + `tsfg-aot-toolchain-linux-x64.tar.gz` |
| **Linux ARM64** | `linux-aarch64-gnu` | Tier 1 | `glibc 2.36`, `ARMv8.0-A` + `NEON` (0-FMA) | `.tbc`, `exe`, `so`, `hot-so`, `static-obj`, `.tpak` | `tsfg-sdk-linux-arm64.tar.gz` + `tsfg-aot-toolchain-linux-arm64.tar.gz` |
| **Web / Minigames** | `wasm32-web` | Tier 1 | Wasm32 + SIMD128 (`auto` / `single`, iOS 16.4+) | `.tbc`, `static-obj`, `wasm`, `hot-wasm`, `.tpak` | `tsfg-v*-wasm32-web-{auto,single}-release.tar.zst` |
| **macOS ARM64** | `macos-arm64` | Tier 2 | macOS 13.0+, DarwinPCS, ad-hoc codesigned | `.tbc`, `exe`, `dylib`, `hot-dylib`, `static-obj`, `.tpak` | `tsfg-runtime-targets-1.0.0.tar.gz` + `TsfgRuntime.xcframework.tar.gz` |
| **Android ARM64** | `android-arm64` | Tier 2 | API 24+, `arm64-v8a`, mandatory 16 KB `PT_LOAD` | `.tbc`, `hot-so`, `static-obj`, `.tpak` (+ NDK `so`/`exe`) | `tsfg-runtime-targets-1.0.0.tar.gz` |
| **iOS & Simulator** | `ios-arm64` / `ios-arm64-sim` | Tier 2 | iOS 16.0+, **zero JIT / zero `dlopen`** | `.tbc`, `static-obj`, `.tpak` (dynamic AOT fail-closed) | `TsfgRuntime.xcframework.tar.gz` + `tsfg-runtime-targets-1.0.0.tar.gz` |
| **OpenHarmony ARM64** | `ohos-arm64` | Tier 2 | `aarch64-linux-ohos`, `ARMv8.0-A` + `NEON` | `.tbc`, `static-obj`, `.tpak` | `tsfg-runtime-targets-1.0.0.tar.gz` |

See [Web Platform Guide](docs/tsfg-web-platform.md) and [ARM64, macOS & Mobile Platforms](docs/tsfg-arm64-platforms.md) for ABI, signing, and packaging specifications.

---

## Benchmarks

Cross-language dual-baseline suite (**22 deterministic workloads**: full 14-benchmark **AreWeFastYet** + 3 **CLBG** + 5 **Game Compute / Host-ABI**, plus **100k-entity `@component + @system` ECS SoA** and **7-mode C11 Host-ABI**, 100% bit-exact checksum & 0-ULP SHA-256 parity on single-core `Intel Xeon Platinum 8481C`, `taskset -c 0`):

| Suite / Metric | `tsfg-vm` (Safe / Fast) | `QuickJS` (`-O2`) | `V8 --jitless` | `LuaJIT -joff` | `tsfg-aot` (Best) | `LuaJIT 2.1 JIT` | `clang++ -O2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game Suite (5, GeoMean)** | 15.45 / **13.46–15.34 ms** | 57.16 ms | 60.10 ms | 44.51 ms | **1.907 ms** (`1.91x` faster than LuaJIT JIT) | 3.644 ms | 0.645 ms |
| **AWFY Micro (9, GeoMean)** | 13.19 / **11.43–12.71 ms** | 20.63 ms | 18.34 ms | 9.60 ms | **1.827 ms** (`1.08x` faster than LuaJIT JIT) | 1.981 ms | 0.461 ms |
| **AWFY Macro (5, GeoMean)** | 17.21 / **14.53–15.84 ms** | 22.43 ms | 15.93 ms | 11.64 ms | **2.951 ms** (`1.42x` faster than LuaJIT JIT) | 4.202 ms | 0.560 ms |
| **CLBG Suite (3, GeoMean)** | 19.87 / **16.95–18.94 ms** | 32.49 ms | 27.27 ms | 10.53 ms | **2.967–3.546 ms** | 2.421 ms | 1.244 ms |
| **Overall 22-Bench GeoMean** | **13.79–15.36** / **13.22–14.73 ms** (`22/22` over QJS) | 28.20 ms | 24.55 ms | 13.64 ms | **2.252 ms** (`1.22x` faster than LuaJIT JIT) | 2.739 ms | 0.595 ms |
| **100k ECS SoA × 60 Frames** | **28.29–34.55 ms** (`23.7x–29.0x` over QJS) | 820.41 ms | 885.53 ms | 135.97 ms | **7.499 ms** strict (0-ULP) / **6.563 ms** `@fast_math` | 8.530 ms | 1.835 ms |
| **C11 Host-ABI (50k calls + 8 KiB)** | **6.63 ms** (`bindgen`) | 10.33 ms (C-API) | — | — | **1.066–1.138 ms** (`eval_i32` / `bindgen`, ~21 ns/call) | — | 0.102 ms (`cpp-virt`) |

- Full 22-workload matrix, 6-round (`R0` -> `R5`) architectural evolution, 0-ULP vs opt-in `@fast_math` AVX2 FMA breakdown, and C11 Host-ABI 7-mode results: **[`docs/benchmarks.md`](docs/benchmarks.md)**
- Harness, workload sources (`suites/`, `suites-tsfg/`, `suites-ablation/`, `native-extra/`) & local reproduction: **[`tests/bench/README.md`](tests/bench/README.md)**
---

## Quick Start

Download a Binary SDK from GitHub Releases (`tsfg-sdk-linux-x64.tar.gz` or `tsfg-sdk-linux-arm64.tar.gz`, plus the matching `tsfg-aot-toolchain-*.tar.gz` for native/cross AOT linking) and add `bin/` to `PATH`:

```sh
# 1. Scaffold a project (templates: minimal | ecs-game | c-host)
tsfgc init ./my-game --template ecs-game

# 2. Build bytecode (.tbc), metadata (.tmeta), ABI (.tsfgabi), and package (.tpkg)
tsfgc build ./my-game --out ./my-game/dist --timings

# 3. Run immediately on the in-process Zig VM
tsfgc run ./my-game/src/main.ts --entry main

# 4. Compile to native AOT (host or cross-target)
tsfgc aot ./my-game/src/main.ts --entry main --mode exe --profile release --run
tsfgc aot ./my-game/src/main.ts --target linux-arm64 --mode static-obj --static-module my_game --profile release-patchable
tsfgc aot ./my-game/src/main.ts --target ios-arm64   --mode static-obj --static-module my_game --profile release-patchable
tsfgc aot ./my-game/src/main.ts --target wasm32-web  --mode static-obj --static-module my_game --profile release-patchable
```

### Example: Zero-GC Frame-Scratch Compute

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

### End-to-End Showcase: 100,000-Entity Swarm Sim

[`examples/flagship-swarm-sim/`](examples/flagship-swarm-sim/README.md) combines `withScratch` spatial hashing, `Vec2f` steering, binary snapshots (`ByteWriter`/`ByteReader`), parallel ECS `CommandBuffer` waves, Vulkan `@gpu_kernel` pipelines, live hot-reload, and a C11 host:

```sh
tsfgc build examples/flagship-swarm-sim
tsfgc run examples/flagship-swarm-sim/src/main.ts --entry runZeroGcTileSimulation --args 256,10
tsfgc aot examples/flagship-swarm-sim/src/main.ts --entry runSwarmSimulation --args 4096,20 --run
```

---

## Architecture

```text
.ts / .d.ts Source
  │
  ▼  tsfg-frontend (TypeScript 7.0.2 Go fork, --serve-native / --lsp)
TSFGHIR2 Binary HIR
  │
  ▼  libtsfg_core_ir (C++20 / MLIR / LLVM 22 unified backend)
  ├──► Verified .tbc + .tmeta / .tpak ──► Zig Predecoded VM (all 9 targets)
  ├──► MLIR -> LLVM (-O2, zero-FMA)   ──► x86-64 / ARM64 / Wasm32 (exe, dll/so/dylib, static-obj, wasm)
  └──► SPIR-V Compute v2              ──► Vulkan 1.3 / Lavapipe GPU Backend
                                                │
                                                ▼
                       Unified Pure-Zig Runtime (tsfg_runtime, include/tsfg_runtime.h)
              [Shared Core Ops | GenGC | FunctionCell Hot-Reload & .tpak | ECS & Job Pool]
```

### Embedding Integrations

Every SDK ships ready-to-use native integration descriptors:
- **C / C++**: [`include/tsfg_runtime.h`](include/tsfg_runtime.h), [`include/tsfg_val_helpers.h`](include/tsfg_val_helpers.h), `tsfgConfig.cmake` (`find_package(tsfg)` with `TSFG_RUNTIME_TARGETS_DIR`), and `tsfg.pc` (`pkg-config`).
- **Zig**: `zig/tsfg_sdk.zig` (target-aware linking across the 9-target runtime matrix).
- **Apple (iOS / macOS)**: `TsfgRuntime.xcframework` with `Headers/module.modulemap` (`@import TsfgRuntime;` / Swift Clang importer).
- **VS Code IDE**: [`tooling/vscode-tsfg/`](tooling/vscode-tsfg/) (zero-dependency extension with LSP, inferred-effect CodeLens, DAP debugging, `.tbc`/`.tmeta` disassembly, and live tweak panel).

---

## CLI Reference

| Command | Purpose |
| :--- | :--- |
| `tsfgc init <dir> [--template minimal\|ecs-game\|c-host]` | Scaffold a project with `tsfg.project.json`, `tsconfig.json`, and editor config |
| `tsfgc check <file.ts>` | Static type, borrow, effect (`@no_alloc`/`@no_gc`/`@no_host_io`), and Core IR check |
| `tsfgc run <file.ts\|.tbc> [--entry fn] [--args ...]` | Compile (if `.ts`), verify, and execute in the in-process Zig VM |
| `tsfgc aot <file.ts> [--target ...] [--mode ...] [--profile ...]` | Emit native/Wasm AOT (`exe`, `dll`/`so`/`dylib`, `hot-*`, `static-obj`, `wasm`) |
| `tsfgc build <project-dir> [--target ...] [--emit ...]` | Build multi-module project artifacts (`.tbc`, `.tmeta`, `.tsfgabi`, `.tpkg`, AOT) |
| `tsfgc pkg verify <file.tpkg>` | Verify `.tpkg` integrity, contract schemas, and exported effect summaries |
| `tsfgc service --watch <entry.ts> [--tier three_phase]` | Live file-watching hot-reload and `.tweak.json` ECS tuning server |
| `tsfgc bench` / `tsfgc trace` / `tsfgc inspect` | Assert `VM === AOT` equivalence, export Chrome/Perfetto traces, inspect artifacts |
| `tsfgc lsp` / `tsfgc dap` | Launch stdio Language Server or VM Debug Adapter Protocol server |
| `tsfgc audit --sdk <dir> [--aot-toolchain <dir>]` | Audit SDKs and binaries (manifests, zero-Node, zero-symlink, GLIBC/ISA, Mach-O, 16 KB ELF) |

For production hosting without compiler binaries, use `tsfg-runtime` (`--info`, `--verify`, `--run`, `--serve`) or link `libtsfg_runtime.a` directly. See [CLI & Project Workflow](docs/sdk/cli-and-project.md) for all flags.

---

## Repository Layout

| Directory | Responsibility |
| :--- | :--- |
| [`compiler/`](compiler/README.md) | `libtsfg_core_ir` C++20/MLIR/LLVM backend, bytecode/AOT/SPIR-V lowering, `stdlib/tsfg-prelude.d.ts` |
| [`runtime/`](runtime/README.md) | Pure-Zig runtime (`build.zig`), bytecode verifier, predecoded VM, GenGC, hot-reload, `.tpak`, ECS, Vulkan 1.3 |
| [`tooling/`](tooling/README.md) | Native Zig CLI (`tooling/tsfgc/`), VS Code extension (`tooling/vscode-tsfg/`), conformance/release auditors |
| `include/` | Public C-ABI v1 headers (`tsfg_runtime.h`, `tsfg_val_helpers.h`, `tsfg_core_ir.h`) |
| `contracts/` | Versioned cross-layer schemas (`1.3.0`), opcodes, diagnostics, traps, and `contracts/registry.json` |
| `examples/` | End-to-end sample projects including [`examples/flagship-swarm-sim/`](examples/flagship-swarm-sim/README.md) |
| [`docs/`](docs/README.md) | SDK guides (`docs/sdk/`), platform guides, architecture specs, ADRs (`docs/adr/`), and ECPs (`docs/proposals/`) |
| `tests/` | Compiler, ABI, VM/AOT differential, ARM64/Web platform, hot-reload, ECS, GPU, and acceptance suites |
| `eng/` | Hermetic control plane (`tsfg-build`), `toolchains.lock.json`, SDK/matrix/XCFramework packagers, CI gates |

---

## Building & Testing from Source

```sh
# Package standalone zero-Node SDKs & cross-platform runtime artifacts
npm run sdk:linux                                              # Linux x64 SDK + AOT toolchain
node eng/build-linux-sdk.mjs --arch arm64                      # Linux ARM64 SDK + AOT toolchain
npm run sdk:windows                                            # Windows x64 SDK
node eng/build-runtime-matrix.mjs                              # 9-target stripped libtsfg_runtime.a matrix
node eng/build-apple-xcframework.mjs                           # Apple TsfgRuntime.xcframework

# Run control-plane, contract, product, and acceptance tests
npm test
npm run typecheck
npm run test:product
npm run test:acceptance
```

Hermetic CI builds run through `eng/tsfg-build` (`prefetch` -> `verify-workspace` -> `build` / `test` / `package` -> `repro-check`) against `eng/toolchains.lock.json`. For Windows host checks, see [Windows Host Development](docs/windows-development.md).

---

## Documentation

- **SDK Guides** ([`docs/sdk/README.md`](docs/sdk/README.md)): [Getting Started](docs/sdk/getting-started.md) · [Language & Types](docs/sdk/language-guide.md) · [CLI & Projects](docs/sdk/cli-and-project.md) · [C/C++ Embedding & ABI](docs/sdk/embedding-c-abi.md) · [GPU & Deployment](docs/sdk/gpu-and-deployment.md)
- **Platform Specs**: [Web & Minigames (`wasm32-web`)](docs/tsfg-web-platform.md) · [ARM64 Linux, macOS, Android & iOS](docs/tsfg-arm64-platforms.md)
- **Architecture & Contracts** ([`docs/README.md`](docs/README.md)): [System Architecture](docs/tsfg-architecture.md) · [Language Contract (R01)](docs/r01-language-contract.md) · [Interpreter Design](docs/interpreter-execution-design.md) · [Benchmarks](docs/benchmarks.md) · [Engineering Charter (R00)](docs/r00-engineering-charter.md) · [Roadmap](docs/tsfg-roadmap.md)

---

## Contributing & Governance

All repository files must pass `eng/workspace-policy.json` (UTF-8 without BOM, LF endings, MIT SPDX headers, approved path casing). Changes crossing governed engineering boundaries (contract schemas, compatibility windows, locked toolchain versions, Tier-1 targets, ADRs, or governed charter sections) follow the two-stage **ECP** process in [`docs/proposals/README.md`](docs/proposals/README.md) (`ECP: docs/proposals/<id>.md`; ordinary fixes and docs use `ECP: none`).

## License

Licensed under the [MIT License](LICENSE). Third-party attributions are recorded in [NOTICE](NOTICE) and `third_party/notices/`.
