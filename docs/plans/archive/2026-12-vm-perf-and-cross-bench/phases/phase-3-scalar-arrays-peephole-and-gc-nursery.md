<!-- SPDX-License-Identifier: MIT -->

# Phase 3 执行单 — 全标量数组拆箱、字节码窥孔/微内联与分代 GC 紧凑化（`P6`–`P8` + `B10`）

涉及仓库：`tcfg`（`feat/vm-perf-and-cross-bench`）
关联规格：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../../spec/vm-perf-and-cross-lang-bench.md) §3.2
Phase 3 提交记录：
- `P7`（Core IR 字节码窥孔、微叶函数内联与确定性 v3 宏指令下沉）：`a155fad8`
- `P8 + B10`（`GenGc` 模块拆解、单块连续对象、Bump-Pointer Nursery 与 AOT 分配器/Safepoint 根治）：`ffa3e307`
- `P6`（全标量数值数组紧凑拆箱 `ARRAY_PACKED_SCALAR` 贯通 Core IR + VM + AOT C-ABI）：`40b457e2`

## 1. 切片 `P6`：全标量数值数组紧凑拆箱 `ARRAY_PACKED_SCALAR`（`40b457e2`）

- [x] **紧凑标量数组底层存储扩展（`runtime/core/array-ops.zig` 544 LOC、`runtime/bytecode/verifier.zig` 1,017 LOC）**：
  - 定义 `PackedArrayKind`（`0=boxed`、`1..11` 覆盖 `u8/i8/bool/i16/u16/i32/u32/f32/i64/u64/f64`），收紧 `isPackedByteArray` 为严格 `arr.aux_u64 == 1`；所有 `1..11` 紧凑数组存于小端连续 `obj.bytes`（`scalars.len == 0`、**`edges.len == 0`**），消除 24 B/元素装箱膨胀（`3x–24x` 内存瘦身）、写屏障与 GC 边扫描；使用对齐安全 `std.mem.readInt`/`writeInt(..., .little)` 与规范 NaN。
- [x] **VM 与 AOT 连续标量数组 / `Span<Scalar>` 直读写快路径**：
  - Core IR（`bc-builder.h`、`bc-lower-expr.cpp`、`bc-lower-array.cpp`、`aot-module-ctx.{h,cpp}`、`aot-shadow-frame.cpp`、`aot-shim-emit.cpp`）对精确非联合标量元素类型发射 `OP_ARRAY_NEW.imm32 = 1..11` 与 `tsfg_rt_alloc_packed_array`（Option A：`TsfgHostApi` 槽位 `101`，`816 -> 824B`）；
  - VM（`dispatch-fast-helpers.zig`、`dispatch-objects.zig`）对 `Array<T>` 与 `Span<T>`/`ReadSpan<T>` 全部 11 种标量类型直读直写 `obj.bytes`，绕过 `TsfgVal` 装箱与写屏障，完整保持越界、`BorrowConflict` 与 `SpanExpired` 语义。

## 2. 切片 `P7`：Core IR 字节码微叶函数内联、窥孔优化与确定性宏指令默认下沉（`a155fad8`）

- [x] **独立优化模块 `compiler/core-ir/unified/bytecode/bc-peephole-inline.{h,cpp}`**（29 / 894 LOC，已登记 `compiler/core-ir/sources.json` 与 `eng/build-inputs.json`）：
  - **私有微叶函数内联**：安全内联非导出、无闭包捕获/异常/循环的私有辅助函数，保持 `OP_FUEL(a=1)` 精确 `VM === AOT` `fuelConsumed` 等价与热更 `OP_GUARD_FN_ID` 守卫；
  - **字节码窥孔优化**：死 `OP_MOV`/`OP_CONST`/`OP_INT_WRAP`/直落 `OP_BR` 清理、基本块局部标量常量复用、`shrinkRegCount` 紧缩帧寄存器数；
  - **确定性 v3 宏指令默认下沉**：默认启用 `scale_add/sub_i32`、`madd/msub_i32`、`shl_add_i32`、`br_if_lt_imm_i32` 与非循环头 `macro_branch_loop`（动态指令数下降 `16.7%–27.6%`），同时完整保留 VM 预解码超级指令融合与 `tsfgc optimize-tbc` 兼容性。

## 3. 切片 `P8` + `B10`：`GenGc` 模块拆解、单块对象、Bump-Pointer Nursery 与 AOT 病理根治（`ffa3e307`）

- [x] **模块化拆解 `runtime/gen-gc.zig`（`1,316 -> 367` LOC）**：
  - 拆分为 `runtime/gc/nursery.zig`（814 LOC）、`runtime/gc/major-mark.zig`（157 LOC）、`runtime/gc/stackmap-roots.zig`（598 LOC）及门面 `runtime/gen-gc.zig`（367 LOC），全部登记至 `eng/build-inputs.json`，彻底清零 `>1,200` LOC 存量债。
