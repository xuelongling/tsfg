<!-- SPDX-License-Identifier: MIT -->

# tsfg 宿主解耦、批次热重载、`.tpak` 线上热更与解释器 PGO / 混合执行专项方案（S1–S12）

- **专项代号**：`2026-12-live-patching-and-mixed-tier-vm`
- **状态**：planned（Phase 0 源码调研、双 ECP 草案、权威技术规格与 Phase 1–6 执行单已就绪；下一接力入口为 Phase 1 `S1`）
- **权威规格**：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
- **变更提案**：
  - [docs/proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md](../../../proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md)（`ECP 2026-0013`）
  - [docs/proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md](../../../proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md)（`ECP 2026-0014`）
- **进度看板**：[progress.md](progress.md)
- **基线版本**：`tcfg` `origin/dev` `8e98f4b0968ea1f6ba81d3b164dfa2511989f1e8`、`typescript` `origin/dev` `e1c870e8deecaef93c8db58e3250372bebb7ccdd`

## 1. 专项目标与双仓边界

本专项协同落地 `ECP 2026-0013`（宿主线程/Vulkan 委托、开发期目录树防抖与 `BatchReloadTx` 帧末原子热重载、`.tmeta` `DynamicEcsWorld` 双层 `SoA+AoS` 原地扩列、三档 AOT 与签名 `.tpak` 商业线上热更）与 `ECP 2026-0014`（解释器三平面 SoA 去胖化与回边预算外提、统一跨层零拷贝底座与首版 `.tpkg` / `@interpreted` 混跑、`.tprof` 情景跑测字节码 PGO、`DynamicChunk` `vcol_*` 整列 SIMD 算子）：

- **`tcfg` 仓（`dev`）**：演进 `include/tsfg_runtime.h`、`include/tsfg_core_ir.h`、`compiler/stdlib/tsfg-prelude.d.ts`、`compiler/core-ir/`、`runtime/{c-abi,core,vm,cross-tier,hot-reload,ecs,gpu}/`、`tooling/tsfgc/`、`contracts/` 与 `docs/adr/`。
- **`typescript` 仓（`dev`）**：仅在 Phase 2 `S4` 扩展内建前奏与装饰器门禁（`tsc/internal/tsfg/prelude/prelude.go`、`tsc/internal/compiler/program.go`、`tsc/internal/checker/grammarchecks.go`、`tsc/internal/tsfg/hir/{diagnostics,effect_guards,module_graph,layout_class,monomorphize}.go`、`tsc/internal/tsfg/lsp/`），支持 `@interpreted` 及其热循环跨层告警 `TSFG-WARN-HOT-TIER-CROSSING`。
- **不可变红线**：
  1. `runtime/` 发布产物（`tsfg_runtime` 6 平台静态/动态库、`tsfg-runtime`、`tsfg-vm`）100% 保持纯 Zig 零第三方外部依赖（零 LLVM/MLIR/`libtsfg_core_ir`/Go/静态 Vulkan Loader 依赖，`.tpak` 验签使用 Zig 0.16 标准库 `std.crypto.sign.Ed25519`）；
  2. 严禁引入运行期动态机器码生成（No Runtime JIT，100% 满足 iOS 与主机 `W^X` 合规）；
  3. 严守双内存平面隔离与 `VM(unfused/fused/PGO/vcol_*) === AOT(x86-64-v2) === AOT(avx2)` IEEE-754 逐位等价（零隐式 FMA、Canonical Quiet NaN、精确首 Trap 行序与 Semantic Fuel 扣减一致）；
  4. `tcfg` 顶层目录集合零增删；单文件生产源码 `<= 1,200` LOC（测试 `<= 1,500` LOC，`typescript` `.go` `<= 1,500` LOC）。

## 2. 切片全表与阶段归属（`S1`–`S12`）

