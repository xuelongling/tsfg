<!-- SPDX-License-Identifier: MIT -->

# P4 Progress Tracker (`2026-12-p4-productivity-gpu-ecosystem`)

- **Master Plan**: [plan.md](plan.md)
- **Active Branch**: `dev` (daily integration; `dev -> main` remains human-controlled)
- **Last Updated**: `2026-12-28` (`Wave P4-4` merged, rebuilt, SDK-synced, and verified on `dev`)

## 1. Repository Baseline OIDs (`origin/dev`, `--ff-only` verified)

| Repository | Branch | HEAD OID | Working Tree Status |
| :--- | :--- | :--- | :--- |
| `tcfg` | `dev` | `1ac80e3543bc6847ec86b5de7eac5477544c538a` (+ closeout commit) | Clean post P4-4 integration (`ECP 2026-0020`: `3cfbabfd` -> `3a1d092b`) |
| `typescript` | `dev` | `97e1acbd65c9910692a83f0887c4edb8a4f87a8c` | Clean (`feat/p4-4{a,b,c}` merged from `dd584e12`) |
| `.agents` | `dev` | `4606f02f801a267ad9051ac1959ba8fe70250aa1` | Clean (`Already up to date.`) |
| `dong` (downstream validation) | `dev` | `562e731713f9c14fc9d20989361c73d763189111` | Clean except pre-existing untracked `dong/third_party/harfbuzz` untouched (`Already up to date.`) |

## 2. Wave Status Table (`P4-0`..`P4-5`)

| Wave | Scope | Contract Gate | Status | Commits | Verification Summary |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Wave P4-0** | Repo sync, 5-toolchain qualification, plan & phase docs | `ECP: none` | Complete | `7b3ae714` | All 4 repos ff-synced; Go/CMake+Core-IR/Zig/Node/Rust qualified; `0` `contracts/**` diff |
| **Wave P4-1** | Time-travel DAP, `tsfgc replay-diff`, Perfetto/Tracy hooks | `ECP: none` | Complete (signed off) | `6934f788` (`04e7b1ce`), `5a985df1` (`591e42be`), `0ac2ff4b` (`100ee1f0`), `1e51a7c2` | `runtime` `2,345/2,345` (`0.067–0.077 us/f` pure CoW, `25.828–26.714 us/f` 1 chunk CoW + event/f Debug `< 50 us/f`); `tsfgc` `73/73`; P4-1 E2E `3/3` (`1.64s`); ISA `fma=0/avx=0/vex=0/evex=0`; `HASH_MISMATCH=0`; `ecp-gate` `passed` |
| **Wave P4-2** | Vector/fixed methods & swizzles, contextual literals, `using`, zero-GC containers, `arena.format` | `ECP: none` | Merged & verified (signed off) | `ts` `6a6a27e7` (`9cfdce61`), `tcfg` `6422f77b` (`c8f91fc4`), `a52e237a` (`08ea12e6`) + closeout `7a56a3bd` | `eng/build-inputs.json` `474` entries; P4-2 E2E `3/3` (`VM === Stencil === AOT`, `gcAllocCount=0`, `arenaUsedBytes=0`, `r01-t-bounds` traps, 3 negative checks); prelude parity `3/3`; `runtime` `2,345/2,345`; `tsfgc` `73/73`; `run-aot-diff` `200/200 MATCH`; ISA `fma=0/avx=0`; `HASH_MISMATCH=0` (`20/20`); `ecp-gate` `passed` |
| **Wave P4-3** | `VersionedCodec<T>`, full value-domain `bindgen` (`zig`/`rust`), Godot 4 Stage B & UE5 batch bridge | `ECP: none` | Complete (signed off) | `ts` `dd584e12` (`76c65e7b`), `tcfg` `1eb16985` (`a67aa5f2`), `d81c3bc0` (`231d624a`), `5b3f15b8` (`06f7cd56`) + `31df4a4c` | `eng/build-inputs.json` `482` entries; P4-3 E2E `3/3` (`TSFGVC01` `V1->V2->V3` + traps `VM === Stencil === AOT`; C11/C++20/Zig/Rust `500r` `gc_stress` + borrow-escape reject; `100k` Godot4/UE5 `1` submit each); prelude parity `3/3`; bindgen `3/3`; `runtime` `2,104/2,104` + 2 cached (`17/17` steps); `tsfgc` `75/75`; `run-aot-diff` `200/200 MATCH`; ISA `fma=0/avx=0`; `HASH_MISMATCH=0` (`25/25`); `ecp-gate` `passed` |
| **Wave P4-4** | GPU Compute v3, ECS v4 (`Accumulate`, `SpatialGrid`/`StaticBVH`, `race`/`all`), LSP DOD & Wave topology | Two-Stage `ECP 2026-0020` + `ADR-0031` | Merged & verified (awaiting final audit) | `ts` `1818e363` (`21c51b13`), `c020933a` (`07085114`), `97e1acbd` (`d0317fd8`); `tcfg` `3cfbabfd` -> `3a1d092b`, `71d90de1` (`c7b02a6d`), `f98438a2` (`b4bbeb3a`), `1ac80e35` (`86fbef0f`) + closeout | `eng/build-inputs.json` `502` entries (`111,243 B`); `ts` Go `11/11` tested pkgs; `p4-4a` `3/3` + Lavapipe Zig `2/2`; `p4-4b` `2/2` (`VM === Stencil === AOT`); `p4-4c` `4/4` + `native-lsp-launch` `3/3` + `vscode-extension-and-cli-dx` `5/5`; prelude parity `3/3`; `runtime` `2,418/2,418` (`17/17` steps); `tsfgc` `76/76` (`4/4` steps); `run-aot-diff` `200/200 MATCH` (`87.2s`); ISA `fma=0/avx=0`, max `DISPATCH_TABLE*.run` `1,530 B` (`0` `callq`), `tsfg_runtime.dll` imports `KERNEL32.dll`+`ntdll.dll` only; `LLVMipo=0`; `HASH_MISMATCH=0` (`24/24`); `ecp-gate` `passed` |
| **Wave P4-5** | Full cross-repo acceptance, SDK audit, docs refresh & archival | `ECP: none` | Pending | — | Moves effort dir to `docs/plans/archive/` |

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

