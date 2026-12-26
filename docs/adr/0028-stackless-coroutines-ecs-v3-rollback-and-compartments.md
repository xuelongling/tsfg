---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# 帧驱动无栈协程、ECS v3、值平面闭环、确定性回滚数学与多租户隔离舱

Owner `@xuelongling` 于 2026-12-26 接受 [ECP 2026-0017](../proposals/2026-0017-p0-p1-coroutines-ecs-v3-compartments.md)（基线 `tcfg@7c4c3604a4fd74e5536399de1021462ec66498cf`，Go 前端 `d1019ecd3955e07a7079476cf9bb83328fbf2286`），固化五项长期架构决策：

1. **帧驱动无栈协程在 Core IR 层统一降维且零新增字节码操作码（`tsfg.r05-bytecode` 保持 `3.1.0`）**：
   - 采用标准 TypeScript 生成器语法（`function*` / `yield` / `yield*`）及纯值令牌（`YieldWait`、`CoroStep<Y, R>`、`Coroutine<Y, R, N>`），严禁引入 JS Promise 微任务队列或有栈 Fiber / 后台事件循环线程。
   - 在 `compiler/core-ir/unified/coro-lower.{h,cpp}` 执行五步扁平状态机归一化（ANF 扁平化 → 控制流与 `ACTION_CANCEL` 双路径 CFG → 跨挂起点活跃槽位着色与 `ownEnvLocal` 闭包环境整指针持久化 → `8B` 头 + `ref_slots[R]` + 对齐降序 `val_slots` 帧布局 → 同步步进函数 `__coro_step_<fn>`）。
   - 字节码后端 100% 复用既有操作码 `0..195`（形态 A `<= 15` 槽走 `OP_NEW_OBJ`，超限自动回退 `OP_NEW_OBJ_DYN` 避免 `CompactObj8` 4-bit 溢出；形态 B 走 `OP_ECS_COL_GET`/`OP_ECS_COL_SET`；状态分发采用平衡二分比较跳转树兼容无环验证器）；LLVM AOT 发射 `SwitchInst` 与分代写屏障协同。
   - 静态验证器强制执行 `r03-coro-borrow-across-yield`、`r03-coro-scratch-across-yield`、`r10-coro-ecs-escape`、`r03-coro-gpu-forbidden`、`r03-coro-value-ref-slot`、`r03-coro-recursive-delegate` 与 `r03-coro-map-iter-alloc`；运行期以 `STATE_RUNNING = 65532` 防自重入（`TSFG_TRAP_BORROW_CONFLICT`），以 `STATE_FAULTED = 65535` 拒绝二次恢复（`TSFG_TRAP_INVALID_HANDLE`），并保证 `yield*` 逆序 `finally` 取消与二补数回绕安全 `tickIfReady`。

2. **`.tmeta 1.4.0` 可选 `coroutines` 反射节与三档热重载跨帧无损恢复**：
   - 在 `tsfg.tmeta` `1.4.0` 新增可选 `coroutines` 反射节（`suspendPoints[]`: `stateId`、`anchorKey`、`liveSlots[]`、`coroLayoutHash`、`stepFnId`、`isValueCoroutine`、`stateCount`），存在时完整参与 RF-01 `reflectionDigest` 计算。
   - 帧末静默点支持 Tier 1（零搬移接管）、Tier 2（2-Phase OOM 安全原地迁槽/无损拓宽）与 Tier 3（开发期按策略重置或生产 `.tpak` fail-closed 回滚）。

3. **拓扑与事件驱动 ECS v3 及值平面类型闭环（`ComponentFieldKind.fixed_blob`）**：
   - 引入 `Lookup<Read/Write<T>>`（`4,096` 实体/页的 `12 B` `EntityRecord` 二级目录）、`Pair<Rel, Target>`（`ChildOf`/`PrefabOf` 深度分桶与级联销毁）、零分配双缓冲值平面事件总线（`EventWriter`/`EventReader`）、`@on_add`/`@on_remove` 观察者、`Res`/`ResMut`、`@stage` 拓扑阶段调度与 `.tprefab` 直装管线。
   - 引入 `FixedArray<T, N>`（`1 <= N <= 65536`；展开叶子 `<= 32` 平铺为标量列，超过 `32` 映射至第 12 类 `ComponentFieldKind.fixed_blob`）、无装箱 `@value` 标签联合（独立判别列 + `fixed_blob` 负载且相等比较忽略 padding）、编译期单态化 `JsonCodec`/`BinaryCodec`、受控 TypedArray 视图与 `tsfgc test` 双后端属性模糊测试。

4. **分页 CoW 回滚网码与跨平台零 FMA 确定性数学**：
   - 结合分页实体目录 `dir_cow_epoch` 与 Chunk 级 `last_changed_tick` 实现 `world.snapshot()` / `world.restore()` / `world.stateHash()`；`@rollback_safe` 隐含 `@no_gc` 且编译期禁止读写可变模块全局变量（`r10-rollback-global-mutation`）。
   - 提供纯软件零 FMA `runtime/core/det-math.zig`、Q16.16 `fx32` / Q32.32 `fx64` / `Vec2fx` / `Vec3fx`、值平面 PRNG（`Pcg32`、`Xoroshiro128Plus`）及 `@net_sync`/`@net_bits`/`@net_quantize` 位级增量包。

5. **多租户 UGC / Mod 能力隔离舱（`tsfg.abi 1.4.0` 增量兼容）**：
   - 在保持 `TSFG_RUNTIME_ABI_VERSION == 1` 与 `TSFG_HOST_API_ABI_VERSION == 1` 向后兼容的前提下，增量登记 `TsfgCompartmentHandle` 与 `struct_size` 版本化 `TsfgCompartmentPolicy`。
   - 每个隔离舱持有物理独立的 `GenGc`、独立每帧 Fuel 与调用深度配额，严禁跨舱传递受管堆裸引用，加载期静态拦截未授权宿主函数与 ECS 组件访问（`r05-verify-cap-denied`）；触发语义 Trap 时遵守 ADR-0017 跳过用户 `catch`/`finally`、丢弃线程局部未提交缓冲并在 `O(1)` 时间内整堆回收。

边界约束：配套在 `contracts/registry.json` 仅原子升级 `tsfg.tmeta` (`1.3.0 -> 1.4.0`)、`tsfg.hir` (`0.14.0 -> 0.15.0`) 与 `tsfg.abi` (`1.3.0 -> 1.4.0`)，`tsfg.r05-bytecode` 维持 `3.1.0` 且其余 8 个契约族与 `contracts/traps.json` 保持逐字节不变。
