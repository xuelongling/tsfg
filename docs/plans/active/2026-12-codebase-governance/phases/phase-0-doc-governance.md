<!-- SPDX-License-Identifier: MIT -->

# Phase 0：Git 文档中心落盘与存量文档清淤

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：done（待独立核验）
涉及仓库：`.agents`（`main`）、`tcfg`（`dev`）

## 目标

1. 将 Vibecoding 专项方案、阶段计划与实时进度全面纳入自研主仓 `tcfg/docs/plans/` 进行 Git 版本化管理。
2. 更新 `.agents` 与 `tcfg` 中的 `AGENTS.md`、`CONTEXT-MAP.md`、`docs/agents/issue-tracker.md`、`skills/workspace-issues/SKILL.md`，确立 `tcfg/docs/plans/` 为方案/进度真源，`.scratch/` 仅保留一次性临时草稿用途，并修正 `../tsfg/CONTEXT.md` → `../tcfg/CONTEXT.md` 失效路径。
3. 清理 `tcfg/docs/` 下已废弃的 R03 切片文档、退役提案 `0005..0043` 与重复 `tcfg/docs/agents/*`，新建 `tcfg/docs/README.md` 总导航与 `compiler/`、`runtime/`、`tooling/` AI 模块地图。

## 任务清单

- [x] 核查 `eng/`、`tests/r00`、`tests/r01`、`tests/release` 与 `eng/build-inputs.json` 中对 `docs/` 的全部引用，确认零破坏性依赖。
- [x] 删除 82 份过期文档：
  - `docs/r03-*.md`（31 份）
  - `docs/common-program-*.md`（2 份）
  - `docs/system-query-*-candidate.md`（5 份）
  - `docs/direct-static-core-build.md`、`docs/query-tmeta.md`、`docs/core-command-modules.md`（3 份）
  - `docs/proposals/0005..0043` 退役 R03 切片提案（38 份）
  - `docs/agents/{domain,issue-tracker,triage-labels}.md` 重复副本（3 份）
- [x] 建立 `tcfg/docs/plans/` 体系（`README.md`、`archive/README.md`、`active/2026-12-codebase-governance/{plan.md,progress.md,phases/phase-0..4.md}`）。
- [x] 新建 `tcfg/docs/README.md`，刷新 `tcfg/{compiler,runtime,tooling}/README.md` AI 代码地图，校准 `tsfg-architecture.md` 与 `tsfg-roadmap.md` 中失效文档链接。
- [x] 更新 `.agents/{AGENTS.md,CONTEXT-MAP.md,docs/agents/issue-tracker.md,skills/workspace-issues/SKILL.md}` 与 `tcfg/{AGENTS.md,CONTEXT-MAP.md}`。
- [x] 核验无 BOM UTF-8、LF 换行、SPDX 头、小写 kebab-case 路径，运行 `.agents` 与 `tcfg` 验证门禁。
- [x] 分别在 `.agents`（`main`）与 `tcfg`（`dev`）提交，并回填精确 commit OID 与验证证据。

## 保留红线（严禁触碰）

- `docs/r00-engineering-charter.md`、`docs/r01-language-contract.md`、`docs/adr/*`、`docs/sdk/*`、`docs/proposals/{0001..0004,2026-0001..2026-0010,README.md,template.md}`。
- 不修改 `contracts/`、`compiler/*.mjs`、`runtime/*.zig`、`tooling/*.mjs`、`eng/`、`tests/` 或 `typescript/` 源码。

## 验收门禁与证据

- **`.agents`（`main` 提交 `9651ce0cc746df79fcf784f3a01248dd9ccc0e98`）**：全套 7 项验证通过（`format`、`tsc --noEmit`、`40/40 tests`、`secret-scan`、`source-integrity`、`license-policy`、`workflow-policy`）。
- **`tcfg`（`dev` 提交 `5cc2db4857ea2a1f956e646ac41e4a399c19cbcc`）**：
  - 21 份新增/修改文件字节级审计：0 BOM、0 CRLF、0 尾随空格、100% `<!-- SPDX-License-Identifier: MIT -->`、`verifyPortablePaths` 全通过。
  - `tests/r00/{ecp-gate,ecp-governance-workflow,product-topology,verify-workspace}.test.mjs` + `tests/r01/*.test.mjs`：164/164 PASS（修复子系统 `README.md` 标题满足 `product-topology.test.mjs` 2/2 PASS）。
  - `tests/r00/workspace-policy-cli.test.mjs`：38 PASS / 1 SKIP / 0 FAIL。
  - 备注：`tcfg` 根目录 `tsc --noEmit` 存在 4 条既有代码报错（`tooling/debugger/tsfg-dap.mjs:274`、`tooling/lsp/tsfg-lsp.mjs:921`、`tooling/tsfgc.mjs:98,107`，均属既有 `closed` 属性缺失，不在 Phase 0 文档边界内，交由后续代码阶段修复）。
