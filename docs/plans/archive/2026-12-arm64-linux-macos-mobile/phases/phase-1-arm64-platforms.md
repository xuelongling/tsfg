<!-- SPDX-License-Identifier: MIT -->

# Phase 1: ARM64 多平台核心契约、编译器后端、运行时、CLI 链接与 SDK 矩阵

- **所属专项**：[`2026-12-arm64-linux-macos-mobile`](../plan.md)
- **治理依据**：[ECP 2026-0016](../../../../proposals/2026-0016-arm64-linux-macos-mobile.md) / [ADR-0027](../../../../adr/0027-arm64-linux-macos-mobile-platforms.md)
- **状态**：已完成归档（2026-12-16，`xuelongling/tsfg` 提案 `6c00e8cd`、实现 `e7ff69db`、`v1.0.0-rc.7` `a0f82d8c`、`in-dreaming/dong` `a432528e`）

## 1. 交付范围清单

1. **治理、文档与契约 `1.3.0`**：
   - `docs/proposals/2026-0016-arm64-linux-macos-mobile.md`（`Status: accepted`，覆盖 `build-identity, compatibility-window, contract-schema, durable-decision, release-security, tier-1`）。
   - `docs/adr/0027-arm64-linux-macos-mobile-platforms.md` 与 `docs/tsfg-arm64-platforms.md`。
   - `docs/r00-engineering-charter.md` §6（Tier 1 增补 `linux-aarch64-gnu`，并记录 Tier 2 `macos-arm64`、`android-arm64`、`ios-arm64`、`ios-arm64-sim` 基线）。
   - `contracts/{abi,tmeta,package,native-patch}.schema.json`（`1.2.0` -> `1.3.0`）与 `contracts/registry.json`（RFC 8785 JCS 规范化，新 `Contract Set ID`：`sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`）。
   - `eng/toolchains.lock.json`（暴露 `llvm.artifacts[*].executables.ld64lld` 并登记五个跨宿主 ARM64 目标，既有 Linux/Windows 闭包摘要零变更）及 `tests/r00/{toolchain-lock.test.mjs,contract-compatibility-fixtures.mjs}`。
2. **Core IR LLVM 22.1.6 AArch64 代码生成**：
   - `compiler/core-ir/CMakeLists.txt` 探测并链入 `LLVMAArch64*`（`TSFG_HAS_LLVM_AARCH64_TARGET=1`）。
   - 统一归一化五大 ARM64 triple、单层 `+neon` 无 FMA lowering、`auditStrictIeee754Module` 拒绝 NEON FMA 内建函数、Mach-O `_` 静态符号隔离与 `compiler/abi.mjs` 对齐。
3. **Zig Runtime NEON、Darwin 与 iOS 合规**：
   - `IsaTier.arm64_neon` 编译期静态分派（零 CPUID）、`IS_IOS_SIMULATOR` 区分、iOS `DYNAMIC_NATIVE_CODE_ALLOWED = false`（`CapabilityDenied`）以及 `runtime/{identity,abi,protocols}.zig` 对齐 `1.3.0` 契约集。
4. **CLI 跨宿主链接、发布审计与打包脚本**：
   - `tooling/tsfgc/` 支持 `linux-aarch64-gnu`（`static-obj`/`hot-so`/`exe`）、`macos-arm64`（`ld64.lld` ad-hoc 签名 + 递增纪元防覆写）、`android-arm64`（16 KB 页对齐）、`ios-arm64`/`ios-arm64-sim`（仅 `static-obj`）与增强版 `tsfgc audit`。
   - `eng/build-linux-sdk.mjs --arch x64|arm64`、`eng/build-macos-sdk.mjs`、`eng/build-runtime-matrix.mjs`（9 目标含 `ios-arm64-sim`）、`eng/build-apple-xcframework.mjs`（`TsfgRuntime.xcframework`）与 `eng/sdk-descriptors.mjs`。

## 2. 验证命令与门禁

- 契约与治理门禁（PASS）：
  ```bash
  node --test tests/r00/workspace-policy-cli.test.mjs tests/r00/toolchain-lock.test.mjs tests/r00/ecp-gate.test.mjs tests/r00/product-topology.test.mjs
  ```
- 契约兼容性套件（14/14 PASS）：
  ```bash
  node --test tests/r00/contract-compatibility-cli.test.mjs
  ```
- 端到端 ARM64 实机仿真（`qemu-aarch64`）与多目标二进制审计（6/6 PASS）：
  ```bash
  node --test tests/aot/arm64-platforms.test.mjs
  ```
