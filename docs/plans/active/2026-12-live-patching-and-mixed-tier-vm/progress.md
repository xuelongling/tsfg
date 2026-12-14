<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-live-patching-and-mixed-tier-vm`

- **当前状态**：Phase 0 立项（`01d09bf8e449fed537e5809cb6f73288c50fafb5`）、`ECP 2026-0013` / `ECP 2026-0014` 签批接受（`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）与 **Phase 1 / `S1`（存量高水位文件 `<= 1,000` LOC 零语义变更拆解）** 均已完成并推送至 `origin/dev`；准备进入 **Phase 1 / `S2`（VM 三平面 SoA 分栈、GC 跳帧与回边预算外提）**
- **权威文档索引**：
  - 总体方案：[plan.md](plan.md)
  - 技术规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
  - 工程提案：[ECP 2026-0013](../../../proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md)（`Status: accepted`，`@ifeuille`，`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）、[ECP 2026-0014](../../../proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md)（`Status: accepted`，`@ifeuille`，`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）
- **双仓启动基线（`origin/dev`）**：
  - `tcfg`：`8e98f4b0968ea1f6ba81d3b164dfa2511989f1e8`（Phase 0：`01d09bf8e449fed537e5809cb6f73288c50fafb5`；ECP 签批：`0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8`）
  - `typescript`：`e1c870e8deecaef93c8db58e3250372bebb7ccdd`
  - 下游参考 `dong`：`c89268e325b6e7c21459952ee19db6a0ff4635ab`
- **下一会话精确接力入口**：
  1. `ECP 2026-0013` 与 `ECP 2026-0014` 均已由 `@ifeuille` 在 `0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8` 签批为 `Status: accepted`，后续 Phase 1–6 不再存在 ECP 门禁阻塞；
  2. 读取 [phases/phase-1-core-split-and-vm-unboxing.md](phases/phase-1-core-split-and-vm-unboxing.md)，直接推进 **`S2`**（编译期 `FnCompiler` 分池寄存器分配 + 三平面 SoA `VmRegFile` + `may_hold_ref` O(1) GC 跳帧 + 惰性 `cur_pc` + 基本块 `block_phys_cost` 外提 + `r0..r3` 受控缓存）。

## 阶段与切片进度看板

