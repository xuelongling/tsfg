<!-- SPDX-License-Identifier: MIT -->

# Phase 6（可选精修）— `Wasm3` 式 `r0`/`fp0` 累加器、`FusionMask` 超指令与全专项收口

- **状态**：Pending（可选精修，Phases 1–5 完成后按边际 ROI 决定实施范围）
- **前置依赖**：Phase 1（[phase-1-preserve-none-l1i.md](phase-1-preserve-none-l1i.md)）与 Phase 4（[phase-4-tile-simd-64row.md](phase-4-tile-simd-64row.md)）
- **预估工期**：3–4 天
- **契约影响**：0 `contracts/**` 变更、0 `.tbc` 格式变更（仅 `runtime/vm/` 内部热表与预解码优化）
- **ROI 评级**：`B+`（锦上添花，主要服务 iOS 等零 JIT 热更中被修改的纯标量控制流/递归函数）

## 1. 目标与量化指标

- 在严守 `DISPATCH_TABLE*.run <= 32,768 B` L1i 红线的前提下，为纯解释零 `PROT_EXEC` 路径引入 **最多 1 个整数累加器 `r0` + 1 个浮点累加器 `fp0`**（`Wasm3` 架构，整数参数总计 `6 <= 8`，继续规避 LLVM 22 `#232957`/`#239045`）与 `256-bit FusionMask` 常用标量超指令。
- 纯解释器在非向量纯标量控制流/递归负载（`awfy-micro` / `awfy-macro`）再提速 **`20%–30%`**，`tsfg-vm-fast` GM22 收敛至 **`5.8–7.5 ms`**。
- 完成 `2026-12-vm-nextgen-v5-v7` 全量收口验收、架构文档刷新与专项归档。

## 2. 技术红线与设计约束

1. **严禁同类型多累加器变体爆炸**：
   - 限制最多 **`1` 个整数累加器 `r0` + `1` 个浮点累加器 `fp0`**（`fp0` 走独立 `%xmm0` 浮点通道，整数参数总数维持 `6 <= 8`）。
   - 禁止扩展至 2 个以上同类型累加器（会令单非交换算子变体从 `3` 暴增至 `10`，直接冲垮 `32 KiB` L1i）。
2. **L1i 硬门禁守卫**：每次新增累加器或超指令变体后立即复核 `DISPATCH_TABLE*.run` 反汇编总字节数，超过 **`32,768 B`** 或出现非冷 `callq` 回退即刻裁撤低频变体。
3. **`256-bit FusionMask` 预解码超指令**：仅融合基准画像中命中的高频标量二/三联组合（如加载-比较-分支、自增-比较-回边），零磁盘格式破坏。

## 3. 任务清单

- [ ] 采集 Phase 4 完成后的纯解释热点分布，筛选收益最高且 L1i 增量最小的 `r0`/`fp0` 变体与 `FusionMask` 组合。
- [ ] 在 `runtime/vm/dispatch-fast.zig` 引入 `r0` / `fp0` 尾调用变体（核验 `TAIL_CC` 整数参数 `= 6 <= 8`）。
- [ ] 在 `runtime/vm/predecode.zig` 接入 `256-bit FusionMask` 超指令重写并保持单步 `r01-t-fuel` 与 Trap 行号精确映射。
- [ ] 全专项最终收口验证：
  - `runtime` 单测、`tooling/tsfgc` 单测、`wasm32` 编译、全量相关 JS/Go 回归套件；
  - `200/200` AOT-vs-VM 差分、`391/391` 语言表面探针、`500` 轮 `--gc-stress`；
  - 三项守门微基准（`ecs-fragmented-sub32`、`cross-tier-vec-pingpong`、`nan-escape-bitcast`）；
  - 全量 22 项 + `--stencil` + `100k ECS SoA` + `vec3d-trs-skinning` + `--hybrid-aot` 基准矩阵回填。
- [ ] 刷新 `docs/benchmarks.md`、子系统 `README.md` 代码地图，经 `git mv` 将本专项迁入 `docs/plans/archive/2026-12-vm-nextgen-v5-v7/` 并同步更新 `docs/plans/README.md` 与 `docs/plans/archive/README.md`。

## 4. 验收门禁

- [ ] `DISPATCH_TABLE*.run` `.text <= 32,768 B` 且 `0` 非冷 `callq`，双臂防 `cmov` 审计 `PASS`。
- [ ] `awfy-micro` / `awfy-macro` 纯解释相对 Phase 4 提升 `20%–30%`；`tsfg-vm-fast` GM22 达到 `5.8–7.5 ms`（或记录按 ROI 跳过 Phase 6 并直接归档的决策依据）。
- [ ] 三项守门微基准与全量回归 `100%` 通过，`eng/ecp-gate.mjs` 返回 `passed`。
- [ ] 文档与归档目录符合 `eng/workspace-policy.json`，变更同步推送 `origin/dev`。
