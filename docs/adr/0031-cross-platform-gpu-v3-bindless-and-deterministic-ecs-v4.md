<!-- SPDX-License-Identifier: MIT -->

---
status: accepted
---

# 跨平台 GPU 计算 v3、Typed Bindless 与确定性并行 ECS v4 架构

Owner `@xuelongling` 于 2026-12-28 接受 [ECP 2026-0020](../proposals/2026-0020-p4-gpu-v3-bindless-ecs-v4-and-dod-contracts.md)（提案基线 `tcfg@3cfbabfd49cd2a717bd9306aa50d270ec5bebccb`，源自 `dev@31df4a4c838ef786cc0c11fa0555165ed3918592`），固化 Wave P4-4 的长期架构决策：

1. **可选 `gpuKernels`、`accumulateQueries` 与 `dodLayouts` 仅扩展 `tsfg.tmeta`（`1.5.0 -> 1.6.0`），保持其余 11 个契约族不变**：
   - `contracts/tmeta.schema.json` 将 `optionalPayload` 扩展为 `["accumulateQueries","coroutines","dodLayouts","functionHashes","gpuKernels"]`，更新 `reflectionDigestAlgorithm` 为按字典序纳入 `[accumulateQueries]`、`[dodLayouts]` 与 `[gpuKernels]` 的规范投影，并新增 `accumulateQueryLayout`、`dodLayout`、`gpuKernelLayout` 及对应 `limits` 上限（各 `4096`，`maxPushConstantBytes = 128`）。
   - 空的可选数组在规范 `.tmeta` 载荷与 `reflectionDigest` 中统一省略，使不含新节的已有产物保持结构与摘要算法不变。
   - `tsfg.r05-bytecode`（`3.1.0`，操作码 `0..195`）、`tsfg.hir`（`0.15.0`）、`tsfg.abi`（`1.4.0`）以及其余 8 个注册契约族保持逐字节不变。

2. **`libtsfg_runtime` 零内嵌 RHI 与 7 函数 `TsfgComputeBackendDesc` 宿主委托**：
   - `libtsfg_runtime` 不内嵌自研 RHI、DXC、Tint、SPIRV-Cross、MoltenVK、Dawn 或 LLVM，不引入任何图形动态库依赖。
   - 通过带 `struct_size` 版本化的 7 函数无状态表 `TsfgComputeBackendDesc`（`create_pipeline`、`ensure_buffer`、`upload_slice`、`dispatch_3d`、`dispatch_indirect`、`memory_barrier`、`readback_slice`）向宿主转发不透明命令上下文句柄，并在 `include/extras/` 提供 D3D12、Metal、WebGPU 与 Godot `RenderingDevice` 只读参考适配头；内置动态 Vulkan/Lavapipe 仅作默认自测后端，并在 `ios-arm64` 与 `wasm32-web` 编译期裁剪。
   - 引入基于脏位列的 GPU 常驻镜像列（`GPU_AUTHORITATIVE`），仅在 CPU 读取、快照或迁移时惰性回读，配合 `DispatchIndirect` 实现零帧间 PCIe 往返。

3. **Typed `u32` Bindless、自动 `NonUniform` 注入与 WebGPU 1.0 Mega-Buffer 兜底**：
   - `@gpu_kernel` 仅允许 `u32` 索引的 `BindlessBuffers<T>`、`BindlessTextures2D<F>` 与 `PushConstants<P>`，编译期拒绝裸 64 位 BDA 指针算术。
   - 对线程发散索引访问，编译器自动生成 `NonUniform` / `NonUniformResourceIndex` 装饰；面向 WebGPU 1.0 的多缓冲 bindless 自动降级至 Mega-Buffer 虚拟页表（`webgpuMegaBuffer: true`），并在静态检查期拒绝 WebGPU 1.0 不支持的多纹理 bindless。
   - GPU 子群归约（`gpuSubgroupAdd` / `gpuSubgroupBroadcast`）遵循显式 opt-in GPU 非确定性契约；`tsfgc build --gpu-targets spirv,msl,wgsl,hlsl` 离线输出目标着色器并在 `.tmeta` 记录 `KernelLayoutSpec`。

4. **确定性并行 ECS v4、原生 SIMD CoW 空间索引与 Form B 结构化协程**：
   - 线程局部 `Accumulate<C>` 延迟增量通道在 Wave 屏障按四元组 `(system_idx, worker_chunk_order, local_seq, target_entity)` 排序合并，保证 `1` 线程与 `16` 线程执行后 `world.stateHash()` 逐位一致；系统参数元信息写入可选 `accumulateQueries`。
   - 原生 Zig `@Vector` SIMD 实现 `ResMut<SpatialGrid2D/3D>` 与 `Res<StaticBVH>`，接入分页 CoW 快照与计数排序重建，输出确定性 `ReadScratchSpan<Handle<Entity>>`。
   - Form B `@coroutine @component` 值协程提供编译期静态展开的 `yield* race(...)` / `yield* all(...)` 组合子，并在任一分支完成或取消时按词法逆序派发 `ACTION_CANCEL`。
   - `dodLayouts` 统一提供类型字节大小、对齐、填充字节与 SoA 列数反射，支撑 IDE 实时 Inlay Hints、填充重排 QuickFix 与 `@stage` 冲突拓扑面板。

边界约束：本次契约窗口仅原子更新 `contracts/tmeta.schema.json`、`contracts/tmeta.md`、`contracts/registry.json` 与对应 JS/Zig/`tsfgc` 镜像及黄金夹具，保持 `tsfg.r05-bytecode` `3.1.0` 及其余 10 个注册契约族与 `contracts/traps.json` 逐字节不变。
