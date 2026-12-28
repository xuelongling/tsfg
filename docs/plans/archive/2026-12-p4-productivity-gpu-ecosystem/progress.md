<!-- SPDX-License-Identifier: MIT -->

# P4 Progress Tracker (`2026-12-p4-productivity-gpu-ecosystem`)

- **Master Plan**: [plan.md](plan.md)
- **Active Branch**: `dev` (daily integration; `dev -> main` remains human-controlled)
- **Last Updated**: `2026-12-28` (`Wave P4-5` complete; effort archived to `docs/plans/archive/2026-12-p4-productivity-gpu-ecosystem/`)

## 1. Repository Final OIDs (`dev`)

| Repository | Branch | HEAD OID (pre-archive) | Working Tree Status |
| :--- | :--- | :--- | :--- |
| `tcfg` | `dev` | `7ccf4a4a58cb16aea9bf8725c8123b23f8f5eec4` (+ Wave P4-5.2 closeout/archive commit) | Clean post P4-5 integration (`ECP 2026-0020`: `3cfbabfd` -> `3a1d092b`, `0` `contracts/**` diff since `3a1d092b`) |
| `typescript` | `dev` | `716c8aa6ba353f871004007276ec0560d567994c` (+ README refresh commit if updated) | Clean (`feat/p4-5a` `d1cdf636` merged onto `97e1acbd`) |
| `.agents` | `dev` | `4606f02f801a267ad9051ac1959ba8fe70250aa1` | Clean |
| `dong` (downstream validation) | `dev` | `562e731713f9c14fc9d20989361c73d763189111` | Clean except pre-existing untracked `dong/third_party/harfbuzz` untouched |

## 2. Wave Status Table (`P4-0`..`P4-5`)

