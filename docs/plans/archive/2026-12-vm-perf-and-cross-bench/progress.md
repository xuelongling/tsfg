<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-perf-and-cross-bench`

- **状态**：**Phase 0–4（`P1`–`P9` + `B10`）全量完成并已验收归档**（归档路径：`docs/plans/archive/2026-12-vm-perf-and-cross-bench/`）。
- **工作分支**：`tcfg` `feat/vm-perf-and-cross-bench`（切自 `origin/dev` `cc7be2c7a2d07d19b87631d563e6d3e212a92331`）；`typescript` `dev`（`d1019ecd3955e07a7079476cf9bb83328fbf2286`）。
- **权威规格**：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../spec/vm-perf-and-cross-lang-bench.md)
- **阶段基准原件（未跟踪本地归档）**：
  - Phase 1 优化前双基线：`out/bench/phase1-baseline.json`
  - Phase 2 纯 VM 提速归档：`out/bench/phase2-vm.json`
  - Phase 3 全量 VM + AOT 归档：`out/bench/phase3-final.json`（16 目标合表：`out/bench/phase3-combined-report/`）

## 阶段看板

| 阶段 / 切片 | 范围 | 状态 | 对应提交 OID | 验收结果与关键指标 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0** | 源码级性能瓶颈审计、跨语言双基线矩阵（含 JIT + 完整 14 项 AWFY）与四阶段方案建档 | **Done** | `c16624eb` | 完成 `origin/dev` VM/GC/Bytecode 9 大瓶颈定位、高水位文件 LOC 盘点、技术规格与 Phase 1–4 执行单建档；R00 策略门禁全绿 |
| **Phase 1 (`P1`–`P3`)** | 跨语言评测编排器、**AWFY 完整 14 项** + CLBG 3 项 + Game 5 项、Interpreter & AOT 双基线首测台账 | **Done** | `4f75ceb8` / `804fd946` | **22/22 负载 × 16 目标** Checksum **100% 一致**；`tsfg-vm-norm` 总 GeoMean `206.0 ms`（`2.81x` QuickJS / `4.31x` V8 `--jitless`）；`tsfg-aot` 暴露 **B10 严重分配/GC 病理**，C11 Host-ABI `tsfg-aot`（`6.95 ms`）快于 QuickJS C-API `1.40x` |
| **Phase 2 (`P4`–`P5`)** | 线程化分发、`ReleaseSafe` 零越界步进、混合帧标量/Span/位运算内联、静态去 Tag、Fuel 寄存器化、非递归调用栈与有效 vtable IC | **Done** | `dc70660a` / `7658717c` | `runtime` **1,010/1,010**、`tsfgc` **51/51**、R00 **51/51** 全绿；纯 Phase 2 **22/22 全部提速、0 退化**，VM 总 GeoMean `206.0 -> 112.7 ms`（**1.83x**），Game 套件 `2.58x`（超越 QuickJS 与 V8 `--jitless`），Fuel 损耗降至 `1.3%` |
| **Phase 3 (`P6`–`P8` + `B10`)** | `P7` 字节码窥孔/微叶内联/v3 宏指令（`a155fad8`）、`P8+B10` `GenGc` 拆解/单块对象/Nursery/AOT 病理根治（`ffa3e307`）、`P6` 全标量紧凑数组 `ARRAY_PACKED_SCALAR`（`40b457e2`） | **Done** | `a155fad8` / `ffa3e307` / `40b457e2` / `dd530028` | `runtime` **1,055/1,055**、`tsfgc` **51/51**、Linux E2E **12/12**、R00 **51/51** 全绿；**22/22 × 7 档 `tsfg` 0 超时/0 退化/0 Checksum 偏差**；VM 总 GeoMean 达 **`84.40 ms`（`2.44x` vs P1、`1.15x` QuickJS；Game `4.09x` 快于 QuickJS `1.89x` & V8 `--jitless` `1.67x`；CLBG `3.27x` 快于 QuickJS `1.05x`；10/22 超越 QuickJS、9/22 超越 V8 `--jitless`）**；AOT 总 GeoMean 达 **`7.21x`**（分配型 AOT 达 **`199x–1,463x`**，`awfy-havlak` 超时清零），C11 Host-ABI `tsfg-aot` `6.60 ms`（快于 QuickJS `1.57x`） |
| **Phase 4 (`P9`)** | 终版双基线白皮书、性能回归门禁核验、`runtime`/`compiler`/架构文档代码地图刷新与专项归档 | **Done** | 待 `@verifier` 终审提交 | 完成 [`phase-4-regression-gates-and-whitepaper.md`](phases/phase-4-regression-gates-and-whitepaper.md) 全量 P1→P2→P3 双表白皮书、刷新 `runtime/README.md` / `compiler/README.md` / `docs/interpreter-execution-design.md` / `docs/spec/vm-perf-and-cross-lang-bench.md` / `tests/bench/README.md`，归档至 `docs/plans/archive/2026-12-vm-perf-and-cross-bench/`，`check-regression.mjs` 0 退化 |

## 阶段性演进核心指标（Phase 1 $\rightarrow$ Phase 2 $\rightarrow$ Phase 3）

- **视角 A — `tsfg-vm` 解释器演进（22 负载 GeoMean，`ReleaseSafe` + `Fuel` 规范安全档）**：
  - `tsfg-vm-norm`：`205.98 ms`（P1）$\rightarrow$ `112.67 ms`（P2, `1.83x`）$\rightarrow$ **`84.40 ms`（P3, `2.44x` vs P1, `1.33x` vs P2）**；`tsfg-vm-fast` 达 **`75.54 ms`**（仅 `1.03x` QuickJS `73.24 ms`）；Fuel 损耗 **`1.0%`**、`ReleaseSafe` 损耗 **`10.5%`**。
  - 跨引擎比值演进：vs `quickjs` `2.81x -> 1.54x -> 1.15x`（**Game `0.53x` 快 1.89x、CLBG `0.95x` 快 1.05x**）；vs `v8-jitless` `4.31x -> 2.36x -> 1.76x`（**Game `0.60x` 快 1.67x**）；vs `luajit-interp` `8.57x -> 4.69x -> 3.57x`（**Game `1.41x`**）。
  - 标志性单项（Phase 3 vs Phase 1）：`clbg-fannkuch-redux` **`5.65x`**（`245.3 Mops/s`，快于 QuickJS `1.49x` & V8 `--jitless` `1.20x`）、`clbg-spectral-norm` **`5.14x`**（`252.1 Mops/s`，快于 QuickJS `1.72x` & V8 `--jitless` `1.53x`）、`game-packet-codec` **`4.91x`**（快于 QuickJS `1.87x`、V8 `--jitless` `1.56x`、LuaJIT `-joff` `1.69x`）、`game-grid-astar` **`4.34x`**、`awfy-sieve` **`4.11x`**（`254.9 Mops/s`）、`game-aabb-raycast` **`4.01x`**（快于 QuickJS `2.14x` & V8 `--jitless` `2.25x`）、`game-ecs-boids` **`3.88x`**（快于 QuickJS `2.69x`、V8 `--jitless` `2.51x`、LuaJIT `-joff` `3.24x`）、`game-host-c-abi` **`3.45x`**、`awfy-mandelbrot` **`3.41x`**（快于 QuickJS `1.48x` & V8 `--jitless` `1.10x`）、`awfy-list` **`3.18x`**。
- **视角 B — `tsfg-aot` 原生编译演进（Phase 1 $\rightarrow$ Phase 3）**：
  - 21 项 Phase 1 完赛基准 GeoMean：`287.15 ms` $\rightarrow$ **`39.81 ms`（`7.21x` 提速）**；全 22 项（含原先超时的 `awfy-havlak`）GeoMean **`49.04 ms`**，0 超时；
  - B10 + P8 根治带来分配型 AOT 数量级跃升：`clbg-binary-trees` **`1,463x`**（`4,145.2 -> 2.83 ms`）、`awfy-storage` **`579x`**（`8,140.8 -> 14.07 ms`）、`awfy-cd` **`407x`**（`6,702.2 -> 16.46 ms`）、`awfy-json` **`242x`**（`4,088.7 -> 16.88 ms`）、`awfy-deltablue` **`199x`**（`1,870.3 -> 9.40 ms`）、`awfy-bounce` **`15.8x`**、`game-aabb-raycast` **`14.0x`**、`awfy-havlak` **`TIMEOUT (>90s) -> 3,918.7 ms`**；
  - 真实 C11 Host-ABI 驱动：`tsfg-aot (.so)` **`6.60 ms`**（快于 QuickJS C-API `10.33 ms` 达 **`1.57x`**），`tsfg-vm (.tbc)` `50.22 -> 36.68 ms`（**`1.37x`**）。

## 进展日志与收口记录

- **2026-12-16（Phase 0 落盘，`c16624eb`）**：源码审计 9 大瓶颈 + 高水位 LOC 盘点 + 技术规格与 Phase 1–4 执行单提交。
- **2026-12-16（Phase 1 完成，`4f75ceb8` / `804fd946`）**：就绪 16 目标工具链（含可重建 `libtsfg_core_ir.so` 的 LLVM/MLIR 22.1.6），交付 77 文件跨语言套件，冻结 22 负载双基线并新暴露 B10 根因。
- **2026-12-16（Phase 2 完成，`dc70660a` / `7658717c`）**：线程化分发、静态去 Tag、混合帧/Span/位运算内联、Fuel 寄存器化、非递归调用栈与有效 vtable IC，纯 Phase 2 实现 22/22 全部提速（GeoMean `1.83x`，Game `2.58x`）。
- **2026-12-16（Phase 3 完成，`a155fad8` / `ffa3e307` / `40b457e2` / `dd530028`）**：落地 `P7`（Core IR 字节码窥孔/微叶内联/v3 宏指令）、`P8+B10`（`GenGc` 拆解 `1,316 -> 367` LOC、单块对象、Bump-Pointer Nursery 与 AOT 分配器/Safepoint 根治）、`P6`（全标量紧凑数组 `ARRAY_PACKED_SCALAR`），达成 VM 总 GeoMean **`2.44x`**（Game **`4.09x`**、CLBG **`3.27x`**）与 AOT 总 GeoMean **`7.21x`**（分配型 **`199x–1,463x`**），全量单测、E2E、R00 与回归门禁全绿。
- **2026-12-16（Phase 4 完成与归档）**：完成终版 22 项双基线白皮书（[`phases/phase-4-regression-gates-and-whitepaper.md`](phases/phase-4-regression-gates-and-whitepaper.md)），刷新 `runtime/README.md`、`compiler/README.md`、`docs/interpreter-execution-design.md`、`docs/spec/vm-perf-and-cross-lang-bench.md` 与 `tests/bench/README.md`，将专项由 `docs/plans/active/` 迁入 `docs/plans/archive/2026-12-vm-perf-and-cross-bench/` 完成闭环。
