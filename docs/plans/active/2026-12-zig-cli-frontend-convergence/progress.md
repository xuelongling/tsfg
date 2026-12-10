<!-- SPDX-License-Identifier: MIT -->

# tsfg 原生增量前端、C-ABI 合流与 Zig 主控 CLI（N1–N8）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../spec/zig-cli-and-native-frontend-convergence.md)
变更提案：[docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)
状态：**Phase 0 立项完成（`ECP 2026-0012` 草案、权威技术规格与三阶段执行单已建档；待在途 `E1–E10` 收口后启动 Phase 1 `N1`–`N3`）**
最后更新：2026-12-10

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：调研收口、`ECP 2026-0012` 起草与全栈规格立项 | `integrator` | done | `tcfg` (`docs/zig-cli-native-frontend-convergence` → `dev`) | `origin/dev` 已同步 | `ecp-gate` `passed`（0 issues）、accepted 占位符校验 `0 issues`、R00 策略/契约/拓扑门禁 `67 pass / 0 fail`；已合入推送 `origin/dev` 并回收工作树 |
| Phase 1 / `N1`：Go 前端 `ParseCache`、`OverlayFS` 与多核确定性 `checkerPool` | `ts-frontend` | pending | `typescript` (`dev`) | - | 待 `E1–E10` 收口后立即启动（`ECP: none`） |
| Phase 1 / `N2`：模块图+HIR 单通合流与 `--serve-native` 二进制帧守护 | `ts-frontend` | pending | `typescript` (`dev`) | - | 依赖 `N1`（`ECP: none`） |
| Phase 1 / `N3`：原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连 | `ts-frontend` + `dx-lsp` | pending | `typescript` (`dev`) + `tcfg` (`feat/n3-native-lsp` → `dev`) | - | 依赖 `N1`、`N2`（`ECP: none`） |
| Phase 2 / `N4`：`TSFGHIR2` 二进制 HIR 编解码器与 JSON 双向逐位对账 | `ts-frontend` + `core-ir` | pending | `typescript` (`dev`) + `tcfg` (`feat/n4-binhir` → `dev`) | - | 依赖 `N2`（`ECP: none`） |
| Phase 2 / `N5`：`libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩 | `core-ir` | pending | `tcfg` (`feat/n5-core-ir-c-abi` → `dev`) | - | 依赖 `N4`（`ECP: none`） |
| Phase 3 / `N6`：Zig 主控 CLI（`tooling/tsfgc/`）核心编译、同进程 VM、AOT 与包/基准套件 | `zig-cli` | pending | `tcfg` (`feat/n6-zig-master-cli` → `dev`) | - | 依赖 `N2`、`N5`（`ECP: none` 建设期） |
| Phase 3 / `N7`：Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务 | `zig-cli` | pending | `tcfg` (`feat/n7-zig-dap-watch` → `dev`) | - | 依赖 `N6`（`ECP: none` 建设期） |
| Phase 3 / `N8`：双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约刷新与 `ADR-0023` | `integrator` | pending | `tcfg` (`feat/n8-sdk-cutover` → `dev`) | - | 依赖 `N3`、`N6`、`N7` 及人工签批 `ECP 2026-0012` 为 `Status: accepted` |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | `<worktrees-root>/zig-cli-docs` | `docs/zig-cli-native-frontend-convergence` | `integrator` | Phase 0 文档起草与门禁验证 | `7632ffc` | removed（已合入 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除临时分支 |

## 3. 关键治理与性能指标看板

| 指标 | 现状基线（`0dc4794` / `ed7bf049a4`） | 当前值 | 目标红线 / 验收门槛 |
| :--- | :--- | :--- | :--- |
| 单模块热增量编译耗时（`.ts` → `.tbc` + `.tmeta`） | `175.9–185.4 ms`（4 进程 + 3x JSON） | 基线已测 | **`< 15 ms`**（提速 `>= 12x`） |
| 单模块冷启动编译执行（`tsfgc run hello.ts`） | `~210+ ms` | 基线已测 | **`< 85 ms`**（同进程 `libtsfg_core_ir` + Zig VM） |
| LSP 工作区容量与单次增量响应 | `8 MiB` `SharedArrayBuffer` 硬上限 | 待切流 | **`> 16 MiB` 工作区 100% 通过且 `< 25 ms`** |
| 发行版 Binary SDK Node.js / 产品 `.mjs` 数量 | `toolchain/node/node.exe`（`~70–90 MiB`）+ `24,102` LOC `.mjs` | 待切流 | **`0` 个 `node` 二进制、`0` 个产品 `.mjs`，体积净减 `>= 70 MiB`** |
| `tcfg` 生产文件最大行数 | `1,189` LOC | `1,189` LOC | `<= 1,200` LOC（0 文件超标） |
| `typescript` `.go` 文件最大行数 | `1,457` LOC | `1,457` LOC | `<= 1,500` LOC（0 文件超标） |
| `ECP 2026-0012` 状态 | - | `Status: draft`（零占位符完整提案） | 进入 `N8` 切流前由 Owner（`@ifeuille`）签批 `Status: accepted` |

## 4. 人工待确认事项（仅阻断 `N8` 最终切流，不阻断 `N1`–`N7` 开发）

- **人工最小动作**：审阅 [`docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md`](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)，确认无误后将其第 5 行 `Status: draft` 更新为 `Status: accepted` 并合入 `tcfg` `dev` 基线。
- **影响范围**：仅受控边界切片 `N8`（修改 `contracts/`、新增 `ADR-0023`、调整 SDK 工具链闭包）需要该前置已接受 ECP；`N1`–`N7` 全部增补开发与差分测试均可在 `ECP: none` 下自主推进。

## 5. 集成日志与下一会话接力入口

- **2026-12-10（Phase 0 立项与全套文档起草）**：完成编译器前端替代路线一手调研与仓内性能取证；选定**「阶段 A + 阶段 B + 新增 Zig 主控 CLI（`tooling/tsfgc/`）合流」**方案；起草完整 [`ECP 2026-0012`](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)、权威技术规格 [`docs/spec/zig-cli-and-native-frontend-convergence.md`](../../../spec/zig-cli-and-native-frontend-convergence.md) 及 Phase 1–Phase 3 分阶段执行单。
- **下一接力入口**：
  1. 待当前活跃专项 `2026-12-full-product-evolution`（`E8`/`E10`）完结归档后，直接按 [phase-1-stage-a-go-incremental-and-native-lsp.md](phases/phase-1-stage-a-go-incremental-and-native-lsp.md) 在 `typescript` `dev` 启动 `N1`（`ParseCache` + `OverlayFS` + 多核 `checkerPool`）与 `N2`（`--serve-native`）；
  2. `N1`–`N7` 推进期间由 `@ifeuille` 完成 `ECP 2026-0012` `Status: accepted` 签批，无缝衔接 `N8` 零 Node.js SDK 切流。
