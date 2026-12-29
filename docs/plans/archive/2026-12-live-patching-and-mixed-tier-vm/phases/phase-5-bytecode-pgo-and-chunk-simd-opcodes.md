<!-- SPDX-License-Identifier: MIT -->

# Phase 5 — 情景跑测字节码 PGO（`.tprof`）与 `DynamicChunk` 整列 SIMD 算子（`S9`、`S10`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：done（`S9` 已于 `bee529b736290b44441e245ca6710cee45251d33` 落地；`S10` 已完成并通过全量单测、280 轮 Fuzz 与 10 万实体 x 60 帧 4 路逐位等价验收）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S9`：`.tprof` 情景采样器与 `tsfgc optimize-tbc` 离线字节码 PGO（ECP-0014 `N3`，**Done**）

- [x] **零默认开销 `.tprof`（`TSFGTPRF` v1）采集（`runtime/vm/profiler-pgo.zig`、`tooling/tsfgc/cmd-compile-run.zig`、`args*.zig`）**：
  - 新建 `runtime/vm/profiler-pgo.zig`（656 LOC）：实现规范 `TSFGTPRF` v1 编码与 fail-closed SHA-256 校验解码器、默认零开销 `PgoProfiler` + `execUnfusedProfiled`，以及 `PgoDeoptState` 抗抖动熔断（`pgo_deopt_threshold = 8`）；接入 `tsfgc run --collect-profile` / `--emit-profile` / `--pgo-profile`。
- [x] **预置 `W^X` 宏指令库与 Guard 零风险退化（`runtime/tsfg-bytecode.zig`、`runtime/bytecode/verifier.zig`、`runtime/vm/{dispatch-macro,predecode,superinstructions,dispatch-fast,interpreter,debug-exec,types}.zig`）**：
  - 在 `TSFGR05B` v3 分配磁盘操作码 `174` (`guard_fn_id`)、`175` (`guard_shape`) 与 `176..183`（8 组 x 8 子操作码 = 64 条严格非 FMA `W^X` 宏指令，并预留 `184..195` 给 `S10`）；新建 `runtime/vm/dispatch-macro.zig`（703 LOC）并补齐 `verifier.zig` / `predecode.zig` / `superinstructions.zig` / `dispatch-fast.zig` 校验与重映射。
  - Guard Miss 即时回退至 `unfused_stream` 精确原 PC，保持寄存器状态、`instructions_executed`、`r01-t-fuel` 与 `TSFGDBG1` 栈帧完全一致；连续失配达阈值 8 次自动置位粘滞冷态位防抖动。
- [x] **离线重写管线 `tsfgc optimize-tbc`（`tooling/tsfgc/{optimize-tbc-passes,cmd-optimize-tbc}.zig`）**：
  - 新建 `optimize-tbc-passes.zig`（916 LOC）与 `cmd-optimize-tbc.zig`（897 LOC）：基于 `.tprof` 执行 Pass 1 单态 Guard 与热叶函数内联、Pass 2 活性证明宏指令坍缩（`176..183`）、Pass 3 分支窥孔优化与 Pass 4 局部寄存器紧缩，完整重映射 `ExceptionHandler` 与严格升序 `TSFGDBG1` 行号表并重算 48B 头 SHA-256 + `verifyAndPredecode` 自检；过期或损坏 `.tprof` fail-closed 拒绝。
  - 同步将 `runtime/vm/{profiler-pgo,dispatch-macro}.zig` 注册至 `runtime/build.zig`，将 4 个 S9 生产文件注册至 `eng/build-inputs.json`（355 项）。

## 2. 切片 `S10`：`OP_ECS_CHUNK_LEN` 修复与 `DynamicChunk` `vcol_*` 整列 SIMD 算子（ECP-0014 `N4`，**Done**）

