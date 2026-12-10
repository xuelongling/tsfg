<!-- SPDX-License-Identifier: MIT -->

# tsfg 原生增量前端、C-ABI 合流与 Zig 主控 CLI（N1–N8）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../spec/zig-cli-and-native-frontend-convergence.md)
变更提案：[docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)
状态：**Phase 1–3 并行推进中（`E1–E10` 已归档，`ECP 2026-0012` 已由 Owner `@ifeuille` 签批 `Status: accepted` 并提交 `9ef5189`，`N1`–`N7` 并行开发中）**
最后更新：2026-12-10

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：调研收口、`ECP 2026-0012` 起草、签批接受与全栈规格立项 | `integrator` | done | `tcfg` (`dev`) | `9ef5189` (`ECP 2026-0012` `Status: accepted`) | `ecp-gate` `passed`（`baaddeb..9ef5189`，0 issues）、`parseProposal(..., true)` 全边界校验通过；已同步 `origin/dev` |
| Phase 1 / `N1`：Go 前端 `ParseCache`、`OverlayFS` 与多核确定性 `checkerPool` | `ts-frontend` | in_progress | `typescript` (`dev`) | BASE `b2026b0044` | 并行开发中（`ECP: none`） |
| Phase 1 / `N2`：模块图+HIR 单通合流与 `--serve-native` 二进制帧守护 | `ts-frontend` | in_progress | `typescript` (`dev`) | BASE `b2026b0044` | 并行开发中（`ECP: none`） |
| Phase 1 / `N3`：原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连 | `ts-frontend` + `dx-lsp` | pending | `typescript` (`dev`) + `tcfg` (`dev`) | - | 紧随 `N1`、`N2` 推进（`ECP: none`） |
| Phase 2 / `N4`：`TSFGHIR2` 二进制 HIR 编解码器与 JSON 双向逐位对账 | `ts-frontend` + `core-ir` | in_progress | `typescript` (`dev`) + `tcfg` (`feat/n4-n5-core-ir`) | BASE `baaddeb` | 隔离工作树开发中（`ECP: none`） |
| Phase 2 / `N5`：`libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩 | `core-ir` | in_progress | `tcfg` (`feat/n4-n5-core-ir`) | BASE `baaddeb` | 隔离工作树开发中（`ECP: none`） |
| Phase 3 / `N6`：Zig 主控 CLI（`tooling/tsfgc/`）核心编译、同进程 VM、AOT 与包/基准套件 | `zig-cli` | in_progress | `tcfg` (`feat/n6-n7-zig-cli`) | BASE `baaddeb` | 隔离工作树开发中（`ECP: none` 建设期） |
| Phase 3 / `N7`：Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务 | `zig-cli` | in_progress | `tcfg` (`feat/n6-n7-zig-cli`) | BASE `baaddeb` | 隔离工作树开发中（`ECP: none` 建设期） |
| Phase 3 / `N8`：双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约刷新与 `ADR-0023` | `integrator` | pending | `tcfg` (`feat/n8-sdk-cutover` → `dev`) | - | `ECP 2026-0012` 已就绪（`9ef5189`）；待 `N3`、`N6`、`N7` 合入后执行切流 |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | `<worktrees-root>/zig-cli-docs` | `docs/zig-cli-native-frontend-convergence` | `integrator` | Phase 0 文档起草与门禁验证 | `7632ffc` | removed（已合入 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除临时分支 |
| `tcfg` | `<worktrees-root>/n4-n5-core-ir` | `feat/n4-n5-core-ir` | `core-ir` | `N4`–`N5` 二进制 HIR 解码与 C-ABI 库化 | `baaddeb` | active | 经 `verifier` 签收并由 `integrator` 合入 `tcfg` `dev` 后执行 `git worktree remove` 与分支清理 |
| `tcfg` | `<worktrees-root>/n6-n7-zig-cli` | `feat/n6-n7-zig-cli` | `zig-cli` | `N6`–`N7` Zig 主控 CLI、原生 DAP 与热更服务 | `baaddeb` | active | 经 `verifier` 签收并由 `integrator` 合入 `tcfg` `dev` 后执行 `git worktree remove` 与分支清理 |

## 3. 关键治理与性能指标看板

| 指标 | 现状基线（`0dc4794` / `ed7bf049a4`） | 当前值 | 目标红线 / 验收门槛 |
| :--- | :--- | :--- | :--- |
| 单模块热增量编译耗时（`.ts` → `.tbc` + `.tmeta`） | `175.9–185.4 ms`（4 进程 + 3x JSON） | 基线已测 | **`< 15 ms`**（提速 `>= 12x`） |
| 单模块冷启动编译执行（`tsfgc run hello.ts`） | `~210+ ms` | 基线已测 | **`< 85 ms`**（同进程 `libtsfg_core_ir` + Zig VM） |
| LSP 工作区容量与单次增量响应 | `8 MiB` `SharedArrayBuffer` 硬上限 | 待切流 | **`> 16 MiB` 工作区 100% 通过且 `< 25 ms`** |
| 发行版 Binary SDK Node.js / 产品 `.mjs` 数量 | `toolchain/node/node.exe`（`~70–90 MiB`）+ `24,102` LOC `.mjs` | 待切流 | **`0` 个 `node` 二进制、`0` 个产品 `.mjs`，体积净减 `>= 70 MiB`** |
| `tcfg` 生产文件最大行数 | `1,189` LOC | `1,189` LOC | `<= 1,200` LOC（0 文件超标） |
| `typescript` `.go` 文件最大行数 | `1,457` LOC | `1,457` LOC | `<= 1,500` LOC（0 文件超标） |
| `ECP 2026-0012` 状态 | - | **`Status: accepted`（`9ef5189`）** | `ecp-gate` `passed` + `parseProposal(..., true)` 通过（已满足 `N8` 准入前提） |

## 4. 人工待确认事项

- **当前无阻断 `N1`–`N8` 的人工待办**：Owner `@ifeuille` 已于 2026-12-10 签批 [`ECP 2026-0012`](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md) 为 `Status: accepted`（`tcfg` `dev` 提交 `9ef5189`）。后续全部开发、验证与 `origin/dev` 集成由代理自主推进；`dev` → `main` 发布合并仍按仓库规则由人工完成。

## 5. 集成日志与下一会话接力入口

- **2026-12-10（Phase 0 立项与全套文档起草）**：完成编译器前端替代路线一手调研与仓内性能取证；选定**「阶段 A + 阶段 B + 新增 Zig 主控 CLI（`tooling/tsfgc/`）合流」**方案；起草完整 [`ECP 2026-0012`](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)、权威技术规格 [`docs/spec/zig-cli-and-native-frontend-convergence.md`](../../../spec/zig-cli-and-native-frontend-convergence.md) 及 Phase 1–Phase 3 分阶段执行单。
- **2026-12-10（`ECP 2026-0012` 签批落地与 Phase 1–3 并行启动）**：在 `E1–E10` 归档基线（`baaddeb`）上完成纯提案提交 `9ef5189`（`Status: draft` → `Status: accepted`，`ecp-gate` `passed` 且 `parseProposal(..., true)` 校验 4 项受控边界全部通过）；登记活跃隔离工作树 `<worktrees-root>/n4-n5-core-ir` 与 `<worktrees-root>/n6-n7-zig-cli` 并同步 `origin/dev`。
- **下一接力入口**：
  1. 待 `@verifier` 逐切片签收 `typescript` `N1`–`N4`、`tcfg` `feat/n4-n5-core-ir` 与 `feat/n6-n7-zig-cli` 后，由 `@integrator` 依序合入 `tcfg` `dev`、重建二进制产物、复验测试、推送 `origin/dev` 并回收工作树；
  2. `N3`、`N6`、`N7` 全部落地后，引用已接受的 `ECP 2026-0012`（`9ef5189`）执行 `N8` 零 Node.js 双平台 SDK 切流与 `ADR-0023` 归档。
