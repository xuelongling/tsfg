<!-- SPDX-License-Identifier: MIT -->

# tsfg 原生增量前端、C-ABI 合流与 Zig 主控 CLI（N1–N8）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../spec/zig-cli-and-native-frontend-convergence.md)
变更提案：[docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)
状态：**已归档（Phase 0–3 / `N1`–`N8` 全量验收通过并同步双仓 `origin/dev`，`ECP 2026-0012` 已接受落地、`ADR-0023` 发布、全部临时工作树已回收）**
最后更新：2026-12-10

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：调研收口、`ECP 2026-0012` 起草、签批接受与全栈规格立项 | `integrator` | done | `tcfg` (`dev`) | `9ef5189` (`ECP 2026-0012` `Status: accepted`) | `ecp-gate` `passed`（`baaddeb..9ef5189`，0 issues）、`parseProposal(..., true)` 全边界校验通过；已同步 `origin/dev` |
| Phase 1 / `N1`：Go 前端 `ParseCache`、`OverlayFS` 与多核确定性 `checkerPool` | `ts-frontend` | done | `typescript` (`dev`) | `94b4c15dbb` + `a7ad43c469` | `@verifier` #25 签收：`go vet` + `go test -race` 12/12 包全绿、100 轮冷热多核逐字节一致、防缓存投毒通过；已同步 `typescript` `origin/dev` |
| Phase 1 / `N2`：模块图+HIR 单通合流与 `--serve-native` 二进制帧守护 | `ts-frontend` | done | `typescript` (`dev`) | `94b4c15dbb` + `a7ad43c469` | `@verifier` #25 签收：热增量 `TSFGIPC1` 往返中位数 **`1.285 ms`**（`< 5 ms`）、400 轮对抗 Fuzz 0 panic；已同步 `typescript` `origin/dev` |
| Phase 1 / `N3`：原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连 | `ts-frontend` + `integrator` | done | `typescript` (`dev`) + `tcfg` (`dev`) | `typescript` `831e788319` + `a7ad43c469`；`tcfg` `3c6eee1` | `@verifier` #25 签收：`> 16 MiB` 工作区增量响应 **`1.453 ms`** / Hover `< 0.5 ms`；`tcfg` `native-lsp-launch.test.mjs` 3/3 + 扩展激活 1/1 全绿，双仓已同步 `origin/dev` |
| Phase 2 / `N4`：`TSFGHIR2` 二进制 HIR 编解码器与 JSON 双向逐位对账 | `ts-frontend` + `core-ir` | done | `typescript` (`dev`) + `tcfg` (`dev`) | `typescript` `831e788319` + `a7ad43c469`；`tcfg` `b3b09bb` (`6ef36f7`) | `@verifier` #25/#32 签收：Go↔C++ 实测 `77/77` R01 + `20/20` AOT + `flagship-swarm-sim` + SPIR-V 100% SHA-256 一致、380+ 轮 Fuzz + `nullarg` 0 崩溃；已合入推送 `origin/dev` |
| Phase 2 / `N5`：`libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩 | `core-ir` | done | `tcfg` (`dev`) | `b3b09bb` (`6ef36f7`) | `@verifier` #32 签收：13/13 DLL 导出、78/78 回归、3,000 次失败编译 `+0 KB` 泄漏、>256 轮 `MLIRContext` 回收确定性全绿；生产 `tsfg_core_ir.dll`/`.lib` 与 `tsfg-core-ir.exe` 已重建、推送 `origin/dev` 并回收工作树 |
| Phase 3 / `N6`：Zig 主控 CLI（`tooling/tsfgc/`）核心编译、同进程 VM、AOT 与包/基准套件 | `zig-cli-2` | done | `tcfg` (`dev`) | `d225629` (`0220a7e`) | `@verifier` #39 签收：热增量编译 **`0.783–0.806 ms`**（`< 15 ms`）、冷启动 `tsfgc run hello.ts` **`73.16 ms`**（`< 85 ms`）、37/37 E2E + `runtime/` 129/129 全绿；Win64+Linux64 生产 `tsfgc` 已重建、推送 `origin/dev` 并回收工作树 |
| Phase 3 / `N7`：Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务 | `zig-cli-2` + `core-ir` | done | `tcfg` (`dev`) | `d225629` + `1d56ce2` (`4171f11`) | `@verifier` #33/#39 签收：合并后 `tooling/tsfgc/` `zig build test` **16/16 PASS**、`zig-watch-and-audit.test.mjs` **5/5 PASS**；已合入推送 `origin/dev` 并回收工作树 |
| Phase 3 / `N8`：双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约刷新与 `ADR-0023` | `integrator` | done | `tcfg` (`dev`) | `e0f7bad` (`eb2e0c9`) | `@verifier` #51 终验签收：Win64 (`636.58 MiB`, `-90 MiB`) 与 Linux64 (`60.37 MiB`) 双目录 RF-01 逐字节一致、`0` Node / `0` `.mjs`、隔离 `tsfgc run/aot/audit` + 全量 `test:product` 208/208 + `r01`/R00 156/156 + `ecp-gate` 全绿；已合入推送 `origin/dev` 并归档 |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | `<worktrees-root>/zig-cli-docs` | `docs/zig-cli-native-frontend-convergence` | `integrator` | Phase 0 文档起草与门禁验证 | `7632ffc` | removed（已合入 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除临时分支 |
| `tcfg` | `<worktrees-root>/n4-n5-core-ir` | `feat/n4-n5-core-ir` | `core-ir` | `N4`–`N5` 二进制 HIR 解码与 C-ABI 库化 | `baaddeb` | removed（已合入 `b3b09bb` 推送 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除分支 `feat/n4-n5-core-ir` |
| `tcfg` | `<worktrees-root>/n6-n7-zig-cli` | `feat/n6-n7-zig-cli` | `zig-cli-2` | `N6` + `dap/*` Zig 主控 CLI 与原生 DAP | `baaddeb` | removed（已合入 `d225629` 推送 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除分支 `feat/n6-n7-zig-cli` |
| `tcfg` | `<worktrees-root>/n7-zig-dap-watch` | `feat/n7-zig-dap-watch` | `core-ir` | `N7` `watch/*.zig` 与 `cmd-release-audit.zig` | `720a7b3` | removed（已合入 `1d56ce2` 推送 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除分支 `feat/n7-zig-dap-watch` |
| `tcfg` | `<worktrees-root>/n3-n8-integration` | `feat/n3-n8-integration` | `integrator` | `N8` 零 Node SDK 切流、契约 `0.14.0` 与文档刷新 | `ea03e5d` | removed（已合入 `e0f7bad` 推送 `origin/dev` 并回收） | 已完成 `git worktree remove` 并删除分支 `feat/n3-n8-integration` |

## 3. 关键治理与性能指标看板

| 指标 | 现状基线（`0dc4794` / `ed7bf049a4`） | 当前值 | 目标红线 / 验收门槛 |
| :--- | :--- | :--- | :--- |
| 前端热增量 `TSFGIPC1` 往返耗时（`N2`） | `~100+ ms`（每次进程冷启 + 全量扫描） | **`1.285 ms`**（`a7ad43c469`，`@verifier` 实测） | **`< 5 ms`** |
| 单模块热增量编译耗时（`.ts` → `.tbc` + `.tmeta`） | `175.9–185.4 ms`（4 进程 + 3x JSON） | **`0.783–0.806 ms`（p95 `2.03–2.22 ms`，提速 `> 220x`）** | **`< 15 ms`**（提速 `>= 12x`） |
| 单模块冷启动编译执行（`tsfgc run hello.ts`） | `~210+ ms` | **`73.16 ms`（p95 `78.56 ms`）** | **`< 85 ms`**（同进程 `libtsfg_core_ir` + Zig VM） |
| LSP 工作区容量与单次增量响应 | `8 MiB` `SharedArrayBuffer` 硬上限 | **`> 16 MiB` 全绿，增量 `1.453 ms` / Hover `< 0.5 ms`** | **`> 16 MiB` 工作区 100% 通过且 `< 25 ms`** |
| 发行版 Binary SDK Node.js / 产品 `.mjs` 数量 | `toolchain/node/node.exe`（`~70–90 MiB`）+ `24,102` LOC `.mjs` | **`0` Node、`0` `.mjs`，Win64 体积净减 `~90 MiB`（`636.58 MiB`）** | **`0` 个 `node` 二进制、`0` 个产品 `.mjs`，体积净减 `>= 70 MiB`** |
| `tcfg` 生产文件最大行数 | `1,189` LOC | `1,189` LOC（新增 C++ `<= 1,045`、Zig `<= 961`） | `<= 1,200` LOC（0 文件超标） |
| `typescript` `.go` 文件最大行数 | `1,457` LOC | **`1,077` LOC**（`a7ad43c469`） | `<= 1,500` LOC（0 文件超标） |
| `ECP 2026-0012` 状态 | - | **`Status: accepted`（`9ef5189`）** | `ecp-gate` `passed` + `parseProposal(..., true)` 通过（已满足 `N8` 准入前提） |

## 4. 人工待确认事项

- **当前无阻断 `N1`–`N8` 的人工待办**：Owner `@ifeuille` 已于 2026-12-10 签批 [`ECP 2026-0012`](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md) 为 `Status: accepted`（`tcfg` `dev` 提交 `9ef5189`）。后续全部开发、验证与 `origin/dev` 集成由代理自主推进；`dev` → `main` 发布合并仍按仓库规则由人工完成。

## 5. 集成日志与下一会话接力入口

- **2026-12-10（Phase 0 立项与全套文档起草）**：完成编译器前端替代路线一手调研与仓内性能取证；选定**「阶段 A + 阶段 B + 新增 Zig 主控 CLI（`tooling/tsfgc/`）合流」**方案；起草完整 [`ECP 2026-0012`](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)、权威技术规格 [`docs/spec/zig-cli-and-native-frontend-convergence.md`](../../../spec/zig-cli-and-native-frontend-convergence.md) 及 Phase 1–Phase 3 分阶段执行单。
- **2026-12-10（`ECP 2026-0012` 签批落地与 Phase 1–3 并行启动）**：在 `E1–E10` 归档基线（`baaddeb`）上完成纯提案提交 `9ef5189`（`Status: draft` → `Status: accepted`，`ecp-gate` `passed` 且 `parseProposal(..., true)` 校验 4 项受控边界全部通过）；登记活跃隔离工作树并同步 `origin/dev`。
- **2026-12-10（Phase 1 `N1`–`N3` 及 `N4` Go 端全量签收落地）**：`typescript` `origin/dev` 推进至 `a7ad43c469`（含 `94b4c15dbb`、`831e788319` 与缓存投毒修复，重建 `tsfg-frontend.exe`），热增量 `TSFGIPC1` 往返中位数 `1.285 ms`、`> 16 MiB` LSP 增量响应 `1.453 ms`、Go `TSFGHIR2` 与 JSON 跨仓逐位一致；`tcfg` `dev` 合入 `N3` VS Code 直连客户端与原生 `--lsp` 联调测试（`3c6eee1`，`native-lsp-launch.test.mjs` 3/3 + 扩展激活 1/1 全绿）并同步 `origin/dev`。
- **2026-12-10（Phase 2 `N4`–`N5` C++ 解码器与 `libtsfg_core_ir` C-ABI 全量签收落地）**：`tcfg` `dev` 合入 `feat/n4-n5-core-ir`（`b3b09bb` ← `6ef36f7`），重建生产 `tsfg_core_ir.dll`/`.lib`、`tsfg_core_ir_static.lib` 与 `tsfg-core-ir.exe` 并同步 `mlir-sdk/bin/`，复验 `binhir-and-c-abi`、`unified-core-ir`、`unified-ts-aot-parity` 与 `e6-gpu-compute-v2` 全绿，推送 `origin/dev` 并回收工作树 `<worktrees-root>/n4-n5-core-ir`。
- **2026-12-10（Phase 3 `N6`–`N7` Zig 主控 CLI、原生 DAP、三阶段热更与发布审计全量签收落地）**：`tcfg` `dev` 依序合入 `feat/n6-n7-zig-cli`（`d225629` ← `0220a7e`）、`feat/n7-zig-dap-watch`（`1d56ce2` ← `4171f11`）及 `TSFG_CORE_IR_DLL` 路径对齐（`6c00df7`），重建 Win64 + Linux64 ReleaseSafe `tsfgc` 生产二进制，验证 `tooling/tsfgc/` `zig build test` 16/16、`runtime/` 129/129、`zig-watch-and-audit.test.mjs` 5/5、热增量编译中位数 `0.783–0.806 ms`、冷启动 `73.16 ms`，推送 `origin/dev`（`cdd784c`）并回收全部临时工作树与构建目录。
- **2026-12-10（Phase 3 `N8` 零 Node.js 双平台 SDK 切流与全专项归档）**：`tcfg` `dev` 合入 `feat/n3-n8-integration`（`e0f7bad` ← `eb2e0c9`，引用已接受 `ECP 2026-0012` `9ef5189`），发布 `ADR-0023`、推进 `tsfg.hir` 至 `0.14.0`（登记 `TSFGHIR2` 并同步 `runtime/identity.zig` `CURRENT_CONTRACT_SET_ID` 与 8 族契约指针）、切换 Win64/Linux64 零 Node SDK 打包器与 PE32+/ELF64 编译器导入阻断、刷新全套 SDK 文档与子系统代码地图。经 `@verifier` #51 终验签收：Win64 与 Linux64 双目录 RF-01 逐字节一致、`0` Node / `0` `.mjs`、隔离 `tsfgc run/aot/audit`（含流式 ISA）全绿、`test:product` 208/208 与 R01/R00 156/156 全绿；移除 `<worktrees-root>/n3-n8-integration` 并通过 `git mv` 归档至 `docs/plans/archive/2026-12-zig-cli-frontend-convergence/`。
- **收口状态**：专项全量 DoD 已完成并同步双仓 `origin/dev`（`typescript` `a7ad43c469`、`tcfg` `dev`）；`dev` → `main` 发布合并按仓库规则由人工处理。
