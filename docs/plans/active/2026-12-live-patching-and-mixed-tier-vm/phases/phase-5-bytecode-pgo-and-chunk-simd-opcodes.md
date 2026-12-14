<!-- SPDX-License-Identifier: MIT -->

# Phase 5 — 情景跑测字节码 PGO（`.tprof`）与 `DynamicChunk` 整列 SIMD 算子（`S9`、`S10`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：in-progress（`S9` 已完成并通过全量验收；`S10` 待推进）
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

## 2. 切片 `S10`：`OP_ECS_CHUNK_LEN` 修复与 `DynamicChunk` `vcol_*` 整列 SIMD 算子（ECP-0014 `N4`）

- [ ] **打通标量与列向量 `@system` 字节码下沉（`compiler/core-ir/unified/bytecode/{bc-lower-stmt,bc-lower-calls}.cpp`）**：
  - 新增 `OP_ECS_CHUNK_LEN`（磁盘操作码 `184`）替代 `bc-lower-stmt.cpp:318` 误发在整数 `chunkCtx` 上的 `OP_ARRAY_LEN`，使标量 `unfused_stream` 下的 VM `@system` 循环完整可跑。
  - 对无跨行依赖、无 `GenGc` 堆分配的 `@system` 内层循环，在 Core IR 字节码下沉器（及 `optimize-tbc`）发射整列向量操作码 `185..195`（`vcol_add/sub/mul/mad/min/max/clamp_f32`、`vcol_integrate_2d/3d_f32`、`vcol_dampen_vel_f32`、`vcol_cmp_mask`、`vcol_select_f32`、`vcol_div_i32`）。
- [ ] **双 ISA 严格非 FMA 列向量执行器（`runtime/vm/dispatch-simd.zig`）**：
  - 直接绑定 `DynamicColumn.field_buffers`（16B 对齐连续 SoA 列；若遇 `stride != elem_size` 或非同址部分重叠切片则自动回退标量行序），校验 `!col.writable` 触发 `r01-t-borrow-conflict`。
  - 复用 `isa_dispatch.activeIsa()` 分派 `x86-64-v2`（4 路 `@Vector(4, f32)`）与 `avx2`（8 路 `@Vector(8, f32)`，隔离在 target-feature 函数内防止 baseline CPU 非法指令）。
  - `@setFloatMode(.strict)` 强制两步独立乘加（零 FMA），冷分支 `@reduce(.Or, res != res)` 规范化 Canonical Quiet NaN；`vcol_div_i32` 写入前预检 0 / `MIN_I32 / -1` 并在首个异常通道按行序精确触发 Trap；精确扣减 `N + 1` 点 Semantic Fuel 对齐标量循环。

## 3. 验收门禁

1. [x] **N3 PGO 加速与 100% Guard Miss 回退验收**（`runtime/vm/tests-pgo.zig`、`tests/vm/s9-pgo-e2e.test.mjs`）：`ReleaseFast` 宏坍缩热循环（`2,000,000` 迭代，指令数 `24,000,008 -> 6,000,006`）耗时 `34.179 ms` vs S2 融合 `47.800 ms`（**`1.40x`**）vs 未融合 `372.126 ms`（**`10.89x`**）；实测编译 TS `runHot` 经 `tsfgc optimize-tbc` 内联优化 `315.89 ms` vs S2 融合 `390.05 ms`（`1.23x`）vs 未融合 `592.36 ms`（`1.88x`）；`tests/vm/s9-pgo-e2e.test.mjs` `2/2` pass（完整 `try/catch`、`TSFGDBG1` Trap 行列号精确无偏、过期/篡改 `.tprof` 拒绝、闭包 Guard Miss 零偏差退化）；260 轮 `.tprof` + 260 轮 `.tbc` (`174..183`) Fuzz 0 崩溃；`runtime/` `660/660`、`tsfgc/` `40/40` pass，全部 S9 生产文件 `<= 1,076` LOC。
2. [ ] **N4 10 万实体 ECS 列算子吞吐与位级确定性验收**：将 `flagship-swarm-sim` 核心物理积分与空间桶系统设为 `"executionTier": "vm"` 运行 `100,000` 实体 60 帧，单帧耗时达到全原生 AOT 的 **`1.1x–1.5x` 以内**，且 60 帧世界快照与 `AOT(x86-64-v2)`、`AOT(avx2)` 及 `TSFG_FORCE_ISA=x86-64-v2` **100% 逐位一致**（含 NaN 规范化与首行除零 Trap 回归）。
3. [ ] 对新操作码 `184..195` `verifyAndPredecode` 补齐 250+ 轮二进制变异 Fuzz 0 崩溃（`S9` 260+260 轮已完成）；全部触达生产文件 `<= 1,200` LOC。
