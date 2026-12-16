<!-- SPDX-License-Identifier: MIT -->

# Phase 3 执行单 — 全标量数组拆箱、字节码窥孔/微内联与分代 GC 紧凑化（`P6`–`P8`）

涉及仓库：`tcfg`（`feat/vm-perf-and-cross-bench`）
关联规格：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../../spec/vm-perf-and-cross-lang-bench.md) §3.2

## 1. 切片 `P6`：全标量数值数组紧凑拆箱 `ARRAY_PACKED_SCALAR`（VM + AOT 共同提速）

- [ ] **紧凑标量数组底层存储扩展（`runtime/core/array-ops.zig`）**：
  - 将现有 `ARRAY_FLAG_PACKED_U8` 推广为覆盖 `i8/u8/bool`（1 B）、`i16/u16/f16`（2 B）、`i32/u32/f32`（4 B）、`i64/u64/f64`（8 B）的紧凑连续字节缓冲布局（元素存于 8 B 对齐 `obj.bytes`，`obj.scalars.len == 0`、**`obj.edges.len == 0`**）；
  - 彻底消除数值数组每元素 24 B 装箱膨胀、读写 `TsfgVal` 解包开销、写屏障 `writeEdge` 开销及 GC 对数值数组的元素级边扫描。
- [ ] **VM 与 AOT 连续标量数组 / `Span<Scalar>` 直读写快路径**：
  - 在 Core IR 字节码/AOT 数组构造与索引路径中，对静态纯标量元素类型绑定紧凑元素宽度；
  - 在解释器热路径与 `Span<T>` / `ReadSpan<T>` 访问中直接按元素字节步长对齐读写 `scalars[dst]`（保留完整越界、`BorrowConflict` 与 `SpanExpired` trap 语义 100% 一致）。

## 2. 切片 `P7`：Core IR 字节码微叶函数内联、窥孔优化与确定性宏指令默认下沉

- [ ] **新建独立优化模块 `compiler/core-ir/unified/bytecode/bc-peephole-inline.{h,cpp}`**（同步注册 `compiler/core-ir/sources.json` 与 `eng/build-inputs.json`，保持 `bc-builder.cpp <= 1,060` LOC）：
  - **微小私有 `@no_gc` 叶函数内联**：对非导出、非 `@hot`/`@interpreted`、无闭包捕获分配、无异常块、非递归且节点数 $\le 16$ 的同模块辅助函数（如位读写、数学 clamp/lerp、积分步进），在字节码下沉前执行安全内联并保留源码调试行映射；
  - **字节码发射后 Peephole 优化**：折叠 `cmp + bool_not + cond_br` 为取反比较跳转、消除基本块内重复标量常量加载、消除写后即死的临时 `mov`；
  - **确定性算术/回边宏指令默认启用**：在常规 release 字节码生成中直接应用无须动态类型猜测的确定性算术与循环回边宏融合，减少 `.tbc` 指令数 25%–45%。

## 3. 切片 `P8`：`GenGc` 前置模块化拆解、单块变长对象布局与 Bump-Pointer 年轻代 Nursery

- [ ] **第一步（零语义变更拆解 `runtime/gen-gc.zig` `1,316 -> <= 650` LOC）**：
  - 拆出年轻代分配与疏散至 `runtime/gc/nursery.zig`、增量三色标记清扫至 `runtime/gc/major-mark.zig`、解释器/AOT StackMap 与线性阴影栈扫描至 `runtime/gc/stackmap-roots.zig`，`runtime/gen-gc.zig` 保留公开类型与门面导出；同步注册 `eng/build-inputs.json` 并先跑通全量 188+ 单测。
- [ ] **第二步（对象单块连续分配与纯数值类零 `edges` 瘦身）**：
  - 将 `GcObject` 头、`scalars`、`edges`、`bytes` 合并为单次对齐内存分配（消除每对象 3~4 次独立 `malloc`/`free`）；
  - 按 `RawTypeEntry` 精确分配 `refFields` 长度的 `edges`（纯标量类如 `Body`、`Vector3D`、`Circle` 的 `edges.len == 0`），压缩标量字段表示。
- [ ] **第三步（年轻代 Bump-Pointer Nursery Arena）**：
  - 为年轻代中小型对象引入 2 MiB 连续碰撞指针区，热路径分配降至常数级指针加法；Minor GC 将存活年轻代对象疏散至目标半区或晋升至老年代单块分配后 O(1) 重置 Nursery，完整保持移动年轻代物理地址迁移特性与严格 `max_heap_bytes` OOM 预算门禁。

## 4. Phase 3 验收门禁

1. [ ] Core IR CMake 重建、`runtime/` `zig build test`、`tooling/tsfgc/` `zig build test`、C-ABI / `bindgen` / 紧凑 `Array<u8>` 零拷贝 E2E 与 340+ 项 `VM === AOT` 全量差分测试 **100% 全绿**（含 70+ 轮移动 GC 压测与严格 OOM 配额测试）；
2. [ ] 复跑 22 项跨语言基准：`Sieve`、`Queens`、`FannkuchRedux`、`SpectralNorm`、`NBody`、`Storage`、`BinaryTrees`、`CD`、`Json`、`game-packet-codec`、`game-ecs-boids` 在 **VM 与 AOT 双基线**下均取得显著提速与峰值内存下降；
3. [ ] 全部生产源文件 `<= 1,100` LOC（彻底清零 `runtime/gen-gc.zig` 超 1,200 LOC 历史欠账），R00 仓库策略与 ECP 门禁 0 错误。
