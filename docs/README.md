<!-- SPDX-License-Identifier: MIT -->

# tsfg Documentation Index

本文件是 `tcfg`（tsfg 自研主产品仓）全部版本化文档的总入口。

## 1. Vibecoding 专项方案与实时进度（Git 管理）

所有跨仓专项方案、阶段执行单、commit OID 映射与会话接力看板统一维护在 [`plans/`](plans/README.md)：

- **专项总台账与协作规约**：[`plans/README.md`](plans/README.md)
- **当前活跃专项**：[`2026-12-v1-p2-p3-roadmap`](plans/active/2026-12-v1-p2-p3-roadmap/progress.md)（Linux x64 已全量验收推送，待异构环境补验归档）
- **已归档专项**：[`plans/archive/README.md`](plans/archive/README.md)（含已收口的 [2026-12 代码质量与 Vibecoding 文档治理专项](plans/archive/2026-12-codebase-governance/progress.md)、[2026-12 Jai 工程特性吸收与安全增强专项（S1–S5）](plans/archive/2026-12-jai-enhancements/progress.md)、[2026-12 tsfg 全栈产品演进与认证收口专项（E1–E10）](plans/archive/2026-12-full-product-evolution/progress.md)、[2026-12 原生增量前端、C-ABI 合流与 Zig 主控 CLI 专项（N1–N8，阶段 A+B）](plans/archive/2026-12-zig-cli-frontend-convergence/progress.md)、[2026-12 宿主解耦、批次热重载、`.tpak` 线上热更与解释器 PGO / 混合执行专项（`ECP 2026-0013` + `ECP 2026-0014`）](plans/archive/2026-12-live-patching-and-mixed-tier-vm/progress.md)、[2026-12 tsfg ARM64 多平台扩展专项（`ECP 2026-0016` / `ADR-0027` / `v1.0.0-rc.7`）](plans/archive/2026-12-arm64-linux-macos-mobile/progress.md)、[2026-12 解释器/运行时性能攻坚与跨语言双基线 Benchmark 专项（`P1`–`P9` + `B10`）](plans/archive/2026-12-vm-perf-and-cross-bench/progress.md)、[2026-12 `tsfg-vm` 解释执行引擎深度优化与超越 LuaJIT `-joff` 专项（Wave V1–V4 + Review-Fix）](plans/archive/2026-12-vm-surpass-luajit-interp/progress.md)、[2026-12 P0–P1 核心特性演进与帧驱动无栈协程专项（`ECP 2026-0017` / `ADR-0028`）](plans/archive/2026-12-p0-p1-coroutines-ecs-v3/progress.md)、[2026-12 `tsfg-vm` 下一代性能优化专项（V5–V7 / Phases 1–6，`ECP 2026-0019` / `ADR-0030`）](plans/archive/2026-12-vm-nextgen-v5-v7/progress.md)、[2026-12 `tsfg-vm` daScript 级性能追平专项（Wave V8–V10）](plans/archive/2026-12-vm-dascript-parity/progress.md) 与 [2026-12 P4 生产力、跨端 GPU Compute v3、ECS v4 与 IDE 生态专项（`ECP 2026-0020` / `ADR-0031`）](plans/archive/2026-12-p4-productivity-gpu-ecosystem/progress.md)，规格见 [`spec/full-product-evolution.md`](spec/full-product-evolution.md)、[`spec/zig-cli-and-native-frontend-convergence.md`](spec/zig-cli-and-native-frontend-convergence.md)、[`spec/live-patching-vm-pgo-and-mixed-tier-execution.md`](spec/live-patching-vm-pgo-and-mixed-tier-execution.md)、[`tsfg-arm64-platforms.md`](tsfg-arm64-platforms.md) 与 [`spec/vm-perf-and-cross-lang-bench.md`](spec/vm-perf-and-cross-lang-bench.md)）

## 2. 长效架构与工程规范