- [x] **单块连续对象 + 自适应 Bump-Pointer 年轻代 Nursery**：
  - 单块连续 `[GcObject | scalars | edges | bytes]` 布局配合自适应 `NurseryArena`（64 KiB $\rightarrow$ 2 MiB 块、侵入式 `forward_ptr`、`From-Space -> To-Space` 真实物理地址疏散与 O(1) 块复位）。
- [x] **根治 Phase 1 新发现的 `B10`（AOT 分配器与 Safepoint 病理）**：
  - `runtime/c-abi/engine.zig`（907 LOC）：非 Debug 原生构建改用 `NativeReleaseAllocator`（`c_allocator`/`smp_allocator`）替代 `DebugAllocator`；
  - `runtime/tsfg-runtime.zig`（666 LOC）：`tsfg_rt_gc_safepoint` 对编译器发射的 AOT 轮询按年轻代阈值（`2 MiB` / `16,384` 对象 / `gc_stress_mode`）门控，保留显式宿主调用无条件触发。

## 4. Phase 3 全量 22 负载双基线验收实测（`P6 + P7 + P8 + B10`）

复测归档：`out/bench/phase3-final.json`（及 16 目标合表 `out/bench/phase3-combined-report/`），经 `check-regression.mjs` 同时对照 `phase1-baseline.json` 与 `phase2-vm.json` 验收：**22/22 × 7 档 `tsfg`（154/154）0 崩溃、0 超时、0 Checksum 偏差、0 退化**！

### 分组汇总（Phase 1 $\rightarrow$ Phase 2 $\rightarrow$ Phase 3，稳态中位数 GeoMean，单位 `ms`）

| 分组 | VM P1 | VM P2 | **VM P3 (`norm`)** | **VM P3/P1** | VM P3/P2 | VM `nofuel` / `fast` | **VM P3 vs `qjs` / `v8-jl`** | AOT P1 (21项) | **AOT P3 (`v2`)** | **AOT P3/P1** |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **AWFY Micro (9)** | 172.42 | 100.58 | **84.72** | **2.04x** | 1.19x | 84.46 / 76.61 | 1.58x / 2.45x | 211.87 | **48.73** | **4.35x** |
| **AWFY Macro (5)** | 168.99 | 114.75 | **99.78** | **1.69x** | 1.15x | 98.50 / 83.92 | 1.60x / 3.29x | 1594.72 | **22.97** (全5项 64.20) | **69.43x** |
| **CLBG (3)** | 243.23 | 136.16 | **74.27** | **3.27x** | 1.83x | 72.52 / 66.89 | **0.95x (快 1.05x)** / 1.39x | 605.75 | **42.53** | **14.24x** |
| **Game (5)** | 312.98 | 121.17 | **76.56** | **4.09x** | 1.58x | 75.59 / 71.31 | **0.53x (快 1.89x) / 0.60x (快 1.67x)** | 80.47 | **41.29** | **1.95x** |
| **Overall (22)** | **205.98** | **112.67** | **84.40** | **2.44x** | **1.33x** | **83.53 (1.0%) / 75.54 (10.5%)** | **1.15x / 1.76x** | **287.15** | **39.81** (全22项 **49.04**) | **7.21x** |

### 全量 22 负载逐项对比（VM `tsfg-vm-norm` 与 AOT `tsfg-aot-v2`）

