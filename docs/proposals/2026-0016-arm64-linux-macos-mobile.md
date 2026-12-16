<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0016: Promote linux-aarch64-gnu to Tier 1 and Register macos-arm64, android-arm64, and ios-arm64 (+ ios-arm64-sim) as Tier 2 Target-Certified ARM64 Platforms

Status: accepted
Owner: @xuelongling
Affected boundaries: build-identity, compatibility-window, contract-schema, durable-decision, release-security, tier-1

## Context

The `tsfg` toolchain and Zig runtime currently define `windows-x86_64-msvc`, `linux-x86_64-gnu`, and `wasm32-web` as Tier 1 targets in `docs/r00-engineering-charter.md` §6 and `eng/toolchains.lock.json`, backed by `contracts/*` at `1.2.0`. Meanwhile, modern server/cloud workloads (AWS Graviton, Ampere Altra, Kunpeng, Jetson, Raspberry Pi 4/5), Apple Silicon developer workstations (`macos-arm64`), and mobile game runtimes (`android-arm64`, `ios-arm64`, `ios-arm64-sim`) are overwhelmingly 64-bit ARM (`aarch64`).

The already-locked `llvm 22.1.6` toolchain ships complete `libLLVMAArch64{CodeGen,Desc,Info,AsmParser,Disassembler,Utils}.a` libraries and the multi-target `lld` binary (`ld.lld` for ELF64 and `ld64.lld` for Mach-O 64), and locked `zig 0.16.0` already cross-compiles `libtsfg_runtime.a` across `aarch64-linux-gnu.2.36`, `aarch64-macos`, `aarch64-linux-android`, `aarch64-ios`, and `aarch64-ios-simulator`. The converged architecture in `docs/tsfg-arm64-platforms.md` promotes `linux-aarch64-gnu` to Tier 1 and registers `macos-arm64`, `android-arm64`, `ios-arm64`, and `ios-arm64-sim` as Tier 2 target-certified platforms without introducing GCC cross-toolchains, Xcode-only build dependencies for cross-compilation, or 32-bit ARMv7 maintenance overhead.

## Goals

1. **Promote `linux-aarch64-gnu` to Tier 1 and Register Tier 2 ARM64 Targets (`docs/r00-engineering-charter.md` §6, `eng/toolchains.lock.json`)**:
   - Promote `linux-aarch64-gnu` (CLI alias `linux-arm64`, LLVM triple `aarch64-unknown-linux-gnu`) to **Tier 1**, locking the minimum runtime baseline to Debian 12 (Bookworm) `arm64`, `glibc 2.36`, Linux kernel `6.1` ABI, and `ARMv8.0-A + NEON` (`-mcpu=generic +neon`, strict no-FMA, zero SVE/LSE requirement).
   - Register **Tier 2 target-certified** 64-bit ARM platforms:
     - `macos-arm64` (`aarch64-apple-macosx13.0.0`, macOS 13.0 Ventura+, Apple Silicon M-series, DarwinPCS, `ld64.lld` ad-hoc codesign + epoch-unique hot-reload paths).
     - `android-arm64` (`aarch64-linux-android24`, Android API 24+ `arm64-v8a`, mandatory 16 KB ELF `PT_LOAD` alignment `-z max-page-size=16384 -z common-page-size=16384` for Android 15+ Google Play compliance).
     - `ios-arm64` (`aarch64-apple-ios16.0`) and `ios-arm64-sim` (`aarch64-apple-ios16.0-simulator`, iOS 16.0+, App Store zero-JIT / zero-`dlopen` compliance: `--mode static-obj` + signed `.tpak` live-patching only, packaged into self-contained `TsfgRuntime.xcframework`).
   - Expose `ld64lld` (`bin/ld64.lld` / `bin/ld64.lld.exe`) under the already-locked `llvm 22.1.6` executable metadata and register cross-host entries for all five ARM64 targets in `eng/toolchains.lock.json` reusing locked `["llvm", "node", "zig"]` without altering existing `linux-x86_64-gnu` or `windows-x86_64-msvc` Toolchain Closure digests.
