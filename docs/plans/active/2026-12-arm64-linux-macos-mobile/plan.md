<!-- SPDX-License-Identifier: MIT -->

# tsfg ARM64 多平台扩展方案（Linux ARM64、macOS ARM64、Android ARM64、iOS ARM64）

- **专项代号**：`2026-12-arm64-linux-macos-mobile`
- **治理提案**：[ECP 2026-0016](../../../proposals/2026-0016-arm64-linux-macos-mobile.md) / [ADR-0027](../../../adr/0027-arm64-linux-macos-mobile-platforms.md)
- **架构规格**：[`docs/tsfg-arm64-platforms.md`](../../../tsfg-arm64-platforms.md)
- **基线版本**：`tsfg v1.0.0-rc.6`（`xuelongling/tsfg` `origin/dev` `f0ece77091af405a28dae1c64ba9eb1962d3a947`）

## 1. 目标与边界

本专项在零新增外部交叉 GCC 依赖的前提下，复用锁定的 `llvm 22.1.6`（`libLLVMAArch64*`、`ld.lld`、`ld64.lld`、`llvm-objcopy`）与 `zig 0.16.0`，完成五大 64 位 ARM 平台的全链路落地：

1. **Tier 1 晋升 — `linux-aarch64-gnu`（`linux-arm64`）**：
   - 最低基线 Debian 12 (Bookworm) `arm64`、`glibc 2.36`、Linux kernel `6.1`、`ARMv8.0-A + NEON`（无 FMA）。
   - 支持跨宿主零 sysroot `static-obj` / `hot-so`（`ld.lld`）与 `exe`（`zig cc`），以及原生 `tsfg-sdk-linux-arm64.tar.gz`（`< 30 MB`）+ `tsfg-aot-toolchain-linux-arm64.tar.gz`。
2. **Tier 2 目标认证 — `macos-arm64`、`android-arm64`、`ios-arm64` 与 `ios-arm64-sim`**：
   - `macos-arm64`：macOS 13.0+、DarwinPCS（`darwin_arm64_c`）、`ld64.lld` 强制 `LC_CODE_SIGNATURE` ad-hoc 签名、递增纪元热更路径防 `dyld` 崩溃、原生 `eng/build-macos-sdk.mjs`。
   - `android-arm64`：Android API 24+ `arm64-v8a`、强制 16 KB ELF `PT_LOAD` 对齐（`-z max-page-size=16384 -z common-page-size=16384`，`p_align == 0x4000`）。
   - `ios-arm64` / `ios-arm64-sim`：iOS 16.0+、编译期锁定 `DYNAMIC_NATIVE_CODE_ALLOWED = false`（零 JIT / 零 `dlopen`，仅 `static-obj` + 签名 `.tpak`）、9 目标运行时矩阵与零符号链接 `TsfgRuntime.xcframework`。
3. **契约与治理升级（`1.2.0` -> `1.3.0`）**：
   - `tsfg.abi`、`tsfg.tmeta`、`tsfg.package`、`tsfg.native-patch` 升级至 `1.3.0`（`Contract Set ID` `sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`），锁定 LLVM 22.1.6 实测 ARM64 DataLayout。
   - `eng/toolchains.lock.json` 暴露 `ld64lld` 并登记五个跨宿主 ARM64 目标，保持既有 `linux-x86_64-gnu` / `windows-x86_64-msvc` 闭包摘要逐字节不变。

### 明确边界

- 不支持 32 位 ARM（`armeabi-v7a`、32 位 iOS），不将 SVE/LSE 作为硬基线。
- 移动设备永不托管编译器；iOS 永不放行动态未签名原生库。
- 全部文件遵守 `eng/workspace-policy.json`（UTF-8 无 BOM、LF、MIT SPDX、ASCII 小写 kebab-case、零本机绝对路径）；日常同步至 `origin/dev`，`dev -> main` 由人工执行。

## 2. 阶段规划与验收门禁

| 阶段 | 执行单 | 关键验收指标 |
|---|---|---|
| **Phase 1** | [phase-1-arm64-platforms.md](phases/phase-1-arm64-platforms.md) | `ECP 2026-0016` / `ADR-0027` / `contracts/*` `1.3.0` + `toolchains.lock.json` 全绿；`libtsfg_core_ir.so` 同时启用 `AArch64` + `WebAssembly` + `X86`；`runtime/` 宿主单测 + 9 目标交叉编译全绿；`qemu-aarch64` 实机运行 AAPCS64 ABI 探针、4 模块 `static-obj` + `.tpak` 补丁回滚、0-ULP 数学对拍与 `hot-so` `dlopen`；`macos-arm64` / `android-arm64` / `ios-arm64` / `ios-arm64-sim` 二进制审计与 `TsfgRuntime.xcframework` 校验 100% PASS |

## 3. 风险与缓解

1. **LLVM 22.1.6 DataLayout 漂移**：通过直接运行锁定 LLVM 22.1.6 `opt` / `clang` 验证 `e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32` 与 `e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32`，在 `contracts/`、`compiler/` 与 `runtime/` 逐字锁定。
2. **既有桌面/Web 工具链闭包哈希稳定性**：`ld64lld` 仅作为 `executables` 指针加入已锁定 LLVM 22.1.6 归档，不进入 `toolchainClosureDigest` 投影字段，由 `tests/r00/toolchain-lock.test.mjs` 回归锁定。
3. **macOS 与 iOS 平台安全约束**：macOS 通过 `ld64.lld` 写入 `LC_CODE_SIGNATURE` 并采用递增纪元热更路径防止 `dyld` 签名失效崩溃；iOS 在 CLI 与 Runtime 双侧静态/运行期 fail-closed 禁止 `dlopen`。
