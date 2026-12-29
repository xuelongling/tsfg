<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — ECS v3, Value-Plane Type Closure & `tsfgc test`

- **状态**：Completed (`swarm/w2-verify`)
- **交付提交**：
  - `w2-ecs-v3` (`runtime/ecs/**`): `3b5049574d8a2f6c9fc7ab6cdb1f4b77d0d714aa`
  - `w2-cli-test` (`tooling/tsfgc/{bindgen*,cmd-test*,pkg-tmeta-policy}`): `6cafbcba90fac4303ddc48387eb29bb1226c4703`, `3aecd4b43af20a4034bce59501f841cd466e1196`
  - `w2-val-compiler` (`compiler/core-ir/**`): `6473d3d2d5100ae6f18890aee90fb57a651d4a5c`, `f051bf25b3d3f730309b1d6f19c2965d2251d8c3`

## 已完成交付清单

1. **ECS v3 拓扑与事件驱动引擎**（`runtime/ecs/{fixed-blob-storage,lookup-api,relations-hierarchy,event-bus,stage-scheduler,prefab-loader}.zig` + `compiler/core-ir/unified/ecs-v3-lower.{h,cpp}`）：
   - [x] `Lookup<Read<T>>` / `Lookup<Write<T>>` 与并行 Wave 冲突矩阵（`r10-ecs-access-conflict`）、过期代次句柄保护（`r01-t-invalid-handle`）与借用冲突陷阱（`r01-t-borrow-conflict`）
   - [x] `Pair<Rel, Target>`（`ChildOf` / `PrefabOf`）64 位复合键、`@hierarchy_propagate(ChildOf)` 层级深度分桶、环检测与级联销毁
   - [x] 双缓冲值平面事件总线（`EventWriter<E>` / `EventReader<E>`）、确定性归并键与 `@on_add` / `@on_remove` 观察者
   - [x] 全局单例资源（`Res<T>` / `ResMut<T>`）、`@stage`（`Stage.PreUpdate..ExportRender`）拓扑排序与环检测（`r10-system-cycle`）
   - [x] 离线 `.tprefab`（`TPREFAB1` 112B 头 + SHA-256 校验）16B 对齐 SoA 模板直装管线
2. **值平面类型闭环 & C/C++ Bindgen**（`compiler/core-ir/unified/{value-types-layout,value-types-lower,schema-codec-json,schema-codec-lower}.{h,cpp}` + `tooling/tsfgc/bindgen-{parser,c,cpp}.zig`）：
   - [x] `FixedArray<T, N>`（`1 <= N <= 65536`；展开叶子 `<= 32` 标量列、`> 32` 映射第 12 类 `ComponentFieldKind.fixed_blob = 11`，支持 `.tmeta` `byteSize`/`alignBytes` 迁移拓宽与缩容拒绝）
   - [x] 无装箱 `@value` 标签联合（独立 `discriminant` `u8`/`u16` 列 + `fixed_blob` payload，忽略未激活 padding 的确定性比较与 C11/C++ 头文件生成）
   - [x] 零反射静态单态化 `JsonCodec.decode<T>`（含精确 `errorOffset` 与溢出拒绝）、`BinaryCodec.encode<T>` / `decode<T>`（小端序往返）
   - [x] `Uint8ArrayView` / `Int32ArrayView` / `Float32ArrayView` 兼容层与越界陷阱（`r01-t-bounds`）
   - [x] `bindgen*.zig` 拆分为 4 个 `<= 1,000` LOC 模块，发射 `std::array<T, N>` / `T field[N]` 与无装箱标签联合静态布局断言
3. **`tsfgc test` 确定性测试框架**（`tooling/tsfgc/{cmd-test,cmd-test-fuzz}.zig`）：
   - [x] 支持 `--dual-tier`、`--seed`、`--runs`/`--fuzz-runs`、`--filter`、`--json`
   - [x] 支持 `@test`、`@test_dual_tier`、`@max_fuel`、`@max_alloc_bytes`、`@property_test`（`SplitMix64` 确定性生成与二分/差分最小反例收缩）

## 验收结果
- `runtime`: `zig build test --summary all` `17/17` steps, `1,487/1,487` passed (`0` leaks)
- `tooling/tsfgc`: `zig build test --summary all` `60/60` passed (`0` leaks) + `tsfgc.exe test` / `tsfgc.exe bindgen` 端到端通过
- `compiler/core-ir`: `run-w2-audit.mjs` `23/23` passed (`globalMaxOp = 176 <= 195`, `IPO_HITS = 0`, `FMA_HITS = 0`), BinHIR v2.0 `FixedArray` `Bag` (`VM === AOT === 101`, OOB `r01-t-bounds`, `.tmeta` `stride=272/align=16` `schema-migrate.zig` 实测迁移通过) 及 Wave 1 协程回归零退化
- 19 个新增追踪文件全部登记至 `eng/build-inputs.json`（Schema `"3"`, RFC 8785 JCS + `\n`, 444 entries）并通过治理与卫生门禁
