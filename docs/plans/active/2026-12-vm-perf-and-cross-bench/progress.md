<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-perf-and-cross-bench`

- **状态**：**Phase 2（`P4`–`P5`）已全部完成并独立验收归档**；下一接力点进入 **Phase 3（`P6`–`P8`）** 全标量数组拆箱、字节码窥孔/微内联（`P7` 已就绪待集成）、`GenGc` 拆解与单块对象/Nursery（含根治 B10）。
- **工作分支**：`tcfg` `feat/vm-perf-and-cross-bench`（切自 `origin/dev` `cc7be2c7a2d07d19b87631d563e6d3e212a92331`）；`typescript` `dev`（`d1019ecd3955e07a7079476cf9bb83328fbf2286`）。
- **权威规格**：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../spec/vm-perf-and-cross-lang-bench.md)
- **阶段基准原件（未跟踪本地归档）**：
  - Phase 1 优化前双基线：`out/bench/phase1-baseline.json`
  - Phase 2 纯 VM 提速归档：`out/bench/phase2-vm.json`

## 阶段看板

| 阶段 / 切片 | 范围 | 状态 | 对应提交 OID | 验收结果与关键指标 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0** | 源码级性能瓶颈审计、跨语言双基线矩阵（含 JIT + 完整 14 项 AWFY）与四阶段方案建档 | **Done** | `c16624eb` | 完成 `origin/dev` VM/GC/Bytecode 9 大瓶颈定位、高水位文件 LOC 盘点、技术规格与 Phase 1–4 执行单建档；R00 策略门禁全绿 |
| **Phase 1 (`P1`–`P3`)** | 跨语言评测编排器、**AWFY 完整 14 项** + CLBG 3 项 + Game 5 项、Interpreter & AOT 双基线首测台账 | **Done** | `4f75ceb8` / `804fd946` | **22/22 负载 × 16 目标** Checksum **100% 一致（0 偏差）**；`tsfg-vm-norm` 总 GeoMean `206.0 ms`（`2.81x` QuickJS / `4.31x` V8 `--jitless` / `8.57x` LuaJIT `-joff`）；`tsfg-aot` 暴露 **B10 严重分配/GC 病理**，C11 Host-ABI 驱动 `tsfg-aot`（`6.95 ms`）快于 QuickJS C-API（`9.77 ms`）`1.40x` |
| **Phase 2 (`P4`–`P5`)** | 线程化分发、`ReleaseSafe` 零越界步进、混合帧标量/Span/位运算内联、静态去 Tag、Fuel 寄存器化、非递归调用栈与有效 vtable IC | **Done** | `dc70660a` | `runtime` **1,010/1,010**、`tsfgc` **51/51**、R00 **51/51** 全绿；纯 Phase 2（锁定 Phase 1 SDK `core-ir`）**22/22 全部提速、0 退化**，总 GeoMean `206.0 -> 112.7 ms`（**1.83x**，vs QuickJS `2.81x -> 1.54x`）；**Game 套件提速 `2.58x`**，规范安全档已超越 QuickJS（`0.84x`）与 V8 `--jitless`（`0.95x`）；Fuel 损耗降至 **`1.3%`**；`mandelbrot` `2.70x`（`265.9 Mops/s`）、`fannkuch` `3.45x`、`aabb-raycast` `3.58x` |
| **Phase 3 (`P6`–`P8`)** | 全标量数组紧凑拆箱 `ARRAY_PACKED_SCALAR`、字节码窥孔/微叶函数内联（`P7` 代码已就绪待合并）、`GenGc` 拆解与单块对象 + Bump-Pointer Nursery（含根治 B10） | In Progress (`P7` ready) | — | 目标：数值数组内存降 `3x–6x`；数组/GC 类负载 VM 与 AOT 共同提速 `>= 3.0x`（修复 B10 后分配型 AOT 预期提速 `100x–1000x`） |
| **Phase 4 (`P9`)** | 22 项全矩阵阶段性收益复测、自动化性能回归对比门禁与架构文档/代码地图收口 | Pending | — | 目标：输出完整优化前后双基线演进报告并通过全部 R00/产品门禁 |

## 阶段性演进核心指标（Phase 1 $\rightarrow$ Phase 2）

- **视角 A — `tsfg-vm` 解释器演进（22 负载 GeoMean）**：
  - `tsfg-vm-norm`：`205.98 ms`（Phase 1）$\rightarrow$ **`112.67 ms`（Phase 2，纯解释器核心提速 `1.83x`）**；
  - 同级解释器比值演进：vs `quickjs` `2.81x -> 1.54x`（**Game 套件已达 `0.84x`，快于 QuickJS `1.19x`**）、vs `v8-jitless` `4.31x -> 2.36x`（**Game 套件已达 `0.95x`，快于 V8 `--jitless` `1.05x`**）、vs `luajit-interp` `8.57x -> 4.69x`；
  - 重点单项突破：`game-aabb-raycast` **`3.58x`**（快于 QuickJS `1.92x`）、`clbg-fannkuch-redux` **`3.45x`**、`game-grid-astar` **`2.80x`**、`awfy-mandelbrot` **`2.70x`**（快于 QuickJS `1.17x`，`ReleaseSafe` 损耗 `53.0% -> 7.7%`）、`game-ecs-boids` **`2.52x`**（快于 QuickJS `1.75x`、V8 `--jitless` `1.63x`、LuaJIT `-joff` `2.10x`）、`game-packet-codec` **`2.47x`**、`awfy-list` **`2.38x`**、`awfy-sieve` **`2.08x`**；
  - 内部损耗剥离：`Fuel` 寄存器驻留后 22 负载平均计量损耗仅 **`1.3%`**；剩余主要瓶颈集中在数组装箱（B6：`fannkuch`/`spectral-norm`/`sieve`/`queens`）、GC 分配（B8：`storage`/`binary-trees`/`cd`/`havlak`）与字节码指令冗余（B7：`P7` 已在工作树就绪）。
- **视角 B — `tsfg-aot` 基线（Phase 1 冻结，待 Phase 3 `P6`/`P8`/B10 攻坚）**：
  - 纯标量 `awfy-mandelbrot` `196.6 ms`（`2.67x` vs C++ `-O2`）；C11 Host-ABI 驱动 `tsfg-aot` `6.95 ms`（快于 QuickJS C-API `1.40x`）；
  - 待 Phase 3 根治 **B10**（`runtime/c-abi/engine.zig:491` `DebugAllocator` + `runtime/tsfg-runtime.zig:343-348` 无条件 `collectMinor()`）与 **B6**（装箱数值数组）。

## 进展日志与下一会话接力入口

- **2026-12-16（Phase 0 落盘，`c16624eb`）**：完成源码级 9 大性能瓶颈审计、高水位文件 LOC 盘点、技术规格与 Phase 1–4 执行单提交。
- **2026-12-16（Phase 1 完成，`4f75ceb8` / `804fd946`）**：就绪 16 目标工具链（含可重建 `libtsfg_core_ir.so` 的 LLVM/MLIR 22.1.6），交付 77 文件跨语言套件，冻结 22 负载双基线并新暴露 B10 根因。
- **2026-12-16（Phase 2 完成，`dc70660a`）**：
  - 落地 Zig Labeled `switch` 线程化分发、静态标量去 Tag `_SS` 融合操作码、混合帧全标量/位运算/`Span<T>` 内联、寄存器驻留 `Fuel`（含 `--no-fuel`）、非递归 `CallFrameStack` 与密集单态 `VtableCallSiteIc`；
  - 独立复测发现并修复 3 项 Game `Span`/位运算退化，将其反转为 `1.84x–3.58x` 提速；全量 22/22 负载通过 `check-regression.mjs`（0 退化、0 Checksum 偏差），`runtime` 1,010/1,010、`tsfgc` 51/51、R00 51/51 全绿。
- **下一步接力点（Next Handoff）**：进入 [`phases/phase-3-scalar-arrays-peephole-and-gc-nursery.md`](phases/phase-3-scalar-arrays-peephole-and-gc-nursery.md)：① 验收并集成工作树中已就绪的 `P7`（`compiler/core-ir/unified/bytecode/bc-peephole-inline.{h,cpp}`）；② 实施 `P6`（全标量数组紧凑拆箱 `ARRAY_PACKED_SCALAR`）与 `P8`（`runtime/gen-gc.zig` 模块拆解、单块连续对象 + Bump-Pointer Nursery + 根治 **B10** AOT `DebugAllocator`/safepoint GC）。
