<!-- SPDX-License-Identifier: MIT -->

# Compiler responsibility area

R00 defines the boundary but intentionally ships no compiler implementation; the unified compiler pipeline documented below was added in subsequent milestones.

本目录承载 tsfg 基于 C++20/MLIR/LLVM 的统一 Core IR 中后端动态/静态库 `libtsfg_core_ir`（公开头文件 `include/tsfg_core_ir.h` 与薄调试 CLI `tsfg-core-ir`）、标准库类型声明 `stdlib/tsfg-prelude.d.ts` 与仓库内遗留辅助驱动（零 Node.js Binary SDK 切流后产品主链路统一由 `tooling/tsfgc/` 直接消费 `libtsfg_core_ir`，详见 [ADR-0023](../docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md)、[ADR-0024](../docs/adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md)、[ADR-0025](../docs/adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)、[ADR-0028](../docs/adr/0028-stackless-coroutines-ecs-v3-rollback-and-compartments.md) 与 [ADR-0031](../docs/adr/0031-cross-platform-gpu-v3-bindless-and-deterministic-ecs-v4.md)）。绝大多数生产文件保持 ≤ 1,200 行紧凑拆分；字节码窥孔与微内联深模块 `core-ir/unified/bytecode/bc-peephole-inline.cpp` 当前为 2,567 行。

## 编译数据流（原生合流与混合执行链路）

```text
.ts / .d.ts 源码（含 @component / @system / @gpu_kernel / @interpreted）
  │
  ▼  typescript/tsc/cmd/tsfg-frontend (--serve-native TSFGIPC1 / --tsfg-hir-bin-v2 / --tsfg-hir-v1)
TSFGHIR2 紧凑二进制 HIR（含 Function.Markers 混合层级标记，与 tsfg.hir.v1 JSON 逐位等价）
  │
  ▼  tooling/tsfgc/ (core-ir-bridge.zig) ══► libtsfg_core_ir (include/tsfg_core_ir.h, 同进程 C-ABI)
  ├──► unified/binhir/             ──► TSFGHIR2 零碎片解码（SHA-256 / 边界 / UTF-8 / 深度校验）
  ├──► unified-verify.{h,cpp} + unified/{verify-scratch-vec,ecs-v2-verify}.{h,cpp}
  │                                (Core IR 静态语义、Scratch/Vec/Byte、ECS v2 与 GPU v2 校验)
  ├──► unified/bytecode/*.cpp      ──► 分池 .tbc v3 字节码（精确 refRegMask、OP_ECS_CHUNK_LEN + vcol_* 列算子）
  │                                    与 `.tmeta` 1.6.0（functionHashes、gpuKernels、accumulateQueries、coroutines、dodLayouts）
  ├──► unified/aot/*.cpp + c-abi/aot-{entry,shim}-emit.cpp
  │                                ──► 三档 AOT（dev-hotreload / release-patchable 64B PatchRedirectTable / release-lto）、
  │                                    post-SROA LLVM 内联、@interpreted 跨层桩 + 伴生 .tbc 段与原生入口桩
  └──► unified-spirv.{h,cpp} + unified/spirv/spirv-{shared-atomics,bindless-v3,transpile-targets}.{h,cpp}
                                   ──► GPU Compute v2/v3（SPIR-V 1.5、MSL 3.0、WGSL 1.0 Mega-Buffer、HLSL SM 6.6）
```

## 模块索引