| Wave | Scope | Contract Gate | Status | Commits | Verification Summary |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Wave P4-0** | Repo sync, 5-toolchain qualification, plan & phase docs | `ECP: none` | Complete | `7b3ae714` | All 4 repos ff-synced; Go/CMake+Core-IR/Zig/Node/Rust qualified; `0` `contracts/**` diff |
| **Wave P4-1** | Time-travel DAP, `tsfgc replay-diff`, Perfetto/Tracy hooks | `ECP: none` | Complete (signed off) | `6934f788` (`04e7b1ce`), `5a985df1` (`591e42be`), `0ac2ff4b` (`100ee1f0`), `1e51a7c2` | `runtime` `2,345/2,345` (`0.067–0.077 us/f` pure CoW, `25.828–26.714 us/f` 1 chunk CoW + event/f Debug `< 50 us/f`); `tsfgc` `73/73`; P4-1 E2E `3/3` (`1.64s`); ISA `fma=0/avx=0/vex=0/evex=0`; `HASH_MISMATCH=0`; `ecp-gate` `passed` |
| **Wave P4-2** | Vector/fixed methods & swizzles, contextual literals, `using`, zero-GC containers, `arena.format` | `ECP: none` | Merged & verified (signed off) | `ts` `6a6a27e7` (`9cfdce61`), `tcfg` `6422f77b` (`c8f91fc4`), `a52e237a` (`08ea12e6`) + closeout `7a56a3bd` | `eng/build-inputs.json` `474` entries; P4-2 E2E `3/3` (`VM === Stencil === AOT`, `gcAllocCount=0`, `arenaUsedBytes=0`, `r01-t-bounds` traps, 3 negative checks); prelude parity `3/3`; `runtime` `2,345/2,345`; `tsfgc` `73/73`; `run-aot-diff` `200/200 MATCH`; ISA `fma=0/avx=0`; `HASH_MISMATCH=0` (`20/20`); `ecp-gate` `passed` |
| **Wave P4-3** | `VersionedCodec<T>`, full value-domain `bindgen` (`zig`/`rust`), Godot 4 Stage B & UE5 batch bridge | `ECP: none` | Complete (signed off) | `ts` `dd584e12` (`76c65e7b`), `tcfg` `1eb16985` (`a67aa5f2`), `d81c3bc0` (`231d624a`), `5b3f15b8` (`06f7cd56`) + `31df4a4c` | `eng/build-inputs.json` `482` entries; P4-3 E2E `3/3` (`TSFGVC01` `V1->V2->V3` + traps `VM === Stencil === AOT`; C11/C++20/Zig/Rust `500r` `gc_stress` + borrow-escape reject; `100k` Godot4/UE5 `1` submit each); prelude parity `3/3`; bindgen `3/3`; `runtime` `2,104/2,104` + 2 cached (`17/17` steps); `tsfgc` `75/75`; `run-aot-diff` `200/200 MATCH`; ISA `fma=0/avx=0`; `HASH_MISMATCH=0` (`25/25`); `ecp-gate` `passed` |
| **Wave P4-4** | GPU Compute v3, ECS v4 (`Accumulate`, `SpatialGrid`/`StaticBVH`, `race`/`all`), LSP DOD & Wave topology | Two-Stage `ECP 2026-0020` + `ADR-0031` | Complete | `ts` `1818e363` (`21c51b13`), `c020933a` (`07085114`), `97e1acbd` (`d0317fd8`); `tcfg` `3cfbabfd` -> `3a1d092b`, `71d90de1` (`c7b02a6d`), `f98438a2` (`b4bbeb3a`), `1ac80e35` (`86fbef0f`), `b36a5dd8` | `eng/build-inputs.json` `502` entries (`111,243 B`); `ts` Go `11/11` tested pkgs; `p4-4a` `3/3` + Lavapipe Zig `2/2`; `p4-4b` `2/2` (`VM === Stencil === AOT`); `p4-4c` `4/4` + `native-lsp-launch` `3/3` + `vscode-extension-and-cli-dx` `5/5`; prelude parity `3/3`; `runtime` `2,418/2,418`; `tsfgc` `76/76`; `run-aot-diff` `200/200 MATCH`; `HASH_MISMATCH=0`; `ecp-gate` `passed` |
| **Wave P4-5** | Two-axis review remediation, `wasm32` fix, split SDK audit, full regression sweep, docs refresh & archival | `ECP: none` (post-`3a1d092b`) | Complete (archived) | `ts` `716c8aa6` (`d1cdf636`); `tcfg` `7ccf4a4a` (`2c43dcd9`, `7af30eba`) + closeout/archive commit | Fixed `engine.zig:1317` `wasm32` `u64` clamp; `ts` Go `11/11`; `runtime` `2,439/2,439` (`17/17`, `ReplayRing` `25.603–26.613 us/f`); `tsfgc` `77/77` (`4/4`); `run-aot-diff` `200/200 MATCH`; `p4-1` `4/4`, `p4-2` `3/3`, `p4-3` `3/3`, `p4-4a` `5/5`, `p4-4b` `3/3`, `p4-4c` `5/5`; `bindgen` `3/3`, `module-graph-and-prelude-parity` `3/3`, `contract-kit` `2/2`, `protocols-and-rf01` `6/6`, `contract-compatibility-cli` `14/14`, `workspace-policy-cli` pass, `native-lsp-launch` `3/3`, `vscode-extension-and-cli-dx` `5/5`, `hardening` `6/6`, `linux-cross-build` `3/3`, `tests/web` `24/24`; split SDK `82`/`84` files, `17.92 MB`, `tsfg_runtime.lib` `5,896,472 B`, `tsfgc audit` `0` violations, `fma=0/avx=0`, `DISPATCH_TABLE` `182 / 27,280 B / max 1,536 B / 0 callq`; `benchmarks.md` Round 11 byte-exact (`9,798 B`) |

## 3. Wave P4-0 Toolchain Qualification Evidence

