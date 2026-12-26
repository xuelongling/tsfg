<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-zig-0-17-1-upgrade`

- **当前状态**：Stage 1A 治理前置提交就绪（`ECP 2026-0018` 已定稿冻结，等待 Commit 2 执行 Zig `0.17.1` 工具链更新与全仓迁移）。
- **跨仓提交映射**：
  - `tcfg` 基线（`dev`）：`92c10dc17c32573464d30d709ed253fe1ee56976`
  - `tcfg` `ECP_BASE_OID`（Commit 1，`ECP 2026-0018`）：待本次提交生成后于 Commit 2 回填
  - `tcfg` Commit 2（Phase 0 实现 + `ADR-0029`）：待执行
- **契约与锁文件边界**：
  - `contracts/registry.json` 全部 **12** 个契约族维持原 SemVer 与 Schema Hash 零变更
  - `eng/build-inputs.json`、`compiler/core-ir/sources.json`、`eng/frontend-toolchains.lock.json`、`eng/go-ast-toolchains.lock.json`、`eng/go-toolchains.lock.json` 维持零变更
  - 仅 `eng/toolchains.lock.json` 中的 `tools.zig` 从 `0.16.0`（LLVM `21.1.0`）升级至 `0.17.1`（LLVM `22.1.8`）

## 阶段看板

| 阶段 | 工作面 | 状态 | 关键验证结果 |
| :--- | :--- | :--- | :--- |
| **Commit 1 (Stage 1A)** | `ECP 2026-0018` 前置提案、活跃计划与 `docs/plans/README.md` 登记 | In Progress | `eng/ecp-gate.mjs` 规则校验通过后冻结提交 |
| **Commit 2 (Phase 0)** | `eng/toolchains.lock.json`、`docs/r00-engineering-charter.md`、`ADR-0029`、全仓 `.zig` 与 `eng/*.mjs` 迁移、`V4-Zig0171` 基线 | Pending | 待执行 `ecp-gate`、`runtime`/`tsfgc` 单测、`wasm`、`200/200` 差分、500 轮 `--gc-stress`、`repro` 与 22 项基准复测 |

## 下一会话接力入口

1. 基于 Commit 1（`ECP_BASE_OID`）推进 Commit 2，禁止修改已接受且冻结的 `docs/proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md`。
2. 遵循 [phase-0-zig-0-17-1-upgrade.md](phases/phase-0-zig-0-17-1-upgrade.md) 完成双平台官方 Zig `0.17.1` 解包验签、全仓语法与脚本迁移及全量回归门禁。