| 路径 | 职责 |
| :--- | :--- |
| `ts-driver.mjs` | 统一前端到 Core IR 驱动：通过 `--tsfg-module-graph-v1` 解析模块图，调用 `--tsfg-hir-v1` 与 `tsfg-core-ir --tsfg-unified-v1`，按 `runtime/**/*.zig` 传递时间戳驱动 `runtime/build.zig` |
| `tsfg-aot-driver.mjs` / `aot/` | 统一 AOT 驱动薄门面与深模块：`aot/driver.mjs`、`aot/c-entry-stub.mjs`、`aot/link-windows.mjs`、`aot/link-linux.mjs`（唯一对接 `tsfg_rt_*` C-ABI，调用 `runtime/build.zig --release=safe`） |
| `tsfg-paths.mjs` / `tsfg-identity.mjs` / `tsfg-dialect.mjs` / `identity.mjs` / `protocols.mjs` | 本机二进制与工具链路径解析（含锁定 `llvm-objdump`）、编译身份摘要、dialect 与协议常量 |
| `abi.mjs` / `bindgen.mjs` / `aot-backend.mjs` | `.tsfgabi` 布局校验、Zig/TypeScript 双向绑定生成与后端辅助 |
| `ecs-query-compiler.mjs` / `gpu-kernel-compiler.mjs` | ECS Query v2（含 `With`/`Without`/`Changed` 过滤器、冲突图与 `CommandBuffer` 元数据）及 GPU Compute v2 内核编译支持 |
| `stdlib/tsfg-prelude.d.ts` / `stdlib/tsfg-prelude.mjs` | 用户侧 tsfg 标准前奏声明（涵盖定宽标量、`Span`、`withScratch`/`ScratchSpan`、`Vec2f..Mat4f` 25 算子、`ByteReader`/`ByteWriter`、ECS v2 过滤器/`CommandBuffer`、GPU Compute v2 与 `@interpreted({ reason?, allowInHotLoop? })`；与 `tsfg-frontend --tsfg-prelude-v1` 由 AST 双向一致性测试锁定同步） |
| `core-ir/main.cpp` / `unified-pipeline.{h,cpp}` / `unified-hir.{h,cpp}` / `unified-verify.{h,cpp}` | `tsfg-core-ir` 薄调试 CLI、统一管线、JSON/二进制 HIR 入口、归一化 64 位 `fnSemanticHash` / `functionHashes` 计算（`computeAllFnSemanticHashes` / `buildFunctionHashesJson`）与总校验 |
| `core-ir/unified/` (P0–P1 协程、ECS v3、值平面与回滚校验) | `coro-{verify,liveness,lower,lower-cfg,lower-calls}.{h,cpp}`（帧驱动无栈协程 7 项静态诊断、跨 `yield` 活跃性分析/`CompactObj8` 自动回退、Form A/B 统一扁平状态机与零新操作码 `.tbc`/`.tmeta 1.6.0` + AOT `SwitchInst` 降级）、`ecs-v3-lower.{h,cpp}`（`Lookup`/`Pair`/`EventWriter`/`EventReader`/`Res`/`ResMut`/`@stage` + `r10-system-cycle`）、`value-types-{lower,layout}.{h,cpp}`（`FixedArray<T, N>` 构造预分配与 `fixed_blob` 布局、无填充 `@value` 标记联合）、`schema-codec-{lower,json}.{h,cpp}`（零分配 `JsonCodec.decode<T>` FSM、`BinaryCodec` 与 `*ArrayView`）、`rollback-verify.{h,cpp}`（`@rollback_safe` 传递性 `r10-rollback-global-mutation` 校验、`@net_*` 元数据与 `det-math`/`fx32`/`fx64`/`Pcg32`/`Xoroshiro128Plus` 降级） |
| `core-ir/unified/binhir/` | `TSFGHIR2` 二进制 HIR 编解码格式头与零崩溃防篡改解码器：`binhir-format.h`、`binhir-decode.{h,cpp}`（64B SHA-256 校验头、节区 `1..27` 与可选稀疏节区 `28..32`、UTF-8 与深度 512 防护） |
| `core-ir/c-abi/` | `libtsfg_core_ir` C-ABI 实现（公开头 `include/tsfg_core_ir.h`）：`core-ir-context.{h,cpp}`（复用 `MLIRContext` 与 LLVM 目标，支持 `TsfgAotProfile` 三档标志）、`core-ir-c-abi.cpp`（内存直出 `.tbc`/`.tmeta`/`.obj`/`.spv`）、`aot-entry-emit.{h,cpp}` 与 `aot-shim-emit.cpp`（原生 LLVM IR → MC ObjectFile AOT `main`/DLL/热补丁入口桩发射、`TsfgHostApi` 102 槽转发桩含槽 `101` `tsfg_rt_alloc_packed_array`、`tsfg_hot_bind_global_base` 偏移跳板与伴生 VM `.tbc` 段导出） |
| `core-ir/unified/verify-scratch-vec.{h,cpp}` | E1/E2 共享操作码表、值平面 `Vec2f..Mat4f` LLVM DataLayout 布局映射，以及 `ScratchSpan` 定宽标量约束与非逃逸 HIR 校验 |
| `core-ir/unified/ecs-v2-verify.{h,cpp}` | E5 ECS v2 HIR 校验：`@value`/`@component` 构造零分配放行、`With`/`Without`/`Changed` 组件校验（`r10-component-nonvalue`）与 `CommandBuffer` 防逃逸检查（`r10-cmdbuf-escape`） |
| `core-ir/unified/aot/` | MLIR/LLVM AOT 后端深模块（由 `unified-mlir-aot.{h,cpp}` 编排）：`aot-dialect.h`、`aot-module-ctx.{h,cpp}`（含 `@interpreted` 分流、Caller-Tier 泛型单态化判定与 `PackedArrayKind 0..11` 路由）、`aot-object-alloc.cpp`（`@value`/struct/tuple `VALUE_BOX_TYPE_ID_FLAG` 跨层同构打标）、`aot-patch-redirect.{h,cpp}`（三档 AOT：`dev-hotreload` / `release-patchable` 64B 对齐 `PatchRedirectTable` + post-`SROA` LLVM 模块内联器 + 纯标量阴影帧消除 / `release-lto` `InternalLinkage` 全量内联与 DCE）、`aot-bounds-elision.{h,cpp}`（广义非负起点边界消除）、`aot-loop-simd.{h,cpp}`（静态 `noalias`、严格 IEEE-754 零 FMA `-O2` 循环/向量化 Pass 管线与双 ISA 配置）、`aot-ecs-kernels.cpp`（纯值 `@system` SoA 内核降级与 `<sym>_v2`/`<sym>_avx2` 双入口发射）、`aot-vec-scratch.{h,cpp}`、`aot-shadow-frame.cpp`（`emitAllocEmptyArrayForType` 分发至 `tsfg_rt_alloc_byte_array` / `tsfg_rt_alloc_packed_array` / `tsfg_rt_alloc_array`）、`aot-control-exc.cpp`、`aot-expr-ops.cpp`、`aot-cast-arith.cpp`、`aot-array-ops.cpp`、`aot-stdlib-calls.cpp`、`aot-llvm-emit.cpp`（支持 `--emit-only-fn-ids` 局部发射，输出 `.tmeta` 1.6.0 `functionHashes` 及 `--hybrid-aot` 静态 `tsfg_aot_fn_meta_table` / `tsfg_aot_fn_meta_count` 描述符表） |
| `core-ir/unified/bytecode/` | `.tbc` v3 字节码降级、优化与编码深模块（由 `unified-bytecode.{h,cpp}` 编排）：`bc-builder.{h,cpp}`（标量/引用分池寄存器分配、`regTypeTag`/`allocDynReg` 类型池临时寄存器分离、共享 `stripGenericTypeKey`、精确不动点 `refRegMask` 与 `packedArrayKindForElemType`）、`bc-peephole-inline.{h,cpp}`（2,567 行：CHA 单态微方法与叶构造器卫生内联，含虚方法 `GUARD_VTABLE_TYPE_ID`/`OP_CALL_VTABLE` 等价防护与 void/构造器早返 `0xFFFF` 语义、前向 DAG `Vec2f` 标量化与常量入口路径可读性检查、块内 `field_get` CSE（`dst != a` 防覆盖守卫）、`i32`/`u32` 严格类型三元/空值窄化与 `OP_INT_WRAP`、`isNamedLocal` 命名局部变量保留（供 DAP）、`cmp+bool_not+cond_br` 窥孔折叠、块内标量常量复用与确定性 v3 宏指令默认下沉）、`bc-lower-stmt.cpp`（含 `OP_ECS_CHUNK_LEN` `184` 与 `vcol_*` `185..195` 列向量循环下沉）、`bc-lower-expr.cpp`（发射 v3 `OP_ARRAY_NEW.imm32` `0..11` 与 `isStrictInt32OrU32Expr` 窄化判定）、`bc-lower-calls.{h,cpp}`（闭包、调用、构造、属性/ECS 访问与 `ecs_cmd` 下沉）、`bc-lower-array.cpp`（数组方法 `slice`/`concat`/`map`/`filter`/`splice` 保持 `PackedArrayKind 0..11`）、`bc-lower-builtins.cpp`、`bc-lower-vec-scratch.{h,cpp}`（E1/E2 操作码 `160..171`）、`bc-encode-tbc.cpp`（`.tbc` 编码与完整 `@component`/`@value`/`@abi` 字段反射及 `.tmeta` 1.6.0 输出，含 `functionHashes`、`gpuKernels`、`accumulateQueries`、`coroutines`、`dodLayouts`） |
| `core-ir/unified/` (P4 值平面容器、编解码、ECS v4 与 Form B 并发) | `p4-value-containers.cpp`、`p4-containers-synth.cpp`（`arena.format`、`using` 守卫 `ScratchMarkGuard`/`ProfilerZoneGuard`/`ByteWriter` 与 `SmallVec`/`FixedMap`/`FixedSet`/`BitSet` 合成降级）、`p4-coro-formb.cpp`（Form B 纯标量容器帧槽降级）、`coro-combinators.{h,cpp}`（Form B `yield* race(...)` / `yield* all(...)` 静态展开与逆序取消）、`schema-codec-versioned*.{h,cpp}`（`VersionedCodec<T>` / `TSFGVC01`）与 `ecs-v4-accumulate.cpp`（`Accumulate<C>` 10 标量 + `Vec2f/3f/4f` 展开、打包 `fieldId`、单调 `local_seq` 与零 GC `ScratchSpan<u8>` 组件名） |
| `core-ir/unified-spirv.{h,cpp}` / `core-ir/unified/spirv/spirv-{shared-atomics,bindless-v3,transpile-targets}.{h,cpp}` | GPU Compute v2/v3 SPIR-V 1.5 与离线跨目标转译（MSL 3.0 / WGSL 1.0 Mega-Buffer / HLSL SM 6.6）：3D `LocalSize`、`WorkgroupShared`、9 类原子、类型化 Bindless（含局部别名与只读 HLSL `StructuredBuffer`）、自动 `OpDecorate NonUniform` (`kSpvDecorationNonUniform = 5300u`) 与 `PushConstants`/`IndirectDispatchArgs`；`.tmeta 1.6.0` 同步输出规范排序 `dodLayouts` |
| `core-ir/CMakeLists.txt` / `core-ir/sources.json` | `tsfg-core-ir` CMake 构建脚本与同步源文件清单 |

## 模块边界与禁令

- **单一语义中枢**：字节码与 AOT 均从 `core-ir/unified-*` 降级，禁止在驱动或下游旁路实现第二套语言语义或 JS 回退。
- **跨层隔离**：编译器与运行时、工具链之间通过 `contracts/` 注册的版本化格式（`TSFGHIR2` v2.0、`TSFGR05B` v3、`.tmeta` 1.6.0、`.tsfgabi` 1.4.0、`.tpkg` 1.3.0、`.tpak` 1.0.0、`tsfg_core_ir.h`、`tsfg_rt_*` C-ABI）通信；`libtsfg_core_ir` 仅由开发工具链 `tooling/tsfgc/` 消费，严禁链接入 `runtime/` 产出的游戏发布运行时。
- **前端分层地图**：同级 Go 前端包结构见 `../typescript/tsc/internal/tsfg/README.md`；已归档治理记录见 [`../docs/plans/archive/2026-12-codebase-governance/plan.md`](../docs/plans/archive/2026-12-codebase-governance/plan.md)。
