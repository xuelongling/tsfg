<!-- SPDX-License-Identifier: MIT -->

# Tooling responsibility area

R00 defines the boundary but intentionally ships no tooling implementation; the product CLI, LSP, debugger, compiler-service, conformance, adversarial fuzz, VS Code extension, and release-audit tooling documented below was added in subsequent milestones.

本目录承载面向 tsfg 用户的开发者工具：主命令行（`tsfgc`）、项目与预编译包系统、LSP 语言服务、DAP/检视调试器、热更编译服务、差分验证平台、对抗性 Fuzz 与高并发压力测试套件、一致性语料运行器、零依赖 VS Code 扩展及发布审计工具。全目录生产文件均 ≤ 1,200 行。

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `tsfgc.mjs` / `cli/` | 产品主 CLI 入口与命令分发：`cli/args.mjs`、`cli/commands.mjs`、`cli/cmd-bench.mjs`（E4 5 组内置性能基准与 `VM(fused) === VM(unfused) === AOT` 等价验证）、`cli/cmd-init-trace.mjs`（E7 `tsfgc init` 三模板项目脚手架与 `tsfgc trace` Perfetto/Chrome Tracing 火焰图导出） |
| `project-and-pkg.mjs` / `project/` | 项目与包管理薄门面及深模块：`project/manifest.mjs`、`project/dependency-graph.mjs`、`project/build-cache.mjs`、`project/packager.mjs`、`project/generic-templates.mjs`、`project/hir-materializer.mjs`、`project/hir-inline-conv.mjs` |
| `lsp/tsfg-lsp.mjs` | 语言服务桥接：转发 `tsfg-frontend --tsfg-lsp-v1 --serve` 并合并 tsfg 语义、效果、内核与热更诊断 |
| `debugger/` | `.tbc` 反汇编、调试会话与 DAP 服务：`inspector-debugger.mjs`（薄门面）、`tbc-disasm.mjs`、`vm-values.mjs`、`vm-numeric-ops.mjs`、`vm-step-ops.mjs`、`debug-session.mjs`、`dap-protocol.mjs`、`tsfg-dap.mjs` |
| `compiler-service/` | 热更增量编译、效果契约与模块事务：`compiler-service.mjs`、`ts-live-hot-reload.mjs`（薄门面）、`hir-contract-diff.mjs`、`module-reload-tx.mjs`、`tmeta-tweak-client.mjs`、`live-reload-session.mjs` |
| `conformance/` | 语言一致性测试语料运行器与 Semantic Oracle 校验（`run-conformance.mjs`、`corpus.mjs`、`sdk-corpus.json`、`README.md`） |
| `diff-platform/` | VM/AOT 双后端与双 ISA 差分测试、随机程序生成与最小化约简：`diff-runner.mjs`、`generator.mjs`、`e1-e3-generators.mjs`（E1 `ScratchSpan`、E2 `Vec2f..Mat4f`/`ByteCodec` 与 E3 广义边界循环确定性生成器及独立参考 Oracle）、`reducer.mjs` |
| `fuzz/` | E9 / R13 固定种子对抗性 Fuzz 与长稳压力套件：`adversarial-runner.mjs`（`TSFG_FUZZ_SEED` / 4 路差分 / 调度编排）、`bytecode-mutation.mjs`（`>= 240` 轮含 E1/E2 操作码 `160..171` 的 `.tbc` v3 结构与位翻转变异）、`churn-stress.mjs`（Layer A `--serve` 热更/热调/E5 过滤与 Layer B 多线程移动 GC/Worker `ValueArena`/E5 `CommandBuffer` 并发长稳压测） |
| `contract-kit/contract-kit.mjs` | 跨层契约格式读写、schema 校验与负例验证工具包 |
| `release/` | R13 / E10 发布治理与机器审计工具：`release-audit.mjs`（PE32+ 导入表封闭性、全仓 SPDX 2.3 SBOM、双目录 RF-01 重现、跨版本迁移与 Ed25519 来源签名验签）、`isa-and-elf-audit.mjs`（Linux ELF64 `DT_NEEDED`/`VERNEED` `GLIBC <= 2.36` 基线审计与基于锁定 `llvm-objdump` 的 `x86-64-v2` 零 AVX / `_avx2` 零 FMA 静态反汇编审计） |
| `vscode-tsfg/` | E7 零运行期 npm 依赖 VS Code 扩展（v1.1.0）：`package.json`、`extension.js`、`lsp-client.js`（持久 stdio JSON-RPC LSP 客户端、效果与热更 CodeLens、自动重连）、`status-telemetry.js`（热更五段耗时状态栏遥测）、`disasm-tweak-panel.js`（只读 `.tbc`/`.tmeta` 虚拟文档预览与 `.tweak.json` 实时调参 Webview 面板）、`syntaxes/tsfg.tm-language.json`（TextMate 语法注入）、`README.md` |

## 模块边界与禁令

- **与 `eng/` 分离**：`tooling/` 只包含面向用户的产品工具；仓库级 hermetic 构建入口、锁文件、ECP/策略门禁与 SDK 打包脚本归属 `eng/`。
- **无循环依赖**：工具通过 `compiler/ts-driver.mjs`、`compiler/tsfg-aot-driver.mjs` 及版本化制品格式消费编译器与运行时能力；`compiler/ts-driver.mjs` 仅单向引用 `debugger/tbc-disasm.mjs`，不反向耦合调试会话层。
- **治理归档**：前期拆分治理记录见 [`../docs/plans/archive/2026-12-codebase-governance/plan.md`](../docs/plans/archive/2026-12-codebase-governance/plan.md)。