- [x] **打通标量与列向量 `@system` 字节码下沉（`compiler/core-ir/unified/bytecode/{bc-builder.h,bc-lower-stmt.cpp,bc-lower-calls.cpp,bc-encode-tbc.cpp}`）**：
  - 分配 `OP_ECS_CHUNK_LEN`（磁盘操作码 `184`）替代 `bc-lower-stmt.cpp` 存量占位实现，并在 `bc-lower-calls.cpp`（`tryCompileEcsForQueryVectorized`）对直线型 SoA `@system` 循环发射 `184` + `185..195`（`vcol_add/sub/mul/div/mul_add/scale_add_f32`、`vcol_add/sub/mul/div_i32`、`vcol_add_f64`），复杂分支循环自动回退标量 `OP_ECS_CHUNK_LEN` 循环；同步扩展 `bc-encode-tbc.cpp` 与 `runtime/bytecode/verifier.zig`（含修复截断 v3 模块 `fn_name` 泄漏）。
- [x] **双 ISA 严格非 FMA 列向量执行器（`runtime/vm/dispatch-simd.zig`，876 LOC）**：
  - 直接绑定 16B 对齐 `DynamicColumn.field_buffers`（遇 strided AoS 或部分重叠切片自动回退标量行序），写前校验 `!writable` 触发 `r01-t-borrow-conflict`；通过 `isa_dispatch.DualIsaKernelPair` 分派 SSE2 4-wide (`SimdKernels(4,2)`) 与隔离 target-feature AVX2 8-wide (`SimdKernels(8,4)`)。
  - 全部内核使用 `@setFloatMode(.strict)` 两步非 FMA 运算与冷分支 Canonical Quiet NaN（`0x7fc00000` / `0x7ff8000000000000`）；`vcol_div_i32` 预检除零与 `INT32_MIN / -1` 并按行序精确单步至首个异常行；精确扣减 `N + 1` 点 Semantic Fuel（支持 `defer_fuel` 多指令合并）。
  - 同步将 `runtime/vm/dispatch-simd.zig` 注册至 `runtime/build.zig` 与 `eng/build-inputs.json`（361 项）。

## 3. 验收门禁（Phase 5 全量通过）

1. [x] **N3 PGO 加速与 100% Guard Miss 回退验收**（`runtime/vm/tests-pgo.zig`、`tests/vm/s9-pgo-e2e.test.mjs`）：`ReleaseFast` 宏坍缩热循环（`2,000,000` 迭代，指令数 `24,000,008 -> 6,000,006`）耗时 `34.179 ms` vs S2 融合 `47.800 ms`（**`1.40x`**）vs 未融合 `372.126 ms`（**`10.89x`**）；实测编译 TS `runHot` 经 `tsfgc optimize-tbc` 内联优化 `315.89 ms` vs S2 融合 `390.05 ms`（`1.23x`）vs 未融合 `592.36 ms`（`1.88x`）；`tests/vm/s9-pgo-e2e.test.mjs` `2/2` pass；260 轮 `.tprof` + 260 轮 `.tbc` (`174..183`) Fuzz 0 崩溃；全部 S9 生产文件 `<= 1,076` LOC。
2. [x] **N4 10 万实体 ECS 列算子吞吐与位级确定性验收**（`runtime/vm/tests-simd.zig`、`tests/vm/s10-vm-simd-e2e.test.mjs`）：`runtime/` `zig build test -j1` **`705/705` pass**（3 路 `Scalar === SSE2-v4 === AVX2-v8` 覆盖全部 11 条 `vcol_*`、零 FMA、Canonical Quiet NaN、`vcol_div_i32` 通道 0/3/5/7/63 精确首 Trap、`N+1` 燃料）；`tests/vm/s10-vm-simd-e2e.test.mjs` pass：真实 TS `@system` 100,000 实体 x 60 帧仿真 VM `vcol_*` AVX2 **`44.451 ms` (`0.74 ms/帧`)** / SSE2 `47.324 ms` vs AOT AVX2 `12.985 ms` / v2 `13.111 ms`，4 路最终世界快照 SHA-256 `1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5` **100% 逐位一致**，含 `checkedDiv` 精确首行 Trap 与分支标量回退回归。
3. [x] **Fuzz 与行数门禁**：`.tprof` 260 轮 + 操作码 `174..183` 260 轮 + 操作码 `184..195` 280 轮二进制变异 Fuzz 0 崩溃 0 泄漏；全部 S10 生产文件 `<= 1,081` LOC（最大 `interpreter.zig` 1,081），测试文件 `<= 894` LOC。
