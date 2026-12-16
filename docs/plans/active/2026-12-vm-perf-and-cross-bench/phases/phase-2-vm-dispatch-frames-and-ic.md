<!-- SPDX-License-Identifier: MIT -->

# Phase 2 执行单 — Zig 解释器核心分发、调用栈与内联缓存攻坚（`P4`–`P5`）

涉及仓库：`tcfg`（`feat/vm-perf-and-cross-bench`）
关联规格：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../../spec/vm-perf-and-cross-lang-bench.md) §3.1

## 1. 切片 `P4`：线程化直接分发、混合帧标量快路径、静态去 Tag 写与 Fuel 寄存器驻留

- [ ] **预解码静态寄存器类型表与哨兵流（`runtime/vm/predecode-regtypes.zig`、`predecode.zig`）**：
  - 新建 `runtime/vm/predecode-regtypes.zig`（确保 `predecode.zig <= 1,050` LOC）：基于函数参数签名与指令定宽目标类型，在加载期推导每个寄存器槽位的唯一静态 `ValTag`（多态汇合槽标记为动态），并在 `fused_stream` 尾部附加安全 `.ret` 哨兵以支撑无越界指针步进；
  - 统计每函数静态标量槽覆盖率供单测与剖析校验。
- [ ] **Zig Labeled `switch` 线程化分发 + `ReleaseSafe` 零越界检查快路径（`runtime/vm/dispatch-fast.zig`）**：
  - 将双层 `while` 循环改造为单层 `dispatch: switch (ip[0].op)`（全覆盖 `u8` `0..255` 分发表）+ 线性指令尾部 `ip += 1; continue :dispatch ip[0].op;`；
  - 移除每条指令的 `pc < blk_end` 检查，改为在块终结/跳转/回边/调用指令处按 `BlockMeta.phys_cost` 结算物理指令配额，超预算时精确回退 `execUnfusedFrom`。
- [ ] **打通混合帧（General Frame）标量内联快路径 + 静态槽免写 `tags[]`**：
  - 消除 `execFusedGeneralFrom` 每条标量指令外调 `execBaseOp` 的断崖：非引用寄存器（`!may_hold_ref.isSet(dst)`）的定宽标量算术、比较、常量与超级指令直接在线程化热循环内联执行；
  - 对唯一静态类型的标量槽位省去热路径 `tags[dst] = ...` 写入与 `readF64Scalar` 的 tag 分支，在冷路径（`toTypedVal`、`DebugHook`、异常/Trap 栈采集）从 `static_reg_tags` 精确还原。
- [ ] **`Fuel` 寄存器驻留与 `enable_fuel_metering` 开关（`runtime/vm/types.zig`、`dispatch-fast.zig`）**：
  - 将 `self.fuel` 提升至热循环局部寄存器 `fuel_rem`，仅在子调用、safepoint、退栈或 trap 时做一次差值回写；
  - 在 `RequestLimits` 增加 `enable_fuel_metering: bool = true`（默认开启；显式关闭时激活 `tsfg-vm-nofuel` 零计量开销路径）。

## 2. 切片 `P5`：非递归显式 `VmCallFrame` 调用栈、重叠寄存器窗口与真实生效的调用点 IC

- [ ] **显式非递归调用栈与重叠寄存器窗口（新建 `runtime/vm/call-frames.zig`，瘦身 `interpreter.zig <= 950` LOC）**：
  - 在 `VmInstance` 内维护预分配连续 `VmCallFrame` 栈，同模块 VM $\rightarrow$ VM 调用直接在解释器主循环内压栈切换 `(func, ip, scalars, refs, tags)`，彻底消除宿主 C 栈递归与每帧 3 个 `defer` 开销；
  - 对顶部连续临时实参区间启用重叠寄存器窗口（Callee `[0 .. param_count)` 原地衔接 Caller 实参槽），省去 VM 内部调用的三平面 `@memcpy`；
  - 预解码绑定 `cell_idx`，仅当目标槽位处于 `tier == .native` 时才物化 `TypedVal` 跨越 `HotDispatchHook`，消除纯字节码调用在挂载热更钩子时的无效参数打包。
- [ ] **修复并升级字段与多态方法调用点内联缓存（`runtime/vm/dispatch-objects.zig`、`call-frames.zig`）**：
  - 移除 `field_get` / `field_set` 中“算完 `effectiveCodeVersion` + `field_caches.lookup` 却丢弃返回值”的负向开销；对固定布局类字段直走静态偏移读写；
  - 为 `call_vtable` / 多态 `call_method` 建立按函数内独立 IC 槽索引的 `{ expected_type_id, code_version_epoch, resolved_fn_idx }` 单态快路径，命中时一次 64 位比较直入 `VmCallFrame` 压栈。
- [ ] **同步构建输入集**：将新增的 `runtime/vm/predecode-regtypes.zig` 与 `runtime/vm/call-frames.zig` 按规范顺序登记至 `eng/build-inputs.json`。

## 3. Phase 2 验收门禁

1. [ ] `runtime/` `zig build test` 全绿（新增静态去 Tag + 70 轮移动 GC 混合栈校验、128 层深递归与异常跨帧展开、物理预算 `1..65` 精确回退、多态 IC 热更失效单测）；
2. [ ] `tooling/tsfgc/` `zig build test` 及 340+ 项 `VM === AOT` 全量差分验收 **0 差异**；
3. [ ] 复跑 Phase 1 22 项基准套件：`Mandelbrot`、`Permute`、`Towers`、`List`、`Richards`、`DeltaBlue`、`Bounce` 在规范档 `tsfg-vm-norm` 下相对 Phase 1 基线获得显著可验证提速（目标 `2.5x–4.5x`），并使用 `perf stat` 验证分支误预测率与指令数下降；
4. [ ] 所有触及生产文件严格 `<= 1,100` LOC，R00 仓库与 ECP 策略门禁 0 错误。
