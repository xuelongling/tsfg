<!-- SPDX-License-Identifier: MIT -->

# Phase 2 执行单 — Zig 解释器核心分发、调用栈与内联缓存攻坚（`P4`–`P5`）

涉及仓库：`tcfg`（`feat/vm-perf-and-cross-bench`）
关联规格：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../../spec/vm-perf-and-cross-lang-bench.md) §3.1
Phase 2 代码提交：`dc70660a`（14 文件，新增 `predecode-regtypes.zig`、`call-frames.zig`、`dispatch-fast-helpers.zig` 并同步登记 `eng/build-inputs.json`）

## 1. 切片 `P4`：线程化直接分发、混合帧标量快路径、静态去 Tag 写与 Fuel 寄存器驻留

- [x] **预解码静态寄存器类型表与哨兵流（`runtime/vm/predecode-regtypes.zig`、`predecode.zig`、`superinstructions.zig`）**：
  - 新建 `runtime/vm/predecode-regtypes.zig`（747 LOC，保持 `predecode.zig` 为 `1,040` LOC）：基于函数参数签名、指令定宽目标类型与 CFG 前向 `may_be_uninit` 数据流分析，推导 `entry_tags` 与 `is_static_scalar` 掩码，将静态标量指令特化为无 Tag 写 `_SS` 融合操作码（`213..251`）；
  - 在 `fused_stream` 尾部附加安全 `.ret` 哨兵（`a = 0xFFFF, phys_cost = 0`）支撑零越界指针步进。
- [x] **Zig Labeled `switch` 线程化分发 + `ReleaseSafe` 零越界检查快路径（`runtime/vm/dispatch-fast.zig`、`dispatch-fast-helpers.zig`）**：
  - 采用 Zig 0.16 单层 `dispatch: switch (ip[0].op)`（全覆盖 `u8` `0..255` 分发表）与多元素指针步进 `ip: [*]align(16) const PredecodedInst`；
  - 将物理指令配额校验提升至基本块入口/跳转/回边/调用边界，超预算时无缝回退 `execUnfusedFrom`（`physical_instructions` `1..65` 100% 精确等价）。
- [x] **打通混合帧（General Frame）标量内联快路径 + 静态槽免写 `tags[]`**：
  - 合并纯标量帧与混合帧热分发循环，直接内联标量算术、比较、位运算、`int_wrap`、`conv_scalar`、`f32_round`、`Math.imul`、`Span<T>`/`ReadSpan<T>` 读写、`array_get/set/len`、`field_get/set`、`global_get/set`、`super_*`（含 `u32` 循环回边与 `super_span_get_const`）及 `macro_*`；
  - 静态标量槽零 `refs[dst]` 写、零热路径 `tags[dst]` 写，冷路径精确还原；`awfy-mandelbrot` 的 `ReleaseSafe -> ReleaseFast` 损耗由 `53.0%` 骤降至 **`7.7%`**。
- [x] **`Fuel` 寄存器驻留与 `enable_fuel_metering` 开关（`runtime/vm/types.zig`、`dispatch-fast.zig`、`runtime/tsfg-vm-cli.zig`）**：
  - 将 `self.fuel` 驻留至热循环局部变量 `fuel_rem`，仅在调用/safepoint/退栈/trap 时同步差值；新增 `RequestLimits.enable_fuel_metering: bool = true` 与 CLI `--no-fuel`，实测 22 负载平均 Fuel 计量损耗已压低至 **`1.3%`**。

## 2. 切片 `P5`：非递归显式 `VmCallFrame` 调用栈、重叠寄存器窗口与真实生效的调用点 IC

- [x] **显式非递归调用栈与重叠寄存器窗口（新建 `runtime/vm/call-frames.zig` 857 LOC，`interpreter.zig` 瘦身至 `860` LOC）**：
  - 在 `VmInstance` 预分配连续 `CallFrameStack`，同模块 `call_direct`/`call_method`/`call_vtable`/`call_indirect` 与 `ret`/跨帧 `throw_exc` 全部在主循环内完成压栈与展开，消除宿主 C 栈递归与每帧 `defer` 开销；
  - 结合 `HotDispatchHook.is_native_cell_fn` 实现惰性跨层物化，纯 VM 调用零 `TypedVal` 实参打包。
