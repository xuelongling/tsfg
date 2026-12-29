<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — Rollback Netcode, Deterministic Math & UGC Compartments

- **状态**：Completed (`swarm/w3-verify`)
- **交付提交**：
  - `w3-rollback-net` (`runtime/ecs/{world-snapshot-cow,net-delta-codec}.zig`): `126ce846b6fa88fb5e1855c5aa10f32c49a9d0da`
  - `w3-compartment` (`runtime/c-abi/{compartment,compartment-abi}.zig`, `runtime/bytecode/verifier.zig`, `include/tsfg_runtime.h`): `c8283108a212984ed8f175a2051cfad0ca045210`, `8f1548495a90e4d8095cec9bfa209c395efb6453`
  - `w3-det-math` (`runtime/core/{det-math,fixed-point,prng}.zig`, `compiler/core-ir/unified/rollback-verify.{h,cpp}`): `0603264311604b67138e063afdc19b4eb03db663`

## 已完成交付清单

1. **微秒级增量世界快照与回滚**（`runtime/ecs/world-snapshot-cow.zig` + `compiler/core-ir/unified/rollback-verify.{h,cpp}`）：
   - [x] 4,096 实体/页（48 KB，`CompactEntityRecord` 12 B）引用计数写时复制目录 `PagedEntityDirectory`
   - [x] `SnapshotRing`（默认 64 帧）+ `DynamicArchetype.super_slabs` 写前 16B 对齐独立缓冲分离（零悬垂别名、零重复释放）
   - [x] `snapshot(tick)`、`restore(tick)`（脏块借用校验、`100k` 实体 5% 脏块 `ReleaseFast` 快照 `318 ns < 2 us`、单帧回滚 `4.21 us < 50 us`）、`captureRollbackToken()` / `rollbackToToken()` 与规范化 `worldStateHash(): u64`
   - [x] `@rollback_safe` 编译期传递闭包护栏（禁止直接/间接读写可变模块全局变量与非回滚 `extern:` 调用，违者报 `r10-rollback-global-mutation`）
2. **跨平台逐位确定性数学、定点数、流式 PRNG 与位级增量网码**（`runtime/core/{det-math,fixed-point,prng}.zig` + `runtime/ecs/net-delta-codec.zig`）：
   - [x] 纯软件 `@setFloatMode(.strict)` 零 `libm` 零 FMA 超越函数（`detSinF32/F64`、`detCosF32/F64`、`detSinCosF32`、`detAtan2F32/F64`、`detAcosF32`、`detExpF32`、`detLog2F32`，`f32 < 2 ULP`、`f64 < 4 ULP`、`VM === AOT` 64 位逐位一致）
   - [x] 定点数 `fx32`（Q16.16）、`fx64`（Q32.32）、`Vec2fx`（8 B）、`Vec3fx`（12 B）、`fxMul`/`fxDiv`（除零陷阱 `r01-t-divide-zero` 双层一致）/`fxSqrt`/`fxSin`/`fxCos`
   - [x] 16 B 值平面 PRNG：`Pcg32` 与 `Xoroshiro128Plus`
   - [x] `@net_sync` / `@net_bits(1..64)` / `@net_quantize(min, max, step)` `.tmeta` 元数据发射与 `encodeDynamicColumnDelta` / `decodeDynamicColumnDelta` 位流往返验证通过
3. **多租户 UGC / Mod 能力隔离舱（`TsfgCompartment`）**（`runtime/c-abi/{compartment,compartment-abi}.zig`）：
   - [x] 每隔离舱独立 `R06Runtime` / `GenGc`、`max_heap_bytes`（`TRAP_OOM = 12`）、`frame_fuel_limit`（`TRAP_FUEL = 1`）、`max_call_depth`（`TRAP_DEPTH = 2`）、禁止跨舱裸 GC 指针与 `O(1)` 整堆销毁（18 个 `tsfg_compartment_*` PE 导出符号及 `FastAotHeader` 280 B / `TsfgHostApi` 102 槽 824 B 零偏移验证通过）
   - [x] ADR-0017 单舱瞬时熔断（跳过用户 `catch`/`finally`、丢弃待提交 `WaveCommandQueue`/`EventChannel`、联动 `SnapshotRing.rollbackToToken` 恢复精确 `worldStateHash()`）
   - [x] `TsfgCompartmentPolicy` 加载期与调用期白名单拦截（Spec §5.2）：`allowed_host_fns`（`required_capabilities`、`Op.host_call`、`Op.call_host`）与加载期 ECS 字节码操作（`verifyBytecodeEcsPolicy` 拒绝未授权 `Op.ecs_col_set`/`Op.vcol_*`/`Op.macro_soa_ecs` 写与零权限 `Op.ecs_col_get`/`Op.ecs_chunk_len`）及 `.tmeta` 系统级校验（`tsfg_compartment_verify_tmeta` / `tsfg_compartment_load_module_with_tmeta` 拦截未授权 `Write<T>`、`Lookup<Write<T>>` 与 `CommandBuffer`）统一报精确 `r05-verify-cap-denied`

## 验收结果
- `runtime`: `zig build test --summary all` `17/17` steps, `1,615/1,615` passed (`0` leaks); `tests/abi/scratch-arena.test.mjs` `2/2` passed
- `tooling/tsfgc`: `zig build test --summary all` `4/4` steps, `60/60` passed (`0` leaks)
- 跨模块集成（`test_w3_integrations.zig`）：`3/3` passed（`TsfgCompartment` + `SnapshotRing` 三类 Trap 回滚、真实 `.tbc` + `.tmeta` Spec §5.2 伤害统计插件只读放行/越权写与 `CommandBuffer.despawn` 加载期 `r05-verify-cap-denied` 拦截、真实 `.tmeta` `@net_*` <-> `net-delta-codec.zig` 位流往返）
- `DISPATCH_TABLE.run` L1i 体积：`181` handlers, `30,587 B <= 32,768 B`；`globalMaxOp = 180 <= 195`，`FMA_HITS = 0`，`IPO_HITS = 0`；`docs/benchmarks.md` Round 11 `9,798 B` SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e` 保持不变
- 7 个新 Zig 源文件已登记至 `runtime/build.zig`，全部 9 个新追踪文件已登记至 `eng/build-inputs.json`（Schema `"3"`, RFC 8785 JCS + `\n`, 453 entries）并通过 ECP/R00/Devtools 治理门禁
