<!-- SPDX-License-Identifier: MIT -->

# tsfg 代码质量与 Vibecoding 文档治理方案

状态：已完成并归档（Phase 0–Phase 4 全量验收通过）
覆盖仓库：`tcfg`（`dev`）、`typescript`（`r03-unified`）、`.agents`（`main`）
进度看板：[progress.md](progress.md)

## 1. 治理目标与总体原则

1. **破坏性减负优先**：移除已被统一生产链路（`--tsfg-hir-v1` → `--tsfg-unified-v1` → `tsfg_runtime.lib` / `tsfg-vm.exe`）取代的 R02/R03 垂直切片代码、`tsfg_common_engine.lib` 双 ABI 分支、未注册候选契约、数十 MB 过时二进制/JSON 夹具与过期切片文档，消除约 50% 死重代码后再做模块拆分。
2. **深模块（Deep Modules）收敛**：消除前端字符串拼接类型表示，消除 VM 与 AOT 标准库双份手写算法，按清晰接口（Seam）拆分超万行/数千行单体文件，设定单文件工程上限（生产代码目标 ≤ 1,200 行、硬上限 1,500 行；测试文件 ≤ 1,500 行）。
3. **Vibecoding 文档全量纳入 Git 管理**：将方案、阶段计划、执行进度、跨仓 commit 映射与 AI 代码地图统一纳入自研主仓 `tcfg/docs/` 进行 Git 版本化管理（零重编开销、零 SDK 发版泄漏）；未受 Git 管理的 `.scratch/` 仅留作一次性临时草稿与实验日志目录。
4. **严守产品工程门禁**：保持 `tcfg` 顶层目录集合稳定（遵守 `eng/ecp-gate.mjs` 的 `repository-topology` 约束）；对 `contracts/` 的清理前置规范 ECP；所有仓库内文件遵守无 BOM UTF-8、LF 换行、SPDX 头与小写 kebab-case 路径策略（`eng/workspace-policy.json`）。

## 2. Git 管理的 Vibecoding 文档体系

依据 [ADR-0001](../../../adr/0001-single-first-party-repository.md)，`tcfg` 是唯一自研主产品仓（`.agents` 仅管通用 Agent 基础设施资产清单，`typescript` 为上游 fork 保持最小侵入）。同时：

- `eng/build-entry-native-identity.mjs` 已将 `docs/**` 排除出 `Build Input Set`，提交与更新方案/进度文档零构建哈希扰动、不触发 C++/Zig 重编；
- `eng/build-windows-sdk.mjs` 仅打包 `docs/sdk/*`，内部方案与治理记录零发行包泄漏。

```mermaid
flowchart LR
    subgraph GIT["Git 版本化管理 (tcfg/docs/ + 子系统 README + .agents 规则)"]
        AG["AGENTS.md & CONTEXT-MAP.md"]
        ROOT["tcfg/docs/README.md"]
        ROOT --> SPEC_DOCS["长效规范与决策 (tsfg-architecture / r01 / r00 / adr/*)"]
        ROOT --> PLANS["Vibecoding 专项中心 (docs/plans/ active & archive)"]
        ROOT --> MMAP["子系统 AI 代码地图 (compiler/ runtime/ tooling/ + internal/tsfg/)"]
        ROOT --> SDK["用户侧手册 (docs/sdk/*)"]
    end

    subgraph LOCAL["非 Git 临时区 (.scratch/)"]
        TMP["一次性重现脚本 / 临时构建日志 / 崩溃 dump"]
    end

    AG --> PLANS
    PLANS -.->|"阶段收口同步校准"| MMAP
```

### 2.1 `tcfg/docs/` 目标目录结构

```text
tcfg/docs/
├── README.md                                        # 全仓文档总入口
├── r00-engineering-charter.md                       # 工程章程（ecp-gate 校验路径，原位保留）
├── r01-language-contract.md                         # 语言契约规范（原位保留）
├── tsfg-architecture.md                             # 整体架构真源
├── tsfg-roadmap.md                                  # 产品宏观路线图
├── adr/                                             # 长期架构决策记录 (0001..0022)
├── proposals/                                       # 正式 ECP 工程变更提案（保留基础与 2026-* 正式 ECP）
├── sdk/                                             # 面向最终用户的 SDK 文档（唯一打包进 SDK 发行物）
└── plans/                                           # Git 管理的 Vibecoding 方案、计划与进度中心
    ├── README.md
    ├── active/2026-12-codebase-governance/
    │   ├── plan.md
    │   ├── progress.md
    │   └── phases/
    │       ├── phase-0-doc-governance.md
    │       ├── phase-1-legacy-cleanup.md
    │       ├── phase-2-layering-and-build.md
    │       ├── phase-3-deep-module-split.md
    │       └── phase-4-contracts-and-branches.md
    └── archive/
        └── README.md
```