| 文档 | 职责 |
| :--- | :--- |
| [`tsfg-architecture.md`](tsfg-architecture.md) | 整体架构方案：语言模型、双内存平面、统一 IR、VM/AOT、热更新与 ECS/GPU 计算模型 |
| [`tsfg-web-platform.md`](tsfg-web-platform.md) | Web 平台（`wasm32-web`，浏览器与小游戏）Tier 1 架构与三态线程/确定性 `.wasm.br` 实施方案 |
| [`tsfg-arm64-platforms.md`](tsfg-arm64-platforms.md) | ARM64 多平台架构与实施方案（Tier 1 `linux-aarch64-gnu` + Tier 2 `macos-arm64` / `android-arm64` / `ios-arm64` + `ios-arm64-sim`） |
| [`r01-language-contract.md`](r01-language-contract.md) | 语言契约与可执行语义规范（Rule ID、Semantic Oracle、Diagnostic/Trap Code） |
| [`r00-engineering-charter.md`](r00-engineering-charter.md) | 工程章程、仓库拓扑、构建身份、工具链闭包与发布门禁（`eng/ecp-gate.mjs` 校验路径） |
| [`tsfg-roadmap.md`](tsfg-roadmap.md) | 产品宏观里程碑（W0–W7）与领域责任（R00–R13） |
| [`execution-boundary-acceptance.md`](execution-boundary-acceptance.md) | GC 根生命周期、目标 ABI 与跨 Tier 调用联合验收边界 |
| [`interpreter-execution-design.md`](interpreter-execution-design.md) | Zig 解释器执行布局、预解码、缓存与批处理优化设计 |
| [`benchmarks.md`](benchmarks.md) | 跨语言权威双基线评测结果（`tsfg-vm` & `tsfg-aot` 对标 QuickJS / V8 / Bun JSC / LuaJIT / C++20，AWFY 14 + CLBG 3 + Game 5） |
| [`r13-release-and-rollback-runbook.md`](r13-release-and-rollback-runbook.md) | 发布、升级、漏洞响应与回滚运行手册 |

## 3. 架构决策（ADR）与工程变更提案（ECP）

- **ADR（`adr/0001..0031`）**：长期不可逆架构决策，见 [`adr/`](adr/0001-single-first-party-repository.md)，含原生主控 CLI 合流 [`adr/0023-zig-master-cli-and-native-compiler-convergence.md`](adr/0023-zig-master-cli-and-native-compiler-convergence.md)、宿主委托/批次热重载与签名 `.tpak` 线上热更 [`adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md`](adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md)、三平面分栈 VM / 字节码 PGO / `vcol_*` 列向量与首版混合执行 [`adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md`](adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)、Web 平台（`wasm32-web`）Tier 1 决策 [`adr/0026-wasm32-web-platform.md`](adr/0026-wasm32-web-platform.md)、ARM64 多平台决策 [`adr/0027-arm64-linux-macos-mobile-platforms.md`](adr/0027-arm64-linux-macos-mobile-platforms.md)、无栈协程 / ECS v3 / 分页 CoW 回滚 / `TsfgCompartment` 决策 [`adr/0028-stackless-coroutines-ecs-v3-rollback-and-compartments.md`](adr/0028-stackless-coroutines-ecs-v3-rollback-and-compartments.md)、Zig `0.17.1` / LLVM `22.1.8` 运行时基线决策 [`adr/0029-zig-0-17-1-runtime-baseline.md`](adr/0029-zig-0-17-1-runtime-baseline.md)、函数级归一化语义哈希混合 AOT 调度 / 无装箱跨层直调桥决策 [`adr/0030-hybrid-aot-semantic-hash-and-unboxed-bridge.md`](adr/0030-hybrid-aot-semantic-hash-and-unboxed-bridge.md) 与 GPU Compute v3 Bindless / ECS v4 `Accumulate<C>` / `.tmeta 1.6.0` DOD 反射决策 [`adr/0031-cross-platform-gpu-v3-bindless-and-deterministic-ecs-v4.md`](adr/0031-cross-platform-gpu-v3-bindless-and-deterministic-ecs-v4.md)。纯 Agent 运行基础设施 ADR 归属 `.agents/docs/adr/`。
- **ECP（`proposals/`）**：工程边界变更提案与审批流程，见 [`proposals/README.md`](proposals/README.md)、[`proposals/template.md`](proposals/template.md)、[`proposals/2026-0011-codebase-governance-and-contract-consolidation.md`](proposals/2026-0011-codebase-governance-and-contract-consolidation.md)、[`proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md`](proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)、宿主委托与 `.tpak` 线上热更提案 [`proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md`](proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md)、解释器去胖化、字节码 PGO 与首版混合执行提案 [`proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md`](proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md)、`wasm32-web` Tier 1 提案 [`proposals/2026-0015-wasm32-web-tier1.md`](proposals/2026-0015-wasm32-web-tier1.md)、ARM64 多平台提案 [`proposals/2026-0016-arm64-linux-macos-mobile.md`](proposals/2026-0016-arm64-linux-macos-mobile.md)、P0–P1 协程 / ECS v3 / 隔离舱提案 [`proposals/2026-0017-p0-p1-coroutines-ecs-v3-compartments.md`](proposals/2026-0017-p0-p1-coroutines-ecs-v3-compartments.md)、Zig `0.17.1` 工具链升级提案 [`proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md`](proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md)、函数级 `fnSemanticHash` 混合 AOT 调度提案 [`proposals/2026-0019-hybrid-aot-fn-semantic-hash.md`](proposals/2026-0019-hybrid-aot-fn-semantic-hash.md) 及 P4 GPU v3 Bindless / ECS v4 / DOD 契约提案 [`proposals/2026-0020-p4-gpu-v3-bindless-ecs-v4-and-dod-contracts.md`](proposals/2026-0020-p4-gpu-v3-bindless-ecs-v4-and-dod-contracts.md)。

