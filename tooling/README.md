<!-- SPDX-License-Identifier: MIT -->

# Tooling responsibility area

R00 defines the boundary but intentionally ships no tooling implementation; the product CLI, LSP, debugger, compiler-service, and conformance tooling documented below was added in subsequent milestones.

本目录承载面向 tsfg 用户的开发者工具：主命令行（`tsfgc`）、项目与包管理、LSP 语言服务、DAP/检视调试器、热更编译服务、差分验证平台、一致性语料运行器及发布审计工具。

## 核心入口索引

| 路径 | 职责 |
| :--- | :--- |
| `tsfgc.mjs` | 产品主 CLI 入口（编译、运行、检查、测试、热更、打包命令分发） |
| `project-and-pkg.mjs` | 项目清单（`tsfg.json`）、模块依赖图、增量构建缓存与本地预编译包管理 |
| `lsp/tsfg-lsp.mjs` | 语言服务桥接：转发 `tsfg-frontend --tsfg-lsp-v1 --serve` 并合并 tsfg 语义/内核/热更诊断 |
| `debugger/inspector-debugger.mjs` / `debugger/tsfg-dap.mjs` | `.tbc` 反汇编、源码映射、统一断点会话与 Debug Adapter Protocol 服务 |
| `compiler-service/compiler-service.mjs` / `compiler-service/ts-live-hot-reload.mjs` | 热更增量编译服务、补丁库链接与实时热更协调 |
| `conformance/run-conformance.mjs` / `conformance/corpus.mjs` | 语言一致性测试语料运行器与 Semantic Oracle 校验 |
| `diff-platform/{diff-runner,generator,reducer}.mjs` | VM/AOT 双后端差分测试、随机程序生成与最小化复现约简 |
| `contract-kit/contract-kit.mjs` | 跨层契约格式读写、schema 校验与负例验证工具包 |
| `release/release-audit.mjs` | 发布制品完整性、依赖封闭性与许可证核查工具 |
| `vscode-tsfg/` | VS Code 语言与调试扩展外壳 |

## 模块边界与禁令

- **与 `eng/` 分离**：`tooling/` 只包含面向用户的产品工具；仓库级 hermetic 构建入口、锁文件、ECP/策略门禁与 SDK 打包脚本归属 `eng/`。
- **契约驱动**：工具通过 `compiler/ts-driver.mjs`、`compiler/tsfg-aot-driver.mjs` 及版本化制品格式（`.tbc`、`.tmeta`、`.tsfgabi`）消费编译器与运行时能力，不绕过契约读写私有内部状态。
- **演进治理**：`project-and-pkg.mjs` 与 `debugger/inspector-debugger.mjs` 的模块化拆分计划见 [`../docs/plans/active/2026-12-codebase-governance/plan.md`](../docs/plans/active/2026-12-codebase-governance/plan.md)（Phase 3.4）。
