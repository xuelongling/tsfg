<!-- SPDX-License-Identifier: MIT -->

# Tooling responsibility area

R00 defines the boundary but intentionally ships no tooling implementation; the product CLI, LSP, debugger, compiler-service, conformance, adversarial fuzz, VS Code extension, and release-audit tooling documented below was added in subsequent milestones.

本目录承载面向 tsfg 用户的开发者工具：原生 Zig 0.16 主控 CLI（`tooling/tsfgc/` → `bin/tsfgc(.exe)`，覆盖编译、同进程 VM、AOT 链接、包管理、LSP 监管、原生 DAP、三阶段热更与 SDK 审计）、零运行期 npm 依赖 VS Code 扩展，以及仓库级差分验证平台、对抗性 Fuzz 与一致性语料套件。发行版 Binary SDK 仅随包提供原生 `bin/tsfgc(.exe)` 与 `tooling/vscode-tsfg/`，零 Node.js、零产品 `.mjs`（[ADR-0023](../docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md)）。全目录生产文件均 ≤ 1,200 行。

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `tsfgc/` | **原生 Zig 0.16 主控 CLI（`bin/tsfgc(.exe)`，零 Node.js 唯一用户命令入口）**：`build.zig`（单向复用 `../../runtime/` 模块）、`main.zig`/`args.zig`/`paths.zig`（自包含 SDK 路径发现）、`frontend-client.zig`（`TSFGIPC1` 常驻帧客户端对接 `tsfg-frontend --serve-native`）、`core-ir-bridge.zig`（`include/tsfg_core_ir.h` C-ABI 桥接 `libtsfg_core_ir`）、`cmd-compile-run.zig`（`check`/`run` 同进程 VM 执行）、`aot-linker.zig`（直驱 `lld-link`/`ld.lld`）、`pkg-manager.zig`（`build`/`pkg` `.tpkg` 打包校验）、`cmd-lsp.zig`（监管 `tsfg-frontend --lsp`）、`cmd-init-bench-trace.zig`（`init`/`bench`/`trace`）、`dap/{dap-protocol,dap-server,vm-inspector}.zig`（原生同进程 VM `DebugHook` DAP 服务器）、`watch/{hot-reload-service,hir-contract-diff,module-tx,tweak-rpc}.zig`（原生三阶段热更与 `.tmeta` 热调服务）、`cmd-release-audit.zig`（`audit` 零 Node.js / PE32+ / ELF64 / ISA 审计） |
| `vscode-tsfg/` | 零运行期 npm 依赖 VS Code 扩展（v1.1.0）：`package.json`、`extension.js`、`lsp-client.js`（优先直连 `bin/tsfgc(.exe) lsp` 或 `tsfg-frontend --lsp`，消除 `8 MiB` 上限；含效果/热更 CodeLens 与指数退避重连）、`status-telemetry.js`（热更五段耗时状态栏遥测）、`disasm-tweak-panel.js`（只读 `.tbc`/`.tmeta` 虚拟预览与 `.tweak.json` 实时调参 Webview 面板）、`syntaxes/tsfg.tm-language.json`、`README.md` |
| `conformance/` | 仓库级语言一致性测试语料运行器与 Semantic Oracle 校验（`run-conformance.mjs`、`corpus.mjs`、`sdk-corpus.json`、`README.md`） |
| `diff-platform/` | 仓库级 VM/AOT 双后端与双 ISA 差分测试、随机程序生成与最小化约简：`diff-runner.mjs`、`generator.mjs`、`e1-e3-generators.mjs`、`reducer.mjs` |
| `fuzz/` | 仓库级固定种子对抗性 Fuzz 与长稳压力套件：`adversarial-runner.mjs`、`bytecode-mutation.mjs`、`churn-stress.mjs` |
| `contract-kit/contract-kit.mjs` | 仓库级跨层契约格式读写、schema 校验与负例验证工具包 |
| `release/` | 仓库级发布治理与机器审计工具：`release-audit.mjs`（PE32+ 导入表封闭性、全仓 SPDX 2.3 SBOM、双目录 RF-01 重现、跨版本迁移与 Ed25519 验签）、`isa-and-elf-audit.mjs`（Linux ELF64 `DT_NEEDED`/`VERNEED` `GLIBC <= 2.36` 与锁定 `llvm-objdump` ISA 审计） |
| `tsfgc.mjs` / `cli/` / `project/` / `lsp/` / `debugger/` / `compiler-service/` | 遗留 Node.js 过渡驱动与测试对照脚本（已由原生 `tooling/tsfgc/` 与 `tsfg-frontend --lsp` 取代，不再随 Binary SDK 分发） |

## 模块边界与禁令

- **与 `eng/` 分离**：`tooling/` 包含用户产品 CLI（`tooling/tsfgc/`）、IDE 扩展（`tooling/vscode-tsfg/`）及仓库级开发验证工具；仓库级 hermetic 构建入口、锁文件、ECP/策略门禁与 SDK 打包脚本归属 `eng/`。
- **单向运行时复用与零污染**：`tooling/tsfgc/` 可编译期复用 `runtime/` 模块并动态/C-ABI 消费 `libtsfg_core_ir`，但 `runtime/build.zig` 产出的发布运行时二进制严禁反向依赖 `tooling/tsfgc/` 或 `libtsfg_core_ir`。
- **治理归档**：前期拆分治理记录见 [`../docs/plans/archive/2026-12-codebase-governance/plan.md`](../docs/plans/archive/2026-12-codebase-governance/plan.md)。