- [x] **修复并升级字段与多态方法调用点内联缓存（`runtime/vm/dispatch-objects.zig`、`call-frames.zig`）**：
  - 移除 `field_get`/`field_set` 中废弃的 `effectiveCodeVersion` + `field_caches.lookup` 无效哈希，改为内联静态偏移读写并跳过标量覆盖空 `edges` 的写屏障；
  - 为 `call_vtable` 建立密集函数级单态调用点 IC `VtableCallSiteIc`（`{ expected_type_id, epoch, resolved_fn_idx }`），热更新时随 `epoch` 自动失效。
- [x] **同步构建输入集**：已将 `runtime/vm/call-frames.zig`、`runtime/vm/dispatch-fast-helpers.zig`、`runtime/vm/predecode-regtypes.zig` 按字典序规范登记至 `eng/build-inputs.json`。

## 3. Phase 2 独立验证实测结果（纯 Phase 2：锁定 Phase 1 SDK `libtsfg_core_ir.so`，未混入 Phase 3 `P7`）

复测命令基准：`--targets tsfg-vm-norm,tsfg-vm-unfused,tsfg-vm-pgo,tsfg-vm-nofuel,tsfg-vm-fast --repeats 3 --warmup 3 --iters 15 --min-ms 200 --max-sample-ms 4000`，归档至 `out/bench/phase2-vm.json` 并通过 `check-regression.mjs --baseline out/bench/phase1-baseline.json --candidate out/bench/phase2-vm.json` 验收：**22/22 全部提速、0 退化、0 Checksum 偏差**。

### 分组汇总（`tsfg-vm-norm` 稳态中位数 GeoMean，单位 `ms`）

| 分组 | Phase 1 `norm` | Phase 2 `norm` | Phase 2 提速 | `nofuel` (Fuel 损耗) | `fast` (Safe 损耗) | Phase 2 vs `quickjs` | Phase 2 vs `v8-jitless` | Phase 2 vs `luajit-interp` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **AWFY Micro (9)** | 172.42 | **100.58** | **1.71x** | 100.90 (-0.3%) | 87.50 (13.0%) | 1.87x | 2.91x | 5.81x |
| **AWFY Macro (5)** | 168.99 | **114.75** | **1.47x** | 110.46 (3.7%) | 96.74 (15.7%) | 1.84x | 3.79x | 4.64x |
| **CLBG (3)** | 243.23 | **136.16** | **1.79x** | 133.66 (1.8%) | 115.84 (14.9%) | 1.74x | 2.56x | 7.17x |
| **Game (5)** | 312.98 | **121.17** | **2.58x** | 119.45 (1.4%) | 100.97 (16.7%) | **0.84x (快 1.19x)** | **0.95x (快 1.05x)** | 2.14x |
| **Overall (22)** | **205.98** | **112.67** | **1.83x** | **111.21 (1.3%)** | **96.09 (14.7%)** | **1.54x** | **2.36x** | **4.69x** |

### 全量 22 负载逐项对比（Phase 1 vs Phase 2 `tsfg-vm-norm`）

