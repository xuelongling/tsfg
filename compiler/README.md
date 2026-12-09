<!-- SPDX-License-Identifier: MIT -->

# Compiler responsibility area

R00 defines the boundary but intentionally ships no compiler implementation; the unified compiler pipeline documented below was added in subsequent milestones.

本目录承载 tsfg 编译器驱动、标准库类型前置声明、ABI/绑定生成，以及基于 C++/MLIR 的统一 Core IR 中后端（`tsfg-core-ir`）。

## 编译数据流（统一生产链路）

```text
.ts / .d.ts 源码
  │
  ▼  typescript/tsc/cmd/tsfg-frontend (--tsfg-hir-v1)
tsfg HIR JSON
  │
  ▼  compiler/ts-driver.mjs  ──►  compiler/core-ir/ (tsfg-core-ir.exe --tsfg-unified-v1)
  ├──► unified-verify.{h,cpp}      (Core IR 静态语义、借用与逃逸校验)
  ├──► unified-bytecode.{h,cpp}    ──► .tbc 类型化字节码 (由 runtime/tsfg-vm.zig 执行)
  ├──► unified-mlir-aot.{h,cpp}    ──► MLIR → LLVM IR → 原生对象/补丁库 (由 tsfg-aot-driver.mjs 链接 tsfg_runtime)
  └──► unified-spirv.{h,cpp}       ──► GPU Kernel SPIR-V 模块
```

## 核心入口索引

| 路径 | 职责 |
| :--- | :--- |
| `ts-driver.mjs` | 统一前端到 Core IR 驱动：调用 `tsfg-frontend --tsfg-hir-v1` 与 `tsfg-core-ir --tsfg-unified-v1` |
| `tsfg-aot-driver.mjs` | 统一 AOT 编译与链接驱动：生成入口胶水、调用 LLD/Zig 链接 `tsfg_runtime`（Windows / Linux 交叉目标） |
| `tsfg-paths.mjs` | 解析本机编译器工具与二进制产物路径（`tsfg-frontend`、`tsfg-core-ir`、`tsfg-vm`、`tsfg_runtime`） |
| `tsfg-identity.mjs` / `tsfg-dialect.mjs` | 编译身份摘要与 tsfg dialect 辅助描述 |
| `abi.mjs` / `bindgen.mjs` | `.tsfgabi` 布局校验、Zig/TypeScript 双向绑定生成 |
| `ecs-query-compiler.mjs` / `gpu-kernel-compiler.mjs` | ECS Query 元数据与显式 GPU Kernel 编译支持 |
| `stdlib/tsfg-prelude.d.ts` / `stdlib/tsfg-prelude.mjs` | tsfg 语言内置类型与标准库声明 |
| `core-ir/unified-pipeline.{h,cpp}` | C++/MLIR 统一中端总入口（`--tsfg-unified-v1`） |
| `core-ir/unified-hir.{h,cpp}` | HIR JSON 反序列化与规范化结构 |
| `core-ir/unified-verify.{h,cpp}` | 统一 IR 验证器（类型、CFG、Span 借用与逃逸） |
| `core-ir/unified-bytecode.{h,cpp}` | Core IR → `.tbc` 寄存器字节码与常量/异常/根图编码 |
| `core-ir/unified-mlir-aot.{h,cpp}` | Core IR → MLIR/LLVM IR → 原生目标码发射（对接 `tsfg_rt_*` C-ABI） |
| `core-ir/unified-spirv.{h,cpp}` | 显式 GPU Kernel → SPIR-V 发射 |
| `core-ir/CMakeLists.txt` / `core-ir/sources.json` | `tsfg-core-ir.exe` CMake 构建与源文件清单 |

## 模块边界与禁令

- **单一语义中枢**：字节码与 AOT 均从 `core-ir/unified-*` 降低，禁止在驱动或下游旁路实现第二套语言语义或 JS 回退。
- **跨层隔离**：编译器与运行时、工具链之间通过 `contracts/` 注册的版本化格式（`.tbc`、`.tmeta`、`.tsfgabi`、`tsfg_rt_*` C-ABI）通信，禁止直接耦合 `runtime/` 内部数据结构。
- **演进治理**：当前目录中尚未清理的 R03 历史切片文件与超大单体文件拆分方案见 [`../docs/plans/active/2026-12-codebase-governance/plan.md`](../docs/plans/active/2026-12-codebase-governance/plan.md)（Phase 1.2 与 Phase 3.2/3.4）。
