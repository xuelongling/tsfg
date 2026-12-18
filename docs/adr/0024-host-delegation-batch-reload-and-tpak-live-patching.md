---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# 宿主资源委托、帧末批次热重载、三档 AOT 与签名 `.tpak` 线上热更

Owner `@ifeuille` 于 2026-12-14 接受 [ECP 2026-0013](../proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md)（基线 `tcfg@01d09bf8`），确立商业游戏引擎嵌入所需的四项长期架构边界（详细规格见 [技术规格](../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)）：

1. **宿主分配器、并行作业委托与外部 Vulkan 1.3 零拷贝借用（`include/tsfg_runtime.h`、`runtime/core/host-allocator.zig`、`runtime/ecs/job-dispatcher.zig`、`runtime/gpu/external-device.zig`、`runtime/c-abi/host-delegation-abi.zig`）**：
   - 在保持 `TSFG_RUNTIME_ABI_VERSION == 1`、`TSFG_HOST_API_ABI_VERSION == 1` 与默认零配置内置 `WorkStealingJobSystem` / 独立 `VulkanGpuDevice` 兼容的前提下，以 `struct_size` 版本化描述符 `TsfgAllocatorDesc`、`TsfgJobDispatcherDesc`（`max_worker_slots` 上限 `256`）与 `TsfgExternalVulkanDesc` 开放宿主资源注入（`tsfg_engine_create_with_allocator`、`tsfg_engine_set_allocator`、`tsfg_engine_set_job_dispatcher`、`tsfg_engine_dispatch_parallel`、`tsfg_ecs_dispatch_chunk_wave`、`tsfg_engine_bind_external_vulkan`、`tsfg_gpu_import_external_buffer`、`tsfg_gpu_release_external_buffer`、`tsfg_gpu_dispatch_external_compute`、`tsfg_gpu_reclaim_recorded`）。
   - 宿主工作线程入口通过 RAII `WorkerTlsGuard` 绑定并恢复每槽 `ValueArena` 与 `tls_current_worker_id`（同步补齐单 worker 确定性分支 TLS 绑定），并行波屏障按 `CommandKey(system_idx, chunk_id, row_idx, local_seq)` 排序重放，实测 8 线程乱序宿主池 10 万实体 60 帧世界 SHA-256 摘要与内置调度器 1/4/8 线程逐位一致且 0 泄漏。
   - `VulkanGpuDevice` 以显式所有权位（`owns_loader`/`owns_instance`/`owns_device`/`owns_buffer`）隔离借用句柄：借用模式严禁改写进程级 `VK_ICD_FILENAMES`，销毁引擎时严禁释放宿主 `VkDevice`/`VkInstance`/`VkBuffer`/`VkDeviceMemory`，且 `libtsfg_runtime.a`（174 个导出符号）继续保持零静态 Vulkan Loader 依赖，同时建立 Mesa Lavapipe 与多厂商物理 GPU 共用的 W5 四项一致性门禁。

2. **目录树防抖、`BatchReloadTx` 帧末静止点提交与 `.tmeta` 双层 ECS `SoA+AoS` 原地扩列（`tooling/tsfgc/watch/`、`runtime/hot-reload/{batch-publish,serve-rpc}.zig`、`runtime/ecs/schema-migrate.zig`、`runtime/c-abi/hot-reload-abi.zig`）**：
   - `workspace-watcher.zig` 递归监听工作区源码树并以默认 `80 ms` 滑动静默窗口聚合写盘，`reverse-import-graph.zig` 沿逆向导入图扩展受波及调用方并按 callee-first 拓扑序重编，彻底替代逐函数 `for (diff.changed)` RPC 循环。
   - 单批次通过 `patch_batch_stage` / `patch_batch_native`（及 C-ABI `tsfg_engine_stage_batch_reload`、`tsfg_engine_has_pending_hot_reload`、`tsfg_engine_commit_pending_hot_reload`、`tsfg_engine_discard_pending_hot_reload`）仅校验一次 `.tbc`（共享引用计数 `OwnedBcModule`）或仅打开一次补丁动态库（共享 `NativePatchHandle`），全量预检通过后暂存 `pending_batch`，任一函数契约冲突或不可迁移变更触发 All-or-Nothing 丢弃，线上 `FunctionCell` 零改动；宿主在帧末静止点（调用深度为 0、无活跃作业、ECS 无活跃借用）单次原子翻页提交，消除半帧跨代撕裂。
   - `bc-encode-tbc.cpp` 与 `pkg-tmeta-policy.zig` 在 `tsfg.tmeta` `1.1.0` 中输出完整 `@component` 字段反射（`name`/`type`/`offset`/`size`/`align`/`fieldIndex`/`readonly`/`defaultVal`/`stride`/`layoutHash`/`schemaHash`）。`runtime/ecs/schema-migrate.zig` 在静止点执行 OOM 安全两阶段双层缓冲交换（16B 对齐 SoA `field_buffers` 与 64 行紧凑 AoS `data` 同步迁移，涵盖空 chunk），存在活跃借用时 fail-closed 返回 `ActiveChunkBorrow`；10 万存活实体跨 4 原型 1,564 chunks 增删重排与无损数值拓宽验收确认 `EntityHandle` 100% 存活、`countSoaPackedMismatches == 0` 且穷举 OOM 注入零损坏零泄漏。

