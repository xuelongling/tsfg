<!-- SPDX-License-Identifier: MIT -->

# tsfg P0–P1 核心特性演进与帧驱动无栈协程工程方案

- **专项代号**：`2026-12-p0-p1-coroutines-ecs-v3`
- **治理提案**：[ECP 2026-0017](../../../proposals/2026-0017-p0-p1-coroutines-ecs-v3-compartments.md) / [ADR-0028](../../../adr/0028-stackless-coroutines-ecs-v3-rollback-and-compartments.md)
- **基线提交**：
  - `tcfg` (`dev`): `7c4c3604a4fd74e5536399de1021462ec66498cf`
  - `typescript` (`dev`): `d1019ecd3955e07a7079476cf9bb83328fbf2286`

## 1. 目标与架构红线

在不改变纯性能压榨与多宿主移植路线的前提下，补齐商业游戏玩法、确定性回滚联机与安全 UGC / Mod 生态所需的四大支柱：

1. **零后台事件循环、零隐式线程**：全部协程、定时器和事件队列均由宿主或 ECS 帧步进显式驱动。
2. **`VM === AOT` 逐位语义等价**：所有新特性统一在 Unified HIR / Core IR 归一化，共享求值顺序、Semantic Fuel、调用深度与首个 Trap 源码锚点。
3. **既有字节码与 Trap 零破坏**：`tsfg.r05-bytecode` 维持 `3.1.0`（操作码 `0..195` 零新增），`contracts/traps.json` 维持 `0..16`，零 `libLLVMipo` 依赖。
4. **编译期静态安全优先**：借用、暂存区纪元、效果闭包与 ECS 读写冲突均在编译期/加载期静态验证。
5. **RF-01 确定性反射摘要**：新增 `coroutines` 反射节与 `fixed_blob` 字段分类完整纳入 `.tmeta` 规范化投影。

## 2. 契约升级范围（仅 3 个契约族）

| 契约族 | 版本变更 | 变更摘要 |
|---|---|---|
| `tsfg.tmeta` | `1.3.0 -> 1.4.0` | 可选 `coroutines` 反射节（`suspendPoints[]`: `stateId`, `anchorKey`, `liveSlots[]`, `coroLayoutHash`, `stepFnId`, `isValueCoroutine`, `stateCount`）及 `fixed_blob` 字段分类 |
| `tsfg.hir` | `0.14.0 -> 0.15.0` | 协程（`function*`/`yield`/`yield*`/`@coroutine`）、`FixedArray<T, N>`、无装箱 `@value` 标签联合、`JsonCodec`/`BinaryCodec`/TypedArray 视图、ECS v3（`Lookup`/`Pair`/`EventWriter`/`EventReader`/`Res`/`ResMut`/`@stage`/`@on_add`/`@on_remove`/`@hierarchy_propagate`）、`@net_sync`/`@net_bits`/`@net_quantize`/`@rollback_safe`、`@test`/`@test_dual_tier`/`@max_fuel`/`@max_alloc_bytes`/`@property_test` |
| `tsfg.abi` | `1.3.0 -> 1.4.0` | 增量 `TsfgCompartmentHandle` / `TsfgCompartmentPolicy` 多租户隔离舱 ABI（`TsfgHostApi` 保持向后兼容） |

其余 9 个契约族（含 `tsfg.r05-bytecode 3.1.0`）保持逐字节不变。

## 3. 分阶段路线图

| 阶段 | 执行单 | 核心交付 |
|---|---|---|
| **Phase 0** | [phase-0-contracts-and-frontend.md](phases/phase-0-contracts-and-frontend.md) | `ECP 2026-0017`、`ADR-0028`、契约 `1.4.0`/`0.15.0`、`prelude` 双向一致、`unified-hir` 与 `TSFGHIR2` 解码、`pkg-tmeta-coroutines.zig` |
| **Phase 1** | [phase-1-stackless-coroutines.md](phases/phase-1-stackless-coroutines.md) | Core IR `coro-lower.{h,cpp}`、静态借用/效果验证、零新操作码 VM/AOT 双后端、`CompactObj8` 溢出回退、`ownEnvLocal` 持久化、`yield*` 逆序取消、三档 `.tmeta` 热重载恢复 |
| **Phase 2** | [phase-2-ecs-v3-and-value-plane.md](phases/phase-2-ecs-v3-and-value-plane.md) | `Lookup` / `Pair` / 层级深度传播 / 双缓冲事件 / 观察者 / `Res` / `@stage` / `.tprefab`、`FixedArray<T, N>` / `fixed_blob`、无装箱标签联合、`JsonCodec`/`BinaryCodec`/TypedArray、`tsfgc test` |
| **Phase 3** | [phase-3-rollback-math-and-compartments.md](phases/phase-3-rollback-math-and-compartments.md) | 4096 分页目录 + Chunk CoW 快照回滚、`@rollback_safe`、`det-math.zig`、`fx32`/`fx64`/`Pcg32`/`Xoroshiro128Plus`、`@net_sync`、`TsfgCompartment` 独立 `GenGc` 熔断隔离 |
