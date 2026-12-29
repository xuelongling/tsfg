<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-arm64-linux-macos-mobile`

- **状态**：已完成归档（2026-12-16）。Phase 1 全部四个工作面、`v1.0.0-rc.7` GitHub Pre-release（11/11 产物实测校验）与 `in-dreaming/dong` 全量同步（桌面 x64 + Web/小游戏 + Linux ARM64 `qemu-aarch64` 实机指令仿真）均已通过独立只读审计并同步至各仓 `origin/dev`。
- **交付提交与发布身份**：
  - 基线提交 `xuelongling/tsfg` (`origin/dev`): `f0ece77091af405a28dae1c64ba9eb1962d3a947`
  - 治理提案提交 `xuelongling/tsfg` (`dev`): `6c00e8cd94fe078c0346d093135100559bec19f4`
  - 工程实现提交 `xuelongling/tsfg` (`dev`): `e7ff69dbdf2e3207a92576c8641b15c5d9f6fa15`
  - 标签与预发布 `xuelongling/tsfg` `v1.0.0-rc.7`: `a0f82d8c0b57dfac7c2b1d2e87af525a03f1d340`（`https://github.com/xuelongling/tsfg/releases/tag/v1.0.0-rc.7`，11/11 资产校验通过）
  - 宿主同步提交 `in-dreaming/dong` (`origin/dev`): `a432528ef49d4b9f4641bc2b0c192fb1834ddd4d`（桌面 x64 核心单测 50/50 + tsfg VM/AOT 单测 34/34 + Web/小游戏 28/28 + `qemu-aarch64` Dong Core 与 ARM64 静态 AOT 零 GC 对拍全部通过）
- **契约集合身份（`1.3.0`）**：
  - `Contract Set ID`: `sha256:62e85264d8b328ff47080bc3f261d4f0126398e69771d0b18b37132b7452a858`
  - `tsfg.abi` (`1.3.0`): `sha256:fcf26862da4603751f05ca65555298b31c300ba0c845d4bb8c8a57d9f6217c2d`
  - `tsfg.tmeta` (`1.3.0`): `sha256:4ae958d93b8fcac8b5301777af95d6af8c5e201deb008db1282e4b45739f5dcd`
  - `tsfg.package` (`1.3.0`): `sha256:eb9850249c63dfde5d148beb4b7846cbfead998c427ef4ce5455fd46693c824e`
  - `tsfg.native-patch` (`1.3.0`): `sha256:46cd1fcad1780111f77c6fa15e50283ccc837fb9d89fbcf0e1a571735faa0bcd`

## 阶段看板

| 工作面 | 负责范围 | 当前状态 | 验证摘要 |
|---|---|---|---|
| **治理与契约 (`1.3.0`)** | `ECP 2026-0016`、`ADR-0027`、`docs/tsfg-arm64-platforms.md`、Charter §6、`contracts/*` `1.3.0`、`eng/toolchains.lock.json`、`eng/build-toolchain.mjs`、`tests/r00/*`、`tests/fixtures/r04/*` | Done | `verifiedContractSet()` 12/12 PASS；`tests/r00/{workspace-policy-cli,toolchain-lock,ecp-gate,product-topology}` PASS；`contract-compatibility-cli` 14/14 PASS；`tests/abi/contract-kit.test.mjs` 2/2 PASS；既有 Linux/Windows/Wasm 闭包哈希逐字节不变 |
| **Core IR AArch64 后端** | `compiler/core-ir/` 开启 `LLVMAArch64*`、单层 `+neon` 无 FMA lowering (`_neon` 后缀)、Mach-O `_` 符号隔离、`compiler/{tsfg-identity,abi,protocols}.mjs` | Done | 5 个 ARM64 目标 `.o`/DataLayout/`LC_BUILD_VERSION`/0 FMA/`_neon` 符号全部实测通过；`tests/abi/protocols-and-rf01.test.mjs` 5/5 PASS（含 Clang 22.1.6 DarwinPCS 栈布局校验与 Zig `r04-validator` 一致性）；`audit-arm64-core` PASS (0 blockers) |
| **Runtime NEON & iOS 合规** | `runtime/ecs/isa-dispatch.zig`、`runtime/vm/dispatch-simd.zig`、`runtime/tsfg-platform.zig`、iOS `CapabilityDenied` 门禁、`1.3.0` 契约对齐、`include/tsfg_runtime.h` | Done | 宿主 `runtime/` 非 Vulkan 单测 958/958 PASS；9 目标静态库交叉编译 9/9 PASS（iOS 设备/模拟器 0 `dlopen`/`dlsym`/`dlclose`）；`qemu-aarch64` 实机指令执行 85/85 PASS；C11/C++20 `-Wall -Wextra -Wpedantic -Werror` PASS |
| **CLI / SDK / XCFramework & E2E** | `tooling/tsfgc/` 五目标链接与严格 Mach-O/16 KB ELF 审计、`build-linux-sdk.mjs --arch arm64`、`build-macos-sdk.mjs`、`build-runtime-matrix.mjs` (9 目标)、`build-apple-xcframework.mjs`、`sdk-descriptors.mjs`、`tests/aot/arm64-platforms.test.mjs` | Done | `tooling/tsfgc` `zig build test` 51/51 PASS；`tests/aot/arm64-platforms.test.mjs` 6/6 PASS（含 `qemu-aarch64` 4 模块 `static-obj` + `.tpak`、`hot-so` `dlopen`、`exe`、0-ULP 跨架构数学一致、macOS `@rpath` `dylib`/`hot-dylib`、Android 16 KB、iOS/iOS-sim + `clang -fmodules` XCFramework、ARM64 原生 SDK 宿主演练与负例审计）；`audit-arm64-sdk` PASS (0 blockers) |
| **发布与 `in-dreaming/dong` 集成** | `v1.0.0-rc.7` Pre-release（11/11 产物与 `SHA256SUMS.txt`）+ `in-dreaming/dong` SDK 锁升级、`build.zig` 9 目标映射、`compile_tsfg_apps.py` ARM64 静态 AOT、iOS `DONG_TSFG_NO_DYNAMIC_AOT` / `TSFG_TRAP_CAPABILITY_DENIED` | Done | `linux-x64` 与 `linux-arm64` 线上拉取 + `tsfgc audit` `ok: true`；桌面核心单测 50/50 + tsfg VM/AOT 单测 34/34 + Web/小游戏 28/28 PASS；`qemu-aarch64` 运行 Dong Core + ARM64 静态 AOT（`test_mixed_tier_tpak` 0-ULP `0x0036108f6b75adff` / `.tpak` 回滚 + `rpg_hud` 零 GC）PASS；`audit-dong-rc7` PASS (0 blockers) |

## 归档结论与后续说明

1. `xuelongling/tsfg` 提案（`6c00e8cd`）、实现（`e7ff69db`）、`v1.0.0-rc.7` 预发布（`a0f82d8c`）及 `in-dreaming/dong` 同步提交（`a432528e`）均已推送至远端 `dev` / Release，`dev -> main` 合并由人工处理。
2. 异构真机环境（`ubuntu-24.04-arm`、Apple Silicon Mac、Android 与 iOS 真机）可在对应宿主机上按 `docs/tsfg-arm64-platforms.md` 直接执行实机复验。
