<!-- SPDX-License-Identifier: MIT -->

# Phase 1：全仓历史双轨与死代码破坏性清淤

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：done（1.1 与 1.2 均已独立验收通过）
涉及仓库：`typescript`（`r03-unified`）、`tcfg`（`dev`）

## 目标

彻底移除已被统一生产链路（`--tsfg-hir-v1` → `--tsfg-unified-v1` → `tsfg_runtime.lib` / `tsfg-vm.exe`）取代的 R02/R03 垂直切片代码、`tsfg_common_engine` 双 ABI 分支与过时大体积夹具，为 Phase 2/3 的包分层与深模块拆分扫清死重代码。

## 1.1 `typescript` 仓清淤（分支 `r03-unified`）

1. **收敛 CLI 入口**：从 `tsc/cmd/tsfg-frontend/frontend_command.go` 移除全部 15 个 `--*-facts-io-*` 遗留模式与无参旧 `runCommand`，仅保留 `--tsfg-hir-v1` 与 `--tsfg-lsp-v1`（含 `--serve`）。
2. **删除遗留切片生产与测试源码**：删除 `tsc/cmd/tsfg-frontend/` 下未被 `--tsfg-hir-v1` / `--tsfg-lsp-v1` 使用的 ~150 个旧切片投影 `.go` 文件与 ~300 个 `*_test.go` 文件；保留 `tsc/internal/checker/tsfg_instantiation.go` 与 `tsfg_class_facts.go` 等统一链路依赖。
3. **验证与重编**：在 `typescript/tsc` 运行 `go test ./cmd/tsfg-frontend/... ./internal/checker/...`，重新编译 `tsfg-frontend.exe` 至 `tcfg/compiler/tsfg-paths.mjs` 约定路径。

## 1.2 `tcfg` 仓清淤与单一 ABI 收敛（分支 `dev`）

1. **迁移残留测试并删除 `tests/r03/`**：
   - 将 `tests/vm/vm-gc-e2e-and-fuzz.test.mjs` 迁移至统一驱动（`compiler/ts-driver.mjs` + `compiler/tsfg-aot-driver.mjs`）；
   - 将 `tests/r03/` 中仍有独立覆盖价值的语言边界用例迁入 `tests/core-ir/` 或 `tests/vm/`，随后整体删除 `tests/r03/`（2,268 文件 / ~240 MB）；
   - 从 `tests/vm/stdlib-parity.test.mjs`、`tests/release/hardening-and-release-gates.test.mjs`、`tests/release/linux-cross-build.test.mjs` 移除 `common_engine` 与 `bytecode-lower.mjs` 断言；
   - 清理 `tests/r00/package-cli.test.mjs`、`tests/r01/compiler-session-inputs.test.mjs`、`tests/r02b/` 中对旧切片文件的依赖。
2. **退役 `tsfg_common_engine`**：
   - 删除 `runtime/common-execution-engine.zig`、`runtime/managed-heap.zig` 及 `eng/build-windows-sdk.mjs` / `eng/build-linux-sdk.mjs` 中的 `tsfg_common_engine` 产物；
   - 从 `compiler/core-ir/unified-mlir-aot.cpp` 与 `compiler/tsfg-aot-driver.mjs` 删除 `TSFG_AOT_RUNTIME_ABI=common_engine` 分支，全仓唯一保留 `tsfg_rt_*` C-ABI。
3. **清理编译器与运行时历史切片**：
   - 清理 `compiler/core-ir/` 旧切片 `.cpp/.h` 并同步更新 `sources.json`、`CMakeLists.txt`、`main.cpp`；
   - 删除 `compiler/` 下未被统一链路引用的旧切片 `.mjs`；
   - 删除 `runtime/wire-program-*.zig`、`runtime/return-origin-*.zig`、`runtime/testdata/{array-packet-*,string-packet-*}` 等旧夹具，并同步清理 `eng/workspace-policy.json` 中对应 `licenseMappings` 与 `eng/build-inputs.json`。
   - `contracts/` 留待 Phase 4 走正式 ECP 清理，本阶段不改动。
4. **重编与验收**：重编 `tsfg-core-ir.exe`、`tsfg-vm.exe`、`tsfg_runtime.lib`、`tsfg_runtime.dll`、`tsfg-runtime.exe`，全绿通过 `pnpm run verify` 与 `pnpm run test:product`。

## 验收门禁与证据

- **Phase 1.1（已完成并经独立验收）**：
  - `typescript`（`r03-unified`）：`7cc2c1ae998a2ccc495bf1a2036aabca61b2aaf0`（1,147 files changed, +91/-134,868；`tsc/cmd/tsfg-frontend` 生产 Go 162→12、测试 Go 311→2、删除 `profiles/`+`testdata/` 680 文件 / 26.4 MB）。
  - 验证：`go test -v -count=1 ./cmd/tsfg-frontend/...` 115 PASS / 0 FAIL、`go vet ./cmd/tsfg-frontend/...` exit 0、`go build ./internal/checker/... ./cmd/tsfg-ast/... ./cmd/tsfg-frontend/...` exit 0；`tsfg-frontend.exe`（27,645,952 B）smoke 通过。
- **Phase 1.2（已完成并经独立验收）**：
  - `tcfg`（`dev`）：`b705b099688d08b906df5a4efcd2e0e803b0de9b`（3,429 files changed, +489/-4,089,511；彻底删除 `tests/r03/`、退役 `tsfg_common_engine` 双 ABI、清理 `compiler/`/`compiler/core-ir/`/`runtime/` 历史 R03 切片与 `eng/workspace-policy.json` 过期映射，修复 4 处既有 `tsc --noEmit` 报错）。
  - 验证：`tsc --noEmit` 0 errors、`pnpm run test:product` **129 PASS / 0 FAIL**、`tests/r00/{build-entry-native,ecp-gate,product-topology,package-cli,workspace-policy-cli}` + `tests/r01/*` **182 PASS / 0 FAIL / 5 SKIPPED**、`tests/r02b/frontend-build.test.mjs` **3 PASS / 0 FAIL**；5 份本机原生二进制全量重编通过。