## 4. 源码准入与开发基线手册

- [`r02a-source-intake.md`](r02a-source-intake.md) / [`r02a-workspace-materialization.md`](r02a-workspace-materialization.md) / [`r02b-frontend.md`](r02b-frontend.md)
- [`source-admission-policy.md`](source-admission-policy.md) / [`intake-ledger.md`](intake-ledger.md) / [`mlir-source-intake.md`](mlir-source-intake.md) / [`typescript-intake-verification.md`](typescript-intake-verification.md)
- [`source-generation.md`](source-generation.md) / [`source-reproducibility.md`](source-reproducibility.md) / [`source-built-ast.md`](source-built-ast.md) / [`go-dependency-prefetch.md`](go-dependency-prefetch.md)
- [`frontend-diagnostics-v1.md`](frontend-diagnostics-v1.md) / [`windows-development.md`](windows-development.md) / [`upgrade-review.md`](upgrade-review.md)

## 5. 用户侧 SDK 文档（唯一随二进制 SDK 发行）

[`sdk/README.md`](sdk/README.md) 及其子文档（`getting-started.md`、`language-guide.md`、`cli-and-project.md`、`embedding-c-abi.md`、`gpu-and-deployment.md`）是唯一打包进最终用户 SDK 的文档目录。

## 6. 子系统 AI 代码地图

- **编译器前端驱动与 Core IR 后端**：[`../compiler/README.md`](../compiler/README.md)
- **Zig 运行时、VM、跨层底座、GC、热更/ `.tpak`、ECS 与 GPU**：[`../runtime/README.md`](../runtime/README.md)
- **CLI、项目包管理、PGO/ `.tpak` 工具、LSP、调试器与工具链**：[`../tooling/README.md`](../tooling/README.md)
- **上游 Go TypeScript 前端内部包地图**：`../typescript/tsc/internal/tsfg/README.md`
- **契约注册表（28 文件，12 注册族）**：[`../contracts/registry.json`](../contracts/registry.json)
- **领域术语表**：[`../CONTEXT.md`](../CONTEXT.md)
