<!-- SPDX-License-Identifier: MIT -->

# tsfg

**Static TypeScript for Games & Real-Time Engines.**

`tsfg` compiles a strict, deterministic TypeScript 7.0.2 subset into **verified register bytecode (`.tbc`)**, **native AOT machine code** (`x86-64` & `ARM64`), **WebAssembly (`wasm32-web`)**, and cross-platform **GPU Compute v3** shaders (`SPIR-V 1.5`, `MSL 3.0`, `WGSL 1.0`, `HLSL SM 6.6`) — all sharing a single pure-Zig embeddable runtime with bit-exact `VM === AOT` semantics and zero Node.js, Go, or LLVM runtime dependencies. (Hardware/toolchain verification: Vulkan 1.3/Lavapipe, `spirv-val`, and `dxc -T cs_6_6` are live-verified; `MSL 3.0`/`WGSL 1.0` emission and the 4 header-only GPU adapters in `include/extras/` are offline/syntax-verified.)

[Why tsfg](#why-tsfg) · [Platform Matrix](#platform-support) · [Benchmarks](#benchmarks) · [Quick Start](#quick-start) · [Architecture](#architecture) · [CLI](#cli-reference) · [Documentation](#documentation)

---

## Why tsfg

- **Bit-Exact `VM === AOT` Determinism**: One C++20/MLIR/LLVM Core IR lowers `.ts` modules to both predecoded bytecode (`.tbc`) and zero-FMA native/Wasm AOT (`x86-64-v2`/`AVX2`, `ARMv8.0-A`+`NEON`, `Wasm32 SIMD128`) with canonical `+qNaN` normalization and 0-ULP deterministic math.
- **Desktop, Mobile (App Store Safe), and Web/Minigames**: Ships standalone Binary SDKs for Desktop (`Windows x64`, `Linux x64/ARM64`), a 9-target cross-platform runtime matrix, Apple `TsfgRuntime.xcframework` (zero JIT, zero `dlopen` on iOS), Android 16 KB page-aligned artifacts, and `wasm32-web` packages for browsers and WeChat/Douyin Minigames.
- **Live Hot-Reload & Signed `.tpak` Live-Patching**: Develop with three-phase `FunctionCell` live hot-reload (`old native -> VM -> new native`) and `.tweak.json` ECS parameter tuning; ship multi-module static AOT `.o`, `@interpreted` mixed-tier fallback, `--hybrid-aot` `fnSemanticHash` unboxed bridge (`25.1 ns`), and Ed25519-signed `.tpak` quiescent frame-end live patching with atomic rollback.
- **Zero-GC Value Plane, Native ECS & GPU Compute**: Fixed-layout `@value` structs, borrow-checked `Span<T>`, epoch-guarded `withScratch` frame arenas, `using` cleanup guards (`ScratchMarkGuard`, `ProfilerZoneGuard`, `ByteWriter`), value-plane containers (`SmallVec`/`FixedMap`/`FixedSet`/`BitSet`), `arena.format`, `VersionedCodec<T>`, compile-time `@no_alloc`/`@no_gc`/`@no_host_io` effect gates, built-in SoA/AoS `@component`/`@system` ECS (`Accumulate<C>`, SIMD CoW `SpatialGrid2D/3D`, `StaticBVH`), Form B coroutine `race`/`all`, and GPU Compute v3 (`@gpu_kernel` -> SPIR-V 1.5 / MSL 3.0 / WGSL 1.0 / HLSL SM 6.6 with Bindless + auto-`NonUniform` + `DispatchIndirect`).
- **Embeddable Pure-Zig 3-Plane VM & C-ABI Runtime**: Three-plane `vals[] + tags[] + 16B vregs[]` interpreter with zero-JIT `64-Row Tile-SIMD 2.0`, `SimNode`-style macro-fusion (AOT-class HPC compute with `0` `PROT_EXEC`), opt-in two-phase `W^X` `--stencil` Tier-0.5 emitter, and C-ABI v1 ([`include/tsfg_runtime.h`](include/tsfg_runtime.h), 209 exported `tsfg_*` symbols) with custom host allocator delegation and fuel/memory quotas.

> `tsfg` is a statically compiled language and runtime, not a JavaScript engine. It rejects `.js`, `any`, `eval`, dynamic prototype mutation, and implicit boxing at compile time.

---

## Platform Support

| Platform | Target ID | Tier | Baseline & Compliance | Execution Modes | Distribution Artifact |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Windows x64** | `windows-x86_64-msvc` | Tier 1 | `x86-64-v2` + runtime `AVX2` (0-FMA) | `.tbc`, `exe`, `dll`, `hot-dll`, `static-obj`, `.tpak` | `tsfg-sdk-windows-x64` + `tsfg-aot-toolchain-windows-x64` |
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

Cross-language horizontal suite on single-core `AMD EPYC 9754` (Windows x64, `--pin-cpu 0`, `Zig 0.17.1` / `LLVM 22.1.8`, **pure `.tbc` `TSFGR05B 3.1.0`** — zero `.tmeta` / zero `--hybrid-*` — `suites-tsfg`: **23 deterministic workloads** covering full 14-benchmark **AreWeFastYet** + 3 **CLBG** + 5 **Game Compute / Host-ABI** + **3D `Vec3f/Quatf/Mat4f` TRS Skinning**, plus **100k-entity × 60-frame `@component + @system` ECS SoA**, **100k `SpatialGrid2D`**, **100k CoW Frame Snapshot**, and **cross-tier / host-C ping-pong**, exact checksums & `22/22` 4-mode `fuel`/`instructions` parity):

| Suite / Metric | `tsfg-vm-fast` (`0` `PROT_EXEC`) | `tsfg-vm-stencil` (Opt-in `W^X`) | `tsfg-aot-avx2` (Strict 0-FMA) | `QuickJS` | `V8 --jitless` | `LuaJIT -joff` | `daScript v0.6.5` (`SimNode`) | `LuaJIT JIT` | `V8 JIT` | `clang++ -O2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game Suite (4 / 5, GeoMean)** | 3.322 / **3.271 ms** | 1.937 / **1.910 ms** | 1.198 / **0.725 ms** | 183.34 / 111.94 ms | 109.18 / 65.78 ms | 69.27 / 45.70 ms | 26.39 / 16.01 ms | 4.051 / 2.445 ms | 2.930 / 1.828 ms | 1.220 / 0.755 ms |
| **CLBG Suite (3, GeoMean)** | **2.893 ms** | **1.501 ms** | **1.134 ms** | 76.45 ms | 39.57 ms | 13.72 ms | 14.20 ms | 3.107 ms | 3.226 ms | 2.035 ms |
| **AWFY Micro (9, GeoMean)** | **3.554 ms** | **1.231 ms** | **0.487 ms** | 42.23 ms | 23.99 ms | 12.35 ms | 10.61 ms | 2.317 ms | 1.362 ms | 0.609 ms |
| **AWFY Macro (5, GeoMean)** | **20.557 ms** | **8.068 ms** | **1.228 ms** | 45.36 ms | 17.46 ms | 14.53 ms | 22.69 ms | 4.494 ms | 1.903 ms | 1.264 ms |
| **Overall 22-Bench GeoMean (`GM22`)** | **5.053 ms** (`3.46x` vs `lj-interp`) | **2.143 ms** (`1.21x` vs `V8`, beats `LJ`/`JSC`) | **0.738 ms** (`0.829x` `clang++`, `2.40x` vs `V8`) | 58.08 ms | 30.05 ms | 17.50 ms | 14.41 ms | 2.838 ms | 1.768 ms | 0.890 ms |
| **HPC-9 Data-Parallel Kernels** | **1.728 ms** (`0.997x` `aot-v2`, `1.063x` `clang++`) | **1.486 ms** (`0.960x` `aot-avx2`) | **1.548 ms** | 154.87 ms | 108.20 ms | 51.45 ms | 33.48 ms | 4.823 ms | 4.427 ms | 1.625 ms |
| **HPC-11 (+ `vec3d` + `100k ECS`)** | **2.109 ms** (`1.100x` `aot-v2`) | **1.786 ms** (`1.050x` `aot-avx2`) | **1.701 ms** | 219.56 ms | 153.75 ms | 87.01 ms | 36.84 ms | 5.679 ms | 5.635 ms | 1.569 ms |
| **OOP-11 (Objects / Graphs)** | **7.711 ms** | **1.802 ms** (`3.45x` vs `daScript`) | **0.274 ms** | 20.49 ms | 9.10 ms | 6.00 ms | 6.21 ms | 1.243 ms | 0.628 ms | 0.368 ms |
| **100k ECS SoA × 60 Frames** | **5.693 ms** (`vcol_*`, 0-ULP; 2C `6.945`) | **5.693 ms** (`vcol_*`) | **3.905 ms** (2C `4.725`) | 1,571.45 ms | 1,288.97 ms | 1,908.32 ms* | 318.48 ms | 21.547 ms* | 26.940 ms | 2.701 ms |
| **3D TRS Skinning (65,536 joints)** | **4.705 ms** (2C `4.673`, `0` allocs) | **2.948 ms** (2C `2.902`) | **1.730 ms** (2C `1.712`) | 709.75 ms | 433.45 ms | 448.77 ms* | 10.075 ms* | 6.507 ms* | 10.353 ms | 0.666 ms |
| **100k SpatialGrid2D (rebuild+1k queries)** | **34.048 ms** (`SpatialGrid2D` RF) | **34.048 ms** (`SpatialGrid2D` RF) | **34.048 ms** (`SpatialGrid2D` RF) | 542.63 ms | 341.55 ms | 321.25 ms | 96.18 ms | 16.278 ms | 36.965 ms | 31.980 ms |
| **100k Frame Snapshot (600f, 4096-page CoW / full)** | **10.99 ms** (`4096p` RT)† | **10.99 ms** (`4096p` RT)† | **10.99 ms** (`4096p` RT)† | 475.82 / 719.58 ms | 396.76 / 631.51 ms | 1,734.57 / 1,832.15 ms | 95.46 / 73.52 ms | 19.23 / 40.23 ms | 33.90 / 257.70 ms | 4.62 / 37.70 ms |

*\*`f64`/FMA checksum deltas (`vec3d-trs-skinning` `-73418614` on LuaJIT/`daScript` vs strict `1023377803`; `ecs-100k-soa` `57074825` on LuaJIT/`cpp-o3` vs `-1063894641`). †`tsfg` native `ReleaseFast` snapshot ring (`chk = -3702784`): `cow4096Page = 10.992 ms` (`18.320 us/f`), `cow1Chunk = 0.486 ms` (`0.810 us/f`), `pureCow = 0.024 ms` (`0.039 us/f`, `restoreOk = true`). `cross-tier-vec-pingpong` (100k unboxed calls): `tsfg` `25.127 ns`/call (`13.6 ns` bridge, `0` boxings, `95%/5%` `1.0674x`, `11.504 ns` direct AOT); `host-vec4-pingpong`: `cpp-o2` `10.034 ns`, `luajit-jit` `10.128 ns` (`ffi.load`), `v8-jit` `15.324 ns` (`js-callback-fallback`, `node_api.h` unavailable), `bun` `16.812 ns` (`bun:ffi`).*

- On **pure data-parallel & numerical game compute (`HPC-9` / `HPC-11`)**, zero-JIT **`tsfg-vm-fast`** (`0` `PROT_EXEC`, iOS/Console/Minigame safe) matches `tsfg-aot-v2` (`1.734 / 1.918 ms`) and `clang++ -O2` (`1.625 / 1.569 ms`), and beats **`daScript v0.6.5` (`SimNode` pure interpreter)** by **`19.38x`** on `HPC-9` (`1.728` vs `33.484 ms`) and **`17.47x`** on `HPC-11` (`2.109` vs `36.842 ms`) via `64-Row Tile-SIMD 2.0`, `SimNode`-style macro-fusion, `16B vregs[]`, and `vcol_*` dual-ISA kernels (`awfy-sieve 0.097`, `awfy-nbody 11.502`, `awfy-mandelbrot 23.527`, `game-aabb-raycast 1.022`, `game-packet-codec 0.412 ms`).
- Across **OOP/recursion/graph workloads (`OOP-11`)**, pure `tsfg-vm-fast` (`7.711 ms`) trails `daScript v0.6.5` (`6.211 ms`), while opt-in single-pass `--stencil` (`1.476 ms` warm 23-module compile) reaches **`1.802 ms`** (**`3.45x` faster than `daScript`**).
- On the **full 22-workload `GM22`** (with native JS string `awfy-json`, replacing the old `StringView` UTF-8 shim), **`tsfg-aot-avx2` (`0.738 ms`) beats ALL engines** (incl. `clang++ -O2` `0.890 ms` and `V8 JIT` `1.768 ms` by **`2.40x`**); **`tsfg-vm-stencil` (`2.143 ms`) beats `Bun JSC` (`2.633 ms`), `LuaJIT JIT` (`2.838 ms`), `daScript v0.6.5` (`14.406 ms`), `LuaJIT -joff` (`17.503 ms`), `V8 --jitless` (`30.050 ms`), and `QuickJS` (`58.080 ms`)**, and trails true `V8 JIT` (`1.768 ms`) by `1.21x`. On JS-compatible `suites/`, `tsfg-vm-stencil` reaches **`4.863 ms`** (`2.66x` over `vm-fast 12.929 ms`).
- Full 22-workload horizontal fill, Run 2A/2B/2C/2D tables (`daScript v0.6.5` 26 workloads, 5 specialty benchmarks), historical R0–R15 Linux `Xeon Platinum 8481C` baselines, and Round 11 17-target verification: **[`docs/benchmarks.md`](docs/benchmarks.md)**
- Harness, workload sources (`suites/`, `suites-tsfg/`, `suites-ablation/`, `native-extra/`, `dascript/`) & local reproduction: **[`tests/bench/README.md`](tests/bench/README.md)**
---

## Quick Start

Download a Binary SDK from GitHub Releases (`tsfg-sdk-windows-x64` + `tsfg-aot-toolchain-windows-x64`, `tsfg-sdk-linux-x64.tar.gz` + `tsfg-aot-toolchain-linux-x64.tar.gz`, or `tsfg-sdk-linux-arm64.tar.gz` + `tsfg-aot-toolchain-linux-arm64.tar.gz`) and add `bin/` to `PATH`:

```sh
# 1. Scaffold a project (templates: minimal | ecs-game | c-host)
tsfgc init ./my-game --template ecs-game

# 2. Build bytecode (.tbc), metadata (.tmeta 1.6.0), ABI (.tsfgabi 1.4.0), GPU targets & .tpkg
tsfgc build ./my-game --out ./my-game/dist --gpu-targets spirv,msl,wgsl,hlsl --timings

# 3. Run immediately on the in-process Zig VM or dual-tier test runner
tsfgc run ./my-game/src/main.ts --entry main
tsfgc test ./my-game --dual-tier

# 4. Generate host/export bindings (C11, C++20, Zig, Rust)
tsfgc bindgen --lang rust --input ./my-game/src/host.d.ts --output ./bindings/host.rs --exports --compartment

# 5. Compile to native AOT (host or cross-target)
tsfgc aot ./my-game/src/main.ts --entry main --mode exe --profile release --run
tsfgc aot ./my-game/src/main.ts --target linux-arm64 --mode static-obj --static-module my_game --profile release-patchable
tsfgc aot ./my-game/src/main.ts --target ios-arm64   --mode static-obj --static-module my_game --profile release-patchable
tsfgc aot ./my-game/src/main.ts --target wasm32-web  --mode static-obj --static-module my_game --profile release-patchable
```

### P4 Productivity, ECS v4 & Cross-GPU v3

Wave P4 adds ergonomic value-plane APIs, deterministic parallel ECS v4 primitives, structured Form B concurrency, and cross-platform GPU Compute v3 — all compiled with zero heap boxing and zero new disk opcodes (`0..195`):

```ts
// Chained Vec3f methods & swizzles, zero-closure `using` guards, value-plane containers & arena.format
function frameScratch(arena: ScratchArena, dir: Vec3f): StringView {
  using _zone = profilerZone("frameScratch");
  using _mark = arena.scopeMark();
  using writer = new ByteWriter(arena.allocSpan<u8>(64));
  const fwd: Vec3f = dir.xyz.normalize().scale(2.0);
  const hits = smallVec<u32, 8>();
  const seen = fixedMap<u32, f32, 8>();
  const flags = bitSet<64>();
  hits.push(1);
  seen.set(1, fwd.x);
  flags.set(3);
  return arena.format("x={}", fwd.x);
}

// Deterministic ECS v4 Accumulate<C>, SIMD CoW spatial indices, VersionedCodec<T>, and Form B race/all
@system function impulseStep(vel: Accumulate<Vec3f>, grid: Res<SpatialGrid3D>, bvh: Res<StaticBVH>): void { /* ... */ }
// VersionedCodec.encode / decode (TSFGVC01) supports V1 -> V2 -> V3 schema evolution with zero GC.
// Inside @coroutine @component Form B generators: yield* race(a, b) / yield* all(a, b).

// Cross-GPU v3 bindless buffers + indirect dispatch (SPIR-V 1.5, MSL 3.0, WGSL 1.0, HLSL SM 6.6)
@gpu_kernel({ workgroupSize: [64, 1, 1] })
function cullKernel(bufs: BindlessBuffers<f32>, args: IndirectDispatchArgs, idx: u32): void { /* ... */ }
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
  ├──► Verified .tbc + .tmeta / .tpak ──► 3-Plane Zig VM (Tile-SIMD 2.0 + Macro-Fusion + opt-in W^X --stencil)
  ├──► MLIR -> LLVM (-O2, zero-FMA)   ──► x86-64 / ARM64 / Wasm32 (exe, dll/so/dylib, static-obj, wasm)
  └──► GPU Compute v3 transpiler       ──► SPIR-V 1.5 / MSL 3.0 / WGSL 1.0 / HLSL SM 6.6
                                                │
                                                ▼
                       Unified Pure-Zig Runtime (tsfg_runtime, include/tsfg_runtime.h)
              [Shared Core Ops | GenGC | FunctionCell Hot-Reload & .tpak | ECS v4 & 7-fn GPU HAL]
```

### Embedding Integrations

Every SDK ships ready-to-use native integration descriptors:
- **C / C++ / Zig / Rust**: [`include/tsfg_runtime.h`](include/tsfg_runtime.h), [`include/tsfg_val_helpers.h`](include/tsfg_val_helpers.h), `include/extras/` (Godot 4 `MultiMesh` / UE5 `Mass` bulk bridges + 4 header-only GPU adapters for D3D12, Metal, WebGPU, Godot `RenderingDevice`), `tsfgc bindgen --lang c|cpp|zig|rust`, `tsfgConfig.cmake` (`find_package(tsfg)` with `TSFG_RUNTIME_TARGETS_DIR`), and `tsfg.pc` (`pkg-config`).
- **Zig**: `zig/tsfg_sdk.zig` (target-aware linking across the 9-target runtime matrix).
- **Apple (iOS / macOS)**: `TsfgRuntime.xcframework` with `Headers/module.modulemap` (`@import TsfgRuntime;` / Swift Clang importer).
- **VS Code IDE**: [`tooling/vscode-tsfg/`](tooling/vscode-tsfg/) (zero-dependency extension with LSP cross-file references, safe rename, call hierarchy, semantic tokens, real-time DOD layout Inlay Hints & field-reorder QuickFix, inferred-effect CodeLens, `@stage` parallel Wave & conflict-edge topology panel `tsfg.showStageTopology`, time-travel DAP reverse debugging `stepBack`/`reverseContinue`/`hotReloadAndReplay`/`.treplay`, `.tbc`/`.tmeta` disassembly, and live tweak panel).

---

## CLI Reference

| Command | Purpose |
| :--- | :--- |
| `tsfgc init <dir> [--template minimal\|ecs-game\|c-host]` | Scaffold a project with `tsfg.project.json`, `tsconfig.json`, and editor config |
| `tsfgc check <file.ts>` | Static type, borrow, effect (`@no_alloc`/`@no_gc`/`@no_host_io`), and Core IR check |
| `tsfgc run <file.ts\|.tbc> [--entry fn] [--args ...]` | Compile (if `.ts`), verify, and execute in the in-process Zig VM |
| `tsfgc aot <file.ts> [--target ...] [--mode ...] [--profile ...]` | Emit native/Wasm AOT (`exe`, `dll`/`so`/`dylib`, `hot-*`, `static-obj`, `wasm`) |
| `tsfgc build <project-dir> [--target ...] [--emit ...] [--gpu-targets spirv,msl,wgsl,hlsl]` | Build multi-module project artifacts (`.tbc`, `.tmeta 1.6.0`, `.tsfgabi 1.4.0`, `.tpkg`, AOT, GPU shaders) |
| `tsfgc test <dir\|file.ts> [--dual-tier]` | Run `@test`, `@test_dual_tier`, effect budgets, and deterministic `@property_test` fuzzing |
| `tsfgc bindgen --lang c\|cpp\|zig\|rust --input <file.ts\|.tpkg\|.tmeta> --output <out> [--exports --compartment]` | Generate full value-domain C11, C++20, Zig, or Rust host/export and compartment bindings |
| `tsfgc pkg verify <file.tpkg>` | Verify `.tpkg` integrity, contract schemas, and exported effect summaries |
| `tsfgc service --watch <entry.ts> [--tier three_phase]` | Live file-watching hot-reload and `.tweak.json` ECS tuning server |
| `tsfgc bench` / `tsfgc trace [--trace-perfetto <out.json>]` / `tsfgc inspect` | Assert `VM === AOT` equivalence, export Chrome/Perfetto traces, inspect artifacts |
| `tsfgc lsp` / `tsfgc dap` / `tsfgc replay-diff` | Launch stdio Language Server (references, rename, call hierarchy, DOD hints), time-travel DAP (`stepBack`, `.treplay`), or binary replay bisector |
| `tsfgc audit --sdk <dir> [--aot-toolchain <dir>]` | Audit SDKs and binaries (manifests, zero-Node, zero-symlink, GLIBC/ISA, Mach-O, 16 KB ELF) |

For production hosting without compiler binaries, use `tsfg-runtime` (`--info`, `--verify`, `--run`, `--serve`) or link `libtsfg_runtime.a` directly. See [CLI & Project Workflow](docs/sdk/cli-and-project.md) for all flags.

---

## Repository Layout

| Directory | Responsibility |
| :--- | :--- |
| [`compiler/`](compiler/README.md) | `libtsfg_core_ir` C++20/MLIR/LLVM backend, bytecode/AOT lowering, GPU Compute v3 (`SPIR-V 1.5`/`MSL 3.0`/`WGSL 1.0`/`HLSL SM 6.6`), P4 value containers/`VersionedCodec`/`Accumulate`/Form B `race`/`all`, `stdlib/tsfg-prelude.d.ts` |
| [`runtime/`](runtime/README.md) | Pure-Zig runtime (`build.zig`), bytecode verifier, 3-plane VM (`Tile-SIMD 2.0` + macro-fusion + opt-in `W^X` `--stencil`), GenGC, hot-reload, `.tpak`, ECS v4 (`Accumulate<C>`, SIMD CoW `SpatialGrid2D/3D`, `StaticBVH`, `ReplayRing`), 7-fn `TsfgComputeBackendDesc` GPU HAL + dynamic Vulkan 1.3 |
| [`tooling/`](tooling/README.md) | Native Zig CLI (`tooling/tsfgc/`), VS Code extension (`tooling/vscode-tsfg/`), conformance/release auditors |
| `include/` | Public C-ABI v1 headers (`tsfg_runtime.h`, `tsfg_val_helpers.h`, `tsfg_core_ir.h`) and `include/extras/` (Godot 4 `MultiMesh` / UE5 `Mass` bulk bridges + 4 header-only GPU adapters for D3D12, Metal, WebGPU, Godot `RenderingDevice`) |
| `contracts/` | Versioned cross-layer schemas (`tsfg.r05-bytecode 3.1.0`, `tsfg.tmeta 1.6.0`, `tsfg.abi 1.4.0`, `tsfg.hir 0.15.0`, `tsfg.package` `.tpkg 1.3.0`, `tsfg.patch-package` `.tpak 1.0.0`), opcodes, diagnostics, traps, and `contracts/registry.json` |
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
