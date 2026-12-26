---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# ARM64 多平台基线（Tier 1 `linux-aarch64-gnu` 与 Tier 2 `macos-arm64` / `android-arm64` / `ios-arm64`）、双调用约定与单层无 FMA NEON

Owner `@xuelongling` 于 2026-12-16 接受 [ECP 2026-0016](../proposals/2026-0016-arm64-linux-macos-mobile.md)（基线 `tsfg@f0ece770`），确立将 `linux-aarch64-gnu` 晋升为与 `windows-x86_64-msvc`、`linux-x86_64-gnu`、`wasm32-web` 同级的 **Tier 1 平台**，并将 `macos-arm64`、`android-arm64`、`ios-arm64`（含 `ios-arm64-sim` 模拟器）确立为 **Tier 2 目标认证（Target-Certified）平台**，固化六项长期工程决策（完整技术方案见 [`tsfg-arm64-platforms.md`](../tsfg-arm64-platforms.md)）：

1. **双轴拆分与平台分级边界（`docs/r00-engineering-charter.md` §6、`eng/toolchains.lock.json`）**：
   - **构建宿主 SDK 轴（仅桌面/服务器）**：在现有 `linux-x64` / `windows-x64` 之外新增原生 `linux-arm64` 与 `macos-arm64` 宿主 SDK（承载 `tsfgc`、`tsfg-frontend`、`libtsfg_core_ir`、`tsfg-lsp` 与伴随 `tsfg-aot-toolchain`）；移动设备（Android/iOS）永不托管编译器。
   - **运行期目标载荷轴（仅 64 位 ARMv8+）**：`linux-aarch64-gnu` 进入 Tier 1（Debian 12 `arm64`、`glibc 2.36`、Linux kernel `6.1`、`ARMv8.0-A + NEON`，每次 PR 经离线 `qemu-aarch64` 与交叉构建验证，结合原生 `ubuntu-24.04-arm` 门禁）；`macos-arm64`（macOS 13.0+）、`android-arm64`（API 24+）、`ios-arm64` 与 `ios-arm64-sim`（iOS 16.0+）定为 Tier 2（PR 执行跨宿主构建与二进制/ABI 静态审计，发版前完成真机/macOS smoke）。明确不维护 32 位 `armeabi-v7a` 或旧 32 位 iOS。
   - 零外部交叉 GCC 依赖：复用已锁定的 `llvm 22.1.6`（内置 `libLLVMAArch64*`、`ld.lld`、`ld64.lld`、`llvm-objcopy`）与 `zig 0.16.0`，在 `eng/toolchains.lock.json` 暴露 `llvm.artifacts[*].executables.ld64lld` 并声明五个跨宿主 ARM64 目标，不改变既有 `linux-x86_64-gnu`、`windows-x86_64-msvc` 与 `wasm32-web` 的 Toolchain Closure 摘要。

2. **单层 128-bit NEON 与严格无 FMA 0-ULP 跨架构等价（`compiler/core-ir/`、`runtime/ecs/isa-dispatch.zig`、`runtime/vm/dispatch-simd.zig`）**：
   - ARMv8-A（`aarch64`）全系标配 128-bit NEON（ASIMD）。对标 `wasm32-web` 的 `+simd128` 单层模型，所有 ARM64 目标统一采用 `IsaTier.arm64_neon`（`-mcpu=generic +neon`，内核后缀 `_neon`），编译期静态分派，不发射 x86 `_v2`/`_avx2` 双版本符号或运行时 CPUID 探测。
   - 强制锁定 `AllowFPOpFusion::Strict`、`"fp-contract"="off"` 与 `"no-trapping-math"="true"`，并在 `auditStrictIeee754Module` 静态拒绝 `llvm.fma.*`、`llvm.fmuladd.*` 及 `llvm.aarch64.neon.fma*`/`fms*` 内建函数；结合纯软件确定性数学库（`detSin`/`detCos`/`detAtan2` 等），保证 `aarch64` === `x86_64` === `wasm32` 逐位一致。

