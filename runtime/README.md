<!-- SPDX-License-Identifier: MIT -->

# Runtime responsibility area

R00 defines the boundary but intentionally ships no runtime implementation; the Zig runtime, VM, GC, hot-reload, ECS, and GPU implementation documented below was added in subsequent milestones.

本目录承载 tsfg 的 Zig 运行时、字节码验证器与加载期预解码解释器、分代追踪 GC、函数级热更新、ECS/JobSystem 调度器与 Vulkan GPU Compute v2 执行宿主。全目录由 `build.zig` 统一构建与测试，仅暴露唯一 `tsfg_rt_*` / `tsfg_ecs_*` C-ABI，发布运行时严禁依赖 TypeScript 前端、MLIR 或 LLVM。

## 执行与共享原语架构

```text
.tbc 字节码 ──► bytecode/ (解码与加载前验证) ──► vm/ (预解码 + 11 类超级指令解释器) ──┐
                                                                                        ├──► core/ (VM === AOT 共享原语: 数值/字符串/容器/Vec/ByteCodec)
AOT 原生对象 / 补丁 DLL ──► hot-reload/ (FunctionCell 热更) ──► c-abi/ (ABI v1 引擎/ECS) ──┘     ├── gen-gc.zig (分代移动 GC + Handle<T>)
                                                                                                 ├── ecs/ (Archetype + 过滤器 + CommandBuffer + 双 ISA 分派)
                                                                                                 └── gpu/ (Vulkan 1.3 3D/Shared/Atomics + ECS↔Vulkan 桥接)
```

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `build.zig` | Zig 0.16 统一构建图：声明 `tsfg_runtime`（`.lib`/`.a`/`.dll`/`.so`）、`tsfg-runtime`、`tsfg-vm`（支持 `--release=safe`、`-Dflat=true`、Linux 交叉编译）与 `zig build test` |
| `core/` | VM 与 AOT 共享标准库唯一真源（由 `tsfg-core-runtime.zig` 导出、`tsfg-core-runtime-test.zig` 测试）：`values.zig`（含受纪元保护的值平面 `ValueArena` / `ScratchSpan`）、`numeric-ops.zig`、`string-ops.zig`、`array-ops.zig`、`collection-ops.zig`、`vec-math.zig`（E2 固定布局 `Vec2f..Mat4f` 25 项严格 IEEE-754 零 FMA 运算）、`binary-codec.zig`（E2 显式 LE/BE 零分配 `ByteReader`/`ByteWriter` 与 `ReadScratchSpan` 拷贝） |
| `c-abi/` | 统一 C-ABI 宿主引擎（由 `tsfg-runtime.zig` / `tsfg-runtime-cli.zig` 暴露）：`engine.zig`、`collections.zig`、`vec-binary-abi.zig`（E1/E2 纪元句柄暂存区、`Vec` 运算与 `ByteReader`/`ByteWriter` 导出）、`ecs-abi.zig`（E5 动态 ECS 世界、`change_tick`、SHA-256 摘要与多线程 `WaveCommandQueue` `tsfg_ecs_*` 导出）、`tests.zig` |
| `bytecode/` | `.tbc` 编码与加载前静态验证器：`encoder.zig`、`verifier.zig`（校验核心与 E1/E2 操作码 `160..171` 并拒绝磁盘非法内部超级指令 `200..212`；由 `tsfg-bytecode.zig` / `validator-cli.zig` 暴露） |
| `vm/` | 加载期预解码寄存器字节码解释器（由 `tsfg-vm.zig` / `tsfg-vm-cli.zig` 暴露、`tsfg-vm-test.zig` 测试）：`types.zig`、`interpreter.zig`、`predecode.zig`（16 字节对齐热 `PredecodedInst` 流与冷源映射旁表）、`superinstructions.zig`（分支目标感知、活性证明的 11 类超级指令融合规划器）、`dispatch-super.zig`（超级指令执行引擎，严守 IEEE-754、燃料与首个 Trap）、`dispatch-scratch-vec.zig`（E1/E2 操作码 `160..171` 分发）、`dispatch-numeric.zig`、`dispatch-objects.zig`、`dispatch-collections.zig`、`patch-manager.zig`、`eval-bridge.zig` |
| `hot-reload/` | `FunctionCell` 三阶段热更新与回收（由 `hot-reload.zig` / `hot-reload-cli.zig` 暴露）：`types.zig`、`cross-tier.zig`、`publish-cell.zig`、`dll-lifecycle.zig`、`reclaim.zig`、`schema-migrate.zig`、`manager.zig`、`tests-core.zig`、`tests-regressions.zig` |
| `ecs/` | 数据导向存储与并行调度（由 `ecs-jobs.zig` / `ecs-cli.zig` 暴露）：`archetype-storage.zig`（SoA + AoS 双层列与每列 `last_changed_tick`）、`query-filters.zig`（E5 `With`/`Without`/`Changed` 掩码与 Chunk 级脏版本过滤）、`command-buffer.zig`（E5 每 Worker 无锁分段与 `(system_idx, chunk_id, row_idx, local_seq)` 确定性波次重放）、`isa-dispatch.zig`（E3 CPUID AVX2 + OS XGETBV YMM 检测、`<sym>_avx2`/`<sym>_v2` 符号分派与 `TSFG_FORCE_ISA=x86-64-v2` 回退）、`tweak-tx.zig`（双层列原子热调事务）、`serve-rpc.zig`（`--serve` JSON-RPC 宿主扩展）、`query-engine.zig`、`work-stealing-pool.zig`（每 Worker 独立 `ValueArena` 与 `CancelToken`）、`legacy-world.zig`、`tests.zig`、`tests-e5.zig` |
| `gpu/` | Vulkan 1.3 GPU Compute v2 后端（由 `vulkan-gpu.zig` / `gpu-cli.zig` 暴露）：`types.zig`、`vk-loader.zig`、`pipeline.zig`、`compute-dispatch.zig`、`shared-atomics.zig`（E6 3D 工作组校验、SPIR-V v2 特性核检与多 Pass `VkBufferMemoryBarrier` 提交）、`ecs-gpu-bridge.zig`（E6 `DynamicEcsWorld` SoA 列到多 Pass Vulkan Compute 的零胶水批量上传与零部分写入回滚回写事务）、`tests.zig` |
| `gen-gc.zig` / `aot-loader.zig` / `abi.zig` / `abi-export.zig` / `tsfg-platform.zig` / `tsfg-profiler.zig` / `identity.zig` / `protocols.zig` | 增量分代移动 GC、动态补丁加载器、C-ABI 布局断言、跨平台原语（含 CPUID/XGETBV 探测）与 Chrome Trace 性能采样器 |

