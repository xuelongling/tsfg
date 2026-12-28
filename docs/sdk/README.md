<!-- SPDX-License-Identifier: MIT -->

# tsfg SDK 文档中心

欢迎使用 **tsfg（TypeScript for Games）Binary SDK**（覆盖 Windows x64 与 Linux x64 独立发行包，CPU 基线 `x86-64-v2`，支持纯值 `@system` SoA 内核 `AVX2` 零 FMA 自动多版本分派）。本套文档面向使用 tsfg 编写高性能游戏逻辑、构建原生 AOT 二进制与 Vulkan Compute 内核，以及在 C/C++/Zig 宿主中嵌入 tsfg 运行时的开发者。

## 文档导航

| 文档 | 内容摘要 |
| --- | --- |
| [快速开始](getting-started.md) | 零 Node.js 原生 SDK 目录结构、使用原生 `tsfgc init` 初始化工程、运行脚本与 `tsfgc bench` 基准测试、`tsfgc trace` 火焰图导出、编译原生 `.exe`/`.dll`、体验 10 万实体 `examples/flagship-swarm-sim/` 与 VS Code 扩展工作流（`tooling/vscode-tsfg/`） |
| [语言与类型指南](language-guide.md) | 定宽数值类型、数组与 `Span`/`ReadSpan` 借用、纪元保护暂存区（`withScratch`/`ScratchArena`/`ScratchSpan<T>`/`ReadScratchSpan<T>`）、SIMD 值平面数学（`Vec2f..Mat4f`）与显式端序零分配编解码（`ByteReader`/`ByteWriter`）、`string`/`StringView`、ECS 过滤器（`With`/`Without`/`Changed`）与确定性 `CommandBuffer`、GPU Compute v2（3D `@gpu_kernel`/`WorkgroupShared`/`gpuAtomic*`）、静态效果门禁及语言边界 |
| [命令行与项目构建](cli-and-project.md) | 原生 Zig 0.17.1 主控 CLI `tsfgc` 全部子命令（`init`/`check`/`build`/`run`/`aot`/`pkg`/`bench`/`trace`/`inspect`/`lsp`/`dap`/`service`/`audit`/`version`）、`tsfg.project.json`、`TSFG_FORCE_ISA=x86-64-v2`、VS Code 扩展（直连 `tsfgc lsp` / `tsfg-frontend --lsp`、效果 CodeLens、热更状态栏、`.tbc`/`.tmeta` 预览、`.tweak.json` 面板）与 `tsfg-runtime` 用法 |
| [C/C++ 嵌入与 ABI 参考](embedding-c-abi.md) | 静态库与动态库链接指南、`include/tsfg_runtime.h` 游戏宿主完整 C-ABI 参考（含 `TsfgArenaMark`/`TsfgScratchSpan`、值平面 `vec`/`byte` 导出、动态 ECS 与确定性 `CommandBuffer` `tsfg_ecs_*` 接口、`ABI v1` `TsfgHostApi` 尾部扩展稳定性）、GC 阴影栈规则，以及独立编译器嵌入头文件 `include/tsfg_core_ir.h` 说明 |
| [GPU 计算、部署与校验](gpu-and-deployment.md) | GPU Compute v2（3D 工作组、16 KiB `WorkgroupShared`、9 个 32 位整型原子算子、多 Pass ECS↔Vulkan 批量桥接）、Vulkan 1.3 硬件与内置 Lavapipe 软件回退、产品精简分发清单、环境变量参考、原生 `tsfgc audit`（零 Node.js、PE32+/ELF64 与 ISA 审计）及 Ed25519 完整性验签 |

## 自带示例与工具扩展

- `../examples/hello/hello.ts` — 单文件 TypeScript 示例，可同时用于字节码 VM 解释执行与原生 AOT 编译
- `../examples/c-host/main.c` — 通过 `include/tsfg_runtime.h` 嵌入 tsfg 运行时的最小 C 宿主示例
- `../examples/flagship-swarm-sim/` — 100,000 实体端到端群落物理与弹幕仿真实战工程，完整串联 `withScratch`/`ScratchSpan<u32>` 零 GC 空间哈希、`Vec2f` 转向积分、`ByteWriter`/`ByteReader` 快照指纹、ECS `With`/`Without`/`Changed` + 并行确定性 `CommandBuffer`、3D/共享内存/原子 `@gpu_kernel`、三阶段热更与 `.tweak.json` 热调，以及原生 C11 宿主 `host/host-main.c`
- `../tooling/vscode-tsfg/` — 零运行期 npm 依赖的 VS Code 扩展，提供持久双向 `tsfgc lsp`、函数效果与热更兼容性 CodeLens、热更五段耗时状态栏、`.tbc`/`.tmeta` 只读虚拟反汇编预览、`.tweak.json` 可视化调参面板与 `tsfgc dap` 调试集成
