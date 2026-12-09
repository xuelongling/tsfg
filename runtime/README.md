<!-- SPDX-License-Identifier: MIT -->

# Runtime responsibility area

R00 defines the boundary but intentionally ships no runtime implementation; the Zig runtime, VM, GC, hot-reload, ECS, and GPU implementation documented below was added in subsequent milestones.

本目录承载 tsfg 的 Zig 运行时、字节码验证器与解释器、分代追踪 GC、函数级热更新、ECS/JobSystem 调度器以及 Vulkan GPU 执行宿主。发布运行时严禁依赖 TypeScript 前端、MLIR 或 LLVM。

## 执行与内存边界

```text
.tbc 字节码 ──► tsfg-bytecode.zig (加载前验证) ──► tsfg-vm.zig (Zig 寄存器解释器) ──┐
                                                                                     ├──► tsfg-runtime.zig / tsfg_rt_* C-ABI
AOT 原生对象 / 热更补丁 DLL ──────────────────────► hot-reload.zig (FunctionCell)  ──┘     ├── gen-gc.zig (引用平面分代 GC + Handle<T>)
                                                                                           ├── ecs-jobs.zig (Archetype 存储 + Work-Stealing Jobs)
                                                                                           └── vulkan-gpu.zig (GPU 设备与队列执行)
```

## 核心入口索引

| 路径 | 职责 |
| :--- | :--- |
| `tsfg-runtime.zig` / `tsfg-core-runtime.zig` | 统一 C-ABI（`tsfg_rt_*`）核心运行时入口，供 AOT 原生代码与嵌入式宿主链接（`tsfg_runtime.lib` / `.dll`） |
| `tsfg-runtime-cli.zig` | 运行时 CLI 宿主包装器（`tsfg-runtime.exe`） |
| `tsfg-vm.zig` / `tsfg-vm-cli.zig` | 类型化寄存器字节码解释器与独立执行入口（`tsfg-vm.exe`） |
| `tsfg-bytecode.zig` | `.tbc` 解码、类型/CFG/预算/根图加载前验证器 |
| `gen-gc.zig` | 增量分代追踪 GC、写屏障、影子根帧与 `Handle<T>` 代数校验 |
| `hot-reload.zig` / `hot-reload-cli.zig` | `FunctionCell` 函数级热更新（旧 native → bytecode → 新 native）、epoch 回收与模块状态迁移 |
| `ecs-jobs.zig` / `ecs-cli.zig` | Archetype/Chunk 连续列存储、Query 迭代、访问冲突图与工作窃取 JobSystem |
| `vulkan-gpu.zig` / `gpu-cli.zig` | 显式 GPU Kernel 加载、资源上传下载与设备调度 |
| `tsfg-platform.zig` / `tsfg-profiler.zig` | 平台抽象层（动态库加载、时间、内存）与运行时采样分析器 |
| `abi.zig` / `abi-export.zig` | 值平面固定布局与 C-ABI 布局断言 |

## 模块边界与禁令

- **双内存平面隔离**：值平面（固定布局值类型、组件、`Span`、`StringView`）零 GC、零装箱；引用平面（密封类、闭包环境、字符串）经 `Handle<T>` 跨界，禁止向 Zig 暴露受管裸指针。
- **验证前置**：`eval_bytecode` 与解释器执行前必须通过 `tsfg-bytecode.zig` 验证；受管异常不跨越 `tsfg_rt_*` C-ABI。
- **构建控制面**：跨仓 hermetic 构建控制面归属 `eng/`，运行时自身构建图与子目录分层（`build.zig`、`core/`、`vm/`、`gc/`、`hot_reload/`、`ecs/`、`gpu/`）按 [`../docs/plans/active/2026-12-codebase-governance/plan.md`](../docs/plans/active/2026-12-codebase-governance/plan.md) Phase 1.2–3.3 推进。
