<!-- SPDX-License-Identifier: MIT -->

# Tooling responsibility area

R00 defines the boundary but intentionally ships no tooling implementation; the product CLI, LSP, debugger, compiler-service, PGO/live-patch CLI, conformance, adversarial fuzz, VS Code extension, and release-audit tooling documented below was added in subsequent milestones.

本目录承载面向 tsfg 用户的开发者工具：原生 Zig 0.17.1 主控 CLI（`tooling/tsfgc/` → `bin/tsfgc(.exe)`，覆盖编译、同进程 VM、三档 AOT 链接、混合层级 `.tpkg` 包管理、`.tprof` 离线字节码 PGO `optimize-tbc`、Ed25519 `.tpak` 补丁签发 `keygen`/`pack-patch`/`verify-patch`、LSP 监管、原生 DAP、目录树防抖 `BatchReloadTx` 热更与 SDK 审计）、零运行期 npm 依赖 VS Code 扩展，以及仓库级差分验证平台、对抗性 Fuzz 与一致性语料套件。发行版 Binary SDK 仅随包提供原生 `bin/tsfgc(.exe)` 与 `tooling/vscode-tsfg/`，零 Node.js、零产品 `.mjs`（[ADR-0023](../docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md)、[ADR-0024](../docs/adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md)、[ADR-0025](../docs/adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)）。绝大多数生产文件保持 ≤ 1,200 行（重型链接器与发布审计入口除外）。

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `tsfgc/` | **原生 Zig 0.17.1 主控 CLI（`bin/tsfgc(.exe)`，零 Node.js 唯一用户命令入口）**：`build.zig`（单向复用 `../../runtime/` 模块）、`main.zig` / `args.zig` / `args-subcommands.zig` / `paths.zig` / `json-util.zig`（自包含 SDK 路径发现与全子命令解析）、`frontend-client.zig`（`TSFGIPC1` 常驻帧客户端对接 `tsfg-frontend --serve-native`）、`core-ir-bridge.zig`（`include/tsfg_core_ir.h` C-ABI 桥接 `libtsfg_core_ir`）、`cmd-compile-run.zig`（`check`/`run` 同进程 VM 执行、`--collect-profile` `.tprof` 采集及 `--hybrid-{aot,base,tmeta,lib}` 复用 `runtime/hot-reload/cross-tier.zig` `loadAndBindHybridCliSession` 混合执行接线）、`cmd-test.zig` / `cmd-test-fuzz.zig`（`tsfgc test`：`@test`、`@test_dual_tier`、`@max_fuel`、`@max_alloc_bytes` 与 `@property_test` `SplitMix64` 确定性收缩模糊测试）、`aot-profile.zig` / `aot-linker.zig`（三档 AOT `dev-hotreload`/`release-patchable`/`release-lto` 配置与直驱 `lld-link`/`ld.lld`）、`pkg-manager.zig` / `pkg-deps.zig` / `pkg-tmeta-policy.zig` / `pkg-tmeta-coroutines.zig`（`build`/`pkg` 混合层级 `.tpkg` 打包校验与 `.tmeta 1.6.0` 反射、`functionHashes`、`gpuKernels`、`accumulateQueries`、`dodLayouts`、`fixed_blob` 及协程挂起点校验，支持 `--gpu-targets spirv,msl,wgsl,hlsl`）、`workspace-build.zig` / `workspace-manifest.zig` / `workspace-graph.zig` / `workspace-cache.zig`（多包拓扑增量构建与按 AOT 档位隔离的 `.tsfg-cache/`）、`cmd-optimize-tbc.zig` / `optimize-tbc-passes.zig`（`optimize-tbc` 离线字节码 PGO）、`cmd-tpak.zig`（`keygen` / `pack-patch` / `verify-patch` / `tpak` 离线 Ed25519 `.tpak` 打包与 `W^X` 平台门禁）、`bindgen.zig` / `bindgen-parser.zig` / `bindgen-cpp.zig` / `bindgen-c.zig` / `bindgen-zig.zig` / `bindgen-rust.zig`（全值域 C11/C++20/Zig/Rust 绑定生成，含 `Vec*`/`Quatf`/`Mat4f`/`FixedArray`/`@value` 标记联合/`Handle<T>`/`TsfgCompartmentHandle` 与 `--exports`）、`cmd-lsp.zig`（监管 `tsfg-frontend --lsp`）、`cmd-init-bench-trace.zig`（`init`/`bench`/`trace --trace-perfetto`）、`cmd-replay-diff.zig`（`.treplay` 二分失同步定位）、`dap/{dap-protocol,dap-server,time-travel,vm-inspector}.zig`（CoW `SnapshotRing` 时间旅行、`hotReloadAndReplay` 与 `.treplay` 导出）、`watch/{workspace-watcher,reverse-import-graph,ecs-schema-diff,hot-reload-service,hir-contract-diff,module-tx,tweak-rpc}.zig`、`cmd-release-audit.zig`、`tests.zig` / `tests-mixed-tier.zig` |
| `vscode-tsfg/` | 零运行期 npm 依赖 VS Code 扩展（v1.1.0）：`package.json`、`extension.js`、`lsp-client.js`（优先直连 `bin/tsfgc(.exe) lsp` 或 `tsfg-frontend --lsp`，消除 `8 MiB` 上限；含效果/热更/`@interpreted` CodeLens、跨文件 `references`/`rename`/`callHierarchy`/`semanticTokens`、DOD `inlayHint` 与字段重排 `codeAction` QuickFix 及指数退避重连）、`status-telemetry.js`（热更五段耗时状态栏遥测）、`disasm-tweak-panel.js`（只读 `.tbc`/`.tmeta` 虚拟预览与 `.tweak.json` 实时调参 Webview 面板）、`stage-topology-analyzer.js` / `stage-topology-panel.js`（`.tmeta 1.4–1.6` 只读 `@stage` 并行 Wave 与冲突边拓扑分析/CSP Webview 面板）、`syntaxes/tsfg.tm-language.json`、`README.md` |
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