3. **三档 AOT 构建配置与 64B 对齐零锁 `PatchRedirectTable`（`include/tsfg_core_ir.h`、`compiler/core-ir/unified/aot/aot-patch-redirect.{h,cpp}`、`tooling/tsfgc/aot-profile.zig`）**：
   - 将 AOT 编译配置划分为 `dev-hotreload`（全函数 `tsfg_rt_call_hot` 开发期毫秒级热更）、`release-patchable`（商业发版默认档：对纯标量无 GC 函数消除 1,600B 阴影帧，在 `SROA`/`Mem2Reg` 后运行多轮 LLVM 模块内联器内联全部内部辅助函数，仅在 `@system` 与模块导出边界生成 64B 对齐扁平 `tsfg_patch_redirect_table` / `tsfg_patch_redirect_descriptors`，单次指针加载零锁零哈希）与 `release-lto`（非导出函数 `InternalLinkage` 全量内联与 DCE，零重定向表）。
   - 同进程 `hot-so` 7 轮稳态基准实测 `release-patchable` 相对 `dev-hotreload` 提速 `33.57x`，相对 `release-lto` 差值 `-1.441%`（满足 `<= 1.5%` 门禁），三档输出 `f32Bits` 与 `fuelConsumed` 逐位一致。

4. **`W^X` 合规签名 `.tpak` 生产热更、双槽熔断回滚与纯软件确定性超越数学（`tooling/tsfgc/cmd-tpak.zig`、`runtime/hot-reload/tpak-loader.zig`、`runtime/core/numeric-ops.zig`）**：
   - 定义 `tsfg.patch-package` `1.0.0`（`.tpak`，魔数 `"TPAK"` / `0x4B415054`），通过 Zig 0.16 标准库 `std.crypto.sign.Ed25519`（零 OpenSSL/libsodium 外部依赖）对 `"TSFG-TPAK-V1" || Header[0..64] || Body[128..total_size]` 离线签发并在运行期严格执行 `Ed25519.Verifier.verifyStrict`（拒绝小阶/单位元公钥与可延展签名）。
   - 挂载入口（`tsfg_engine_mount_tpak` / `tsfg_engine_mount_patch_package`）强制冷态门禁（引擎静止且 ECS 存活实体为 0），按“头边界与 `W^X` 平台策略 → `Ed25519.verifyStrict` → `base_build_hash` 与单调 `patch_epoch` 防降级 → 全局/节区/条目 SHA-256 → 全量 `verifyAndPredecode` → 槽位签名绑定”顺序 fail-closed 执行；`--platform ios|console` 在打包期与 iOS 目标编译期双重硬禁止原生段。通过编译期静态 `W^X` 跳板将 `PatchRedirectTable` 路由至 `aotToVmThunk`，并以 `active_tpak` / `last_known_good_tpak` 双槽支持崩溃哨兵与 `tsfg_engine_rollback_tpak` 原子回退。300 轮二进制变异 Fuzz 零崩溃零泄漏。
   - `runtime/core/numeric-ops.zig` 落地 13 个 `f64`/`f32` 纯软件确定性 IEEE-754 超越与根式函数（`detSqrt`/`detSin`/`detCos`/`detTan`/`detAsin`/`detAcos`/`detAtan`/`detAtan2`/`detExp`/`detLog`/`detPow`/`detCbrt`/`detHypot`，零宿主 `libm`/FMA，Canonical Quiet NaN），确保 `.tpak` 字节码热修与 `release-lto` 原生客户端运行 10,000 帧 `0 ULP` 逐位一致。

边界约束：上述全部运行期能力均位于纯 Zig `runtime/` 与 `include/tsfg_runtime.h` 内，维持零 LLVM/MLIR/Go/静态 Vulkan/第三方密码库依赖；`BatchReloadTx` 与 `.tpak` 均拒绝活跃栈帧 OSR 迁移；生产 `.tpak` 仅允许冷态挂载。配套契约族 `tsfg.abi`/`tsfg.tmeta`/`tsfg.compiler-service`/`tsfg.module-reload`/`tsfg.native-patch` 演进至 `1.1.0` 并注册 `tsfg.patch-package` `1.0.0`。