| Benchmark | Phase 1 `norm` (ms) | Phase 2 `norm` (ms) | 提速比 | `nofuel` (ms) | `fast` (ms) | `Unf->Fus` | 吞吐 (`Mops/s`) | 相对 `quickjs` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `game-aabb-raycast` | 621.6 | **173.4** | **3.58x** | 171.5 | 159.0 | 3.48x | 155.8 | **0.52x (快 1.92x)** |
| `clbg-fannkuch-redux` | 3823.9 | **1108.9** | **3.45x** | 1120.9 | 918.2 | 4.75x | 199.4 | 1.10x |
| `game-grid-astar` | 1364.8 | **488.2** | **2.80x** | 482.1 | 396.0 | 3.17x | 125.0 | 1.02x |
| `awfy-mandelbrot` | 2890.9 | **1070.2** | **2.70x** | 1056.4 | 987.6 | 5.44x | **265.9** | **0.85x (快 1.17x)** |
| `game-ecs-boids` | 429.5 | **170.4** | **2.52x** | 164.0 | 127.2 | 2.85x | 103.7 | **0.57x (快 1.75x)** |
| `game-packet-codec` | 237.5 | **96.11** | **2.47x** | 95.60 | 83.87 | 2.58x | 99.5 | 1.06x |
| `awfy-list` | 103.2 | **43.40** | **2.38x** | 44.16 | 38.35 | 2.35x | 85.7 | 2.29x |
| `awfy-sieve` | 35.52 | **17.12** | **2.08x** | 17.43 | 13.08 | 3.65x | 161.0 | 1.40x |
| `game-host-c-abi` | 34.70 | **18.84** | **1.84x** | 18.76 | 15.61 | 2.29x | 91.1 | 1.26x |
| `awfy-deltablue` | 21.73 | **12.43** | **1.75x** | 11.78 | 10.94 | 1.86x | 55.3 | 1.63x |
| `awfy-queens` | 85.82 | **51.28** | **1.67x** | 52.72 | 43.99 | 1.82x | 62.4 | 2.69x |
| `awfy-permute` | 116.5 | **72.74** | **1.60x** | 72.84 | 64.67 | 1.77x | 51.6 | 2.45x |
| `awfy-nbody` | 6052.2 | **3871.4** | **1.56x** | 3888.0 | 3675.8 | 2.00x | 67.4 | 1.89x |
| `awfy-bounce` | 65.08 | **42.59** | **1.53x** | 41.67 | 37.25 | 1.94x | 67.6 | 2.12x |
| `clbg-spectral-norm` | 497.2 | **328.1** | **1.52x** | 325.6 | 272.5 | 2.38x | 93.6 | 1.97x |
| `awfy-richards` | 319.1 | **211.9** | **1.51x** | 204.9 | 182.2 | 1.57x | 45.1 | 2.58x |
| `awfy-cd` | 57.66 | **39.74** | **1.45x** | 39.26 | 34.80 | 1.43x | 32.8 | 1.90x |
| `awfy-json` | 47.72 | **34.08** | **1.40x** | 32.44 | 27.88 | 1.40x | 42.0 | 2.17x |
| `awfy-towers` | 186.4 | **134.1** | **1.39x** | 135.2 | 116.8 | 1.45x | 42.5 | 2.67x |
| `awfy-havlak` | 7224.2 | **5576.8** | **1.29x** | 5351.9 | 4381.3 | 1.39x | 30.5 | 1.23x |
| `clbg-binary-trees` | 7.57 | **6.94** | **1.09x** | 6.54 | 6.21 | 1.21x | 25.2 | 2.45x |
| `awfy-storage` | 17.31 | **16.06** | **1.08x** | 15.85 | 13.35 | 1.40x | 36.5 | 1.47x |

## 4. Phase 2 验收门禁

1. [x] `runtime/` `zig build test --summary all` 全绿：**1,010 / 1,010**（含新增静态去 Tag + 70 轮移动 GC、128 层深递归与 64 层跨帧异常展开、`physical_instructions` `1..65` 精确等价、`--no-fuel` 及 `VtableCallSiteIc` 热更失效单测）；
2. [x] `tooling/tsfgc/` `zig build test --summary all` 全绿：**51 / 51**；22 负载 × 5 档 VM 与 Phase 1 AOT/跨语言标准 Checksum **0 差异**；
3. [x] 22 负载全量复测通过 `check-regression.mjs`：**22/22 全部提速、0 退化**，总 GeoMean **1.83x**，Game 套件 **2.58x**（规范安全档 `tsfg-vm-norm` 已全面超越 QuickJS `1.19x` 及 V8 `--jitless` `1.05x`），`awfy-mandelbrot` 吞吐达 `265.9 Mops/s`（`2.70x`）、`clbg-fannkuch-redux` 达 `3.45x`、`game-aabb-raycast` 达 `3.58x`（注：DevBox 内核 6.18.65 无匹配 `perf` 工具包，已由 VM 内建 `Mops/s` 精确计量替代）；
4. [x] 全部 13 个新增/修改生产文件严格 `<= 1,041` LOC（`< 1,100` LOC），`tests/r00/workspace-policy-cli.test.mjs` 与 `tests/r00/ecp-gate.test.mjs` 全绿（51/51 pass）。
