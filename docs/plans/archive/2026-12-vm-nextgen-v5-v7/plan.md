<!-- SPDX-License-Identifier: MIT -->

# tsfg-vm 下一代性能优化专项方案（V5–V7 / Phases 1–6）

- **专项代号**：`2026-12-vm-nextgen-v5-v7`
- **状态**：Archived — Complete (Post-Archival Review & Fixes Landed)
- **前置完成专项**：[`2026-12-zig-0-17-1-upgrade`](../../archive/2026-12-zig-0-17-1-upgrade/plan.md)（Phase 0，[ECP 2026-0018](../../../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md) / [ADR-0029](../../../adr/0029-zig-0-17-1-runtime-baseline.md)）
- **实施基线提交**：`tcfg` (`dev`): `619fe054f7db531cfa8941030979632deb949494`（`V4-Zig0171`，Zig `0.17.1` / LLVM `22.1.8`）
- **目标平台锚点**：AMD EPYC 9754 128-Core Processor（Windows x64 Tier-6，`--pin-cpu 0`）+ Linux x64 / ARM64（`linux-aarch64-gnu`、`macos-arm64`、`android-arm64`）+ 零 `PROT_EXEC` 平台（`ios-arm64`、Wasm、小游戏）

## 1. 目标与核心架构决策（D1–D8）

在 Phase 0（Zig `0.17.1` 工具链升级）收口后，本专项围绕**纯解释零 `PROT_EXEC` 档**、`W^X` **单遍基线档（`--stencil`）**与**生产热重载混合终局档（`--hybrid-aot`）**三条执行赛道，按拓扑硬依赖与单位工期量化 ROI 依次交付 Phases 1–6：

