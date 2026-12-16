<!-- SPDX-License-Identifier: MIT -->

# tsfg ARM64 多平台（Linux ARM64、macOS ARM64、Android ARM64、iOS ARM64）整体架构与实施方案

状态：**已由 [ECP 2026-0016](proposals/2026-0016-arm64-linux-macos-mobile.md) 与 [ADR-0027](adr/0027-arm64-linux-macos-mobile-platforms.md) 批准，契约族升级至 `1.3.0`**
上位事实来源：[`tsfg-architecture.md`](./tsfg-architecture.md)、[`tsfg-roadmap.md`](./tsfg-roadmap.md)、[`r00-engineering-charter.md`](./r00-engineering-charter.md)、[`ECP 2026-0016`](proposals/2026-0016-arm64-linux-macos-mobile.md)、[`ADR-0027`](adr/0027-arm64-linux-macos-mobile-platforms.md)

## 1. 架构定位与双轴拆分原则

`tsfg` 对 64 位 ARM（`aarch64`）平台的扩展沿**构建宿主 SDK 轴（Host Compiler SDK）**与**运行期目标载荷轴（Target Runtime & AOT Payload）**两条正交轴推进：

- **构建宿主 SDK 轴（仅桌面/服务器）**：承载 `tsfgc`、`tsfg-frontend`、`libtsfg_core_ir.{so,dylib,dll}`、`tsfg-lsp` 与伴随 `tsfg-aot-toolchain`。在现有 `linux-x64` 与 `windows-x64` 基础上新增原生 **`linux-arm64`** 与 **`macos-arm64`** 宿主 SDK；移动设备（Android / iOS）永不托管编译器。
- **运行期目标载荷轴（全 64 位 ARM 覆盖）**：承载自包含静态库 `libtsfg_runtime.a`、字节码（`TSFGR05B`）/ 签名热补丁 `.tpak`、符号隔离多模块静态 AOT `.o`（`--mode static-obj --static-module <slug>`）与桌面/Android 动态热更库（`hot-so` / `hot-dylib`）。覆盖 **`linux-aarch64-gnu`**（Tier 1）以及 **`macos-arm64`**、**`android-arm64`**、**`ios-arm64`**、**`ios-arm64-sim`**（Tier 2 目标认证）。

```mermaid
flowchart LR
    subgraph HOST["桌面与服务器构建宿主 SDK"]
        H1["linux-x64 / windows-x64"]
        H2["linux-arm64 原生 SDK"]
        H3["macos-arm64 原生 SDK"]
    end

    subgraph COREIR["统一 Core IR -> LLVM 22.1.6 AArch64 后端"]
        NEON["单层 128-bit NEON (+neon, 禁 FMA, Canonical NaN)"]
        ABI["DataLayout 驱动双 ABI (AAPCS64 | Apple DarwinPCS)"]
        GC["64-bit CAotShadowFrame (40B/align 8) & TsfgStaticHotModuleBind (80B)"]
    end

    subgraph TARGETS["运行期目标载荷与合规容器"]
        T1["Tier 1: linux-aarch64-gnu (exe / hot-so / static-obj + .tpak)"]
        T2["Tier 2: macos-arm64 (ad-hoc 签名 hot-dylib / static-obj + .tpak)"]
        T3["Tier 2: android-arm64 (16KB 页对齐主 .so / hot-so / static-obj + .tpak)"]
        T4["Tier 2: ios-arm64 + ios-arm64-sim (TsfgRuntime.xcframework + static-obj + .tpak, 零 JIT/dlopen)"]
    end

    HOST --> COREIR
    COREIR --> T1 & T2 & T3 & T4
```

已锁定的 `llvm 22.1.6` 工具闭包已内置全套 `libLLVMAArch64*` 与多合一 `lld`（支持 `ld.lld` ELF64、`ld64.lld` Mach-O 64、`wasm-ld` Wasm32），配合已锁定的 `zig 0.16.0` 交叉静态运行时矩阵，任意桌面构建机无需安装交叉 GCC、Android NDK 或全量 Xcode 即可生成全部五个 ARM64 目标的 AOT 产物。

---

## 2. 平台分级与最低系统基线

