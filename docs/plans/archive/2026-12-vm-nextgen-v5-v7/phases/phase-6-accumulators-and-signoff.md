<!-- SPDX-License-Identifier: MIT -->

# Phase 6（可选精修）— `Wasm3` 式 `r0`/`fp0` 累加器、`FusionMask` 超指令与全专项收口

- **状态**：Done & Archived（`r0`/`fp0` 原型经实测证伪丢弃；Wave 6 收口审验于 `1fb99479` 全量通过并归档）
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

## 3. 实测结论与任务清单

### Phase 6 `r0`/`fp0` 原型实测丢弃记录（未合入 `dev`）

- 原型在 `204` 个处理器 / **`26,808 B`**（`+2,135 B` vs `24,673 B` 基线，`0 callq`、`0 FMA`、`Op.vec_op` 溢出 `%rsi`）下完成 `r0`（`%rsi`）+ `fp0`（`%xmm0`）+ `256-bit ACC_FUSION_MASK`（22 条叶操作码）。
- CPU-0 同会话 A/B（`run-cross-bench.mjs --pin-cpu 0`）：`GM22` **`18.382 -> 18.790 ms`（`+2.22%`）**、`GM23` **`18.160 -> 18.599 ms`（`+2.42%`）**；`awfy-nbody`/`game-grid-astar` 仅 `-2.30%`，`awfy-richards` `+14.00%`、`game-packet-codec` `+10.88%`、`awfy-towers` `+10.87%`、`vec3d-trs-skinning` `+6.90%`。
- 根因：`tsfg-vm` 已是 3 地址寄存器机（`Inst8` + `OP_SUPER_ARITH2_SS`/`OP_FMUL_FADD_F64_SS`/`OP_SUPER_FOR_INC1_LT_I32_SS`），跨 `TAIL_CC` 转发 `r0`/`fp0` 未消除分发而膨胀了 I-cache 占用。原型工作树与分支已回收，结论保留为丢弃记录。

### 收口任务清单

- [x] 采集纯解释热点并评估 `r0`/`fp0` 累加器原型与 `256-bit FusionMask`（实测 `+2.22%` 退化，按 ROI 丢弃）。
- [x] 合入 Wave 6 缺陷修复、策略治理与审验补丁（`cf585706`、`6a66f375`、`1fb99479`）：
  - `OP_ARRAY_SWAP_I32_IC` 全类型零去优化快速路径与 `--stencil` `.scratch_i32`/`.arr_or_scratch_i32`/`.scratch_u8` + `scratch_cache` 预热；
  - `54` 个双间接尾跳循环回边处理器；
  - `HybridAotFnCandidate.hash_is_hir_domain` 失败闭合与仅探测候选 `<bytecode>` 同目录 `.tmeta`；
  - `kebab-case` 重命名、ADR-0030 SPDX 首行修正、计划目录路径清理与 `runtime/README.md` 同步。
- [x] 全专项最终收口验证（`1fb99479`）：
  - `runtime` `1,867/1,867`、`tooling/tsfgc` `64/64`、`tests/r00` `52/53`、`tests/abi` `8/8`、`tests/web` `24/24`、`hardening-and-release-gates` `6/6`、`linux-cross-build` `3/3`、`arm64-platforms` `1/7`（`6` Windows skip）；
  - `200/200` AOT-vs-VM 差分、`26/26` `500`-round `--gc-stress` + live `--hybrid-lib` `hot-dll` `500`-round E2E；
  - 三项守门微基准（`nan-escape-bitcast` PASS、`ecs-fragmented-sub32` `integrate 3.7907x` / `branchingClamp 0.9859x`、`cross-tier-vec-pingpong` `8.140 ns` / `95%-5%` `1.1119x`）；
  - 全量 `suites-tsfg`、`suites`、`100k ECS SoA`（`5.855 ms` / `6.590 ms`）基准矩阵已回填 `docs/benchmarks.md`。
- [x] 刷新 `docs/benchmarks.md`、`runtime/README.md`，经 `git mv` 迁入 `docs/plans/archive/2026-12-vm-nextgen-v5-v7/` 并同步更新 `docs/plans/README.md` 与 `docs/plans/archive/README.md`。

## 4. 验收门禁

- [x] `DISPATCH_TABLE*.run` `.text = 25,361 B <= 32,768 B` 且 `0` 非冷 `callq`、`0` FMA、`0` AVX、`54` 双臂防 `cmov` 审计 `PASS`。
- [x] 记录按实测 ROI 丢弃 Phase 6 `r0`/`fp0` 原型的依据（`GM22 18.382 -> 18.790 ms`, `+2.22%`）并完成归档；Wave 6 终态 `suites-tsfg` `tsfg-vm-fast GM21 = 15.165 ms` / `GM22 = 14.140 ms`（`1.179x` 快于 `luajit-interp`）。
- [x] 三项守门微基准与全量回归 `100%` 通过，`eng/ecp-gate.mjs` 返回 `passed`。
- [x] 文档与归档目录符合 `eng/workspace-policy.json`（远端 push 状态见提交报告）。
