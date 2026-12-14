<!-- SPDX-License-Identifier: MIT -->

# Phase 5 — 情景跑测字节码 PGO（`.tprof`）与 `DynamicChunk` 整列 SIMD 算子（`S9`、`S10`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：planned（前置依赖：Phase 1 `S2`、Phase 2 `S3`；涉及新操作码/契约文档更新前须 `ECP 2026-0014` `Status: accepted`）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S9`：`.tprof` 情景采样器与 `tsfgc optimize-tbc` 离线字节码 PGO（ECP-0014 `N3`）

- [ ] **零默认开销 `.tprof`（`TSFGTPRF` v1）采集（`runtime/vm/profiler-pgo.zig`、`include/tsfg_runtime.h`、`tooling/tsfgc/cmd-compile-run.zig`）**：
  - 新增 `tsfgc run --collect-profile=<file.tprof>` 与宿主 C-ABI `tsfg_engine_enable_bytecode_pgo_capture` / `tsfg_engine_flush_bytecode_pgo_profile`。未开启采样时不分配计数器且主循环零分支增加。
  - 采集四类确定性指标：① 基本块与 4..16 步指令 N-gram 命中计数；② `cond_br` 跳转/落入偏斜度；③ 虚调用/闭包目标 `function_id` 与对象字段 `numeric_type_id` Shape 分布；④ `@system` Chunk 循环迭代权重。
- [ ] **预置 `W^X` 宏指令库与 Guard 零风险退化（`runtime/vm/dispatch-macro.zig`、`predecode.zig`、`runtime/bytecode/verifier.zig`）**：
  - 在 `TSFGR05B` v3 预留磁盘操作码区分配 `174` (`guard_fn_id`)、`175` (`guard_shape`) 与 `176..183`（预置 ~64 条高频游戏数学与 SoA 访存复合宏指令，如 `vec2/vec3` 非 FMA 乘加/点积、`clamp_lerp_f32`、`soa_load2_arith_store`）。
  - Guard Miss 时通过 `ColdSideTable.origPcAt(pc)` 无缝跳回未特化 `unfused_stream` 执行；连续失配达阈值（8 次）后置位粘滞冷态位，杜绝未覆盖多态输入下的反复退化抖动。
- [ ] **离线重写管线 `tsfgc optimize-tbc`（`tooling/tsfgc/cmd-optimize-tbc.zig`）**：
  - 基于 `.tprof` 执行带 Guard 的热小函数/单态调用字节码内联、最大权重子图宏指令坍缩、按分支偏斜度的热路径基本块线性拉直，以及局部寄存器区间 `param_count .. reg_count - 1` 热度重排（严格保持 `0 .. param_count - 1` 参数 ABI 与 `call_*`/`array_new`/`vec_op`/`scratch_write` 的连续操作数块 `[a .. a + k)` 不被拆散）。
  - 完整重映射 `ExceptionHandler.{try_start, try_end, handler_pc}`，按严格升序重建 `TSFGDBG1` 源码行号表并重算 48B 头 SHA-256，产出 100% 通过标准 `verifyAndPredecode`（含 3 色 DFS 燃料无环校验）并保留原函数契约哈希的 `.tbc`。

## 2. 切片 `S10`：`OP_ECS_CHUNK_LEN` 修复与 `DynamicChunk` `vcol_*` 整列 SIMD 算子（ECP-0014 `N4`）

- [ ] **打通标量与列向量 `@system` 字节码下沉（`compiler/core-ir/unified/bytecode/{bc-lower-stmt,bc-lower-calls}.cpp`）**：
  - 新增 `OP_ECS_CHUNK_LEN`（磁盘操作码 `184`）替代 `bc-lower-stmt.cpp:318` 误发在整数 `chunkCtx` 上的 `OP_ARRAY_LEN`，使标量 `unfused_stream` 下的 VM `@system` 循环完整可跑。
  - 对无跨行依赖、无 `GenGc` 堆分配的 `@system` 内层循环，在 Core IR 字节码下沉器（及 `optimize-tbc`）发射整列向量操作码 `185..195`（`vcol_add/sub/mul/mad/min/max/clamp_f32`、`vcol_integrate_2d/3d_f32`、`vcol_dampen_vel_f32`、`vcol_cmp_mask`、`vcol_select_f32`、`vcol_div_i32`）。
- [ ] **双 ISA 严格非 FMA 列向量执行器（`runtime/vm/dispatch-simd.zig`）**：
  - 直接绑定 `DynamicColumn.field_buffers`（16B 对齐连续 SoA 列；若遇 `stride != elem_size` 或非同址部分重叠切片则自动回退标量行序），校验 `!col.writable` 触发 `r01-t-borrow-conflict`。
  - 复用 `isa_dispatch.activeIsa()` 分派 `x86-64-v2`（4 路 `@Vector(4, f32)`）与 `avx2`（8 路 `@Vector(8, f32)`，隔离在 target-feature 函数内防止 baseline CPU 非法指令）。
  - `@setFloatMode(.strict)` 强制两步独立乘加（零 FMA），冷分支 `@reduce(.Or, res != res)` 规范化 Canonical Quiet NaN；`vcol_div_i32` 写入前预检 0 / `MIN_I32 / -1` 并在首个异常通道按行序精确触发 Trap；精确扣减 `N + 1` 点 Semantic Fuel 对齐标量循环。

## 3. 验收门禁

1. **N3 PGO 加速与 100% Guard Miss 回退验收**：复杂游戏状态机与业务脚本经 `.tprof` + `tsfgc optimize-tbc` 优化后耗时收敛至原生 AOT 的 **`2.5x–4x`**；构造未覆盖多态/异常输入触发全部 Guard Miss，结果与 `unfused_stream` 及 AOT 100% 逐位一致且 `TSFGDBG1` Trap 行列号精确无偏。
2. **N4 10 万实体 ECS 列算子吞吐与位级确定性验收**：将 `flagship-swarm-sim` 核心物理积分与空间桶系统设为 `"executionTier": "vm"` 运行 `100,000` 实体 60 帧，单帧耗时达到全原生 AOT 的 **`1.1x–1.5x` 以内**，且 60 帧世界快照与 `AOT(x86-64-v2)`、`AOT(avx2)` 及 `TSFG_FORCE_ISA=x86-64-v2` **100% 逐位一致**（含 NaN 规范化与首行除零 Trap 回归）。
3. 对 `.tprof` 解析器与新操作码 `174..195` `verifyAndPredecode` 执行 250+ 轮二进制变异 Fuzz 0 崩溃；全部触达生产文件 `<= 1,200` LOC。
