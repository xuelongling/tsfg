<!-- SPDX-License-Identifier: MIT -->

# Runtime responsibility area

R00 defines the boundary but intentionally ships no runtime implementation; the Zig runtime, VM, GC, hot-reload, ECS, and GPU implementation documented below was added in subsequent milestones.

本目录承载 tsfg 的 Zig 运行时、字节码验证器与解释器、分代追踪 GC、函数级热更新、ECS/JobSystem 调度器与 Vulkan GPU 执行宿主。全目录由 `build.zig` 统一构建与测试，仅暴露唯一 `tsfg_rt_*` C-ABI，发布运行时严禁依赖 TypeScript 前端、MLIR 或 LLVM。

## 执行与共享原语架构

```text
.tbc 字节码 ──► bytecode/ (解码与加载前验证) ──► vm/ (Zig 寄存器解释器) ──┐
                                                                           ├──► core/ (VM === AOT 共享标准库原语)
AOT 原生对象 / 补丁 DLL ──► hot-reload/ (FunctionCell 热更) ──► c-abi/  ──┘     ├── gen-gc.zig (分代 GC + Handle<T>)
                                                                                 ├── ecs/ (Archetype + Work-Stealing Jobs)
                                                                                 └── gpu/ (Vulkan 设备与计算调度)
```

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `build.zig` | Zig 0.16 统一构建图：声明 `tsfg_runtime`（`.lib`/`.a`/`.dll`/`.so`）、`tsfg-runtime`、`tsfg-vm`（支持 `--release=safe`、`-Dflat=true`、Linux 交叉编译）与 `zig build test` |
| `core/` | VM 与 AOT 共享标准库唯一真源：`values.zig`（含受纪元保护的值平面 `ValueArena` / `ScratchSpan`）、`numeric-ops.zig`、`string-ops.zig`、`array-ops.zig`、`collection-ops.zig`（由 `tsfg-core-runtime.zig` 导出） |
| `c-abi/` | 统一 `tsfg_rt_*` C-ABI 宿主引擎：`engine.zig`、`collections.zig`、`tests.zig`（由 `tsfg-runtime.zig` / `tsfg-runtime-cli.zig` 暴露） |
| `bytecode/` | `.tbc` 编码与加载前静态验证器：`encoder.zig`、`verifier.zig`（由 `tsfg-bytecode.zig` / `validator-cli.zig` 暴露） |
| `vm/` | 寄存器字节码解释器：`types.zig`、`interpreter.zig`、`dispatch-numeric.zig`、`dispatch-objects.zig`、`dispatch-collections.zig`、`patch-manager.zig`、`eval-bridge.zig`（由 `tsfg-vm.zig` / `tsfg-vm-cli.zig` 暴露） |
| `hot-reload/` | `FunctionCell` 三阶段热更新与回收：`types.zig`、`cross-tier.zig`、`publish-cell.zig`、`dll-lifecycle.zig`、`reclaim.zig`、`schema-migrate.zig`、`manager.zig`、`tests-{core,regressions}.zig`（由 `hot-reload.zig` / `hot-reload-cli.zig` 暴露） |
| `ecs/` | 数据导向存储与并行调度：`archetype-storage.zig`、`tweak-tx.zig`（双层列原子热调事务）、`serve-rpc.zig`（`--serve` JSON-RPC 宿主扩展）、`query-engine.zig`、`work-stealing-pool.zig`（每 Worker 独立 `ValueArena`）、`legacy-world.zig`、`tests.zig`（由 `ecs-jobs.zig` / `ecs-cli.zig` 暴露） |
| `gpu/` | Vulkan GPU 计算后端：`types.zig`、`vk-loader.zig`、`pipeline.zig`、`compute-dispatch.zig`、`tests.zig`（由 `vulkan-gpu.zig` / `gpu-cli.zig` 暴露） |
| `gen-gc.zig` / `aot-loader.zig` / `abi.zig` / `abi-export.zig` / `tsfg-platform.zig` / `tsfg-profiler.zig` / `identity.zig` / `protocols.zig` | 增量分代 GC、动态补丁加载器、C-ABI 布局断言、平台抽象与性能采样器 |

## 模块边界与禁令

- **VM/AOT 共享真源**：`Array`、`String`、`Map`/`Set`、`Number`/`Math` 语义统一在 `core/` 实现，严禁在 `vm/` 与 `c-abi/` 各自维护重复算法。
- **双内存平面隔离**：值平面（固定布局值类型、组件、`Span`、`StringView`）零 GC、零装箱；引用平面对象经 `Handle<T>` 跨界，禁止向 Zig 暴露受管裸指针。
- **验证前置与单 ABI**：`eval_bytecode` 执行前必须通过 `bytecode/verifier.zig` 验证；受管异常不跨越 `tsfg_rt_*` C-ABI；构建控制面归属 `eng/`。
