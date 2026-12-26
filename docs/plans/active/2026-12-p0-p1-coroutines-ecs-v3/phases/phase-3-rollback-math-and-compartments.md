<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — Rollback Netcode, Deterministic Math & UGC Compartments

- **状态**：Planned（依赖 Phase 0–2 基础设施）

## 目标交付清单

1. **微秒级增量世界快照与回滚**：
   - 4096 实体/页目录 `dir_cow_epoch` + `DynamicColumn` Chunk 级写时复制 `SnapshotRing`（默认 64 帧）
   - `world.snapshot()`、`world.restore(snapId)`（帧边界检查 `hasActiveBorrows() == false`）与规范化 `world.stateHash(): u64`
   - `@rollback_safe` 编译期静态护栏（隐含 `@no_gc`，禁写可变全局变量，违者报 `r10-rollback-global-mutation`）
2. **跨平台逐位确定性数学、定点数与流式 PRNG**：
   - `runtime/core/det-math.zig` 纯软件零 FMA 超越函数（`detSinF32/F64`、`detCosF32/F64`、`detSinCosF32`、`detAtan2F32/F64`、`detAcosF32`、`detExpF32`、`detLog2F32`）
   - 定点数 `fx32`（Q16.16）、`fx64`（Q32.32）、`Vec2fx`、`Vec3fx`、`fxMul`/`fxDiv`/`fxSqrt`
   - 可内联值结构 PRNG：`Pcg32`（16B）、`Xoroshiro128Plus`（16B）
   - `@net_sync` / `@net_bits` / `@net_quantize` 位级增量编解码器
3. **多租户 UGC / Mod 能力隔离舱（`TsfgCompartment`）**：
   - 每隔离舱独立 `GenGc` 实例、独立 `frame_fuel_limit` 与 `max_call_depth`，禁止跨舱裸 GC 指针，卸载/熔断 `O(1)` 整堆销毁
   - `TsfgCompartmentPolicy`（`allowed_host_fns`、`allowed_ecs_read`、`allowed_ecs_write`）加载期静态拦截（`r05-verify-cap-denied`）
   - ADR-0017 单舱瞬时熔断（不执行用户 `catch`/`finally`、丢弃线程局部 `CommandBuffer`/`EventWriter`、`FAULTED -> UNLOADED` 状态机）