| Target ID | CLI 别名 | 平台等级 | LLVM Triple | 最低运行基线 | CPU / ISA 基线 | 允许的 AOT 形态 |
|---|---|---|---|---|---|---|
| `linux-aarch64-gnu` | `linux-arm64` | **Tier 1** | `aarch64-unknown-linux-gnu` | Debian 12 (Bookworm) `arm64`、`glibc 2.36`、Linux kernel `6.1` ABI | `ARMv8.0-A + NEON`（`generic`, `+neon`, 无 FMA） | `static-obj`, `hot-so`, `exe` |
| `macos-arm64` | `aarch64-apple-darwin` | **Tier 2** | `aarch64-apple-macosx13.0.0` | macOS 13.0 (Ventura)+，Apple Silicon (M1–M4) | `ARMv8.0-A + NEON`（`generic`, `+neon`, 无 FMA） | `static-obj`, `hot-dylib`（强制 ad-hoc 签名） |
| `android-arm64` | `aarch64-linux-android` | **Tier 2** | `aarch64-linux-android24` | Android API 24+（Android 7.0 `arm64-v8a`），兼容 Android 15+ 16 KB 页大小 | `ARMv8.0-A + NEON`（`generic`, `+neon`, 无 FMA） | `static-obj`, `hot-so`（16 KB `PT_LOAD` 对齐） |
| `ios-arm64` | `aarch64-apple-ios` | **Tier 2** | `aarch64-apple-ios16.0` | iOS / iPadOS 16.0+ 真机（`LC_BUILD_VERSION` `IOS=2`） | `ARMv8.0-A + NEON`（`generic`, `+neon`, 无 FMA） | 仅 `static-obj`（零 JIT / 零 `dlopen`） |
| `ios-arm64-sim` | `aarch64-apple-ios-simulator` | **Tier 2** | `aarch64-apple-ios16.0-simulator` | iOS 16.0+ Apple Silicon 模拟器（`LC_BUILD_VERSION` `IOSSIMULATOR=7`） | `ARMv8.0-A + NEON`（`generic`, `+neon`, 无 FMA） | 仅 `static-obj`（零 JIT / 零 `dlopen`） |

明确排除 32 位 ARM（`armeabi-v7a`、32 位 iOS），并且不将 SVE/SVE2、LSE 等 ARMv8.1+ 可选扩展作为硬门槛。

---

## 3. 跨 ARM64 核心公共机制

### 3.1 单层 128-bit NEON 与严格 0-ULP IEEE-754 确定性

1. **单层 `arm64_neon` 分派模型**：
   - `runtime/ecs/isa-dispatch.zig` 与 `runtime/vm/dispatch-simd.zig` 定义 `IsaTier.arm64_neon`（`name() -> "arm64-neon"`，`suffix() -> "_neon"`）。
   - 在 `comptime builtin.cpu.arch == .aarch64` 时编译期直接选定 `.arm64_neon`，零 x86 CPUID 调用，所有 `@system` SoA 内核仅生成单一 `_neon` 128-bit 向量化版本（`@Vector(4, f32)`、`@Vector(4, i32)`、`@Vector(2, f64)`）。
2. **禁绝隐式 FMA 与平台 NaN 漂移**：
   - LLVM `TargetMachine` 固定 `Reloc::PIC_`、`CodeModel::Small`、`AllowFPOpFusion::Strict`、`target-cpu="generic"`、`target-features="+neon"`，函数属性强制标注 `"fp-contract"="off"` 与 `"no-trapping-math"="true"`。
   - `auditStrictIeee754Module` 拒绝任何 fast-math 标志以及 `llvm.fma.*`、`llvm.fmuladd.*`、`llvm.aarch64.neon.fma*`/`fms*` 内建函数，强制 `a * b + c` 独立舍入为 `fmul` + `fadd`。
   - 配合纯软件确定性数学库（`detSqrt`/`detSin`/`detCos`/`detTan`/`detAsin`/`detAcos`/`detAtan`/`detAtan2`/`detExp`/`detLog`/`detPow`/`detCbrt`/`detHypot`）与 Canonical Quiet NaN 规范化，确保跨 `aarch64` / `x86_64` / `wasm32` 逐位一致。

### 3.2 AAPCS64（`aapcs64_c`）与 Apple DarwinPCS（`darwin_arm64_c`）精确建模

`contracts/abi.schema.json`（`1.3.0`）显式区分两种 64 位 ARM C ABI，全部 LLVM DataLayout 均以锁定 LLVM `22.1.6` `TargetMachine::createDataLayout()` 实测输出为准：

