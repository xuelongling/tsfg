<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-live-patching-and-mixed-tier-vm`

- **当前状态**：Phase 0（`01d09bf8e449fed537e5809cb6f73288c50fafb5` / `0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）、**Phase 1（`S1` + `S2`）**、**Phase 2（`S3` + `S4`，双仓全量完成）** 与 **Phase 4 / `S7`** 均已完成；紧随提交 **Phase 4 / `S8`** 并推进 **Phase 3（`S5`、`S6`）** 与 **Phase 5（`S9`、`S10`）**
- **权威文档索引**：
  - 总体方案：[plan.md](plan.md)
  - 技术规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
  - 工程提案：[ECP 2026-0013](../../../proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md)（`Status: accepted`，`@ifeuille`，`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）、[ECP 2026-0014](../../../proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md)（`Status: accepted`，`@ifeuille`，`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）
- **双仓启动基线（`origin/dev`）**：
  - `tcfg`：`8e98f4b0968ea1f6ba81d3b164dfa2511989f1e8`（Phase 0：`01d09bf8e449fed537e5809cb6f73288c50fafb5`；ECP 签批：`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`；`S1`：`1685a64666cb7636985383eef7c7ecaf48f60c6d`；`S2`：`42e89c6f4c1a61ff2f7d324fc2d2a2e5b7f09b9e`；`S7`：`b6a0c683f02e97f0c7181d2d59c6c00f9eac4b49`）
  - `typescript`：`e1c870e8deecaef93c8db58e3250372bebb7ccdd`（`S4` 前端：`34c2fa539f9c73b92f3bc8afa3f442e7a985566e`）
  - 下游参考 `dong`：`c89268e325b6e7c21459952ee19db6a0ff4635ab`
- **下一会话精确接力入口**：
  1. Phase 1（`S1` + `S2`）与 Phase 2（`S3` + `S4`）已 100% 完成并通过双仓单测及跨层 E2E 验收；
  2. 紧随完成 Phase 4 / `S8` 集成提交，随后推进 Phase 3（`S5` 批量热重载事务、`S6` 动态 ECS 热迁移）与 Phase 5（`S9`/`S10`）。

## 阶段与切片进度看板

