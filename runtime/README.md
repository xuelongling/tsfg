<!-- SPDX-License-Identifier: MIT -->

# Runtime responsibility area

R00 defines the boundary but intentionally ships no runtime implementation; the Zig runtime, VM, cross-tier substrate, GC, hot-reload, `.tpak` live-patching, ECS, and Vulkan GPU implementation documented below was added in subsequent milestones.

本目录承载 tsfg 的纯 Zig 运行时、字节码验证器与三平面分栈预解码解释器（含 `.tprof` PGO 采样、64 条 `W^X` 宏指令与 `vcol_*` 双 ISA 列向量算子）、引擎级统一零拷贝跨层底座、分代追踪 GC、帧末批次热重载与签名 `.tpak` 冷态挂载器、ECS/宿主作业委托调度器与外部 Vulkan 1.3 零拷贝计算宿主。全目录由 `build.zig` 统一构建与测试，仅暴露唯一 `tsfg_rt_*` / `tsfg_ecs_*` / `tsfg_gpu_*` C-ABI（`include/tsfg_runtime.h`，174 个导出符号），发布运行时严禁依赖 TypeScript 前端、MLIR、LLVM、静态 Vulkan Loader 或外部密码库（[ADR-0023](../docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md)、[ADR-0024](../docs/adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md)、[ADR-0025](../docs/adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)）。

## 执行与共享原语架构

```text
.tbc v3 / .tpak ──► bytecode/ (加载前校验) ──► vm/ (三平面 SoA 栈 + PGO/宏 + vcol_* SIMD) ──┐
                                                                                             ├──► core/ (VM === AOT 共享原语 + 13 纯软件超越数学 + HostAllocator)
AOT 三档对象 / 补丁库 ──► hot-reload/ (BatchReloadTx + .tpak Ed25519) ──► cross-tier/ ──────┤     ├── gen-gc.zig (分代移动 GC + Handle<T>)
                                                                 (cell_base + GlobalBlock   │     ├── ecs/ (Archetype + 双层 SoA+AoS 热迁移 + 宿主 Job 委托)
宿主 C-ABI (c-abi/) ◄────────────────────────────────────────────── + 零拷贝 AOT<->VM Thunk)─┘     └── gpu/ (Vulkan 1.3 独立/借用模式 + 外部 VkBuffer 零拷贝)
```

## 目录与模块索引