## 4. Next-Session / Wave Handoff Entrypoint

1. Wave P4-4 is integrated on `typescript` `dev` (`97e1acbd65c9910692a83f0887c4edb8a4f87a8c`) and `tcfg` `dev` (`3cfbabfd` -> `3a1d092b` -> `71d90de1`, `f98438a2`, `1ac80e35` + closeout commit registering 20 new files in `eng/build-inputs.json`, staging 4 GPU host adapter headers in `eng/build-{windows,linux}-sdk.mjs`, and updating plan docs).
2. Worktrees `wt-p4-4*` remain intact for final Wave P4-4 audit; Wave P4-5 starts after audit sign-off and worktree reclamation. Read [phase-4-wave-p4-4-gpu-v3-ecs-v4-ide.md](phases/phase-4-wave-p4-4-gpu-v3-ecs-v4-ide.md) for real vs offline/mock GPU backend status.
3. Tracked follow-up items discovered during Wave P4-3 verification (outside P4-3 scope, logged for Wave P4-4/P4-5 triage):
   - **Runtime**: calling an AOT `hot-dll` on the same `TsfgEngineHandle` after running a VM tier + `tsfg_compartment_destroy` faults (`0xC0000005`, even with `gc_stress=0`); using a separate `TsfgEngineHandle` per tier avoids the issue cleanly.
   - **Core IR AOT**: un-narrowed union field access (`v2.evt.dmg` without binding `const e2 = v2.evt` on `HealV2(amt: u32) | HitV2(dmg: i32)`) yields `TSFG_TAG_U32` (`11`) in AOT vs `TSFG_TAG_I32` (`3`) in VM, causing strict `!== 321` mismatch (reproduces on plain object literals independent of `VersionedCodec`).
4. Exact host-local absolute paths for closures are recorded outside Git docs (in session logs / local env config) to preserve zero local-path hygiene under `docs/**`.