| ABI 维度 | Linux / Android ARM64 (`aapcs64_c`) | macOS / iOS ARM64 (`darwin_arm64_c`) |
|---|---|---|
| **规范 LLVM 22.1.6 DataLayout** | `e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32` | `e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32` |
| **寄存器传参 / 返回** | `X0`-`X7`、`V0`-`V7`、HFA `<= 4`、大聚合 `> 16B` 经 `sret_x8` | `X0`-`X7`、`V0`-`V7`、HFA `<= 4`、大聚合 `> 16B` 经 `sret_x8` |
| **栈参数布局与 Red Zone** | 每栈参数最小 8B 槽位，16B 栈对齐，0B red zone | `< 8B` 栈参数按自然对齐紧凑排列（如双 `i32` 共占 8B），16B 栈对齐，128B red zone |
| **窄整型扩展约束** | 按 AAPCS64 扩展（`bool`/`u8`/`u16` `zeroext`，`i8`/`i16` `signext`） | 调用方强制对 `i8`/`i16`/`u8`/`u16`/`bool` 执行 `signext`/`zeroext` |
| **目标文件格式与符号前缀** | ELF64 (`EM_AARCH64 = 183`)，符号无前导下划线（`tsfg_static_module_<slug>_*`） | Mach-O 64 (`CPU_TYPE_ARM64 = 0x0100000c`)，`m:o` 自动冠以前导 `_`（`_tsfg_static_module_<slug>_*`） |

64 位运行时核心结构体（`CAotShadowFrame` 40B/align 8、`TsfgStaticHotModuleBind` 80B/align 8、`TsfgVal` 16B/align 8、`Handle<T>` 8B/align 4）在 `x86_64` 与全部 `aarch64` 目标上内存布局完全一致。

---

## 4. 各平台链接、打包与合规细则

### 4.1 `linux-aarch64-gnu`（Tier 1）

- **零交叉 GCC 三模式 AOT 链接（`tooling/tsfgc/aot-linker.zig`）**：
  - `--mode static-obj --static-module <slug>`：直接经 `libtsfg_core_ir` 输出符号隔离的 ELF64 `EM_AARCH64` `.o`，与 `lib/linux-arm64/libtsfg_runtime.a` 静态合链，经 `tsfg_engine_load_static_hot_module_ex` 加载。
  - `--mode hot-so`：调用 `ld.lld -m aarch64linux -shared --eh-frame-hdr -z noexecstack -Bsymbolic-functions --gc-sections` 直接链接无 CRT 依赖的热更 `.so`，经 `llvm-objcopy` 分离 `.debug`。
  - `--mode exe`：调用 `zig cc -target aarch64-linux-gnu.2.36 -mcpu=baseline -fno-lto -fno-fast-math` 与目标 `libtsfg_runtime.a` 链接独立可执行文件。
- **原生宿主 SDK（`eng/build-linux-sdk.mjs --arch arm64`）**：
  - 产出 `tsfg-sdk-linux-arm64.tar.gz`（目标 `< 30 MB`）与 `tsfg-aot-toolchain-linux-arm64.tar.gz`（内置零符号链接的 `ld.lld`、`wasm-ld` 4 KB trampoline、`ld64.lld` 4 KB trampoline、`llvm-objcopy`、`llvm-objdump`）。
  - `libtsfg_core_ir.so` 同时启用 `X86`、`AArch64` 与 `WebAssembly` 三个 LLVM 后端，并在 `sdk-manifest.json` 登记 `coreIrAArch64Target` 与 `coreIrWasm32Target`。
  - 发布门禁由 `tsfgc audit --sdk --aot-toolchain` 校验 `EM_AARCH64`、`GLIBC <= 2.36`、零禁用依赖与零软硬链接。

### 4.2 `macos-arm64`（Tier 2）

- **`ld64.lld` 跨宿主链接与强制 Ad-hoc 签名**：
  - Apple Silicon 内核禁止映射无 `LC_CODE_SIGNATURE` 的可执行页。`tsfgc aot --target macos-arm64 --mode hot-dylib` 调用 `ld64.lld -arch arm64 -platform_version macos 13.0.0 14.0 -dylib -undefined dynamic_lookup` 并写入合法 SHA-256 `LC_CODE_SIGNATURE` ad-hoc 签名，Linux/Windows 构建机亦可在无 Xcode 条件下交叉产出签名 `.dylib`。
- **递增纪元热重载防 `dyld` 签名崩溃**：
  - 禁止对已 `mmap` 的 `.dylib` 执行原地 `O_TRUNC` 覆写；热重载构建统一输出递增纪元路径或写入新临时文件后原子 `rename` 替换至新 inode。
- **原生宿主 SDK（`eng/build-macos-sdk.mjs`）**：
  - 打包 `GOOS=darwin GOARCH=arm64` 的 `tsfg-frontend`、Zig `aarch64-macos` 的 `tsfgc`、`@rpath/libtsfg_core_ir.dylib`、`libtsfg_runtime.a` 与伴随 `ld64.lld`/`wasm-ld`/`dsymutil`，所有 Mach-O 产物强制完成 ad-hoc 签名（正式版可叠加 Developer ID 签名与公证）。