| 切片 | 阶段 | 名称 | 归属仓库与核心触达模块 | 前置依赖 | ECP 门禁 | 阶段执行单 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `S1` | Phase 1 | 存量高水位文件模块化拆解（清零 `> 1,200` LOC 技术债） | `tcfg`：`runtime/c-abi/{engine,loader-abi,vec-binary-abi}.zig`、`runtime/core/{values,host-types}.zig`、`runtime/vm/{interpreter,debug-exec}.zig`、`compiler/core-ir/unified/bytecode/{bc-lower-expr,bc-lower-calls}.cpp`、`tooling/tsfgc/{args,args-subcommands,workspace-build}.zig` | 无 | `ECP: none` | [phase-1-core-split-and-vm-unboxing.md](phases/phase-1-core-split-and-vm-unboxing.md) |
| `S2` | Phase 1 | VM 三平面 SoA 分栈、`may_hold_ref` O(1) GC 跳帧、冷表解耦与回边预算外提 | `tcfg`：`runtime/vm/{reg-file,types,predecode,interpreter,dispatch-*}.zig`、`compiler/core-ir/unified/bytecode/{bc-builder,bc-lower-stmt}.cpp` | `S1` | `ECP: none` | [phase-1-core-split-and-vm-unboxing.md](phases/phase-1-core-split-and-vm-unboxing.md) |
| `S3` | Phase 2 | `runtime/cross-tier/` 统一 `cell_base`、共享 `ModuleGlobalBlock` 与零拷贝 `AOT<->VM` Thunk | `tcfg`：`runtime/cross-tier/{registry,thunks}.zig`、`runtime/c-abi/{engine,loader-abi,collections}.zig`、`compiler/core-ir/c-abi/aot-shim-emit.cpp` | `S2` | `ECP: none` | [phase-2-unified-cross-tier-and-mixed-packages.md](phases/phase-2-unified-cross-tier-and-mixed-packages.md) |
| `S4` | Phase 2 | `@interpreted` 装饰器、热循环跨层诊断与 `.tpkg` `executionTier` 首版混跑 | `typescript`：`internal/tsfg/{prelude,hir,lsp}`、`internal/compiler/program.go`<br>`tcfg`：`compiler/stdlib/tsfg-prelude.d.ts`、`compiler/core-ir/`、`tooling/tsfgc/{pkg-manager,pkg-deps,workspace-build}.zig` | `S3` | `ECP: none`（触及 `contracts/package.*` 时引用已批 `ECP 2026-0014`） | [phase-2-unified-cross-tier-and-mixed-packages.md](phases/phase-2-unified-cross-tier-and-mixed-packages.md) |
| `S5` | Phase 3 | 目录树 80ms 防抖监听、逆向导入扩展与 `BatchReloadTx` 帧末静止点原子热重载 | `tcfg`：`tooling/tsfgc/watch/{workspace-watcher,hot-reload-service,module-tx}.zig`、`runtime/hot-reload/{batch-publish,serve-rpc,manager}.zig`、`runtime/c-abi/hot-reload-abi.zig`、`include/tsfg_runtime.h` | `S3` | 触及 `contracts/compiler-service.*` 前须 `ECP 2026-0013` `accepted` | [phase-3-batch-hot-reload-and-ecs-soa-migration.md](phases/phase-3-batch-hot-reload-and-ecs-soa-migration.md) |
| `S6` | Phase 3 | 完整 `.tmeta` 组件字段反射与 `DynamicEcsWorld` 双层 `SoA+AoS` 原地热迁移 | `tcfg`：`compiler/core-ir/unified/bytecode/bc-encode-tbc.cpp`、`tooling/tsfgc/{pkg-tmeta-policy,watch/ecs-schema-diff}.zig`、`runtime/ecs/schema-migrate.zig`、`contracts/tmeta.*` | `S5` | `ECP: docs/proposals/2026-0013-...md` | [phase-3-batch-hot-reload-and-ecs-soa-migration.md](phases/phase-3-batch-hot-reload-and-ecs-soa-migration.md) |
| `S7` | Phase 4 | 宿主并行波 `TsfgJobDispatcherDesc` 委托与每槽 TLS Arena 确定性重放 | `tcfg`：`include/tsfg_runtime.h`、`runtime/c-abi/host-delegation-abi.zig`、`runtime/ecs/{work-stealing-pool,query-engine}.zig` | `S1` | `ECP: none` | [phase-4-host-delegation-and-external-vulkan.md](phases/phase-4-host-delegation-and-external-vulkan.md) |
| `S8` | Phase 4 | 外部 Vulkan 1.3 借用模式、零拷贝 `VkBuffer` 桥接与 W5 物理 GPU 验收矩阵 | `tcfg`：`include/tsfg_runtime.h`、`runtime/c-abi/host-delegation-abi.zig`、`runtime/gpu/{external-device,compute-dispatch,ecs-gpu-bridge}.zig` | `S7` | 触及 `contracts/abi.*` / `.github/workflows/` 时引用已批 `ECP 2026-0013` | [phase-4-host-delegation-and-external-vulkan.md](phases/phase-4-host-delegation-and-external-vulkan.md) |
| `S9` | Phase 5 | `.tprof` 情景跑测采样器与 `tsfgc optimize-tbc` 离线字节码 PGO（内联/Guard/~64 宏指令） | `tcfg`：`runtime/vm/{profiler-pgo,dispatch-macro,predecode}.zig`、`tooling/tsfgc/cmd-optimize-tbc.zig`、`include/tsfg_runtime.h` | `S2`、`S3` | `ECP: docs/proposals/2026-0014-...md` | [phase-5-bytecode-pgo-and-chunk-simd-opcodes.md](phases/phase-5-bytecode-pgo-and-chunk-simd-opcodes.md) |
| `S10` | Phase 5 | `OP_ECS_CHUNK_LEN` 修复与 `DynamicChunk` `vcol_*` 双 ISA 零 FMA 列向量算子 | `tcfg`：`compiler/core-ir/unified/bytecode/{bc-lower-stmt,bc-lower-calls}.cpp`、`runtime/vm/dispatch-simd.zig`、`runtime/bytecode/verifier.zig` | `S2`、`S9` | `ECP: docs/proposals/2026-0014-...md` | [phase-5-bytecode-pgo-and-chunk-simd-opcodes.md](phases/phase-5-bytecode-pgo-and-chunk-simd-opcodes.md) |
| `S11` | Phase 6 | 三档 AOT 配置（`dev-hotreload` / `release-patchable` `PatchRedirectTable` / `release-lto` post-`SROA` 内联） | `tcfg`：`include/tsfg_core_ir.h`、`compiler/core-ir/unified/aot/{aot-loop-simd,aot-shadow-frame,aot-llvm-emit}.cpp`、`tooling/tsfgc/{aot-linker,workspace-build}.zig` | `S3` | `ECP: docs/proposals/2026-0013-...md` | [phase-6-release-patchable-and-tpak-live-patching.md](phases/phase-6-release-patchable-and-tpak-live-patching.md) |
| `S12` | Phase 6 | `tsfgc pack-patch`、`.tpak` `Ed25519.verifyStrict` 冷态挂载与熔断回滚、契约注册表收口及双 ADR 归档 | `tcfg`：`tooling/tsfgc/cmd-tpak.zig`、`runtime/hot-reload/tpak-loader.zig`、`runtime/c-abi/hot-reload-abi.zig`、`contracts/registry.json`、`runtime/identity.zig`、`docs/adr/` | `S6`、`S10`、`S11` | `ECP: docs/proposals/2026-0013-...md` | [phase-6-release-patchable-and-tpak-live-patching.md](phases/phase-6-release-patchable-and-tpak-live-patching.md) |

