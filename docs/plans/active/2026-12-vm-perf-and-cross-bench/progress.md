<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-perf-and-cross-bench`

- **状态**：Phase 0 调研与方案规格已锁定（待审阅确认后进入 Phase 1 `P1`–`P3` 跨语言双基线搭建与首轮实测）。
- **工作分支**：`tcfg` `feat/vm-perf-and-cross-bench`（切自 `origin/dev` `cc7be2c7a2d07d19b87631d563e6d3e212a92331`）；`typescript` `dev`（`d1019ecd3955e07a7079476cf9bb83328fbf2286`）。
- **权威规格**：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../spec/vm-perf-and-cross-lang-bench.md)

## 阶段看板

| 阶段 / 切片 | 范围 | 状态 | 对应提交 OID | 验收结果与关键指标 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0** | 源码级性能瓶颈审计、跨语言双基线矩阵（含 JIT + 完整 14 项 AWFY）与四阶段方案建档 | Done（待用户确认开工） | 待提交 | 完成 `origin/dev` VM/GC/Bytecode 9 大瓶颈定位、高水位文件 LOC 盘点、技术规格与 Phase 1–4 执行单建档 |
| **Phase 1 (`P1`–`P3`)** | 跨语言评测编排器、**AWFY 完整 14 项** + CLBG 3 项 + Game 5 项、Interpreter & AOT 双基线首测台账 | Pending | — | 目标：22 负载 × 解释器/JIT/AOT/C++ 全矩阵 Checksum 100% 对齐，冻结优化前双基线数据 |
| **Phase 2 (`P4`–`P5`)** | 线程化分发、`ReleaseSafe` 零越界步进、混合帧标量内联、静态去 Tag、Fuel 寄存器化、非递归重叠窗口调用栈与有效 IC | Pending | — | 目标：`VM === AOT` 0 差异；标量/递归/OOP 解释执行规范档提速 `2.5x–4.5x` |
| **Phase 3 (`P6`–`P8`)** | 全标量数组紧凑拆箱 `ARRAY_PACKED_SCALAR`、字节码窥孔/微叶函数内联、`GenGc` 拆解与单块对象 + Bump-Pointer Nursery | Pending | — | 目标：数值数组内存降 `3x–6x`；数组/GC 类负载 VM 与 AOT 共同提速 `>= 3.0x` |
| **Phase 4 (`P9`)** | 22 项全矩阵阶段性收益复测、自动化性能回归对比门禁与架构文档/代码地图收口 | Pending | — | 目标：输出完整优化前后双基线演进报告并通过全部 R00/产品门禁 |

## 进展日志与下一会话接力入口

- **2026-12-16（Phase 0 调研与方案落盘）**：
  - 完成 `tcfg@cc7be2c7` 全量 VM（`runtime/vm/`）、对象与数组核心（`runtime/core/`）、分代 GC（`runtime/gen-gc.zig`）及 Core IR 字节码下沉器（`compiler/core-ir/unified/bytecode/`）逐文件性能瓶颈与 LOC 水位审计；
  - 锁定用户确认的四大方案决策：① 基于双仓 `origin/dev` 切分支并在 `docs/plans/active/` 规范建档；② 被测矩阵纳入主流 JIT（Node V8 JIT、同源 TS $\rightarrow$ V8 JIT、Bun JSC JIT、LuaJIT JIT），并分别输出 `tsfg-vm`（Interpreter）与 `tsfg-aot`（AOT）两套独立对标基线；③ 首轮完整覆盖 **AWFY 全部 14 项标准基准**（5 Macro + 9 Micro）外加 CLBG 3 项与游戏计算 5 项；④ 同时输出规范 `ReleaseSafe` + 带 `Fuel` 列与免 `Fuel` / `ReleaseFast` 实验上限列；
  - 建成技术规格 [`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../spec/vm-perf-and-cross-lang-bench.md) 与 Phase 1–4 四份分阶段执行单。
- **下一步接力点（Next Handoff）**：用户审阅确认本方案后，按 [`phases/phase-1-cross-lang-bench-baseline.md`](phases/phase-1-cross-lang-bench-baseline.md) 启动 Phase 1 `P1`（评测框架与运行时工具链就绪检查）$\rightarrow$ `P2`（AWFY 14 项完整移植与 Checksum 对账）$\rightarrow$ `P3`（CLBG + Game 负载与首份双基线实测报告）。