| Benchmark | VM P1 (ms) | VM P2 (ms) | **VM P3 (ms)** | **VM P3/P1** | VM vs `qjs` | VM vs `v8-jl` | VM `Mops/s` | AOT P1 (ms) | **AOT P3 (ms)** | **AOT P3/P1** |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `clbg-fannkuch-redux` | 3823.9 | 1108.9 | **677.1** | **5.65x** | **0.67x** | **0.83x** | 245.3 | 772.9 | **662.3** | 1.17x |
| `clbg-spectral-norm` | 497.2 | 328.1 | **96.77** | **5.14x** | **0.58x** | **0.65x** | 252.1 | 69.38 | **40.99** | 1.69x |
| `game-packet-codec` | 237.5 | 96.11 | **48.40** | **4.91x** | **0.53x** | **0.64x** | 160.7 | 50.78 | **40.86** | 1.24x |
| `game-grid-astar` | 1364.8 | 488.2 | **314.6** | **4.34x** | **0.66x** | **0.76x** | 154.6 | 297.9 | **280.9** | 1.06x |
| `awfy-sieve` | 35.52 | 17.12 | **8.64** | **4.11x** | **0.71x** | **0.90x** | 254.9 | 20.57 | **5.37** | **3.83x** |
| `game-aabb-raycast` | 621.6 | 173.4 | **155.2** | **4.01x** | **0.47x** | **0.45x** | 158.9 | 752.9 | **53.82** | **13.99x** |
| `game-ecs-boids` | 429.5 | 170.4 | **110.6** | **3.88x** | **0.37x** | **0.40x** | 129.6 | 88.29 | **81.12** | 1.09x |
| `game-host-c-abi` | 34.70 | 18.84 | **10.07** | **3.45x** | **0.67x** | **0.91x** | 139.5 | 3.35 | **2.39** | 1.40x |
| `awfy-mandelbrot` | 2890.9 | 1070.2 | **847.2** | **3.41x** | **0.68x** | **0.91x** | 243.1 | 196.6 | **203.6** | 0.97x |
| `awfy-list` | 103.2 | 43.40 | **32.42** | **3.18x** | 1.71x | 4.64x | 77.2 | 55.74 | **14.67** | **3.80x** |
| `awfy-deltablue` | 21.73 | 12.43 | **11.42** | **1.90x** | 1.49x | 2.80x | 50.1 | 1870.3 | **9.40** | **198.9x** |
| `awfy-queens` | 85.82 | 51.28 | **48.12** | **1.78x** | 2.52x | 3.40x | 55.4 | 67.29 | **31.60** | **2.13x** |
| `awfy-richards` | 319.1 | 211.9 | **182.4** | **1.75x** | 2.22x | 4.39x | 41.5 | 126.2 | **106.6** | 1.18x |
| `awfy-havlak` | 7224.2 | 5576.8 | **4259.1** | **1.70x** | **0.94x** | 2.63x | 31.7 | TIMEOUT | **3918.7** | **修复超时!** |
| `awfy-permute` | 116.5 | 72.74 | **68.66** | **1.70x** | 2.32x | 2.87x | 44.7 | 66.11 | **48.79** | 1.35x |
| `awfy-bounce` | 65.08 | 42.59 | **39.35** | **1.65x** | 1.96x | 3.02x | 49.7 | 497.5 | **31.47** | **15.81x** |
| `awfy-nbody` | 6052.2 | 3871.4 | **3764.6** | **1.61x** | 1.84x | 1.89x | 55.6 | 1986.5 | **2047.2** | 0.97x |
| `awfy-cd` | 57.66 | 39.74 | **36.13** | **1.60x** | 1.73x | 3.66x | 29.5 | 6702.2 | **16.46** | **407.3x** |
| `awfy-json` | 47.72 | 34.08 | **30.86** | **1.55x** | 1.97x | 3.28x | 37.4 | 4088.7 | **16.88** | **242.2x** |
| `awfy-towers` | 186.4 | 134.1 | **131.1** | **1.42x** | 2.61x | 3.89x | 36.6 | 106.6 | **69.07** | **1.54x** |
| `clbg-binary-trees` | 7.57 | 6.94 | **6.25** | **1.21x** | 2.21x | 4.98x | 22.6 | 4145.2 | **2.83** | **1463.1x** |
| `awfy-storage` | 17.31 | 16.06 | **14.77** | **1.17x** | 1.36x | 3.92x | 30.7 | 8140.8 | **14.07** | **578.6x** |

### C11 真实宿主互操作驱动 Phase 3 复测（`game-host-c-abi.c`，`checksum=-357437796`）

- `cpp-virt`：`0.126 ms`
- `tsfg-aot`（`.so`）：**`6.60 ms`**（Phase 1 `6.95 ms`，**快于 QuickJS C-API `10.33 ms` 达 `1.57x`**）
- `qjs`（QuickJS C-API）：`10.33 ms`
- `tsfg-vm`（`.tbc`）：**`36.68 ms`**（Phase 1 `50.22 ms`，提速 **`1.37x`**）

## 5. Phase 3 验收门禁

1. [x] Core IR CMake 重建（0 warnings/0 errors）、`runtime/` `zig build test`（**1,055/1,055**）、`tooling/tsfgc/` `zig build test`（**51/51**）、Linux E2E（`tests/bindgen-exports.test.mjs`、`tests/packed-byte-array.test.mjs`、`tests/p2-build-watch-diag.test.mjs`、`tests/vm/s9-pgo-e2e.test.mjs` 及 `tests/vm/e4-predecode-and-superinstructions.test.mjs` 全部 Linux 用例 = **12/12 PASS**，仅 Windows MSVC 跨链子用例按平台跳过）与 22 项跨语言 `VM === AOT === 外部引擎` 校验 **0 差异**；
2. [x] 22 项全矩阵 VM + AOT 双基线复测通过 `check-regression.mjs`（对照 Phase 1 与 Phase 2 均 **0 退化、0 Checksum 偏差**）：VM 总 GeoMean 达 **`2.44x`**（Game 达 **`4.09x`**、CLBG 达 **`3.27x`**，**10/22 超越 QuickJS、9/22 超越 V8 `--jitless`**），AOT 总 GeoMean 达 **`7.21x`**（分配型 AOT 达 **`199x–1,463x`** 并根除 `awfy-havlak` 超时）；
3. [x] 全部新增/修改生产源文件严格 `<= 1,118` LOC（`< 1,200` LOC 硬红线，`runtime/gen-gc.zig` 已由 `1,316` 降至 `367` LOC），`tests/r00/workspace-policy-cli.test.mjs` 与 `tests/r00/ecp-gate.test.mjs` 全绿（**51/51 pass**）。
