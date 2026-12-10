<!-- SPDX-License-Identifier: MIT -->

# Compiler responsibility area

R00 defines the boundary but intentionally ships no compiler implementation; the unified compiler pipeline documented below was added in subsequent milestones.

本目录承载 tsfg 统一编译器驱动、标准库类型声明、ABI/绑定生成，以及基于 C++/MLIR 的统一 Core IR 中后端（`tsfg-core-ir`）。全目录生产文件均 ≤ 1,200 行，无历史 R03 切片残留。

## 编译数据流（统一生产链路）

```text
.ts / .d.ts 源码
  │
  ▼  typescript/tsc/cmd/tsfg-frontend (--tsfg-module-graph-v1 / --tsfg-hir-v1 / --tsfg-prelude-v1)
tsfg HIR JSON
  │
  ▼  compiler/ts-driver.mjs  ──►  compiler/core-ir/ (tsfg-core-ir.exe --tsfg-unified-v1)
  ├──► unified-verify.{h,cpp} + unified/{verify-scratch-vec,ecs-v2-verify}.{h,cpp}
  │                                (Core IR 静态语义、Scratch/Vec/Byte、ECS v2 与 GPU v2 校验)
  ├──► unified/bytecode/*.cpp      ──► .tbc 类型化字节码 (由 runtime/tsfg-vm.zig 预解码执行)
  ├──► unified/aot/*.cpp           ──► MLIR → LLVM IR (-O2 严格 IEEE-754 向量化 / 双 ISA) → 原生对象
  └──► unified-spirv.{h,cpp} + unified/spirv/spirv-shared-atomics.{h,cpp}
                                   ──► GPU Compute v2 SPIR-V 模块 (3D / WorkgroupShared / 整型原子)
```

## 模块索引

| 路径 | 职责 |
| :--- | :--- |
| `ts-driver.mjs` | 统一前端到 Core IR 驱动：通过 `--tsfg-module-graph-v1` 解析模块图，调用 `--tsfg-hir-v1` 与 `tsfg-core-ir --tsfg-unified-v1`，按 `runtime/**/*.zig` 传递时间戳驱动 `runtime/build.zig` |
| `tsfg-aot-driver.mjs` / `aot/` | 统一 AOT 驱动薄门面与深模块：`aot/driver.mjs`、`aot/c-entry-stub.mjs`、`aot/link-windows.mjs`、`aot/link-linux.mjs`（唯一对接 `tsfg_rt_*` C-ABI，调用 `runtime/build.zig --release=safe`） |
| `tsfg-paths.mjs` / `tsfg-identity.mjs` / `tsfg-dialect.mjs` / `identity.mjs` / `protocols.mjs` | 本机二进制与工具链路径解析（含锁定 `llvm-objdump`）、编译身份摘要、dialect 与协议常量 |
| `abi.mjs` / `bindgen.mjs` / `aot-backend.mjs` | `.tsfgabi` 布局校验、Zig/TypeScript 双向绑定生成与后端辅助 |
| `ecs-query-compiler.mjs` / `gpu-kernel-compiler.mjs` | ECS Query v2（含 `With`/`Without`/`Changed` 过滤器、冲突图与 `CommandBuffer` 元数据）及 GPU Compute v2 内核编译支持 |
| `stdlib/tsfg-prelude.d.ts` / `stdlib/tsfg-prelude.mjs` | 用户侧 tsfg 标准前奏声明（涵盖定宽标量、`Span`、`withScratch`/`ScratchSpan`、`Vec2f..Mat4f` 25 算子、`ByteReader`/`ByteWriter`、ECS v2 过滤器/`CommandBuffer` 与 GPU Compute v2；与 `tsfg-frontend --tsfg-prelude-v1` 由 AST 双向一致性测试锁定同步） |
| `core-ir/main.cpp` / `unified-pipeline.{h,cpp}` / `unified-hir.{h,cpp}` / `unified-verify.{h,cpp}` | `tsfg-core-ir` CLI、统一管线、HIR 反序列化与总校验入口 |
| `core-ir/unified/verify-scratch-vec.{h,cpp}` | E1/E2 共享操作码表、值平面 `Vec2f..Mat4f` LLVM DataLayout 布局映射，以及 `ScratchSpan` 定宽标量约束与非逃逸 HIR 校验 |
| `core-ir/unified/ecs-v2-verify.{h,cpp}` | E5 ECS v2 HIR 校验：`@value`/`@component` 构造零分配放行、`With`/`Without`/`Changed` 组件校验（`r10-component-nonvalue`）与 `CommandBuffer` 防逃逸检查（`r10-cmdbuf-escape`） |
| `core-ir/unified/aot/` | MLIR/LLVM AOT 后端深模块（由 `unified-mlir-aot.{h,cpp}` 编排）：`aot-dialect.h`、`aot-module-ctx.{h,cpp}`、`aot-bounds-elision.{h,cpp}`（广义非负起点边界消除，覆盖 `Span`/`ScratchSpan`/列切片）、`aot-loop-simd.{h,cpp}`（静态 `noalias` 元数据、严格 IEEE-754 零 FMA `-O2` 循环/向量化 Pass 管线与双 ISA 配置）、`aot-ecs-kernels.cpp`（纯值 `@system` SoA 内核降级与 `<sym>_v2`/`<sym>_avx2` 双入口发射）、`aot-vec-scratch.{h,cpp}`（E1 `withScratch` 异常安全回卷与 E2 `Vec`/`Byte` 降级）、`aot-shadow-frame.cpp`、`aot-control-exc.cpp`、`aot-expr-ops.cpp`、`aot-cast-arith.cpp`、`aot-array-ops.cpp`、`aot-stdlib-calls.cpp`、`aot-llvm-emit.cpp`（支持 `--emit-only-fn-ids` 局部发射） |
| `core-ir/unified/bytecode/` | `.tbc` 字节码降级与编码深模块（由 `unified-bytecode.{h,cpp}` 编排）：`bc-builder.{h,cpp}`、`bc-lower-stmt.cpp`、`bc-lower-expr.cpp`、`bc-lower-array.cpp`、`bc-lower-builtins.cpp`、`bc-lower-vec-scratch.{h,cpp}`（E1/E2 操作码 `160..171` 与异常安全 `withScratch` 回卷降级）、`bc-encode-tbc.cpp` |
| `core-ir/unified-spirv.{h,cpp}` / `core-ir/unified/spirv/spirv-shared-atomics.{h,cpp}` | GPU Compute v2 SPIR-V 发射与静态校验：3D `LocalSize`（`<= 1024`）、4 类坐标 BuiltIn、`StorageClass::Workgroup`（`<= 16 KiB`）、`OpControlBarrier` 与 9 类 32 位整型 `OpAtomic*` |
| `core-ir/CMakeLists.txt` / `core-ir/sources.json` | `tsfg-core-ir` CMake 构建脚本与同步源文件清单 |

## 模块边界与禁令

- **单一语义中枢**：字节码与 AOT 均从 `core-ir/unified-*` 降级，禁止在驱动或下游旁路实现第二套语言语义或 JS 回退。
- **跨层隔离**：编译器与运行时、工具链之间通过 `contracts/` 注册的版本化格式（`.tbc`、`.tmeta`、`.tsfgabi`、`tsfg_rt_*` C-ABI）通信，禁止直接耦合 `runtime/` 内部数据结构。
- **前端分层地图**：同级 Go 前端包结构见 `../typescript/tsc/internal/tsfg/README.md`；已归档治理记录见 [`../docs/plans/archive/2026-12-codebase-governance/plan.md`](../docs/plans/archive/2026-12-codebase-governance/plan.md)。
