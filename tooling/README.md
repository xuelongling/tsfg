<!-- SPDX-License-Identifier: MIT -->

# Tooling responsibility area

R00 defines the boundary but intentionally ships no tooling implementation; the product CLI, LSP, debugger, compiler-service, and conformance tooling documented below was added in subsequent milestones.

本目录承载面向 tsfg 用户的开发者工具：主命令行（`tsfgc`）、项目与预编译包系统、LSP 语言服务、DAP/检视调试器、热更编译服务、差分验证平台、一致性语料运行器及发布审计工具。全目录生产文件均 ≤ 1,200 行。

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `tsfgc.mjs` / `cli/` | 产品主 CLI 入口与命令分发：`cli/args.mjs`、`cli/commands.mjs` |
| `project-and-pkg.mjs` / `project/` | 项目与包管理薄门面及深模块：`project/manifest.mjs`、`project/dependency-graph.mjs`、`project/build-cache.mjs`、`project/packager.mjs`、`project/generic-templates.mjs`、`project/hir-materializer.mjs`、`project/hir-inline-conv.mjs` |
| `lsp/tsfg-lsp.mjs` | 语言服务桥接：转发 `tsfg-frontend --tsfg-lsp-v1 --serve` 并合并 tsfg 语义、内核与热更诊断 |
| `debugger/` | `.tbc` 反汇编、调试会话与 DAP 服务：`inspector-debugger.mjs`（薄门面）、`tbc-disasm.mjs`、`vm-values.mjs`、`vm-numeric-ops.mjs`、`vm-step-ops.mjs`、`debug-session.mjs`、`dap-protocol.mjs`、`tsfg-dap.mjs` |
| `compiler-service/` | 热更增量编译、效果契约与模块事务：`compiler-service.mjs`、`ts-live-hot-reload.mjs`（薄门面）、`hir-contract-diff.mjs`、`module-reload-tx.mjs`、`tmeta-tweak-client.mjs`、`live-reload-session.mjs` |
| `conformance/` | 语言一致性测试语料运行器与 Semantic Oracle 校验（`run-conformance.mjs`、`corpus.mjs`、`sdk-corpus.json`） |
| `diff-platform/` | VM/AOT 双后端差分测试、随机程序生成与最小化约简（`diff-runner.mjs`、`generator.mjs`、`reducer.mjs`） |
| `contract-kit/contract-kit.mjs` | 跨层契约格式读写、schema 校验与负例验证工具包 |
| `release/release-audit.mjs` | 发布制品完整性、依赖封闭性与许可证核查工具 |
| `vscode-tsfg/` | VS Code 语言与调试扩展外壳 |

## 模块边界与禁令

- **与 `eng/` 分离**：`tooling/` 只包含面向用户的产品工具；仓库级 hermetic 构建入口、锁文件、ECP/策略门禁与 SDK 打包脚本归属 `eng/`。
- **无循环依赖**：工具通过 `compiler/ts-driver.mjs`、`compiler/tsfg-aot-driver.mjs` 及版本化制品格式消费编译器与运行时能力；`compiler/ts-driver.mjs` 仅单向引用 `debugger/tbc-disasm.mjs`，不反向耦合调试会话层。
- **治理归档**：本轮拆分明细见 [`../docs/plans/archive/2026-12-codebase-governance/plan.md`](../docs/plans/archive/2026-12-codebase-governance/plan.md)。
