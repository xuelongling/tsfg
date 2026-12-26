<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — 独立 16B 向量平面 `vregs[]` 直驻与零栈帧 `FASTCALL`

- **状态**：Pending
- **前置依赖**：Phase 1（[phase-1-preserve-none-l1i.md](phase-1-preserve-none-l1i.md)，`DISPATCH_TABLE*.run <= 22 KiB` 且 `preserve_none` 已收口）
- **预估工期**：3–5 天
- **契约影响**：0 `TSFGR05B` 字节码变更、0 C++ 前端变更、0 `include/tsfg_runtime.h` / `16B TsfgVal` / `contracts/**` 变更
- **ROI 评级**：`S++`（最高单点拔钉收益，消灭 `50x–66x` 3D 向量性能悬崖）

## 1. 目标与量化指标

- 在全部向量运算与调用热路径彻底消除 `self.rt.vec_store` 句柄分配与 `arg_buf: [8]TsfgVal` 临时装箱。
- 建立统一 16 字节对齐第三向量寄存器平面 `vregs[]`，一次性同时服务于纯解释器、Phase 3 Stencil 2.0 XMM 驻留、Phase 4 Tile-SIMD 与 Phase 5 `__tsfg_ub_*` 无装箱跨层桥。
- 落地 `Luau` `LOP_FASTCALL*` 式零栈帧纯数学/向量/位运算内置函数快路径。
- 目标收益（相对 `V4-Zig0171` 基线）：
  - `vec3d-trs-skinning`：纯解释 **`115.383 ms -> ~9–12 ms`**，`--stencil` **`118.926 ms -> ~4.5–6.0 ms`**（提速 `10x–25x`）；
  - `game-aabb-raycast`（`34.656 ms`）与 `game-ecs-boids`（`32.836 ms`）解除 `stencilFnShouldCompile` 整函数弃编；
  - `tsfg-vm-fast` GM22 推进至 **`12.5–14.0 ms`**。

## 2. 架构设计规格

1. **`VmRegFile` 按需挂载独立第三向量平面 `vregs: []align(16) [4]f32`**（`runtime/vm/reg-file.zig`、`predecode.zig`、`predecode-regtypes.zig`）：
   - **`Vec2f` 保持不变**：现有 `scalars[]` 64-bit 内联与 `macro_vec_math` 快路径维持零改动。
   - **超过 64-bit 的向量映射至 `vregs[]`**：`Vec3f`（低 3 通道 + 零填充）、`Vec4f`、`Quatf` 各占 **1 个 16B `[4]f32` 槽**，`Mat4f` 占**连续 4 个 16B `[4]f32` 列槽**（对齐 `daScript` 原地 `evalTo` 语义）。
   - **预解码期静态计算**：为每个函数计算 `vreg_stride`（纯标量函数 `vreg_stride = 0`，压栈零额外开销），将 `Inst8` 中的向量寄存器号原地重映射为紧凑 `vregs` 槽位索引 `v_idx`（`u8` 独立索引空间可容纳 `254` 个 `Vec4f` 或 `63` 个 `Mat4f`，杜绝 `Inst8` 溢出）。
   - **零 GC 伪指针扫描**：`GenGc.visitRoots` 完全不扫描 `vregs[]`。
2. **`rt.vec_store` 降级为逃逸边界冷后备池**：
   - 仅当向量跨边界逃逸至 `16B TsfgVal`、堆对象字段、泛型数组/字典、动态 `any`/联合体或 `vec-binary-abi.zig` 宿主 C-ABI 时，在 `toTsfgVal`/`fromTsfgVal` 惰性物化。
   - 补齐帧/作用域水位复位，消除现有 `VecStore` 只增不减内存泄漏与自旋锁争用。
3. **跨函数调用双平面传参契约**（`runtime/vm/call-frames.zig`）：
   - `callee.vreg_stride == 0`（占 90%+ 的纯标量函数）维持 `was_overlapped` 零拷贝滑窗零额外开销。
   - `callee.vreg_stride > 0` 时，调用序言在推进 `vreg_sp` 的同时按被调函数向量形参掩码拷入 1–4 个 16B 向量槽。