| 路径 | 职责 |
| :--- | :--- |
| `build.zig` | Zig 0.16 统一构建图：声明 `tsfg_runtime`（`.lib`/`.a`/`.dll`/`.so`）、`tsfg-runtime`、`tsfg-vm`（支持 `--release=safe`、`-Dflat=true`、6 平台交叉编译）与 `zig build test` |
| `core/` | VM 与 AOT 共享标准库唯一真源（由 `tsfg-core-runtime.zig` 导出、`tsfg-core-runtime-test.zig` 测试）：`values.zig`（含纪元保护 `ValueArena` / `ScratchSpan`）、`host-types.zig`（`TsfgHostApi`、`TsfgTrapInfo`、委托/批次热更/`.tpak` C-ABI 结构体与 comptime 布局断言）、`host-allocator.zig`（`TsfgAllocatorDesc` 到 Zig 0.16 `std.mem.Allocator` 桥接）、`numeric-ops.zig`（含 13 个 `f64`/`f32` 纯软件确定性 IEEE-754 超越与根式函数，零 `libm`/FMA）、`string-ops.zig`、`array-ops.zig`、`collection-ops.zig`、`vec-math.zig`（`Vec2f..Mat4f` 25 项严格零 FMA 运算）、`binary-codec.zig`（显式 LE/BE 零分配 `ByteReader`/`ByteWriter`） |
| `c-abi/` | 统一 C-ABI 宿主引擎（由 `tsfg-runtime.zig` / `tsfg-runtime-cli.zig` 暴露）：`engine.zig`（引擎生命周期、AOT 状态、燃料/Trap/统计/日志）、`loader-abi.zig`（`TsfgModule`、统一 `.tbc` 与 `hot-dll`/`hot-so` 加载及 `tsfg_module_call`）、`host-delegation-abi.zig`（自定义分配器、`tsfg_engine_set_job_dispatcher`、外部 Vulkan 1.3 借用与零拷贝 `VkBuffer` C-ABI）、`hot-reload-abi.zig`（`BatchReloadTx` 帧末静止点提交与 `.tpak` 冷态挂载/双槽回滚 C-ABI）、`collections.zig`、`vec-binary-abi.zig`、`ecs-abi.zig`（动态 ECS、`change_tick`、SHA-256 摘要、`WaveCommandQueue` 与 `tsfg_ecs_dispatch_chunk_wave`）、`tests.zig` |
| `cross-tier/` | 引擎级统一零拷贝跨层子系统（由 `TsfgEngine` 直接持有，`cross-tier-test.zig` 暴露）：`registry.zig`（引擎全局不重叠 `cell_base` 分配器与跨层槽位表）、`module-globals.zig`（每模块隔离且同模块跨层共享的 `GenGc` 根托管 `ModuleGlobalBlock`）、`thunks.zig`（共享 `GenGc`/`ValueArena` 零拷贝 `aotToVmThunk` / `vmToAotThunk` / `vmToVmThunk`，处理 `env_obj <-> r0`、共享燃料、异常桥接、移动 GC 锚定与 8 层跨层 Trap 回溯）、`tests-cross-tier.zig` |
| `bytecode/` | `.tbc` 编码与加载前静态验证器：`encoder.zig`、`verifier.zig`（校验核心指令、E1/E2 `160..173`、PGO Guard/宏 `174..183`、`ecs_chunk_len` `184` 与 `vcol_*` `185..195`，执行 3 色 DFS 燃料无环检查并拒绝磁盘非法内部超级指令 `200..212`；由 `tsfg-bytecode.zig` / `validator-cli.zig` 暴露） |
| `vm/` | 三平面 SoA 预解码寄存器字节码解释器（由 `tsfg-vm.zig` / `tsfg-vm-cli.zig` 暴露、`tsfg-vm-test.zig` 测试）：`types.zig`、`reg-file.zig`（`scalars`/`refs`/`tags` 三平面分栈、`OverflowRegFrame`、零拷贝传参与 O(1) 纯标量帧 GC 跳过）、`predecode.zig`（16B 对齐热指令流、`may_hold_ref` 512 位图、冷源映射旁表与基本块 `block_phys_cost` 外提）、`superinstructions.zig`（11 类静态超级指令融合规划器）、`dispatch-fast.zig`（`execFusedPureScalar` / `execFusedGeneralFrom` / `execUnfusedFrom`）、`interpreter.zig`、`debug-exec.zig`（冷 `DebugHook` 单步与 Trap 栈帧采集）、`profiler-pgo.zig`（`.tprof` `TSFGTPRF` v1 零默认开销采样器与抗抖动熔断）、`dispatch-macro.zig`（`guard_fn_id`/`guard_shape` `174..175` 与 64 条 `W^X` 预置严格非 FMA 宏指令 `176..183`）、`dispatch-simd.zig`（`ecs_chunk_len` `184` 与双 ISA `x86-64-v2`/`avx2` 严格非 FMA `vcol_*` 列向量算子 `185..195`）、`dispatch-super.zig`、`dispatch-scratch-vec.zig`、`dispatch-numeric.zig`、`dispatch-objects.zig`、`dispatch-collections.zig`、`patch-manager.zig`、`eval-bridge.zig`、`tests-unboxing.zig`、`tests-pgo.zig` |
| `hot-reload/` | `FunctionCell` 批次热重载与签名 `.tpak` 生产热更（由 `hot-reload.zig` / `hot-reload-cli.zig` 暴露）：`types.zig`、`batch-publish.zig`（`BatchReloadTx` 单次校验/打开、All-or-Nothing 暂存与帧末静止点原子提交）、`serve-rpc.zig`（`patch_batch_stage`/`patch_batch_native`/`commit_pending_hot_reload`/`discard_pending_hot_reload` 与 `migrate_*` JSON-RPC 处理器）、`tpak-loader.zig`（`.tpak` `"TPAK"` 二进制解包、`Ed25519.verifyStrict` 验签、冷态门禁、编译期 `W^X` `PatchRedirectTable` 跳板与 `active_tpak`/`last_known_good_tpak` 双槽熔断回滚）、`cross-tier.zig`、`publish-cell.zig`、`dll-lifecycle.zig`、`reclaim.zig`、`schema-migrate.zig`、`manager.zig`、`tests-core.zig`、`tests-regressions.zig`、`tests-s5-batch.zig`、`tests-s12-tpak.zig` |
| `ecs/` | 数据导向存储、并行委托与原地扩列（由 `ecs-jobs.zig` / `ecs-cli.zig` 暴露）：`archetype-storage.zig`（SoA + AoS 双层列与 `last_changed_tick`）、`schema-migrate.zig`（基于 `.tmeta` 1.1.0 的 OOM 安全两阶段 `SoA+AoS` 原地扩列热迁移与 `ActiveChunkBorrow` 守卫）、`job-dispatcher.zig`（`TsfgJobDispatcherDesc` 宿主作业委托与每槽 RAII `WorkerTlsGuard` `ValueArena` 绑定）、`query-filters.zig`（`With`/`Without`/`Changed`）、`command-buffer.zig`（确定性 `(system_idx, chunk_id, row_idx, local_seq)` 重放）、`isa-dispatch.zig`（CPUID/XGETBV `avx2`/`x86-64-v2` 探测与回退）、`tweak-tx.zig`、`serve-rpc.zig`、`query-engine.zig`、`work-stealing-pool.zig`、`legacy-world.zig`、`tests.zig`、`tests-e5.zig`、`tests-s6-schema-migrate.zig`、`tests-s7-host-jobs.zig` |
| `gpu/` | Vulkan 1.3 GPU Compute v2 独立/借用双模式后端（由 `vulkan-gpu.zig` / `gpu-cli.zig` 暴露）：`types.zig`、`vk-loader.zig`、`external-device.zig`（借用宿主 `VkInstance`/`VkDevice`/`VkQueue`、显式所有权位、零 `VK_ICD_FILENAMES` 改写、零拷贝外部 `VkBuffer` 与宿主 `VkCommandBuffer` 录制）、`pipeline.zig`、`compute-dispatch.zig`、`shared-atomics.zig`、`ecs-gpu-bridge.zig`、`tests.zig`、`tests-external-vulkan.zig`、`tests-w5-conformance.zig`（Lavapipe 与多厂商物理 GPU W5 一致性门禁） |
| `gen-gc.zig` / `aot-loader.zig` / `abi.zig` / `abi-export.zig` / `tsfg-platform.zig` / `tsfg-profiler.zig` / `identity.zig` / `protocols.zig` | 增量分代移动 GC、动态补丁加载器、C-ABI 布局断言、跨平台原语、Chrome Trace 剖析器与规范 R04 身份/协议校验器 |

