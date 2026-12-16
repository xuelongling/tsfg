<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-perf-and-cross-bench`

- **状态**：**Phase 1（`P1`–`P3`）已全部完成并冻结双基线**；下一接力点进入 **Phase 2（`P4`–`P5`）** Zig 解释器核心执行引擎提速。
- **工作分支**：`tcfg` `feat/vm-perf-and-cross-bench`（切自 `origin/dev` `cc7be2c7a2d07d19b87631d563e6d3e212a92331`）；`typescript` `dev`（`d1019ecd3955e07a7079476cf9bb83328fbf2286`）。
- **权威规格**：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../spec/vm-perf-and-cross-lang-bench.md)
- **Phase 1 冻结基线原件**：未跟踪本地基准原件 `out/bench/phase1-baseline.json`（及 `out/bench/table-{1-vm,2-aot}-baseline.md`），作为 Phase 2/3/4 `check-regression.mjs --baseline` 的唯一基线对照。

## 阶段看板

| 阶段 / 切片 | 范围 | 状态 | 对应提交 OID | 验收结果与关键指标 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0** | 源码级性能瓶颈审计、跨语言双基线矩阵（含 JIT + 完整 14 项 AWFY）与四阶段方案建档 | **Done** | `c16624eb` | 完成 `origin/dev` VM/GC/Bytecode 9 大瓶颈定位、高水位文件 LOC 盘点、技术规格与 Phase 1–4 执行单建档；R00 策略门禁全绿 |
| **Phase 1 (`P1`–`P3`)** | 跨语言评测编排器、**AWFY 完整 14 项** + CLBG 3 项 + Game 5 项、Interpreter & AOT 双基线首测台账 | **Done** | `4f75ceb8` | **22/22 负载 × 16 目标**全矩阵 Checksum **100% 一致（0 偏差）**；`tsfg-vm-norm` 总体 GeoMean `206.0 ms`（`2.81x` QuickJS / `4.31x` V8 `--jitless` / `8.57x` LuaJIT `-joff` / `76.89x` V8 JIT / `204.47x` C++ `-O2`）；`tsfg-aot` 暴露 **B10 严重分配/GC 病理**（`DebugAllocator` + 无条件 `collectMinor`），C11 Host-ABI 驱动 `tsfg-aot`（`6.95 ms`）已快于 QuickJS C-API（`9.77 ms`）`1.40x` |
| **Phase 2 (`P4`–`P5`)** | 线程化分发、`ReleaseSafe` 零越界步进、混合帧标量内联、静态去 Tag、Fuel 寄存器化、非递归重叠窗口调用栈与有效 IC | Pending | — | 目标：`VM === AOT` 0 差异；标量/递归/OOP 解释执行规范档提速 `2.5x–4.5x` |
| **Phase 3 (`P6`–`P8`)** | 全标量数组紧凑拆箱 `ARRAY_PACKED_SCALAR`、字节码窥孔/微叶函数内联、`GenGc` 拆解与单块对象 + Bump-Pointer Nursery（含根治 B10） | Pending | — | 目标：数值数组内存降 `3x–6x`；数组/GC 类负载 VM 与 AOT 共同提速 `>= 3.0x`（修复 B10 后分配型 AOT 预期提速 `100x–1000x`） |
| **Phase 4 (`P9`)** | 22 项全矩阵阶段性收益复测、自动化性能回归对比门禁与架构文档/代码地图收口 | Pending | — | 目标：输出完整优化前后双基线演进报告并通过全部 R00/产品门禁 |

## Phase 1 双基线核心指标汇总（`tcfg@4f75ceb8`，优化前冻结基线）

- **视角 A — `tsfg-vm` 解释器基线（22 负载 GeoMean）**：
  - `tsfg-vm-norm`（`ReleaseSafe` + Fused + Fuel）= **`206.0 ms`**；`tsfg-vm-unfused` = `256.8 ms`（融合净收益 **`1.25x`**，纯标量 `awfy-mandelbrot` 达 `2.18x`）；`tsfg-vm-pgo` = `204.6 ms`；`tsfg-vm-fast`（`ReleaseFast`）= `173.6 ms`（安全检查损耗 **`15.7%`**，纯标量 `awfy-mandelbrot` 高达 **`53.0%`**，说明 B9 空间巨大）。
  - 同级解释器比值：`2.81x` vs `quickjs`（`73.24 ms`；Game 套件仅 `2.16x`，`game-ecs-boids` `1.44x`）、`4.31x` vs `v8-jitless`（`47.84 ms`）、`8.57x` vs `luajit-interp`（`26.15 ms`）。
  - 跨层比值：`76.89x` vs `v8-jit`（`2.68 ms`）、`86.19x` vs `jsc-jit`（`2.39 ms`）、`41.47x` vs `luajit-jit`（`5.41 ms`）、`204.47x` vs `cpp-o2-v2`（`1.01 ms`）。
- **视角 B — `tsfg-aot` 原生编译基线（21 负载完成 + `awfy-havlak` 超时 >90s）**：
  - 纯标量零分配基准 `awfy-mandelbrot`：`tsfg-aot-v2 = 196.6 ms` vs `cpp-o2-v2 = 73.60 ms`（**`2.67x`**），冷编译+首帧 `419.7 ms`（快于 `ts-v8-jit` `1107.1 ms` 与 `clang++` `2380.1 ms`）。
  - 真实 C11 Host-ABI 互操作（50,000 次双向调用 + 8 KiB 零拷贝缓冲）：`cpp-virt = 0.129 ms`、**`tsfg-aot (.so) = 6.95 ms`（快于 QuickJS C-API `9.77 ms` 达 `1.40x`）**、`tsfg-vm (.tbc) = 50.22 ms`。
  - **新发现关键根因 B10（AOT 分配器/GC 病理）**：`runtime/c-abi/engine.zig:491` 使用 `std.heap.DebugAllocator(.{}){}` 且 `runtime/tsfg-runtime.zig:343-348` 的 `tsfg_rt_gc_safepoint` 无条件调用 `collectMinor()`，导致 7 项分配密集型用例（`awfy-storage` `8140.8 ms`、`awfy-cd` `6702.2 ms`、`clbg-binary-trees` `4145.2 ms`、`awfy-json` `4088.7 ms`、`awfy-deltablue` `1870.3 ms`、`game-aabb-raycast` `752.9 ms`、`awfy-bounce` `497.5 ms`、`awfy-havlak` `TIMEOUT >90s`）反常慢于 `tsfg-vm`；其余数组/字段计算负载（`clbg-fannkuch-redux` `28.3x`、`game-grid-astar` `38.4x`、`clbg-spectral-norm` `46.8x`、`game-ecs-boids` `79.4x`）清晰量化了 B6（装箱数值数组）与运行时 C-ABI 读写调用成本。

## 进展日志与下一会话接力入口

- **2026-12-16（Phase 0 落盘，`c16624eb`）**：完成源码级 9 大性能瓶颈审计、高水位文件 LOC 盘点、技术规格与 Phase 1–4 执行单提交。
- **2026-12-16（Phase 1 完成，`4f75ceb8`）**：
  - 在未跟踪工作区工具目录就绪全部 16 个运行时目标（含锁定 `Zig 0.16.0`、锁定 `LLVM/MLIR 22.1.6` 可重建 `libtsfg_core_ir.so`、QuickJS CLI + `libquickjs.a`、LuaJIT、Node v22、`tsc` 5.9.2、Bun 1.2.14、Clang++ 18.1.3、Vulkan Lavapipe）；
  - 交付 `tests/bench/` 77 个文件（编排器 + 双视角报表生成器 + 回归检查器 + 6 语言垫片 + 22 项标准负载 + `game-ecs-boids-typed.js` + C11 Host-ABI 驱动），全部 `<= 876` LOC、SPDX `MIT`、LF、无 BOM、零绝对路径、`eng/build-inputs.json` 零变更；
  - 跑通全量 22 负载 × 16 目标（`repeats=3, warmup=3, iters=15, min-ms=200`）+ 4 模式 C11 Host-ABI 驱动，0 崩溃、0 Checksum 偏差；`tests/r00/workspace-policy-cli.test.mjs` 与 `tests/r00/ecp-gate.test.mjs` 全绿（51/51 pass）。
- **下一步接力点（Next Handoff）**：按 [`phases/phase-2-vm-dispatch-frames-and-ic.md`](phases/phase-2-vm-dispatch-frames-and-ic.md) 启动 Phase 2 `P4`（Zig Labeled `switch` 直接线程化分发、`ReleaseSafe` 零越界步进、混合帧标量内联、静态寄存器去 Tag 写、`Fuel` 寄存器驻留与 `--no-fuel` 开关）$\rightarrow$ `P5`（显式非递归 `VmCallFrame` 调用栈与有效调用点 IC）；并在 Phase 3 `P6`–`P8` 同步根治 Phase 1 新暴露的 **B10**（AOT `DebugAllocator` + 无条件 `collectMinor`）。