| 阶段 / 切片 | 范围摘要 | ECP 门禁 | 状态 | 提交 OID (`tcfg` / `typescript`) | 关键指标与验证结果 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Phase 0** | 双仓深度源码审计、`ECP 2026-0013` / `ECP 2026-0014` 草案与签批接受、统一技术规格与 6 阶段执行单 | `ECP: accepted` | **Done** | `01d09bf8e449fed537e5809cb6f73288c50fafb5` + `0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8` (`tcfg` `origin/dev`) | `r00` 策略测试、`contract-compatibility` 与 `ecp-gate` 校验全绿（两份 ECP 均 `status="accepted"`） |
| **Phase 1 / `S1`** | 存量超限文件拆解（`engine.zig` `1,992 -> 858`、`values.zig` `1,223 -> 846`、`interpreter.zig` `1,181 -> 930`、`bc-lower-expr.cpp` `1,199 -> 721`、`args.zig` `1,253 -> 663`、`workspace-build.zig` `2,265 -> 795`，新增 10 个拆分源文件 + `sources.json`/`build-inputs.json`） | `ECP: none` | **Done** | 本次 `S1` 提交 (`tcfg` `origin/dev`) | 17 个触达/新增生产文件 100% `<= 930` LOC（最大 `interpreter.zig` 930）；Core IR CMake 重建并产出 `bc-lower-calls.cpp.o`；`runtime/` `188/188` pass 且 `152/152` C-ABI 符号零丢失；`tooling/tsfgc/` `24/24` pass 且 `tsfgc` 构建通过；`ecp-gate` + `workspace-policy-cli` `51/52` pass（0 fail，1 CI skip）+ `build-source-policy` 全绿 |
| **Phase 1 / `S2`** | VM 三平面 SoA 分栈（`scalars`/`refs`/`tags`）、`FnCompiler` 分池分配、`may_hold_ref` O(1) GC 跳帧、惰性 `cur_pc` 与基本块 `phys_ops` 外提 | `ECP: none` | Pending | — | 目标：VM 标量/混合吞吐 `>= 2.2x` 基线，`GenGc` VM 栈根扫描耗时下降 `>= 50%` |
| **Phase 2 / `S3`** | `runtime/cross-tier/` 统一 `cell_base`、共享 `ModuleGlobalBlock` 与零拷贝 `aot_to_vm_thunk` / `vm_to_aot_thunk` | `ECP: none` | Pending | — | 目标：消除全局槽位分裂与 VM 闭包 `TRAP_INVALID_HANDLE`，全类型交替栈 64+ 轮移动 GC 零错误 |
| **Phase 2 / `S4`** | `@interpreted` 装饰器、热循环跨层告警 `TSFG-WARN-HOT-TIER-CROSSING` 与 `.tpkg` `executionTier` 首版混跑 | 触及 `contracts/` 时需 `ECP 2026-0014` `accepted` | Pending | — | 目标：双仓单测全绿，`AOT .tpkg -> VM .tpkg -> AOT .tpkg` 帧 CRC32 与全 AOT 逐位一致 |
| **Phase 3 / `S5`** | 目录树 80ms 防抖监听、逆向依赖扩展、`BatchReloadTx` 两阶段预检与 `tsfg_engine_commit_pending_hot_reload` | 需 `ECP 2026-0013` `accepted` | Pending | — | 目标：3 模块 12 函数 60 FPS 热更零帧内撕裂，第 12 函数冲突 100% All-or-Nothing 回滚 |
| **Phase 3 / `S6`** | 完整 `.tmeta` 组件字段反射与 `DynamicEcsWorld` 双层 `SoA+AoS` 原地扩列热迁移 | `ECP 2026-0013` `accepted` | Pending | — | 目标：10 万存活实体增删改列无损保留，`countSoaPackedMismatches == 0`，OOM 安全回滚 |
| **Phase 4 / `S7`** | 宿主并行波 `TsfgJobDispatcherDesc` 委托与每槽 TLS `ValueArena` 确定性重放 | `ECP: none` | Pending | — | 目标：外部 8 线程宿主池与内置 `WorkStealingJobSystem` 10 万实体 60 帧 CRC32 逐位一致 |
| **Phase 4 / `S8`** | 外部 Vulkan 1.3 借用模式、零拷贝 `VkBuffer` 导入与 W5 多厂商物理 GPU 认证套件 | `ECP 2026-0013` `accepted` | Pending | — | 目标：宿主 `VkDevice`/`VkBuffer` 零拷贝计算与零误销毁，Lavapipe + 物理 GPU `@gpu_kernel` 全绿 |
| **Phase 5 / `S9`** | `.tprof` 情景采样器与 `tsfgc optimize-tbc` 离线字节码 PGO（带 Guard 内联 + ~64 预置宏指令 + `TSFGDBG1` 重映射） | `ECP 2026-0014` `accepted` | Pending | — | 目标：业务状态机解释耗时收敛至 AOT `2.5x–4x`，100% Guard Miss 无损回退 `unfused_stream` |
| **Phase 5 / `S10`** | `OP_ECS_CHUNK_LEN` 修复与 `DynamicChunk` `vcol_*` 双 ISA 零 FMA 列向量算子 | `ECP 2026-0014` `accepted` | Pending | — | 目标：`flagship-swarm-sim` VM 模式 10 万实体耗时达 AOT `1.1x–1.5x`，60 帧世界快照逐位一致 |
| **Phase 6 / `S11`** | 三档 AOT（`dev-hotreload` / `release-patchable` `PatchRedirectTable` / `release-lto` post-`SROA` LLVM 内联） | `ECP 2026-0013` `accepted` | Pending | — | 目标：`release-patchable` 未打补丁稳态耗时相比 `release-lto` 损耗 `<= 1.5%` |
| **Phase 6 / `S12`** | `tsfgc pack-patch`、`.tpak` `Ed25519.verifyStrict` 冷态挂载与双槽熔断回滚、契约注册表刷新及双 ADR 发布 | `ECP 2026-0013` `accepted` | Pending | — | 目标：`.tpak` 1B 篡改 100% 拦截（250+ Fuzz 0 崩溃），10,000 帧 `.tpak` vs `release-lto` 快照逐位一致 |