## 3. 工程纪律与门禁（强制）

1. **ECP 先行准入铁律（`eng/ecp-gate.mjs`）**：
   - 任何修改 `contracts/**`、`contracts/registry.json`、`docs/adr/*.md`、`.github/workflows/*.yml` 或 `docs/r00-engineering-charter.md` 的提交区间，**不得在同一 PR 中新建或修改其所引用的 ECP**，且每次 PR 正文最多携带一行 `ECP: docs/proposals/2026-001X-....md`（因此 `ECP 2026-0013` 与 `ECP 2026-0014` 的受管契约/ADR 变更必须分属各自独立提交/PR 引用对应 ECP）。
   - Phase 1（`S1`–`S2`）、Phase 2 非契约部分（`S3` 及内部 `S4`）、Phase 4 纯 C-ABI 部分（`S7`）均不触碰受管边界，可在人工 Owner 审阅双 ECP 期间直接以 `ECP: none` 先行推进；触及 `contracts/` 或 `docs/adr/` 前，须先由 `@ifeuille` 将对应 ECP 状态切换为 `Status: accepted` 合入 `dev` 基线。
2. **真实策略校验命令（替代空入口脚本）**：
   - `eng/build-workspace-policy.mjs` 与 `eng/build-source-policy.mjs` 为纯 ESM 导出库（直接 `node ... --check` 无 CLI 入口）；每次提交后**必须**运行 `node --experimental-test-module-mocks --test tests/r00/workspace-policy-cli.test.mjs tests/r00/contract-compatibility-cli.test.mjs tests/r00/ecp-gate.test.mjs` 及 `committedTree` 源码策略断言。