2. **Dual-Axis Split: Host Compiler SDKs vs. Target Runtime & AOT Payloads**:
   - Host compiler SDKs (`tsfgc`, `tsfg-frontend`, `libtsfg_core_ir`, `tsfg-lsp`, companion `tsfg-aot-toolchain`) remain desktop/server-only, adding native `linux-arm64` and `macos-arm64` SDK packages alongside `linux-x64` and `windows-x64`. Mobile devices (`android-arm64`, `ios-arm64`, `ios-arm64-sim`) never host compiler binaries.
   - All five ARM64 targets support cross-host compilation from `linux-x86_64-gnu` and `windows-x86_64-msvc` (plus `linux-arm64` and `macos-arm64` native hosts) via `--mode static-obj --static-module <slug>` (symbol-isolated multi-module static AOT bound via `tsfg_engine_load_static_hot_module_ex` and `TsfgStaticHotModuleBind`), plus `hot-so` (`linux-aarch64-gnu`, `android-arm64`), `exe` (`linux-aarch64-gnu`), and ad-hoc-signed `hot-dylib` (`macos-arm64`).
3. **Strict 0-ULP IEEE-754 Determinism & Single-ISA 128-bit NEON (`arm64_neon`)**:
   - Mirror the `wasm32-web` single-ISA vector model: every `aarch64` target emits a single 128-bit NEON (`+neon`, `_neon` SoA kernel suffix) codegen tier with zero x86 CPUID probing or multi-symbol `_v2`/`_avx2` dispatch.
   - Lock `TargetOptions::AllowFPOpFusion = Strict`, `"fp-contract"="off"`, and `"no-trapping-math"="true"`, and extend `auditStrictIeee754Module` to reject `llvm.fma.*`, `llvm.fmuladd.*`, and `llvm.aarch64.neon.fma*` / `fms*` intrinsics so floating-point arithmetic plus software deterministic math (`detSin`, `detCos`, `detAtan2`, etc.) remain bit-identical across `aarch64`, `x86_64`, and `wasm32`.
4. **Exact Dual ARM64 C-ABI Modeling (`aapcs64_c` & `darwin_arm64_c`) and Contract Evolution to `1.3.0`**:
   - Model `aapcs64_c` (Linux/Android ELF64: `X0`-`X7`, `V0`-`V7`, `sret_x8`, 8-byte stack slots, 16-byte stack alignment, 0-byte red zone, unprefixed ELF symbols) separately from `darwin_arm64_c` (macOS/iOS Mach-O 64: compact `<8B` stack parameter packing, mandatory caller `signext`/`zeroext` for narrow integers, 128-byte red zone, Mach-O leading `_` symbol prefix).
   - Lock verified LLVM 22.1.6 `TargetMachine::createDataLayout()` strings verbatim across `contracts/abi.schema.json`, `compiler/`, and `runtime/`:
     - ELF AArch64 (`linux-aarch64-gnu`, `android-arm64`): `e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32`.
     - Mach-O AArch64 (`macos-arm64`, `ios-arm64`, `ios-arm64-sim`): `e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32`.
   - Advance `tsfg.abi`, `tsfg.tmeta`, `tsfg.package`, and `tsfg.native-patch` from `1.2.0` to `1.3.0` with updated RFC 8785 JCS `schemaHash` and `Contract Set ID` in `contracts/registry.json`.

## Non-goals

1. **32-bit ARM (`armeabi-v7a`, `armv7-linux-gnueabihf`, 32-bit iOS)**: Excluded from all support tiers; Google Play and the App Store mandate 64-bit binaries and modern ARM hardware is uniformly ARMv8+ `aarch64`.
2. **Optional ARMv8.1+ / ARMv9 ISA Extensions as Mandatory Baselines**: LSE atomics, SVE/SVE2, SME, and dotprod are not required by the baseline ISA so binaries run universally across ARMv8.0-A through Apple M4 and Graviton 4.
3. **Mobile-Hosted Compilers or JIT Execution**: Compiler services (`tsfgc`, `tsfg-frontend`, `libtsfg_core_ir`, `tsfg-lsp`) are never shipped to Android or iOS devices, and runtime JIT compilation is prohibited on all platforms.
4. **Dynamic Unsigned Native Code on iOS**: `dlopen` of downloaded `.dylib` payloads is unconditionally forbidden on `ios-arm64` and `ios-arm64-sim`; production updates use signed `.tpak` bytecode patches over `release-patchable` static AOT modules.
5. **External Cross-GCC or Xcode-Mandatory Cross-Linking**: Cross-compiling ARM64 static objects, ELF shared libraries, and ad-hoc-signed Mach-O dynamic libraries from Linux/Windows x64 hosts uses only locked LLVM 22.1.6 (`ld.lld`, `ld64.lld`, `llvm-objcopy`) and Zig 0.16.0; full Apple notarization and Developer ID signing remain release-pipeline sidecars.

## Affected contracts