- **Host Build Volume Free Space**: `836.43 GB` free (`163.57 GB` used).
- **Go (`<go-closure-2ae2a692>`)**: `go version go1.26.8 windows/amd64`. `go test ./internal/tsfg/... ./cmd/tsfg-frontend/...` exited `0` (`11/11` packages with tests `ok`, `schema` has no test files). Temporary `go build ./cmd/tsfg-frontend` exited `0` at `29,935,616 B` (exact size match with canonical `<sdk-bin>/tsfg-frontend.exe`), temp binary removed.
- **C++20 / MLIR / Core IR (`<win-closure-a3936599>` + `<mlir-sdk-build>`)**: `clang-cl 22.1.6` (`x86_64-pc-windows-msvc`), `cmake 4.4.3`, `ninja 1.13.2`. `<core-ir-unified-build>/CMakeCache.txt` points to `<win-closure-a3936599>` and `<mlir-sdk-build>` (`CMAKE_BUILD_TYPE=Release`). Prebuilt outputs verified: `bin/tsfg-core-ir.exe` (`57,262,592 B`), `bin/tsfg_core_ir.dll` (`57,204,736 B`, matching `<sdk-bin>/tsfg_core_ir.dll`), `lib/tsfg_core_ir.lib`, `lib/tsfg_core_ir_static.lib`. Import policy check: `SDK ordinary-imports=psapi;shell32;ole32;uuid;advapi32;ws2_32;ntdll;LLVMDemangle`.
- **Zig (`<win-closure-12ca761a>`)**: `0.17.1`. Both closures (`12ca761a` and `a3936599`) also ship identical `clang-cl 22.1.6`.
- **Node (`<win-closure-12ca761a>`)**: `v24.20.0`.
- **Rust (`<cargo-bin>` with `RUSTUP_HOME` & `CARGO_HOME`)**: `stable-x86_64-pc-windows-gnu` (active, default), `rustc 1.100.1 (20ddd0171 2026-11-25)`, `cargo 1.100.1 (3acc79c0c 2026-11-05)`.
- **Canonical `<sdk-bin>` Inventory post Wave P4-4** (`6` binaries, core runtime+lib set `18,689,540 B` / `17.82 MB < 30 MB`, stripped `tsfg_runtime.lib` `5,873,664 B`, `sdk-manifest.json` `82` files, `contractSetId`: `sha256:528786714e9c17323d78ee3c795b924ef53f1158382ed1c4511b36f588a15ecd`):
  - `tsfg-frontend.exe`: `30,405,632 B`
  - `tsfg-runtime.exe`: `4,813,312 B` -> refreshed via `buildWindowsX64ProductSdk`
  - `tsfg-vm.exe`: `3,493,376 B` (Safe) / `3,482,112 B` (Fast `x86-64-v2`)
  - `tsfgc.exe`: refreshed via `tooling/tsfgc` ReleaseSafe
  - `tsfg_core_ir.dll`: `58,653,696 B` (`tsfg-core-ir.exe`: `58,716,160 B`)
  - `tsfg_runtime.dll`: `4,226,048 B` (Fast) / Safe in SDK (`KERNEL32.dll` + `ntdll.dll` only)

## 4. Archival Summary & Follow-Up Items

1. Effort `2026-12-p4-productivity-gpu-ecosystem` is closed and archived to `docs/plans/archive/2026-12-p4-productivity-gpu-ecosystem/`.
2. Two-axis review remediation (Wave P4-5.1A/B) landed cleanly via `typescript` `d1cdf636` (`716c8aa6`) and `tcfg` `2c43dcd9` / `7af30eba` (`7ccf4a4a`): real `on_zone_begin`->`on_zone_end` spans + `ns`-aligned Perfetto JSON + `CAT_GPU` spans, `ByteWriter` + `ProfilerZoneGuard` `using` guards with zero-GC `ScratchSpan<u8>`, read-only HLSL `StructuredBuffer` + WGSL aliased bindless Mega-Buffer + `kSpvDecorationNonUniform = 5300u`, `VulkanBackendVtable` `>16` binding dynamic descriptor pool + `GpuMirrorTable` + live Lavapipe tests, `Accumulate<C>` 10-scalar + `Vec2f/3f/4f` + monotonic `local_seq` + `DynamicEcsWorld` merge, `.tmeta 1.6.0` canonical sorted `dodLayouts`, `time-travel.zig` CoW `SnapshotRing`, and Go LSP `withTypedFile` dedup.
3. Closeout regression sweep caught and fixed a 32-bit `wasm32` compile bug in `runtime/c-abi/engine.zig:1317` (`@as(usize, std.math.maxInt(i64))` -> `@as(u64, std.math.maxInt(i64))`).
4. GPU verification scope recorded honestly: SPIR-V 1.5 (`spirv-val --target-env vulkan1.2`), HLSL SM 6.6 (`dxc -T cs_6_6`), and Vulkan 1.3 / Lavapipe (`VulkanBackendVtable` + `GpuMirrorTable`) executed live; MSL 3.0 & WGSL 1.0 verified by offline source emission; 4 single-header adapters verified by `clang-cl /W4 /WX /Zs` (C/C++20) with no native D3D12/Metal/WebGPU/Godot hardware runs claimed.
5. Tracked follow-up items outside P4 scope (unchanged from Wave P4-3):
   - **Runtime**: calling an AOT `hot-dll` on the same `TsfgEngineHandle` after running a VM tier + `tsfg_compartment_destroy` faults (`0xC0000005`, even with `gc_stress=0`); using a separate `TsfgEngineHandle` per tier avoids the issue cleanly.
   - **Core IR AOT**: un-narrowed union field access (`v2.evt.dmg` without binding `const e2 = v2.evt` on `HealV2(amt: u32) | HitV2(dmg: i32)`) yields `TSFG_TAG_U32` (`11`) in AOT vs `TSFG_TAG_I32` (`3`) in VM.
6. Exact host-local absolute paths for closures are recorded outside Git docs to preserve zero local-path hygiene under `docs/**`.