| 决策域 | 定案路线 | 否决方案 | 关键依据与边界 |
| :--- | :--- | :--- | :--- |
| **D1. 工具链基线** | 锁定 **Zig `0.17.1`（LLVM `22.1.8`）**（Phase 0 已落地） | 停留在 Zig `0.16` 手写多平台汇编桩；或直上 `0.17.0` / `0.18.0-dev` | 原生支持 `x86_64_preserve_none` / `aarch64_preserve_none` 并对齐 `tsfg-aot` 的 LLVM `22.1.x` |
| **D2. 热表容量与调用约定** | Phase 1 先物理剥离冷分支将 `DISPATCH_TABLE*.run` 压至 `<= 22 KiB`，再原子切换 `TAIL_CC` 至 `preserve_none` 并同步重映射 Stencil 基址（整数参数 `<= 8`） | 在 `30,613 B` 余量仅 `2,155 B` 上堆砌新指令；或使用 11–12 个整数参数 | 保护 `32 KiB` L1i 预算；物理规避 LLVM 22 `#232957`（第 12 参数被 `%rax` 覆盖）与 `#239045`（`%r11` 栈探测覆盖） |
| **D3. 向量物理表示** | 热路径去句柄化 + 逃逸边界惰性物化：`Vec2f` 保持 `scalars[]` 64-bit 内联不变；`Vec3f`/`Vec4f`/`Quatf`（1 槽）与 `Mat4f`（4 槽）驻留 `VmRegFile` 独立 16B 对齐第三平面 `vregs[]`；`rt.vec_store` 降级为仅逃逸时惰性物化的冷后备池并补齐水位回收 | 继续使用外部 `rt.vec_store` 句柄池；或在 `scalars[]` 内按偶数槽展开 `Mat4f` 为连续 8 槽 | 消除 `50x–66x` 3D 向量悬崖，杜绝 `Inst8` `u8` 溢出与 GC 伪指针扫描；对 `include/tsfg_runtime.h`、`16B TsfgVal` 与宿主 C-ABI 保持 0 破坏 |
| **D4. Stencil 2.0 模型** | 预解码期循环头固定寄存器着色（回边 0 洗牌）+ 基本块内单遍 `CacheState` 寄存器转发，拆分 `runtime/vm/stencil-x64.zig`（后续 `stencil-arm64.zig`），收敛在 ~1.5k 行，配冷热双缓冲 + 惰性 `+qNaN` + 同 Slab `call rel32` + Win64 `RtlAddFunctionTable` | 维持无寄存器驻留的 Sparkplug 式模板拼接；或引入重型多遍 SSA/图着色 JIT | 消除 4.5 周期 STLF 内存往返与每步 `ucomisd` 税，将 `--stencil` 从 `16.036 ms` 推进至 `2.0–3.2 ms` |
| **D5. 零 JIT 密集计算** | DuckDB/Velox/numexpr 式 `64-Row` L1d 常驻瓦片 SIMD 微内核（`u64` 条件位掩码、`< 32` 实体短块熔断、`CBQN` 式整批计数排序空间网格原语） | 仅扩充单算子 `vcol_*`；或盲目使用 `>= 4096` 大批尺寸溢出 L1d | 在 iOS/主机/小游戏 **100% 零 `PROT_EXEC`** 约束下，令 100k ECS SoA 与 Boids 逼近原生 AVX2 AOT 的 `1.15x–1.60x` |
| **D6. 跨平台 Stencil 边界** | x86-64 Stencil 2.0 收口后通过 **Phase 3B** 扩展 ARM64 NEON 后端（覆盖 `linux-aarch64-gnu`、`macos-arm64` `MAP_JIT`、`android-arm64` 16KB 页对齐）；`ios-arm64`/Wasm 永不启用 Stencil | 在 iOS 尝试动态可执行页；或在 x86-64 未稳前双端同时重写后端 | 对齐 `ECP 2026-0015`/`2026-0016` 平台分级策略与 App Store 零 JIT 铁律 |
| **D7. 生产热更终局** | HybridCLR DHE + daScript 函数级 `fnSemanticHash` 差分混合执行（`--hybrid-aot`）+ 无装箱 `__tsfg_ub_*` 跨层直调桥（独立契约治理窗口落地） | 热重载时整模块退回解释器；或跨层调用继续经 `TsfgVal` 装箱编组 | 95%+ 未改引擎/ECS/物理代码保持 `1.00x` 原生 AOT（`0.750 ms` 级），整帧收敛至 `0.78–1.05 ms` |
| **D8. 多累加器标量精修** | `Wasm3` 式 `r0`/`fp0` 单整 + 单浮尾调用累加器与 `256-bit FusionMask` 超指令定为 Phase 6 可选收尾项 | 前置实施多累加器；或扩充至 2 个以上同类型累加器导致变体 `3 -> 10` 爆炸 | 严守 L1i 体积预算，在前五步兑现核心收益后按需收口 |

## 2. 三条不可逆拓扑硬依赖链

1. **依赖链 A（L1i 容量前置）**：Phase 0（已完成）-> Phase 1（冷尾剥离至 `<= 22 KiB` + `preserve_none` + 双臂防 `cmov` 门禁）-> Phase 2 / Phase 4 / Phase 6。当前 `DISPATCH_TABLE*.run` 为 `30,613 B`，距离 `32,768 B` 红线仅余 `2,155 B`，须先腾退空间。
2. **依赖链 B（16B 向量平面前置）**：Phase 2（独立 `vregs[]` 平面 + 逃逸惰性物化 + 零栈帧 `FASTCALL`）-> Phase 3（Stencil 2.0 XMM 驻留）、Phase 4（Tile-SIMD / Boids）与 Phase 5（`--hybrid-aot` 无装箱桥）。
3. **依赖链 C（零契约红利带优先）**：Phases 1–4 在 **0 `TSFGR05B` 格式破坏、0 `contracts/**` 变更、0 C++ 前端侵入** 的纯运行时/预解码层闭环交付；唯一涉及 `.tmeta` 与 C++ `compiler/core-ir` 的 Phase 5 独立安排单次契约 ECP 治理窗口。

## 3. 七大底层架构层修改影响面（Blast Radius）