1. **`contracts/abi.schema.json` (`tsfg.abi` `1.2.0` -> `1.3.0`)**: Adds `callingConventions.aapcs64_c` and `callingConventions.darwin_arm64_c`; adds `targets["linux-aarch64-gnu"]`, `targets["macos-arm64"]`, `targets["android-arm64"]`, `targets["ios-arm64"]`, and `targets["ios-arm64-sim"]` with verified LLVM 22.1.6 DataLayouts; adds `TsfgStaticHotModuleBind` to `hostRuntimeAbi.structSizeVersionedDescriptors` and `hostRuntimeAbi.staticHotModuleEntrypoints` (`["tsfg_engine_load_static_hot_module_ex"]`).
2. **`contracts/tmeta.schema.json` (`tsfg.tmeta` `1.2.0` -> `1.3.0`)**: Adds all five ARM64 targets to `supportedTargets`, adds `functionEntryModels.aarch64` (64-bit `code_pointer`), and documents `isaKernelModels` (`arm64_neon` single-ISA 128-bit no-FMA model alongside `wasm_simd128` and `x86_64_multi_tier`).
3. **`contracts/package.schema.json` (`tsfg.package` `1.2.0` -> `1.3.0`)**: Adds all five ARM64 targets to `supportedTargets`, adds `android16kbPageAlignment` (`-z max-page-size=16384 -z common-page-size=16384`, `PT_LOAD` `0x4000`, Android API 24+), and adds `xcframework` (`TsfgRuntime.xcframework` with `ios-arm64`, `ios-arm64-simulator`, and `macos-arm64` slices, headers, `module.modulemap`, zero symlinks).
4. **`contracts/native-patch.schema.json` (`tsfg.native-patch` `1.2.0` -> `1.3.0`)**: Adds `"elf-static-obj"` and `"macho-static-obj"` alongside `"macho-dylib"` in `artifactFormats`, adds `macosAdhocCodesign` (`ld64.lld`, `LC_CODE_SIGNATURE`, epoch-unique reload paths prohibiting in-place `mmap` overwrite), and adds `iosDynamicNativeCodeDenied` (`dynamic_native_code = false`, CLI rejection of dynamic modes, runtime `CapabilityDenied`, static AOT + signed `.tpak` only).
5. **`contracts/registry.json`, `docs/r00-engineering-charter.md` (§6), `eng/toolchains.lock.json`, and `docs/adr/0027-arm64-linux-macos-mobile-platforms.md`**: Advances contract SemVer + RFC 8785 JCS `schemaHash` + `Contract Set ID` (`sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`) in lockstep, exposes `llvm.artifacts[*].executables.ld64lld` and cross-host `targets` in `eng/toolchains.lock.json` while keeping existing Linux/Windows closure digests byte-identical, updates Charter §6, and records ADR-0027.

## Alternatives

1. **Promote macOS, Android, and iOS directly to Tier 1 alongside `linux-aarch64-gnu`**:
   - Rejected because Tier 1 mandates native PR execution and dual-producer reproducibility on every pull request; tying every routine PR to macOS runners and physical iOS/Android device farms slows iteration and adds cost without increasing static-contract assurance. Tier 1 for `linux-aarch64-gnu` (verifiable offline via `qemu-aarch64` plus native `ubuntu-24.04-arm` runners) combined with Tier 2 target certification (PR cross-build + binary/ABI format audits + pre-release native smoke) gives fast PR feedback and full release fidelity.
2. **Treat all `aarch64` platforms under one shared `aapcs64_c` calling convention**:
   - Rejected because Apple DarwinPCS diverges from generic AAPCS64 in `<8B` stack argument packing, caller-side narrow-integer sign/zero extension, red-zone size (128B vs 0B), Mach-O `_` symbol decoration, and LLVM DataLayout (`e-m:o-...` vs `e-m:e-...i8:8:32-i16:16:32...`). Conflating them would silently corrupt cross-FFI calls on macOS and iOS.
3. **Require GCC cross-compilers or Android NDK / Xcode installations for `tsfgc aot`**:
   - Rejected because external host toolchains break hermeticity and force every developer workstation to install multi-gigabyte platform SDKs just to compile script AOT objects. Reusing locked LLVM 22.1.6 (`libLLVMAArch64*`, `ld.lld`, `ld64.lld`, `llvm-objcopy`) and Zig 0.16.0 enables zero-sysroot `static-obj` across all five ARM64 targets and zero-GCC `hot-so`/`hot-dylib` linking.
4. **Support 32-bit `armeabi-v7a` alongside 64-bit `android-arm64`**:
   - Rejected because 32-bit ARM doubles ABI/GC/register-pressure surface area for deprecated devices already barred from modern app store distribution.

## Compatibility