## 模块边界与禁令

- **VM/AOT 共享真源**：`Array`、`String`、`Map`/`Set`、`Number`/`Math`（含 13 个纯软件确定性超越函数）、`Vec2f..Mat4f` 与 `ByteReader`/`ByteWriter` 语义统一在 `core/` 实现，严禁在 `vm/` 与 `c-abi/` 各自维护重复算法。
- **双内存平面隔离与零 JIT**：值平面（固定布局值类型、组件、`ValueArena`/`ScratchSpan`、`Vec2f..Mat4f`、`ByteReader`/`ByteWriter`、`StringView`）零 GC、零装箱；引用平面对象经 `Handle<T>` 或已注册 `TsfgAotShadowFrame`/`LocalRootSliceHook` 跨界。运行期禁止任何动态机器码生成（`W^X` 100% 合规）。
- **验证前置、单 ABI 与单向复用铁律**：`eval_bytecode` 执行前必须通过 `bytecode/verifier.zig` 验证；受管异常不跨越 `tsfg_rt_*` C-ABI；构建控制面归属 `eng/`。开发期主控 CLI `tooling/tsfgc/` 可单向导入 `runtime/` 模块（`bytecode/`、`vm/`、`hot-reload/`、`ecs/`、`tsfg-profiler.zig`），但 `runtime/build.zig` 的全部发布目标（`tsfg_runtime`、`tsfg-runtime`、`tsfg-vm`）**严禁**反向依赖 `tooling/tsfgc/`、`libtsfg_core_ir`、LLVM、MLIR 或 Go 运行时（[ADR-0023](../docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md)）。