### 2.2 存量文档治理与 AI 代码地图

| 操作 | 目标范围 | 处理方式 |
| :--- | :--- | :--- |
| 删除过期切片文档 | `docs/r03-*.md`、`docs/common-program-*.md`、`docs/system-query-*-candidate.md`、`docs/direct-static-core-build.md`、`docs/query-tmeta.md`、`docs/core-command-modules.md` | `git rm` 移除 |
| 精简退役提案 | `docs/proposals/0005..0043` 退役 R03 切片提案 | `git rm` 移除；保留 `0001..0004`、`2026-*`、`README.md`、`template.md` |
| 消除重复与失效索引 | `tcfg/docs/agents/*` 及 `CONTEXT-MAP.md` 中旧 `../tsfg/CONTEXT.md` 路径 | 删除重复副本，校准 `CONTEXT-MAP.md` 与 `AGENTS.md` |
| 保留核心真源 | `r00-engineering-charter.md`、`r01-language-contract.md`、`tsfg-architecture.md`、`tsfg-roadmap.md`、`adr/*`、`sdk/*`、有效准入/发布手册 | 原位保留并同步校准失效链接 |
| 新建总导航与 AI 代码地图 | `docs/README.md`、`docs/plans/README.md`、`compiler/README.md`、`runtime/README.md`、`tooling/README.md`、`typescript/tsc/internal/tsfg/README.md` | 入库职责表、数据流、入口文件索引与跨层调用禁令 |

## 3. 分阶段治理路线图（Phase 0 → Phase 4）

严格按“先落盘 Git 治理文档与清淤（做减法）→ 再建包边界与构建图 → 最后拆分超大文件与抽取共享原语 → 契约与分支收口”顺序推进。各阶段详细执行单如下：

| 阶段 | 执行单 | 核心目标 | 涉及仓库 |
| :--- | :--- | :--- | :--- |
| Phase 0 | [phase-0-doc-governance.md](phases/phase-0-doc-governance.md) | 建立 `docs/plans/`、更新 Vibecoding 规则、清理 80+ 份过期文档、建 AI 代码地图 | `.agents`, `tcfg` |
| Phase 1 | [phase-1-legacy-cleanup.md](phases/phase-1-legacy-cleanup.md) | 破坏性清理 `typescript` 与 `tcfg` 全部 R02/R03 历史切片与 `tsfg_common_engine` 双 ABI | `typescript`, `tcfg` |
| Phase 2 | [phase-2-layering-and-build.md](phases/phase-2-layering-and-build.md) | `typescript/tsc/internal/tsfg/` 分包与 `TsfgType`、`runtime/build.zig` 与子目录分层、单一真源 | `typescript`, `tcfg` |
| Phase 3 | [phase-3-deep-module-split.md](phases/phase-3-deep-module-split.md) | 拆分前端/Core IR/Runtime/Tooling 巨型单体文件（≤ 1,200 行目标）、抽取 VM/AOT 共享标准库 | `typescript`, `tcfg` |
| Phase 4 | [phase-4-contracts-and-branches.md](phases/phase-4-contracts-and-branches.md) | 正式 ECP + 契约注册表收口、清理本地历史分支、更新 `build-inputs.json` 与全量发布门禁总验 | `tcfg`, `typescript` |

## 4. 代码体量与质量红线

- **单文件行数**：生产代码目标 ≤ 1,200 行、硬上限 1,500 行；测试文件 ≤ 1,500 行。
- **单一执行真源**：VM 与 AOT 共用 `runtime/core/` 标准库原语，严禁两套手写语义实现。
- **单一运行时 ABI**：全仓仅保留 `tsfg_rt_*` C-ABI，彻底移除 `tsfg_common_engine`。
- **全绿门禁**：每阶段提交前必须通过所属仓库验证，最终全绿通过 `go test ./...`（`typescript`）、`zig build test`（`tcfg/runtime`）、`pnpm run verify`、`pnpm run test:product`、`pnpm run test:ts-official`、`pnpm run test:linux-cross`、`pnpm run sdk:windows`。
