<!-- SPDX-License-Identifier: MIT -->

# Phase 5 — 语义哈希 `--hybrid-aot` 混跑与无装箱 `__tsfg_ub_*` 跨层直调桥

- **状态**：Pending
- **前置依赖**：Phase 2（[phase-2-vreg-plane-fastcall.md](phase-2-vreg-plane-fastcall.md)，统一 `vregs[]` 16B 向量平面定型）
- **预估工期**：6–8 天
- **契约影响**：**1 次独立受控契约治理窗口**（先合入 `Status: accepted` 的新 ECP 文档扩展 `.tmeta` `fnSemanticHash` 与 `__tsfg_ub_*` 导出描述符，再合入实现；`TSFGR05B` 字节码格式保持 0 改动）
- **ROI 评级**：`S`（商业游戏生产热更终局架构，整帧逼近 `1.00x` 原生 AOT）

## 1. 目标与量化指标

- 借鉴 Unity HybridCLR DHE 与 `daScript` `SimFunction::aotFunction`，在现有 `HotPatchSlot`（`runtime/vm/types.zig`）与 `HotValVmBridge`（`runtime/hot-reload/cross-tier.zig`）底座上补齐**函数级差分混合执行闭环**。
- 真实热重载 / Mod 场景（95%+ 未改底层 ECS/物理/编解码函数 + 5% 热改逻辑函数）：未改函数继续直跑原生 AOT（`0.750 ms` 级），整帧实测收敛至 **`0.78–1.05 ms`**（目标守门 **`<= 1.15x` 全量原生 AOT**）。
- 无装箱跨层直调桥 `__tsfg_ub_*` 单次往返开销压至 **`~2 ns`**，跨层调用 `TsfgVal` 临时装箱分配计数 **`= 0`**。

## 2. 治理与跨子系统设计

1. **前置契约 ECP（两步合入）**：
   - 检查 `docs/proposals/` 下一个可用编号（当前最新为 `2026-0018`），新建并先合入 `Status: accepted` 的 ECP 提案覆盖 `.tmeta` `fnSemanticHash` 与 `__tsfg_ub_*` 导出符号契约变更；随后 PR 在描述单列 `ECP:` 行且不修改已接受 ECP 原文。
   - **严禁触碰 `TSFGR05B` 磁盘字节码格式与 `16B TsfgVal` 布局**。
2. **函数级归一化语义摘要（`fnSemanticHash`）**：
   - 在 `compiler/core-ir/` 对归一化 `HirFunction`（含其依赖的固定布局 `@value`/`@component` `layoutHash`）输出只读 64 位 `fnSemanticHash`（~200 行，零优化 Pass 改动），写入 `.tmeta` 与 AOT 符号描述符表。
3. **启动与热更自动分层绑定（`--hybrid-aot`）**：
   - 宿主静态链接（iOS/主机发行包）或动态加载上一次 AOT 模块后加载新版字节码 / `.tpak` 时，逐函数比对 `fnSemanticHash`：
     - 哈希未变函数保持 `FunctionCell` 指向原生 AOT 机器码（`1.00x` 原生速度）；
     - 哈希变化函数精准切换至 VM / `--stencil` / Tile-SIMD 执行。
4. **跨层无装箱 `__tsfg_ub_*` 直调桥**（`runtime/cross-tier/thunks.zig`、`aot-entry-emit.cpp`）：
   - 在现有 `HotValVmBridge` 旁路 `TsfgVal[64]` 装箱慢路径，为已知签名导出函数生成或复用签名分类轻量寄存器桥。
   - VM / `StencilCodeBuf` 直接传递 `&scalars[arg_base]` 与 16B 对齐 `&vregs[v_arg_base]` 定宽标量与向量指针直调原生 AOT 函数（严格区分同字节宽度的整型与浮点结构体 ABI，汲取 HybridCLR `MethodBridge` 踩坑经验）。

## 3. 任务清单

- [ ] 起草并先合入扩展 `.tmeta` `fnSemanticHash` 的契约治理 ECP 文档（`Status: accepted`）。
- [ ] 在 `compiler/core-ir/` 实现只读 64 位 `fnSemanticHash` 计算并写入 `.tmeta` 与 AOT 描述符（含 `layoutHash` 依赖传递）。
- [ ] 在 `aot-entry-emit.cpp` 与 `runtime/cross-tier/thunks.zig` 实现 `__tsfg_ub_*` 无装箱直调桥（支持标量、`Vec3f..Mat4f` `vregs[]` 指针与 `CompactObj8`）。
- [ ] 扩展 `runtime/hot-reload/cross-tier.zig` 与 `FunctionCell` 绑定逻辑支持 `--hybrid-aot` 自动逐函数差分分流。
- [ ] 入库守门微基准 **`cross-tier-vec-pingpong`**（100,000 次热更 VM 与未改 AOT 双向互传 `Vec3f` / `CompactObj8`）。
- [ ] 构造“95% 未改 + 5% 热改（含 ECS Query 与跨层互调）”端到端集成基准并验收。

## 4. 验收门禁与回退边界

- [ ] `eng/ecp-gate.mjs` 校验 `status="passed"`、`issues=[]`。
- [ ] `95% 未改 + 5% 热改` 集成基准整帧耗时 **`<= 1.15x` 全量原生 AOT**（目标 `0.78–1.05 ms`），跨层 `TsfgVal` 临时装箱次数 **`= 0`**。
- [ ] `cross-tier-vec-pingpong` 单次往返 **`~2 ns`**，`TsfgVal` 堆/栈装箱分配为 **`0`**。
- [ ] `layoutHash` 变更或签名不匹配时自动安全降级至回退桥/解释路径，严禁 ABI 错位调用。
- [ ] `runtime` / `tsfgc` 单测、热重载回归套件、`200/200` 差分、`500` 轮 `--gc-stress` 全量通过。
