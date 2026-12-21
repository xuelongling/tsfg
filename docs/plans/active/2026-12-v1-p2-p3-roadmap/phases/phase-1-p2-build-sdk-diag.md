<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — P2 生产化收口（增量构建、SDK 拆包与多平台、源码行号诊断）

## 任务清单

### 1.1 项目级增量构建、单次双产物与 `--watch`
- [x] **Workspace / 清单构建**（`tooling/tsfgc/`）：支持在 `tsfg.project.json` 中声明多子项目依赖图（含 `.tpkg` 拓扑排序与传递依赖挂载）与内容哈希缓存（`.tsfg-cache/`），未变更目标自动跳过。
- [x] **单次前端双产物（`--emit tbc,hot-dll` / `--emit tbc,hot-so`）**：复用同一次前端 AST / HIR 与 Core IR 校验结果，并行产出 `.tbc` 与 AOT 原生库。
- [x] **热更监听（`tsfgc build --watch --json-events`）**：监听源文件变更执行增量重编，向 stdout 输出结构化 JSON 事件（供 `dong` `LiveReloader` 直接消费）。

### 1.2 SDK 拆包瘦身、多平台矩阵与原生构建包描述
- [x] **拆包流水线**（`eng/build-windows-sdk.mjs`、`eng/build-linux-sdk.mjs`、`eng/build-macos-sdk.mjs`、`eng/sdk-descriptors.mjs`）：
  - 轻量主包 `tsfg-sdk-<os>-<arch>`（实测 Linux x64 27.2 MiB `< 30 MB`）：`include/`、`lib/`、`bin/tsfgc`、`bin/tsfg-frontend`、`cmake/tsfgConfig.cmake`、`lib/pkgconfig/tsfg.pc`、`zig/tsfg_sdk.zig`；
  - 可选 AOT 包 `tsfg-aot-toolchain-<os>-<arch>`：LLVM/LLD 链接器及平台支撑库；`tsfgc` 自动发现同级目录或 `TSFG_AOT_TOOLCHAIN_DIR`。
- [x] **跨平台运行时静态库矩阵**（`eng/build-runtime-matrix.mjs`）：产出 `linux-x64`、`linux-arm64`、`macos-arm64` 及移动端（`android-arm64`、`ios-arm64`、`ohos-arm64`）自包含 `libtsfg_runtime.a`。
- [x] **标准校验与审计**：发布流程统一生成 `SHA256SUMS.txt`；更新 `tooling/tsfgc/cmd-release-audit.zig` 分别审计轻量包与 AOT 扩展包（0 Node、0 `.mjs`、ISA 合规、原生构建描述完整）。

### 1.3 调试行表、栈回溯、日志路由与指标快照
- [x] **源码行号表**（`typescript/tsc/internal/tsfg/` + `compiler/core-ir/` + `runtime/tsfg-bytecode.zig`）：
  - 在 Core IR 传递源码 `file_id/line/col`；
  - `TSFGR05B` 尾部新增可选调试段（`"TSFGDBG1"`，向后兼容 v3）；
  - VM 触发 trap 时按 `pc` 二分查表填充 `TsfgTrapInfo` 的 `file`、`line`、`column` 与调用栈帧（最多 8 层 `TsfgStackFrame`）；AOT 在冷 trap 路径填充函数名与源码位置。
- [x] **日志回调与引擎指标**（`include/tsfg_runtime.h` + `runtime/c-abi/engine.zig`）：
  - 新增 `tsfg_engine_set_log_callback`（接管 `tsfg_rt_console_write` 与 VM `console_log` 输出，未设置时保留默认 stdout/stderr 行为）；
  - 新增 `tsfg_engine_get_stats` 返回 `TsfgEngineStats`（GC 分配次数、堆占用、回收次数、Scratch 峰值、模块数、总燃料消耗）。

## 验收标准

1. `go test -count=1 ./internal/tsfg/... ./cmd/tsfg-frontend/...` 全绿（实测 11/11 PASS）。
2. `runtime/` 与 `tooling/tsfgc/` `zig build test` 全绿，新增 `tests/p2-build-watch-diag.test.mjs` 验证增量缓存、`--emit tbc,hot-dll`、`--watch` JSON 事件、真实 `line > 0`/`column > 0` 与 `tsfg_engine_set_log_callback`（Linux x64 与 Windows x64 均全绿）。
3. 轻量拆包 SDK 配合 `tsfg-aot-toolchain` 通过 `tsfgc audit --sdk` 与 `sdk-acceptance.test.mjs` 100% 验收（Linux x64 `tsfg-sdk-linux-x64.tar.gz` 28.6 MB `< 30 MB`；Windows x64 `tsfg-sdk-windows-x64.zip` 32.83 MiB / `34,427,920 B`，较 189.1 MiB 单包缩减 83%，`sdk-acceptance.test.mjs` 4/4 PASS：108/108 + 391/391 + 67/67 + 200/200 AOT===VM，SHA-256 `853a0ad925199cedc31517e26035e69e427cdafd2f4db1687ea8ab4cd5781877`）。
4. `eng/build-workspace-policy.mjs --check` 与 `eng/build-source-policy.mjs --check` 0 错误（已复验）。