### 4.3 `android-arm64`（Tier 2）

- **Google Play Android 15+ 16 KB 页大小合规**：
  - 全部 `android-arm64` 共享库链接（`tsfgc` `hot-so` 与 `eng/sdk-descriptors.mjs` 生成的 CMake/Zig 描述符）统一注入 `-z max-page-size=16384 -z common-page-size=16384`，并由 `tsfgc audit` 强制核验每个 `PT_LOAD` 段 `p_align == 0x4000`。
- **生产合链与运行时集成**：
  - 推荐以 `--target android-arm64 --mode static-obj --static-module <slug> --profile release-patchable` 将脚本静态合链入宿主主 `lib<app>.so`（链接 `lib/android-arm64/libtsfg_runtime.a` 与 `-lm -ldl -llog`）；APK/AAB 内的字节码与 `.tpak` 通过 `AAssetManager` 读入内存后经内存加载接口注入，零裸文件路径依赖。

### 4.4 `ios-arm64` 与 `ios-arm64-sim`（Tier 2）

- **App Store 零 JIT / 零 `dlopen` 合规门禁**：
  - `runtime/tsfg-platform.zig` 对 `IS_IOS` 编译期锁定 `DYNAMIC_NATIVE_CODE_ALLOWED = false`；`tsfgc` 对 `ios-arm64` / `ios-arm64-sim` 静态拒绝 `hot-dylib`/`hot-so`/`hot-dll`/`exe`，仅放行 `static-obj`；运行期 `tsfg_engine_load_hot_library` / `tsfg_engine_load_hot_library_ex` 确定性返回 `CapabilityDenied` 且永不调用 `dlopen`。
  - 生产逻辑经 `static-obj` 静态链入 Xcode 主程序并随 IPA 整体签名；开发期与线上热修通过 `release-patchable` `PatchRedirectTable` + Ed25519 签名 `.tpak` 数据包实现毫秒级热替换。
- **自包含 `TsfgRuntime.xcframework`（`eng/build-apple-xcframework.mjs`）**：
  - `eng/build-runtime-matrix.mjs` 扩展至 9 目标，区分 `ios-arm64`（`aarch64-ios`，`LC_BUILD_VERSION` `IOS=2`）与 `ios-arm64-sim`（`aarch64-ios-simulator`，`IOSSIMULATOR=7`）。
  - 打包脚本组装包含 `ios-arm64`、`ios-arm64-simulator`、`macos-arm64` 三切片静态库、`Headers/{tsfg_runtime.h,tsfg_val_helpers.h}`、`Modules/module.modulemap` 与 `Info.plist` 的零符号链接 `TsfgRuntime.xcframework` 并自动校验 Mach-O 平台标签。

---

## 5. 契约族 `1.3.0` 与验证矩阵

- **契约族原子升级**：`tsfg.abi`、`tsfg.tmeta`、`tsfg.package`、`tsfg.native-patch` 推进至 `1.3.0`，新 `Contract Set ID` 为 `sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`。
- **PR 自动化门禁**：
  1. 治理与锁检查：`tests/r00/{workspace-policy-cli,toolchain-lock,ecp-gate,product-topology}.test.mjs` 与 `eng/contract-set.mjs:verifiedContractSet()`。
  2. 运行时 9 目标交叉编译 + 宿主全量 `zig build test`。
  3. 端到端 ARM64 套件（`tests/aot/arm64-platforms.test.mjs`）：
     - `linux-aarch64-gnu`：离线 `qemu-aarch64` 实机仿真运行 AAPCS64 ABI 探针、4 模块 `static-obj` + 多模块 `.tpak` 补丁/回滚、0-ULP 数学对拍与 `hot-so` `dlopen`。
     - `macos-arm64`：DarwinPCS ABI 探针 + `ld64.lld` ad-hoc 签名 `hot-dylib` / `static-obj` Mach-O 负载审计。
     - `android-arm64`：`static-obj` / `hot-so` ELF64 `EM_AARCH64` 与 16 KB `PT_LOAD` (`0x4000`) 审计。
     - `ios-arm64` / `ios-arm64-sim`：`LC_BUILD_VERSION` 区分校验、CLI 动态模式 fail-closed 拒绝与 `TsfgRuntime.xcframework` 完整性校验。
- **发布前异构补验（Tier 2）**：在原生 ARM64 Linux runner（`ubuntu-24.04-arm`）、Apple Silicon macOS 真机以及 Android / iOS 真机或模拟器执行发布 smoke 并将结果归档至 Release Evidence。
