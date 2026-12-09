<!-- SPDX-License-Identifier: MIT -->

# 代码质量与 Vibecoding 文档治理 — 实时进度看板

专项方案：[plan.md](plan.md)
最后更新：2026-12-09

## 阶段总览

| 阶段 | 状态 | 执行单 | `tcfg` Commit (`dev`) | `typescript` Commit (`r03-unified`) | `.agents` Commit (`main`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Git 文档中心与存量清淤 | done | [phase-0-doc-governance.md](phases/phase-0-doc-governance.md) | `5cc2db4` | N/A | `9651ce0` |
| Phase 1：全仓历史双轨与死代码清淤 | in_progress | [phase-1-legacy-cleanup.md](phases/phase-1-legacy-cleanup.md) | 待 Phase 1.2 | `7cc2c1a`（Phase 1.1 已验） | N/A |
| Phase 2：包/目录分层与构建加固 | pending | [phase-2-layering-and-build.md](phases/phase-2-layering-and-build.md) | - | - | N/A |
| Phase 3：超大单体拆分与深模块重构 | pending | [phase-3-deep-module-split.md](phases/phase-3-deep-module-split.md) | - | - | N/A |
| Phase 4：契约注册表、分支与总验 | pending | [phase-4-contracts-and-branches.md](phases/phase-4-contracts-and-branches.md) | - | - | N/A |

## 关键指标追踪

| 指标 | 基线（治理前） | 当前值 | 目标 |
| :--- | ---: | ---: | :--- |
| `tcfg/docs/` 文件总数 | 132 | 60（Phase 0 清理 82 份过期文档 + 新增 10 份治理/导航文档） | 仅保留有效真源 + `docs/plans/` + `docs/sdk/` |
| `typescript/tsc/cmd/tsfg-frontend/` CLI 遗留模式 | 15 个 `--*-facts-io-*` | 0（Phase 1.1 `7cc2c1a` 仅留 `--tsfg-hir-v1` / `--tsfg-lsp-v1`，删除 459 Go 文件 / 83,164 LOC + 680 夹具） | 仅保留 `--tsfg-hir-v1` 与 `--tsfg-lsp-v1` |
| `tcfg/tests/r03/` 遗留夹具 | 2,268 文件 (~240 MB) | 待 Phase 1.2 | 0（有效边界用例迁入 `tests/vm/` / `tests/core-ir/`） |
| `tcfg` 生产文件最大行数 | 7,356 (`unified-mlir-aot.cpp`) | 待 Phase 3 | ≤ 1,200 目标 / ≤ 1,500 硬上限 |
| `typescript` 生产文件最大行数 | 14,458 (`tsfg_hir_lower.go`) | 待 Phase 3 | ≤ 1,200 目标 / ≤ 1,500 硬上限 |
| 运行时 ABI 数量 | 2 (`tsfg_rt_*` + `tsfg_common_engine`) | 待 Phase 1.2 | 1（唯一 `tsfg_rt_*`） |

## 阶段验收日志

- **2026-12-09（Phase 0）**：
  - `.agents`（`main`）：提交 `9651ce0cc746df79fcf784f3a01248dd9ccc0e98`（4 文件），通过全套 7 项验证（`format`、`typecheck`、`40/40 tests`、`secret-scan`、`source-integrity`、`license-policy`、`workflow-policy`）。
  - `tcfg`（`dev`）：提交 `5cc2db4857ea2a1f956e646ac41e4a399c19cbcc`（99 files changed, +581/-6,348），清理 `tcfg/docs/` 下 82 份过期 R03 切片文档、退役提案 `0005..0043` 与重复 `docs/agents/*`；建立 `tcfg/docs/plans/` 体系、总导航 `docs/README.md` 与 `compiler/`、`runtime/`、`tooling/` AI 模块地图；更新 `tcfg/{AGENTS.md,CONTEXT-MAP.md}` 与架构/路线图链接。验证：`ecp-gate`/`ecp-governance-workflow`/`product-topology`/`verify-workspace` + `tests/r01/*.test.mjs` 164/164 PASS、`workspace-policy-cli.test.mjs` 38 PASS / 1 SKIP / 0 FAIL。
- **2026-12-09（Phase 1.1 — `typescript` 独立验收通过）**：
  - `typescript`（`r03-unified`）：提交 `7cc2c1ae998a2ccc495bf1a2036aabca61b2aaf0`，删除 1,147 文件改动（+91/-134,868），`tsc/cmd/tsfg-frontend` 生产 Go 162→12、测试 Go 311→2，`go test -v -count=1 ./cmd/tsfg-frontend/...` 115/115 PASS，重建 `tsfg-frontend.exe`（27.6 MB）。

## 下一会话接力点

1. `tcfg` 进入 Phase 1.2（迁移 `vm-gc-e2e-and-fuzz.test.mjs`、退役 `tsfg_common_engine`、删除 `tests/r03/` 与遗留切片源码，顺带修复 `tooling/{tsfgc,lsp/tsfg-lsp,debugger/tsfg-dap}.mjs` 既有 4 处 `tsc --noEmit` 报错）。
2. `typescript` 进入 Phase 2.1（收缩 `tsc/cmd/tsfg-frontend/` 并分层至 `tsc/internal/tsfg/{types,prelude,compat,hir,borrow,lsp}`）。
