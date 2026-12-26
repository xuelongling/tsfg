<!-- SPDX-License-Identifier: MIT -->

# `tsfg.package` 1.3.0 (`.tpkg`) Precompiled Package Contract

`tsfg.package` defines the canonical, content-addressed local precompiled
package envelope produced by `tsfgc build`
(`tooling/tsfgc/pkg-manager.zig:sealTpkgFullAlloc`) and verified detached from
original `.ts` sources by `tooling/tsfgc/pkg-manager.zig:loadAndVerifyTpkg`.

## Invariants

1. **Canonical Envelope**: Canonical JCS JSON envelope (`family =
   "tsfg.package"`, `version = 1`) sealed with `digest = sha256(payload)`.
2. **Inner Payload (`formatVersion: 1`)**: Binds `name`, `version`, `target`
   (`windows-x86_64-msvc`, `linux-x86_64-gnu`, `linux-aarch64-gnu`,
   `macos-arm64`, `android-arm64`, `ios-arm64`, `ios-arm64-sim`, `wasm32-web`,
   or target triple), `contractSetId`, `abiHash`, `executionTier` (`"aot"` |
   `"vm"`, defaulting to `"aot"` when omitted for backward compatibility),
   `exports`, `exportEffects`, `entryModule`, `sourceModules`,
   `genericTemplates`, `genericTemplatesDigest`, `hirProgram`, base64-encoded
   `.tsfgabi` (`abiBase64`), `.tmeta` (`tmetaBase64`), and `TSFGR05B` `.tbc`
   bytecode (`bytecodeBase64`), plus generated Zig ABI bindings (`zigBindings`)
   and TypeScript declarations (`dtsDeclarations`).
3. **Mixed-Tier Execution & Caller-Tier Monomorphization (1.1.0, ECP 2026-0014)**:
   - `tsfg.project.json` and `.tpkg` support `"executionTier": "aot" | "vm"`;
     any other value is rejected with `r12-execution-tier-invalid`.
   - When an `"aot"` package imports a `"vm"` `.tpkg`, unmarked generic
     templates follow **Caller-Tier Monomorphization** and specialize into the
     caller's AOT compilation unit, whereas ordinary exports and functions
     marked `@interpreted` (serialized via `Function.Markers` `"interpreted"` /
     `"interpreted:allow_hot_loop"` in `TSFGHIR2`) execute on the shared
     `TsfgEngine` VM tier via zero-copy `aotToVmThunk` stubs and embedded
     companion `.tbc` sections.
   - Combining `@interpreted` with `@gpu_kernel` fails compilation with
     `TSFG-ERR-CONFLICTING-TIER`; calling an `@interpreted` function from an
     AOT `@system` or `@no_gc` hot loop without `allowInHotLoop: true` emits
     `TSFG-WARN-HOT-TIER-CROSSING`.
4. **Web & ARM64 Mobile Distribution Metadata (`1.2.0` / `1.3.0`)**:
   - `webDistribution`: `tar.zst`, `--web-threading auto|single|shared`,
     `.wasm.debug`, deterministic Node 24 `.wasm.br`, and `browser`/`minigame`
     loaders.
   - `android16kbPageAlignment`: mandatory `-z max-page-size=16384 -z
     common-page-size=16384` (`PT_LOAD` `0x4000`, Android API 24+) for
     `android-arm64`.
   - `xcframework`: self-contained, zero-symlink `TsfgRuntime.xcframework`
     bundling `ios-arm64` (`IOS=2`), `ios-arm64-simulator` (`IOSSIMULATOR=7`),
     and `macos-arm64` (`MACOS=1`) static libraries with `tsfg_runtime.h`,
     `tsfg_val_helpers.h`, and `module.modulemap`.
5. **Consumer Verification**: Consumers MUST verify envelope `digest`, target
   match, `executionTier` validity, `contractSetId` / `abiHash` compatibility,
   and inner `.tsfgabi` / `.tmeta` / `TSFGR05B` structural validity before
   admitting any symbol.
