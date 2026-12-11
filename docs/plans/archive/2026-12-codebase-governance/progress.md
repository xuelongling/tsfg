<!-- SPDX-License-Identifier: MIT -->

# 代码质量与 Vibecoding 文档治理 — 最终进度看板

专项方案：[plan.md](plan.md)
状态：**已完成并归档（Phase 0–Phase 4 全量验收通过）**
最后更新：2026-12-09

## 阶段总览

| 阶段 | 状态 | 执行单 | `tcfg` Commit (`dev`) | `typescript` Commit (`r03-unified`) | `.agents` Commit (`main`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Git 文档中心与存量清淤 | done（已验） | [phase-0-doc-governance.md](phases/phase-0-doc-governance.md) | `5cc2db4`, `4d219af` | N/A | `9651ce0` |
| Phase 1：全仓历史双轨与死代码清淤 | done（已验） | [phase-1-legacy-cleanup.md](phases/phase-1-legacy-cleanup.md) | `b705b09` | `7cc2c1a` | N/A |
| Phase 2：包/目录分层与构建加固 | done（已验） | [phase-2-layering-and-build.md](phases/phase-2-layering-and-build.md) | `2d51f7b`, `081b83c`, `6ee10c4` | `0f0cc12`, `6fb9e1c` | N/A |
| Phase 3：超大单体拆分与深模块重构 | done（已验） | [phase-3-deep-module-split.md](phases/phase-3-deep-module-split.md) | `093529d`, `2d51f7b`, `081b83c`, `6ee10c4` | `83737b6`, `d47609d` | N/A |
| Phase 4：契约注册表、分支、文档与归档 | done | [phase-4-contracts-and-branches.md](phases/phase-4-contracts-and-branches.md) | `5fd7f93`, `5f1d772`, 归档提交 | `d47609d`（分支清理） | N/A |

## 关键指标最终对比

| 指标 | 基线（治理前） | 终态（治理后） | 目标 |
| :--- | ---: | ---: | :--- |
| `tcfg/docs/` 版本化文档 | 132 文件（含 82 份过期 R03 文档） | 60+ 精简真源 + `docs/plans/` + `ECP 2026-0011` | 仅保留有效真源 + `docs/plans/` + `docs/sdk/` |
| `typescript/tsc/cmd/tsfg-frontend/` CLI | 15 个 `--*-facts-io-*` 遗留模式，473 Go 文件 | 0 遗留模式；薄 CLI 56 生产 LOC（`--tsfg-hir-v1`/`--tsfg-lsp-v1`/`--tsfg-prelude-v1`/`--tsfg-module-graph-v1`） | 仅保留统一链路模式，薄 CLI < 100 LOC |
| `tcfg/tests/r03/` 遗留夹具 | 2,268 文件 (~240 MB) | 0（全部清除，有效用例迁入统一链路） | 0 |
| `tcfg` 生产文件最大行数 | 7,356 (`unified-mlir-aot.cpp`) | **1,183** (`unified-verify.cpp`)；0 文件 > 1,200 | ≤ 1,200 目标 / ≤ 1,500 硬上限 |
| `tcfg` 测试文件最大行数 | 2,447 (`ts-live-hot-reload.test.mjs`) | **1,356** (`run-deep-areas.mjs`)；0 文件 > 1,500 | ≤ 1,500 硬上限 |
| `typescript` Go 文件最大行数 | 29,316 (`tsfg_hir_test.go`) / 14,458 (`tsfg_hir_lower.go`) | **1,457** 生产 / **1,246** 测试；0 文件 > 1,500 | ≤ 1,500 硬上限 |
| 运行时 ABI 数量 | 2 (`tsfg_rt_*` + `tsfg_common_engine`) | **1**（唯一 `tsfg_rt_*` C-ABI，共享 `runtime/core/` 原语） | 1 |
| `contracts/` 文件数 | 75 文件 | **26 文件**（9 注册族 + 活跃数据表，ECP 2026-0011 批准） | 仅留注册族与活跃数据 |
| 本地历史分支数 | `tcfg` 460 / `typescript` 154 | **`tcfg` 2 (`dev`, `main`) / `typescript` 2 (`r03-unified`, `main`)** | 仅留活跃主干分支 |

## 阶段验收摘要

- **Phase 0（已独立验收）**：`.agents` `9651ce0cc746df79fcf784f3a01248dd9ccc0e98`（7/7 检查通过，40/40 tests）；`tcfg` `5cc2db4857ea2a1f956e646ac41e4a399c19cbcc` + `4d219af590687849ebc6b92a730fdc4d1331fb68`（删除 82 份过期文档，建立 `docs/plans/` 与子系统 `README.md`）。
- **Phase 1（已独立验收）**：
  - Phase 1.1 `typescript` `7cc2c1ae998a2ccc495bf1a2036aabca61b2aaf0`（1,147 files, +91/-134,868；`go test ./cmd/tsfg-frontend/...` 115/115 PASS）；
  - Phase 1.2 `tcfg` `b705b099688d08b906df5a4efcd2e0e803b0de9b`（3,429 files, +489/-4,089,511；退役 `tsfg_common_engine` 与 `tests/r03/`；修复 4 处既有 `tsc --noEmit` 报错；`test:product` 129/129 PASS，`r00+r01` 182/182 PASS，`r02b` 3/3 PASS）。
- **Phase 2 & 3（已独立验收）**：
  - `typescript` `0f0cc12e16aaeb58a9f7e70e31ad53509b6eab83`（包分层 DAG）+ `83737b655c2075bccf219438a5b1ac9a5623f149`（全量拆至 ≤ 1,457 LOC）+ `d47609d8d2ec70ec72a36fd5b36cece40c09b852`（`--tsfg-prelude-v1` + 清理 152 本地分支）+ `6fb9e1c1dba41e0bb0e1299448dce90a2bdd7bdf`（`--tsfg-module-graph-v1`）：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` **128/128 PASS**。
  - `tcfg` `093529deaf1e0eb0c0209a7b43b8b6604fa93b99`（`compiler/core-ir` 拆分）+ `2d51f7bbf84ee6d2f1697b55f531c2a51a5c4d60`（`runtime/build.zig` + `runtime/core/` 共享标准库 + 7 大子域拆分，`zig build test` **73/73 PASS**）+ `081b83cbc572c993629d8d944512425e5c12a307` + `6ee10c4d73567cc77502da17133c49abe738959b`（`compiler/aot/` + `tooling/` 拆分 + AST 模块图 + prelude 双向测试 + `--release=safe`）：`tsc --noEmit` **0 errors**，`test:product` **132/132 PASS**。
- **Phase 4（已收口）**：
  - Phase 4A：`tcfg` `5fd7f93366fecaefeae52f3ff76398e6fa08860e`（ECP 2026-0011）+ `5f1d77239e538bae33b092a4680cbfa79b7d96ac`（`contracts/` 75→26、`registry.json`、`build-inputs.json` 207→235、Windows/Linux SDK 打包脚本、清理 458 本地分支）；`ecp-gate.mjs` PASS、`tsc --noEmit` 0 errors、`sdk:windows` E2E PASS（3,407 文件）、`test:product`（含 `test:ts-official`、`linux-cross-build`）**132/132 PASS**、`r00+r01` **195/195 PASS**。
  - Phase 4B：刷新 `docs/README.md` 与 `{compiler,runtime,tooling}/README.md` 最终模块地图，补齐全部阶段 OID 与验收证据，并将本专项经 `git mv` 归档至 `docs/plans/archive/2026-12-codebase-governance/`。