3. **逐切片同步 `origin/dev` 与工作树回收**：每完成一个切片立即更新 [progress.md](progress.md) 与对应 `phases/phase-*.md`，提交并推送对应仓 `origin/dev`，回收全部临时构建产物与工作树。

## 4. 完结全量验收定义（Definition of Done）

1. **解释器与列算子性能指标（ECP-0014）**：
   - `N1` 三平面分栈 + 回边预算外提：标量/对象混合基准单核吞吐较 `24 B TypedVal` 基线提升 **`>= 2.2x`**，`GenGc` VM 栈根扫描耗时下降 **`>= 50%`**；
   - `N3` `.tprof` PGO 重写：复杂业务状态机已覆盖路径耗时收敛至原生 AOT 的 **`2.5x–4x`**，100% Guard Miss 零损回退 `unfused_stream`；
   - `N4` `DynamicChunk` `vcol_*` 列算子：`flagship-swarm-sim` 核心系统在 `"executionTier": "vm"` 下跑 10 万实体 60 帧，耗时达到全原生 AOT 的 **`1.1x–1.5x`** 以内，且 60 帧世界快照与 `AOT(x86-64-v2)` / `AOT(avx2)` **100% 逐位一致**。
2. **首版混跑、批次热重载、宿主委托与 `.tpak` 线上热更指标（ECP-0013 + ECP-0014）**：
   - `N2` 首版混跑：`AOT .tpkg -> VM .tpkg -> AOT .tpkg` 全类型（`@value`、`Span<f32>`、紧凑 `Array<u8>`、`Handle<T>`、闭包、WTF-8 字符串）64+ 轮年轻代移动 GC 压测零内存错误，帧 CRC32 与全 AOT 逐位一致；
   - `M1 + M2` 开发期热重载：3 模块 12 函数 60 FPS 并发热更零半帧撕裂、第 12 函数冲突时前 11 函数 100% All-or-Nothing 回滚；10 万存活实体 `@component` 增删改列原地迁移 100% 保留状态且 `countSoaPackedMismatches == 0`；
   - `M3` 宿主委托：外部线程池（`max_worker_slots = 8`）与外部 `VkDevice`/`VkBuffer` 零拷贝注入下 10 万实体 60 帧 CRC32 与内置调度器逐位一致，Mesa Lavapipe 及物理 GPU 驱动 `@gpu_kernel` 全绿；
   - `M4` 商业线上热更：`release-patchable` 未挂载补丁稳态帧耗时相比 `release-lto` 损耗 **`<= 1.5%`**；`.tpak` 任意 1 字节篡改 100% 被 `Ed25519.verifyStrict` / SHA-256 拦截（250+ 轮 Fuzz 0 崩溃）；挂载纯字节码 `.tpak` 实例与重编 `release-lto` 实例运行 10,000 帧世界快照 **100% 逐位一致**。
3. **跨平台 SDK 与治理门禁**：6 平台运行时静态库矩阵全绿，轻量 SDK `< 30 MB` 且 `tsfgc audit --sdk` 0 违规，双仓单测、策略检查、`contract-compatibility` 与 `ecp-gate` 100% 全绿，刷新架构文档与子系统 `README.md` 后归档。