1. **Byte-Identical Existing Desktop & Web Closures and `Build Identity`**:
   - Existing `linux-x86_64-gnu`, `windows-x86_64-msvc`, and `wasm32-web` Toolchain Closure digests remain byte-for-byte unchanged because `ld64lld` is an executable metadata pointer inside already-locked `llvm 22.1.6` archives and `toolchainClosureDigest` projects only `{id, version, platform, archiveSha256, unpackedTreeSha256}`.
   - Existing `windows-x86_64-msvc`, `linux-x86_64-gnu`, and `wasm32-web` `Build Identity` payloads remain unchanged.
2. **Contract Family Compatibility (`1.2.0` -> `1.3.0`)**:
   - All four contract updates (`tsfg.abi`, `tsfg.tmeta`, `tsfg.package`, `tsfg.native-patch`) are additive minor extensions preserving every existing envelope field, limit, and `x86_64`/`wasm32` definition; exact-match consumers (`runtime/identity.zig`, `runtime/abi.zig`, `runtime/protocols.zig`, `tests/r00/contract-compatibility-fixtures.mjs`) advance to `Contract Set ID` `sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858` in lockstep.
3. **Cross-Architecture Semantic & Numeric Equivalence**:
   - `TSFGR05B` VM bytecode, Ed25519-signed `.tpak` patch packages, 64-bit `CAotShadowFrame` (40B/align 8) and `TsfgStaticHotModuleBind` (80B/align 8) layouts, strict no-FMA IEEE-754 arithmetic with canonical Quiet NaN normalization, and software deterministic transcendentals remain bit-exact across `linux-aarch64-gnu`, `macos-arm64`, `android-arm64`, `ios-arm64`, `ios-arm64-sim`, `x86_64`, and `wasm32-web`.

## Migration and rollback

1. **Phased Delivery on `dev`**:
   - **Step 1 (Governance & Contracts `1.3.0`)**: Land `ECP 2026-0016`, `ADR-0027`, `docs/tsfg-arm64-platforms.md`, Charter §6, `contracts/{abi,tmeta,package,native-patch}.schema.json` (`1.3.0`), `contracts/registry.json`, `eng/toolchains.lock.json`, and `tests/r00/*`.
   - **Step 2 (Core IR LLVM AArch64 Backend & Runtime NEON / iOS Compliance)**: Enable `TSFG_HAS_LLVM_AARCH64_TARGET=1` (`LLVMAArch64*`), single-ISA `+neon` no-FMA lowering, Mach-O `_` symbol isolation, `IsaTier.arm64_neon`, `IS_IOS_SIMULATOR`, `DYNAMIC_NATIVE_CODE_ALLOWED` iOS fail-closed gate, and `1.3.0` contract sync in `runtime/`.
   - **Step 3 (CLI Cross-Linking, Audit & SDK / XCFramework Packaging)**: Extend `tooling/tsfgc` (`aot-linker.zig`, `cmd-release-audit.zig`, `paths.zig`) for all five ARM64 targets (`ld.lld`, `ld64.lld` ad-hoc codesign + epoch paths, Android 16 KB page alignment, iOS static-only enforcement), generalize `eng/build-linux-sdk.mjs --arch x64|arm64`, extend `eng/build-runtime-matrix.mjs` to 9 targets (adding `ios-arm64-sim`), and add `eng/build-macos-sdk.mjs` and `eng/build-apple-xcframework.mjs`.
   - **Step 4 (Verification Matrix & Downstream Integration)**: Run offline `qemu-aarch64` live E2E tests (AAPCS64 ABI probe, 4-module `static-obj` + `.tpak` patch/rollback, `hot-so` `dlopen`, 0-ULP math parity), Mach-O/ELF static format audits for macOS/Android/iOS + `TsfgRuntime.xcframework`, native ARM64 runner checks, and downstream `dong` ARM64 SDK wiring.
2. **Rollback**:
   - Because this change adds no new third-party dependencies to the locked host closures and preserves existing desktop/Web closure digests and `Build Identity`, reverting the ARM64 integration commits cleanly restores the prior `1.2.0` three-target (`windows-x86_64-msvc`, `linux-x86_64-gnu`, `wasm32-web`) baseline without invalidating cached closures or existing `TSFGR05B` / `.tpkg` artifacts.

## Security and licensing

