<!-- SPDX-License-Identifier: MIT -->

# Phase 4：契约注册表、本地分支清理与发布级门禁收口

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：done（4A 已完成验证，4B 完成模块地图刷新与归档）
涉及仓库：`tcfg`（`dev`）、`typescript`（`r03-unified`）

## 目标

按 `eng/ecp-gate.mjs` 规范完成 `contracts/` 历史候选契约清理与注册表路径更新，清理双仓本地已退役历史分支，刷新 `eng/build-inputs.json` 与架构/模块地图文档，执行全量发布级总验，并将本专项归档至 `docs/plans/archive/2026-12-codebase-governance/`。

## 任务清单

1. **前置 ECP 与契约收口**：
   - 提交覆盖 `contract-schema` 与 `compatibility-window` 边界的正式 ECP：`docs/proposals/2026-0011-codebase-governance-and-contract-consolidation.md`；
   - 删除 `contracts/` 下未注册的 60+ 个 `*-candidate.schema.json` 与 `*-development.json`；
   - 更新 `contracts/registry.json` 的 `producer`、`consumer` 新模块路径与有效 `fixtures` 引用，并校准 `contracts/*.md` 中残留的历史文档链接。
2. **本地历史分支清理**：
   - 核验无未合入独有提交后，清理 `tcfg` 本地 ~450+ 个退役 `r02*`/`r03*` 分支与 `typescript` 本地 ~150+ 个历史切片分支；
   - 保留活跃主干分支：`tcfg`（`dev`、`main`）、`typescript`（`r03-unified`）、`llvm-project`（`r03-m01-source`、`main`）。
3. **构建输入与文档终态校准**：
   - 同步更新 `eng/build-inputs.json`；
   - 校准 `docs/tsfg-architecture.md`、`docs/tsfg-roadmap.md`、`docs/README.md` 及各子系统 `README.md` 代码地图，确保与拆分后最终目录结构完全一致。
4. **全量发布级门禁总验**：
   - `typescript`：`go test ./...`
   - `tcfg/runtime`：`zig build test`
   - `tcfg`：`pnpm run verify`、`pnpm run test:product`、`pnpm run test:ts-official`、`pnpm run test:linux-cross`、`pnpm run sdk:windows`
5. **专项归档**：
   - 全部验收通过后，更新 `progress.md` 与各 phase 文档的最终 commit OID，执行 `git mv docs/plans/active/2026-12-codebase-governance docs/plans/archive/2026-12-codebase-governance` 并更新 `docs/plans/README.md` 与 `docs/plans/archive/README.md`。

## 验收门禁与证据

- **Phase 4A（ECP + 契约注册表 + `build-inputs.json` + SDK + 本地分支清理，`tcfg dev`）**：
  - ECP 前置提交：`5fd7f93366fecaefeae52f3ff76398e6fa08860e`（`docs/proposals/2026-0011-codebase-governance-and-contract-consolidation.md`，`Status: accepted`，覆盖 `contract-schema, compatibility-window`）。
  - 契约与构建输入同步提交：`5f1d77239e538bae33b092a4680cbfa79b7d96ac`（53 files changed, +141/-906；`contracts/` 75→26 文件，保留全部 9 注册族与活跃数据表；`contracts/registry.json` 刷新路径且 0 `semver`/`schemaHash` 变更；`eng/build-inputs.json` 207→235 项；`eng/build-{windows,linux}-sdk.mjs` 接入 `runtime/build.zig --release=safe` 并排除 `compiler/core-ir/`）。
  - 本地分支清理：`tcfg` 清理 458 个退役分支（460→2，仅留 `dev`, `main`）；`typescript` 已于 `d47609d` 清理 152 个分支（154→2，仅留 `r03-unified`, `main`）。
  - 验证：`eng/ecp-gate.mjs` `status: passed`、`tsc --noEmit` 0 errors、`pnpm run sdk:windows` E2E PASS（3,407 文件 / 233.5 MB ZIP，解包运行 `hello.ts` OK）、`pnpm run test:product`（含 `test:ts-official`、`linux-cross-build`、`hardening-and-release-gates`）**132 PASS / 0 FAIL / 0 SKIPPED**、clean-env `tests/r00`+`tests/r01` **195 PASS / 0 FAIL / 1 SKIPPED**；全仓 0 文件 > 1,500 LOC（生产 0 文件 > 1,200 LOC）。
- **Phase 4B（最终模块地图刷新与专项归档，`tcfg dev`）**：
  - 刷新 `docs/README.md` 与 `{compiler,runtime,tooling}/README.md` 反映最终目录树，更新 `progress.md` 与 `phases/phase-0..4.md`，经 `git mv` 将本专项归档至 `docs/plans/archive/2026-12-codebase-governance/` 并同步更新 `docs/plans/README.md` 与 `docs/plans/archive/README.md`。