| 架构层与核心模块 | Phases 1–4（纯 VM 核心提速） | Phase 5（`--hybrid-aot`） | 隔离机制与风险控制 |
| :--- | :--- | :--- | :--- |
| **L1. C++ 前端、Core HIR 与字节码生成**（`compiler/core-ir/unified/bytecode/*`） | 0% 改动 | 仅新增只读 `fnSemanticHash`（~200 行） | 零 IR 语义侵入 |
| **L2. 磁盘字节码与校验器**（`contracts/bytecode/*`、`runtime/bytecode/verifier.zig`） | 0% 格式与操作码改动 | 0% 格式与操作码改动 | 预解码侧表吸收，旧字节码免重编直跑 |
| **L3. 外部 C-ABI、`16B TsfgVal` 与 `.tmeta`**（`include/tsfg_runtime.h`、`values.zig`、`vec-binary-abi.zig`） | 0% 契约改动 | 扩展 `.tmeta` `fnSemanticHash` 与 `__tsfg_ub_*` 导出符号（1 次契约 ECP） | `rt.vec_store` 逃逸惰性物化屏蔽外部层 |
| **L4. 分代移动式 GC、对象模型与 ECS**（`gen-gc.zig`、`nursery.zig`、`runtime/ecs/*`） | 0% 布局与根扫描逻辑改动 | 0% 布局与根扫描逻辑改动 | `vregs[]` 与 `TileReg` 免 GC 扫描 |
| **L5. VM 寄存器堆、调用帧与预解码器**（`reg-file.zig`、`call-frames.zig`、`predecode*.zig`） | 中度扩展（`vregs[]`、向量形参拷入、`vreg_map`、64-Row 循环识别，~900–1,400 行） | 0 改动 | 封闭在 `runtime/vm/` 内部 |
| **L6. VM 热分发器、Stencil 2.0 与 Tile 微内核**（`dispatch-fast.zig`、`stencil-{x64,arm64}.zig`、`dispatch-tile-simd.zig`） | 主要工作量（拆出 `stencil-x64.zig` ~1.5k 行） | 增补 `__tsfg_ub_*` 调用分支 | 可经 `--no-stencil` 与瓦片回退开关单点熔断 |
| **L7. DAP、无栈协程与热更桥**（`vm-inspector.zig`、`debug-exec.zig`、`runtime/cross-tier/*`） | 定点读取适配（~150 行，断点靠脏寄存器排空契约） | 在 `HotValVmBridge` 扩展无装箱直调桥（~600–900 行） | 调试器与协程无需感知物理寄存器分配 |

## 4. 分阶段路线图与目标水位

