<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — ECS v3, Value-Plane Type Closure & `tsfgc test`

- **状态**：Planned（依赖 Phase 0 完成）

## 目标交付清单

1. **ECS v3 拓扑与事件驱动引擎**：
   - `Lookup<Read<T>>` / `Lookup<Write<T>>` 与并行 Wave 冲突矩阵、12B `EntityRecord` 4096/页二级目录
   - `Pair<Rel, Target>`（`ChildOf` / `PrefabOf`）64 位复合键、`@hierarchy_propagate(ChildOf)` 层级深度分桶与级联销毁
   - 双缓冲值平面事件总线（`EventWriter<E>` / `EventReader<E>`）、确定性归并键与 `@on_add` / `@on_remove` 观察者
   - 全局单例资源（`Res<T>` / `ResMut<T>`）、`@stage`（`Stage.PreUpdate..ExportRender`）拓扑排序与环检测（`r10-system-cycle`）
   - 离线 `.tprefab` 16B 对齐 SoA 模板直装管线
2. **值平面类型闭环**：
   - `FixedArray<T, N>`（`1 <= N <= 65536`；展开叶子 `<= 32` 标量列、`> 32` 映射第 12 类 `ComponentFieldKind.fixed_blob`）
   - 无装箱 `@value` 标签联合（独立 `discriminant` 列 + `fixed_blob` payload，忽略未激活 padding 的确定性 `===` 与哈希）
   - 零反射静态单态化 `JsonCodec.decode<T>`、`BinaryCodec.encode<T>` / `decode<T>`
   - `Uint8ArrayView` / `Int32ArrayView` / `Float32ArrayView` 兼容层
3. **`tsfgc test` 确定性测试框架**：
   - 支持 `--dual-tier`、`--seed`、`--fuzz-runs`、`--filter`、`--json`
   - 支持 `@test`、`@test_dual_tier`、`@max_fuel`、`@max_alloc_bytes`、`@property_test`（含确定性收缩反例复跑）