| 阶段 / 切片 | 范围摘要 | ECP 门禁 | 状态 | 提交 OID (`tcfg` / `typescript`) | 关键指标与验证结果 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Phase 0** | 双仓深度源码审计、`ECP 2026-0013` / `ECP 2026-0014` 草案与签批接受、统一技术规格与 6 阶段执行单 | `ECP: accepted` | **Done** | `01d09bf8e449fed537e5809cb6f73288c50fafb5` + `0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8` (`tcfg` `origin/dev`) | `r00` 策略测试、`contract-compatibility` 与 `ecp-gate` 校验全绿（两份 ECP 均 `status="accepted"`） |
| **Phase 1 / `S1`** | 存量超限文件拆解（`engine.zig` `1,992 -> 858`、`values.zig` `1,223 -> 846`、`interpreter.zig` `1,181 -> 930`、`bc-lower-expr.cpp` `1,199 -> 721`、`args.zig` `1,253 -> 663`、`workspace-build.zig` `2,265 -> 795`，新增 10 个拆分源文件 + `sources.json`/`build-inputs.json`） | `ECP: none` | **Done** | `1685a64666cb7636985383eef7c7ecaf48f60c6d` (`tcfg` `origin/dev`) | 17 个触达/新增生产文件 100% `<= 930` LOC（最大 `interpreter.zig` 930）；Core IR CMake 重建并产出 `bc-lower-calls.cpp.o`；`runtime/` `188/188` pass 且 `152/152` C-ABI 符号零丢失；`tooling/tsfgc/` `24/24` pass 且 `tsfgc` 构建通过；`ecp-gate` + `workspace-policy-cli` `51/52` pass（0 fail，1 CI skip）+ `build-source-policy` 全绿 |
| **Phase 1 / `S2`** | VM 三平面 SoA 分栈（`scalars`/`refs`/`tags`）、`FnCompiler` 分池分配与真实 `refRegMask`、`may_hold_ref` O(1) GC 跳帧、惰性 `cur_pc` 与基本块 `phys_ops` 外提（新增 `reg-file.zig`、`dispatch-fast.zig`、`tests-unboxing.zig`） | `ECP: none` | **Done** | `42e89c6f4c1a61ff2f7d324fc2d2a2e5b7f09b9e` (`tcfg` `origin/dev`) | `ReleaseFast` 标量热循环 `41.274 ms` (`629.9 Mops/s`) vs 未融合 `413.973 ms` (`62.8 Mops/s`) = **`10.03x`**；`ReleaseSafe` 实测编译 TS `sumScalar` 较 S2 前 24B AoS 融合基线提速 **`2.37x`**（`165.00 ms` vs `390.44 ms`，较未融合 `4.45x`）；GC 扫描纯标量帧 `0` 槽位（`1,800/2,200` 帧 O(1) 跳过），混合栈槽位扫描下降 **`98.48%`**（`600/39,600`）；`runtime/` `291/291` pass，15 个生产文件全部 `<= 1,068` LOC |
| **Phase 2 / `S3`** | `runtime/cross-tier/` 统一 `CrossTierRegistry` (`cell_base`)、共享 `ModuleGlobalBlock` (`tsfg_hot_bind_global_base`) 与零拷贝 `aotToVmThunk` / `vmToAotThunk`（新增 `module-globals.zig`、`registry.zig`、`thunks.zig`、`tests-cross-tier.zig`） | `ECP: none` | **Done** | 本次 `S3/S4` 提交 (`tcfg` `dev`) | `test-cross-tier` `84/84` pass（含 64 轮移动 GC `AOT -> VM -> AOT` 零拷贝压测、多 `hot-so` 全局槽位 0 隔离、跨层闭包与双向异常/`r01-t-fuel` 穿透）；E2E 3 双 `hot-so` + 内嵌伴生 VM C 宿主实测 pass |
| **Phase 2 / `S4`** | `@interpreted` 装饰器、热循环跨层告警 `TSFG-WARN-HOT-TIER-CROSSING`、Core IR `@interpreted` 分流、Caller-Tier 泛型单态化与 `.tpkg` `executionTier: "aot" \| "vm"` 首版混跑 | `ECP: none` | **Done** | 本次 `S3/S4` 提交 (`tcfg` `dev`) + `34c2fa539f9c73b92f3bc8afa3f442e7a985566e` (`typescript` `origin/dev`) | `typescript` Go 11/11 包测试与 `-race` 全绿；Core IR `39/39` 编译通过；`runtime/` `460/460`、`tsfgc/` `29/29` pass；`tests/cross-tier/mixed-tier-e2e.test.mjs` `3/3` pass（混合 AOT exe 与纯 VM 逐位一致、`.tpkg` `executionTier:vm/aot` + Caller-Tier 单态化、`TSFG-ERR-CONFLICTING-TIER` 与 `r12-execution-tier-invalid` 拦截）；全部生产文件 `<= 1,095` LOC |
| **Phase 3 / `S5`** | 目录树 80ms 防抖监听、逆向依赖扩展、`BatchReloadTx` 两阶段预检与 `tsfg_engine_commit_pending_hot_reload` | 需 `ECP 2026-0013` `accepted` | Pending | — | 目标：3 模块 12 函数 60 FPS 热更零帧内撕裂，第 12 函数冲突 100% All-or-Nothing 回滚 |
| **Phase 3 / `S6`** | 完整 `.tmeta` 组件字段反射与 `DynamicEcsWorld` 双层 `SoA+AoS` 原地扩列热迁移 | `ECP 2026-0013` `accepted` | Pending | — | 目标：10 万存活实体增删改列无损保留，`countSoaPackedMismatches == 0`，OOM 安全回滚 |
| **Phase 4 / `S7`** | 宿主分配器 `TsfgAllocatorDesc`、并行波 `TsfgJobDispatcherDesc` 委托、每槽 TLS `ValueArena` 确定性重放与单 worker TLS 修复（新增 `host-allocator.zig`、`job-dispatcher.zig`、`host-delegation-abi.zig`、`tests-s7-host-jobs.zig`、`tests/ecs/s7-host-job-delegation.cpp`） | `ECP: none` | **Done** | `b6a0c683f02e97f0c7181d2d59c6c00f9eac4b49` (`tcfg` `origin/dev`) | `libtsfg_runtime.a` 导出 **`157`** `tsfg_*` 符号（含 5 个 S7 新符号）；C++20 8 线程乱序宿主池 100k 实体 x 60 帧仿真（`86,714` 重放命令、`3,335` 过期拒绝、`60` 宿主派发、`12,691` 次分配/释放 0 泄漏、峰值 `9,280,086 B`）SHA-256 `4cb035536d632e3e3f119f855df0f99478d056ff02230e58dd4428747dd306f9` 与内置 1/4/8 线程 100% 逐位一致；`runtime/` `291/291`、`tsfgc/` `24/24`、`r00` `51/52` pass；全部 S7 生产文件 `<= 1,084` LOC |
| **Phase 4 / `S8`** | 外部 Vulkan 1.3 借用模式、零拷贝 `VkBuffer` 导入与 W5 多厂商物理 GPU 认证套件 | `ECP 2026-0013` `accepted` | Pending | — | 目标：宿主 `VkDevice`/`VkBuffer` 零拷贝计算与零误销毁，Lavapipe + 物理 GPU `@gpu_kernel` 全绿 |
| **Phase 5 / `S9`** | `.tprof` 情景采样器与 `tsfgc optimize-tbc` 离线字节码 PGO（带 Guard 内联 + ~64 预置宏指令 + `TSFGDBG1` 重映射） | `ECP 2026-0014` `accepted` | Pending | — | 目标：业务状态机解释耗时收敛至 AOT `2.5x–4x`，100% Guard Miss 无损回退 `unfused_stream` |
| **Phase 5 / `S10`** | `OP_ECS_CHUNK_LEN` 修复与 `DynamicChunk` `vcol_*` 双 ISA 零 FMA 列向量算子 | `ECP 2026-0014` `accepted` | Pending | — | 目标：`flagship-swarm-sim` VM 模式 10 万实体耗时达 AOT `1.1x–1.5x`，60 帧世界快照逐位一致 |
| **Phase 6 / `S11`** | 三档 AOT（`dev-hotreload` / `release-patchable` `PatchRedirectTable` / `release-lto` post-`SROA` LLVM 内联） | `ECP 2026-0013` `accepted` | Pending | — | 目标：`release-patchable` 未打补丁稳态耗时相比 `release-lto` 损耗 `<= 1.5%` |
| **Phase 6 / `S12`** | `tsfgc pack-patch`、`.tpak` `Ed25519.verifyStrict` 冷态挂载与双槽熔断回滚、契约注册表刷新及双 ADR 发布 | `ECP 2026-0013` `accepted` | Pending | — | 目标：`.tpak` 1B 篡改 100% 拦截（250+ Fuzz 0 崩溃），10,000 帧 `.tpak` vs `release-lto` 快照逐位一致 |