1. **Zero New Unapproved Dependencies**: Reuses already-approved locked tools (`zig 0.16.0` MIT, `llvm 22.1.6` Apache-2.0 WITH LLVM-exception, `node 24.20.0` MIT) and Debian 12 Bookworm `arm64` sysroot packages under the existing Debian license expressions; all new compiler, runtime, CLI, and packaging code is first-party MIT.
2. **Apple Silicon Mandatory Code Signing & Crash-Free Hot-Reload**: `macos-arm64` dynamic libraries linked via `ld64.lld` carry mandatory `LC_CODE_SIGNATURE` ad-hoc SHA-256 signatures (upgradable to Developer ID signing/notarization in release sidecars) and use epoch-unique filenames / atomic rename to fresh inodes during hot-reload so `dyld`-mapped pages never incur `EXC_BAD_ACCESS (Code Signature Invalid)`.
3. **iOS App Store Zero-JIT / Zero-`dlopen` Enforcement**: On `ios-arm64` and `ios-arm64-sim`, `DYNAMIC_NATIVE_CODE_ALLOWED` is compile-time `false`, `tsfgc` rejects dynamic library link modes, and runtime dynamic hot-library loading fails closed with `CapabilityDenied` without calling `dlopen`. Live hot-fixes use exclusively Ed25519-verified `.tpak` data payloads over statically linked `release-patchable` AOT modules.
4. **Android 15+ Memory-Page Hardening & Zero-Symlink Packaging**: All `android-arm64` shared libraries enforce 16 KB (`0x4000`) `PT_LOAD` alignment, and all SDK / `TsfgRuntime.xcframework` / `tsfg-aot-toolchain` archives enforce zero symlinks and zero hardlinks via `tsfgc audit`.

## Verification evidence

Implementation pull requests referencing this ECP must provide green automated evidence for:

1. **Governance, Lock & Contract Integrity**: `eng/ecp-gate.mjs` passes cleanly; `eng/contract-set.mjs:verifiedContractSet()` validates all 12 families in `contracts/registry.json` (`Contract Set ID` `sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`); `tests/r00/toolchain-lock.test.mjs`, `tests/r00/workspace-policy-cli.test.mjs`, `tests/r00/ecp-gate.test.mjs`, and `tests/r00/product-topology.test.mjs` pass with byte-identical Linux/Windows closure digests.
2. **Core IR LLVM 22.1.6 AArch64 Backend & Runtime Matrix**: `libtsfg_core_ir.so` builds with both `TSFG_HAS_LLVM_AARCH64_TARGET=1` and `TSFG_HAS_LLVM_WASM_TARGET=1`; emits valid `ELF64 EM_AARCH64` and `Mach-O 64 ARM64` objects (verified `LC_BUILD_VERSION` tags `MACOS=1`, `IOS=2`, `IOSSIMULATOR=7`, exact DataLayouts, strict no-FMA instructions, clean symbol isolation); `runtime/` host `zig build test` passes 100% and cross-compiles all 9 runtime matrix targets cleanly.
3. **Live `linux-aarch64-gnu` Execution under `qemu-aarch64` & Multi-Target Format Audits (`tests/aot/arm64-platforms.test.mjs`)**:
   - `linux-aarch64-gnu`: live `qemu-aarch64` execution of AAPCS64 Zig-vs-Clang ABI probe, 4-module symbol-isolated `static-obj` + multi-module `.tpak` live-patch/rollback, 0-ULP math parity vs `x86_64`, and zero-GCC `ld.lld` `hot-so` `dlopen` loading.
   - `macos-arm64`: DarwinPCS Zig-vs-Clang ABI probe plus `ld64.lld` ad-hoc signed `hot-dylib` and `static-obj` audit (`CPU_TYPE_ARM64`, `LC_CODE_SIGNATURE`, `LC_BUILD_VERSION` `MACOS 13.0`, `_tsfg_static_module_*`).
   - `android-arm64`: `static-obj` and `hot-so` ELF64 `EM_AARCH64` + `PT_LOAD` `p_align == 0x4000` (16 KB) verification.
   - `ios-arm64` & `ios-arm64-sim`: distinct `LC_BUILD_VERSION` (`IOS=2` vs `IOSSIMULATOR=7`), CLI rejection of dynamic link modes, runtime `CapabilityDenied` gate unit test, and `TsfgRuntime.xcframework` structural + zero-symlink verification.

## Decision

Accepted by owner `@xuelongling` on 2026-12-16 onto the `dev` baseline (`f0ece77091af405a28dae1c64ba9eb1962d3a947`). Authorized for full ARM64 platform execution across governance/contracts (`1.3.0`), LLVM 22.1.6 AArch64 Core IR/AOT codegen, Zig runtime NEON & iOS compliance, CLI cross-linking/auditing, native `linux-arm64`/`macos-arm64` SDK + `TsfgRuntime.xcframework` packaging, and live `qemu-aarch64` + format-audit verification under `docs/tsfg-arm64-platforms.md` and `docs/adr/0027-arm64-linux-macos-mobile-platforms.md`.