4. **纯解释器与 `StencilCodeBuf` 双端内联**：
   - 纯解释器（`OP_WARM_PURE_SIDECAR` / 热处理器）：在 `@setFloatMode(.strict)` 下以 `@Vector(4, f32)` 原地读写 `vregs[v_base + v_idx]` 覆盖 `vecAdd`、`vecSub`、`vecMul`、`vecScale`、`vecDot`、`vecLengthSq`、`vecLerp`、`quatMul`、`quatRotateVec3`、`mat4fTRS`、`mat4Mul`、`mat4TransformVec4`。
   - `StencilCodeBuf`：纳入 `Op.vec_op` 与 `Op.vec_field_get`（`.x/.y/.z/.w` 单条 `movss` + `movd`；`Vec3f/Vec4f` 算术发射 `movaps` + `addps/subps/mulps` + 惰性 NaN 检查；`mat4Mul`/`quatRotateVec3` 走内联 4-XMM 核或裸指针微桩）。
5. **零栈帧 `FASTCALL`**：对不触发 GC、不 `yield`、不回调用户脚本的纯数学/向量/位运算内置函数，在主分发路径直接执行（无栈帧压栈）。
6. **DAP 调试器与无栈协程兼容**：
   - `tooling/tsfgc/dap/vm-inspector.zig` 按 `predecoded.vreg_map[logical_reg]` 直接读取当前帧 `vregs[]` 解码 `Vec3f..Mat4f`。
   - 无栈协程在 `yield` 挂起保存帧状态时，仅当 `vreg_stride > 0` 时附带复制 `vregs[0..vreg_stride]` 切片。

## 3. 任务清单

- [ ] 在 `runtime/vm/reg-file.zig` 新增按需分配的 `vregs: []align(16) [4]f32` 与 16B 对齐调试断言。
- [ ] 在 `runtime/vm/predecode.zig` / `predecode-regtypes.zig` 计算 `vreg_stride`、向量形参掩码与 `vreg_map`（静态校验 `v_idx < 255`）。
- [ ] 改造 `runtime/vm/call-frames.zig` 实现 `vreg_stride > 0` 时的向量形参拷入与 `vreg_sp` 回退。
- [ ] 改造 `runtime/vm/dispatch-scratch-vec.zig` 与 `dispatch-fast.zig`：热路径向量算子直读直写 `vregs[]`，`rt.vec_store` 降级为逃逸冷池并补齐水位回收；接入 `FASTCALL`；更新 `StencilCodeBuf` 支持 `Op.vec_op` 与 `Op.vec_field_get`。
- [ ] 适配 `tooling/tsfgc/dap/vm-inspector.zig` 与无栈协程快照挂起/恢复路径。
- [ ] 补齐 `vec_store` 热路径零分配断言测试与 3D 向量/骨骼/射线/Boids 复测。

## 4. 验收门禁与回退边界

- [ ] `vec3d-trs-skinning`、`game-aabb-raycast`、`game-ecs-boids` 全程 `self.rt.vec_store` 热路径分配计数 **`= 0`**。
- [ ] Debug/Test 下 `&vregs[v_base + v_idx]` 16 字节对齐断言与 `v_idx < 255` 静态校验零触发。
- [ ] `DISPATCH_TABLE*.run` 仍稳守 `<= 32,768 B`（目标保留充裕余量供后续阶段使用）。
- [ ] `runtime` 单测、`tsfgc` 单测（含 DAP 向量检视与无栈协程用例）、`200/200` AOT-vs-VM 差分、`500` 轮 `--gc-stress` 零伪指针误扫全量通过。
- [ ] `vec3d-trs-skinning` 达成纯解释 `9–12 ms`、`--stencil` `4.5–6.0 ms`；`vm-fast` GM22 `12.5–14.0 ms`。
- [ ] 涉及逃逸的边界若出现异常可先退回逃逸物化路径定位；`rt.vec_store` 仅作冷路径保留，确保外部 C-ABI 零回归。