| 阶段 | 执行单 | 前置依赖 | 预估工期 | 契约影响 | 核心目标（AMD EPYC 9754，`V4-Zig0171` 锚点） |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Phase 1** | [phase-1-preserve-none-l1i.md](phases/phase-1-preserve-none-l1i.md) | Phase 0 | 1.5–2 天 | 0 契约 diff | `DISPATCH_TABLE*.run` `30,613 B -> <= 22,528 B`；原子切换 `TAIL_CC` 至 `preserve_none` 并重映射 Stencil 基址；双臂防 `cmov` 审计；`vm-fast` GM22 `18.525 -> 15.8–16.8 ms` |
| **Phase 2** | [phase-2-vreg-plane-fastcall.md](phases/phase-2-vreg-plane-fastcall.md) | Phase 1 | 3–5 天 | 0 `.tbc`/契约 diff | `vregs[]` 16B 第三向量平面 + 逃逸惰性物化 + 零栈帧 `FASTCALL`；`vec3d-trs-skinning` `115.383 / 118.926 -> 9–12 / 4.5–6.0 ms`；`vec_store` 热路径分配归 0；`vm-fast` GM22 `12.5–14.0 ms` |
| **Phase 3** | [phase-3-stencil-2-x64-arm64.md](phases/phase-3-stencil-2-x64-arm64.md) | Phase 2 | 4–6 天（3B 另计） | 0 契约 diff | 拆分 `stencil-x64.zig`；单遍 `CacheState` + 冷热双缓冲 + 惰性 `+qNaN` + 预头外提 + 同 Slab `call rel32` + Win64 `RtlAddFunctionTable` + `V4-E` 22/22 覆盖；`--stencil` GM22 `16.036 -> 2.0–3.2 ms`；派生 Phase 3B ARM64 NEON |
| **Phase 4** | [phase-4-tile-simd-64row.md](phases/phase-4-tile-simd-64row.md) | Phases 1, 2 | 5–7 天 | 0 `.tbc`/契约 diff | 零 `PROT_EXEC` `64-Row` L1d 瓦片 SIMD 微内核 + `u64` 掩码 + `< 32` 短块熔断 + 整批计数排序空间网格原语；100k ECS SoA `27.688 -> 3.8–5.2 ms`；`game-ecs-boids` `32.836 -> 2.8–4.5 ms`；纯解释 GM22 `7.8–9.8 ms` |
| **Phase 5** | [phase-5-hybrid-aot-unboxed-bridge.md](phases/phase-5-hybrid-aot-unboxed-bridge.md) | Phase 2 | 6–8 天 | 1 次契约 ECP | 函数级 `fnSemanticHash`（`--hybrid-aot`）+ 无装箱 `__tsfg_ub_*` 跨层直调桥（~2 ns 往返，0 `TsfgVal` 装箱）；95% 未改 + 5% 热改整帧 `0.78–1.05 ms`（`<= 1.15x` AOT 守门目标） |
| **Phase 6** | [phase-6-accumulators-and-signoff.md](phases/phase-6-accumulators-and-signoff.md) | Phases 1, 4 | 3–4 天（可选） | 0 契约 diff | `Wasm3` 式 `r0`/`fp0` 单整 + 单浮尾调用累加器 + `256-bit FusionMask` 超指令；纯解释 GM22 收敛至 `5.8–7.5 ms`；三项守门微基准全量验收与归档收口 |

## 5. 全局验收红线与守门微基准

1. **正确性与确定性红线**：全程严守零 FMA（`@setFloatMode(.strict)`）、单步精确 `r01-t-fuel`、IEEE-754 规范化 `+qNaN` 逐比特对齐、`200/200` AOT-vs-VM 差分、`391/391` 语言表面探针零缺口及 `500` 轮 `--gc-stress` 零悬垂引用。
2. **工具链与回归门禁**：基于 Zig `0.17.1`，每阶段收口执行 `runtime` 单测（基线 `1,651/1,651`）、`tooling/tsfgc` 单测（基线 `62/62`）、`tests/r00/workspace-policy-cli.test.mjs`、`eng/ecp-gate.mjs` 与目标基准复测。
3. **三项专抓副作用的守门微基准（随 Phases 3–5 入库）**：
   - `ecs-fragmented-sub32`：单 Archetype 活跃实体 `4–24` 个（`< 32`），校验 Phase 4 短块熔断零负优化（`>= 1.00x`）。
   - `cross-tier-vec-pingpong`：100,000 次热更 VM 与未改 AOT 双向互传 `Vec3f` / `CompactObj8`，校验 Phase 5 无装箱直调桥单次往返稳定 `~2 ns` 且 `TsfgVal` 装箱分配为 `0`。
   - `nan-escape-bitcast`：循环中途 `break`、`DataView.setFloat64` 位重解释、`-0.0` 符号保留与 sNaN 传播，校验 Phase 3 惰性 `+qNaN` 与 AOT `100%` 逐比特一致。
4. **交付与归档策略**：日常改动经本地核验后同步并推送 `origin/dev`；`dev -> main` 由人工完成；Phases 1–6 全量验收并刷新架构文档后 `git mv` 至 `docs/plans/archive/2026-12-vm-nextgen-v5-v7/`。