## 模块边界与禁令

- **VM/AOT 共享真源**：`Array`、`String`、`Map`/`Set`、`Number`/`Math`、`Vec2f..Mat4f` 与 `ByteReader`/`ByteWriter` 语义统一在 `core/` 实现，严禁在 `vm/` 与 `c-abi/` 各自维护重复算法。
- **双内存平面隔离**：值平面（固定布局值类型、组件、`ValueArena`/`ScratchSpan`、`Vec2f..Mat4f`、`ByteReader`/`ByteWriter`、`StringView`）零 GC、零装箱；引用平面对象经 `Handle<T>` 或已注册 `TsfgAotShadowFrame` 跨界，禁止向 Zig 暴露未注册受管裸指针。
- **验证前置、单 ABI 与单向复用铁律**：`eval_bytecode` 执行前必须通过 `bytecode/verifier.zig` 验证；受管异常不跨越 `tsfg_rt_*` C-ABI；构建控制面归属 `eng/`。开发期主控 CLI `tooling/tsfgc/` 可单向导入 `runtime/` 模块（`bytecode/`、`vm/`、`tsfg-profiler.zig`）以实现零子进程同进程执行与 DAP 调试，但 `runtime/build.zig` 的全部发布目标（`tsfg_runtime`、`tsfg-runtime`、`tsfg-vm`）**严禁**反向依赖 `tooling/tsfgc/`、`libtsfg_core_ir`、LLVM、MLIR 或 Go 运行时（[ADR-0023](../docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md)）。
