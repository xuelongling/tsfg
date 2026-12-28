<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-dascript-parity`

- **当前状态**：**Active — Wave 2（Wave V9）三轨已合入 `dev`（`0cfa9958`），全门禁与独占 CPU-0 矩阵收口，准备启动 Wave 3 收敛与签收**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../../archive/2026-12-vm-nextgen-v5-v7/progress.md)
- **基线提交（`tcfg` / 本地 `dev`）**：`f9e70396`（Wave 6：`47c776f8`；Wave 0：`daf1e03c`；Wave 1：`a6eb7fb4`；Wave 2 三轨合入：`0cfa9958`）
- **工具链锁定**：Zig `0.17.1`（LLVM `22.1.8`），Windows x64 Tier-6 / Linux x64 `x86-64-v2` / ARM64 跨目标

## 阶段看板

| 阶段 | 执行单 | 状态 | 分支 / 提交 OID | 核心验收摘要 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | Done | `dev` @ `daf1e03c`（合入 `d8b4c9b8` + `fcf03e4a`） | 双轨零冲突合入；`HASH_MISMATCH=0`；`runtime` **`2,014/2,014`**；`hardening` **`6/6`**；`run-aot-diff` **`200/200`**；Linux ELF `182` / `25,734 B` / `0 callq` / `54 dual_jmp` |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | Done | `dev` @ `a6eb7fb4`（四轨合入 `9a388a5f` + 跨轨修复 `a6eb7fb4`） | **`suites-tsfg` `GM22`: `vm-stencil 3.064 ms`（`3.15x`）、`vm-fast 5.012 ms`（`2.85x`）**；`suites` `GM22`: `vm-stencil 6.442 ms`；`runtime` **`2,141/2,141`**（`+41` 缓存共 `2,182`）；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`200/200`**；500 轮 `--gc-stress` **`30/30 BAD=0`**；Linux ELF `182` / **`25,734 B`** / `0 callq` / `54 dual_jmp` |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | Done | `dev` @ `0cfa9958`（合入 `feat/v9-cv` `6a174204` + `feat/v9-oop` `de4a5cca` + `feat/v9-col` `2c187e2f`） | **`suites-tsfg` `GM22`: `vm-stencil 2.569 ms`、`GM23 2.584 ms`**；`suites` `GM22`: `vm-stencil 5.300 ms`；`vec3d-trs-skinning` `2.931 ms`（`5.75x` vs W1）；`clbg-binary-trees` `0.146 ms`（`4.71x`）；`awfy-storage` `0.632 ms`（`2.75x`）；`awfy-list` `1.084 ms`（`1.91x`）；`100k ECS` `auto 5.653 ms`；`compile_ns` `8.455 / 1.330 ms`；`runtime` **`2,263/2,263`**；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`200/200`**；`--gc-stress` **`36/36 BAD=0`**；Linux ELF `182` / **`26,970 B`** / `0 callq` / `54 dual_jmp` |
| **Phase 3（Wave V10）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | Ready | 待 Wave V10 开工 | 收敛剩余北极星缺口（`GM22` 冲刺 `2.50 ms`、`deltablue`/`richards`/`storage`/`queens`、`compile_ns`）、文档刷新、归档 |

## 关键指标快照（Wave 2 合入 `0cfa9958`，独占 CPU-0）

- `suites-tsfg` `GM21 / GM22 / GM23`（对照 Wave 1 `a6eb7fb4`）：
  - `vm-norm`：`5.433 / 5.314 / 5.298 ms`（`5.393 / 5.279 / 5.260 ms`）
  - `vm-fast`：`5.197 / 5.072 / 5.054 ms`（`5.134 / 5.012 / 4.990 ms`）
  - `vm-stencil`：**`2.615 / 2.569 / 2.584 ms`**（`3.145 / 3.064 / 3.300 ms`）
- `suites`（JS-compat）`GM21 / GM22 / GM23`（对照 Wave 1 `a6eb7fb4`）：
  - `vm-norm`：`15.007 / 13.908 / 13.299 ms`（`15.304 / 14.163 / 13.522 ms`）
  - `vm-fast`：`14.133 / 13.101 / 12.524 ms`（`14.381 / 13.316 / 12.710 ms`）
  - `vm-stencil`：**`5.756 / 5.300 / 5.164 ms`**（`7.056 / 6.442 / 6.716 ms`）
- `100k x 60f ECS SoA`（CPU-0 五次中位，SHA-256 `1d87e2c9...` 逐位一致）：`auto` `vmVcol=5.653 ms`（`aotV2=5.447 ms`、`aotAvx2=4.360 ms`、`vm/aotV2=1.038x`、`vm/aotAvx2=1.297x`）；`v2` `vmVcol=6.425 ms`
- 23 模块 Stencil 编译耗时（CPU-0 五次中位，`initial == cumulative`）：总计 **`8.455 ms`**（`8,455,400 ns`），单模块最大 **`1.330 ms`**（`1,329,600 ns`，`awfy-deltablue`），7 个整核 Tile 旁路模块为 `0 ns`，稳态 `vecStoreAllocs=0`
- `DISPATCH_TABLE*.run`（Linux ELF `x86_64_v2`）：`182` 项 / **`26,970 B <= 32,768 B`**、`callq=0`、`dual_jmp=54`、`FMA=0`、`YMM/ZMM=0`、`VEX=0`；Win64 PE（fast / safe）：`FMA=0`、`YMM/ZMM=0`、`VEX=0`
- 门禁：`runtime` 单测 **`2,263/2,263`**（`17/17` 步骤，0 泄漏）；`tsfgc` 单测 **`64/64`**；`hardening-and-release-gates` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200 MATCH`**；4 模 `.tbc` 差分 **`200/200 MATCH`**；`--gc-stress`（17 项 `500`r + `havlak` `5`r，`pure` + `--stencil`）**`36/36 BAD=0`**

## 会话接力入口

1. Wave 2 三轨（`feat/v9-cv` `6a174204`、`feat/v9-oop` `de4a5cca`、`feat/v9-col` `2c187e2f`）零冲突合入 `dev` @ `0cfa9958`（`tree 9d069daf`），`contracts/**` 与 `compiler/core-ir/sources.json` `0` diff；3 个 Wave 2 临时工作树、分支与构建目录已回收（释放 `+9.73 GB`）。
2. 全量双布局重建（`18` 对 SHA-256 `HASH_MISMATCH=0`）、全部门禁与独占 CPU-0 矩阵一次性通过（`hardening` 并发期间曾发生一次临时文件 `EBUSY` 清理冲突，独立重跑 `6/6` 通过）。
3. Wave 3（Phase 3）收敛候选：`suites-tsfg` `GM22` 距 `2.50 ms` 冲刺目标仅差 **`+0.069 ms`**；单负载北极星缺口为 `awfy-deltablue`（`2.148` vs `1.10 ms`）、`awfy-richards`（`10.462` vs `8.50 ms`）、`awfy-queens`（`1.904` vs `1.10 ms`）、`awfy-storage`（`0.632` vs `0.52 ms`）、`game-grid-astar`（`44.422` vs W1 `38.579 ms`）以及 23 模块 Stencil 编译耗时（总计 `8.455 ms` / 最大 `1.330 ms`）。