3. **精确区分 AAPCS64（`aapcs64_c`）与 Apple DarwinPCS（`darwin_arm64_c`）（`contracts/abi.schema.json` `1.3.0`）**：
   - Linux/Android ELF64 目标采用 `aapcs64_c`（`X0`-`X7`、`V0`-`V7`、`sret_x8`、8B 栈槽、16B 栈对齐、0B red zone、无前导下划线符号）与 LLVM 22.1.6 验证 DataLayout `e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32`。
   - macOS/iOS Mach-O 64 目标采用 `darwin_arm64_c`（`<8B` 栈参数按自然对齐紧凑排列、窄整型调用方强制 `signext`/`zeroext`、128B red zone、Mach-O 符号自动冠以前导 `_`）与 LLVM 22.1.6 验证 DataLayout `e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32`。
   - 统一由对应 triple 的 `llvm::TargetMachine::createDataLayout()` 实时派生并与 Zig/Clang 跨目标 ABI 探针逐字段比对。

4. **多模块静态 AOT 隔离合链与 `macos-arm64` 强制 Ad-hoc 签名 / 递增纪元热重载（`tooling/tsfgc/aot-linker.zig`、`contracts/native-patch.schema.json` `1.3.0`）**：
   - 全 ARM64 目标统一支持 `--mode static-obj --static-module <slug>` 符号隔离静态合链（经 `tsfg_engine_load_static_hot_module_ex` 与 `TsfgStaticHotModuleBind` 注册至宿主，支持单包多模块 `.tpak` 路由）。
   - `macos-arm64` `hot-dylib` 经 `ld64.lld -arch arm64 -platform_version macos 13.0.0 14.0 -dylib -undefined dynamic_lookup` 写入合法 `LC_CODE_SIGNATURE` ad-hoc 签名，实现零 Xcode 跨宿主产出可直接装载的签名 `.dylib`；热重载强制写入递增纪元路径或原子换新 inode，禁止原地覆写已 `mmap` 的 `.dylib` 防止 `EXC_BAD_ACCESS (Code Signature Invalid)`。

5. **`android-arm64` 强制 16 KB 页对齐（`contracts/package.schema.json` `1.3.0`、`eng/sdk-descriptors.mjs`）**：
   - 为满足 Google Play Android 15+ 64 位 16 KB 页大小硬性要求，所有 `android-arm64` 动态库链接（`tsfgc` 直链 `hot-so` 与 CMake/Zig 宿主集成描述符）强制注入 `-z max-page-size=16384 -z common-page-size=16384` 并由 `tsfgc audit` 校验 ELF `PT_LOAD` 段 `p_align == 0x4000`。

6. **`ios-arm64` / `ios-arm64-sim` 零 JIT / 零 `dlopen` 合规锁闭与标准 `TsfgRuntime.xcframework`（`runtime/tsfg-platform.zig`、`eng/build-apple-xcframework.mjs`）**：
   - iOS 真机（`LC_BUILD_VERSION` `IOS=2`）与 Apple Silicon 模拟器（`IOSSIMULATOR=7`）在 `runtime/tsfg-platform.zig` 编译期锁定 `DYNAMIC_NATIVE_CODE_ALLOWED = false`；CLI 拒绝 `--mode hot-dylib`/`hot-so`/`hot-dll`/`exe`，运行期 `tsfg_engine_load_hot_library` 确定性返回 `CapabilityDenied` 且永不调用 `dlopen`。生产代码经 `static-obj` 随主程序整体签名，开发与线上热修经 Ed25519 签名 `.tpak` + `PatchRedirectTable` 实现零重签更新。
   - 新增 `ios-arm64-sim` 进入 `build-runtime-matrix.mjs`（9 目标矩阵），并通过 `eng/build-apple-xcframework.mjs` 产出零符号链接的自包含 `TsfgRuntime.xcframework`（整合 `ios-arm64`、`ios-arm64-simulator`、`macos-arm64` 三切片静态库、公开 C 头文件与 `module.modulemap`）。

边界约束：配套在 `contracts/registry.json` 将 `tsfg.abi`、`tsfg.tmeta`、`tsfg.package`、`tsfg.native-patch` 原子推进至 `1.3.0`（新 `Contract Set ID`：`sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`），并在 `runtime/`、`compiler/` 与 `tests/r00/` 同步对齐。
