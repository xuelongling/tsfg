<!-- SPDX-License-Identifier: MIT -->

# tsfg Windows x64 SDK 文档中心

欢迎使用 **tsfg（TypeScript for Games）Windows x64 Binary SDK**。本套文档面向使用 tsfg 编写游戏逻辑、构建原生 AOT 二进制以及在 C/C++/Zig 宿主中嵌入 tsfg 运行时的开发者。

## 文档导航

| 文档 | 内容摘要 |
| --- | --- |
| [快速开始](getting-started.md) | 目录结构、5 分钟运行第一个 TypeScript 脚本、编译原生 `.exe`/`.dll` 及 C 宿主程序 |
| [语言与类型指南](language-guide.md) | 定宽数值类型、数组与 `Span`/`ReadSpan` 借用、`string`/`StringView`、泛型、ECS/GPU 标记及语言边界 |
| [命令行与项目构建](cli-and-project.md) | `tsfgc` 全部子命令、`tsfg.project.json` 配置、`.tpkg` 包构建与离线复用、LSP/DAP/热重载及 `tsfg-runtime.exe` 用法 |
| [C/C++ 嵌入与 ABI 参考](embedding-c-abi.md) | 静态库与动态库链接指南、`include/tsfg_runtime.h` 完整 C-ABI 接口参考与 GC 阴影栈规则 |
| [GPU 计算、部署与校验](gpu-and-deployment.md) | Vulkan 1.3 硬件加速与内置 Lavapipe 软件回退、产品精简分发清单、环境变量参考与 Ed25519 完整性验签 |

## 自带示例

- `../examples/hello/hello.ts` — 可同时用于字节码解释执行与原生 AOT 编译的 TypeScript 示例
- `../examples/c-host/main.c` — 通过 `include/tsfg_runtime.h` 调用 tsfg 运行时的 C 宿主示例
