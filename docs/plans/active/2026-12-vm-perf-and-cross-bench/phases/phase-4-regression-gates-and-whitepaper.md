<!-- SPDX-License-Identifier: MIT -->

# Phase 4 执行单 — 全矩阵双基线复测、性能回归门禁固化与文档归档（`P9`）

涉及仓库：`tcfg`（`feat/vm-perf-and-cross-bench`）
关联规格：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../../spec/vm-perf-and-cross-lang-bench.md) §2 & §4

## 1. 切片 `P9`：22 项全矩阵阶段对比复测、回归守护脚本与代码地图收口

- [ ] **Phase 1 $\rightarrow$ Phase 2 $\rightarrow$ Phase 3 全量纵向归因与横向跨语言终测**：
  - 在相同锁频/绑核测试条件下，完整重跑 22 个标准负载（AWFY 14 项 + CLBG 3 项 + Game 5 项）× 全部解释器 / JIT / AOT / C++ 档位（每项独立重复 $\ge 5$ 次计算中位数与 95% CI）；
  - 输出最终版双独立对标报告：
    - **《`tsfg-vm` 解释器跨语言对标与纵向演进报告》**（展示 Phase 1 基线 $\rightarrow$ Phase 2 分发/调用栈 $\rightarrow$ Phase 3 数组/内联/GC 逐阶段加速倍率，以及最终对标 QuickJS、`node --jitless`、`luajit -joff`、V8/JSC/LuaJIT JIT、`tsfg-aot` 与 C++ 的位置）；
    - **《`tsfg-aot` 原生编译跨语言对标与纵向演进报告》**（展示 Phase 3 数组拆箱与 GC Nursery 后 `tsfg-aot` 对标各大 JIT 冷启动/稳态及 `clang++ -O2/-O3` 的最新比率，明确下一代 AOT 优化清单）。
- [ ] **自动化性能基线回归对比工具（`tests/bench/check-regression.mjs`）**：
  - 支持读取历史基线 JSON 与当前候选 JSON 进行统计显著性比对（超阈值退化标红退出非零码），供后续任何 VM / Core IR / GC 改动快速自检，且不侵入确定性功能 CI 的构建身份。
- [ ] **文档、代码地图校准与专项归档准备**：
  - 刷新 [`runtime/README.md`](../../../../runtime/README.md)、[`compiler/README.md`](../../../../compiler/README.md)、[`docs/interpreter-execution-design.md`](../../../../interpreter-execution-design.md) 与 [`docs/README.md`](../../../../README.md) 中的模块文件地图；
  - 重打并审计 Linux x64 拆分 SDK（`tsfgc audit --sdk --aot-toolchain` 0 违规，确保评测资产零泄漏进发布包）；
  - 全量门禁通过后，按 Vibecoding 规约更新 `progress.md` 并准备归档。

## 2. Phase 4 完结终验门禁

1. [ ] 22 项跨语言套件全运行时 Checksum 100% 一致，双基线完整对比表数据可重放核验；
2. [ ] `runtime/` `zig build test`、`tooling/tsfgc/` `zig build test`、Node E2E 回归、340+ 项 `VM === AOT` 差分全绿；
3. [ ] 全仓生产文件 `<= 1,200` LOC，`tests/r00/workspace-policy-cli.test.mjs`、`tests/r00/contract-compatibility-cli.test.mjs`、`tests/r00/ecp-gate.test.mjs` 与 `tsfgc audit --sdk` 100% 零错误。
