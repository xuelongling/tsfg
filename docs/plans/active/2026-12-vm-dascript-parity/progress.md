<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-dascript-parity`

- **当前状态**：**Active — Wave 3（Wave V10）三轨已合入 `dev`（`2c5504bd`），`GM22` 达 `2.215 ms`、`GM23` 达 `2.248 ms`（超越 `2.50 ms` 冲刺线），全门禁与独占 CPU-0 矩阵收口，剩余长尾项交由 Wave 3B 收敛后归档**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../../archive/2026-12-vm-nextgen-v5-v7/progress.md)
- **基线提交（`tcfg` / 本地 `dev`）**：`f9e70396`（Wave 6：`47c776f8`；Wave 0：`daf1e03c`；Wave 1：`a6eb7fb4`；Wave 2：`0cfa9958`；Wave 3 三轨合入：`2c5504bd`）
- **工具链锁定**：Zig `0.17.1`（LLVM `22.1.8`），Windows x64 Tier-6 / Linux x64 `x86-64-v2` / ARM64 跨目标

## 阶段看板

| 阶段 | 执行单 | 状态 | 分支 / 提交 OID | 核心验收摘要 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | Done | `dev` @ `daf1e03c`（合入 `d8b4c9b8` + `fcf03e4a`） | 双轨零冲突合入；`HASH_MISMATCH=0`；`runtime` **`2,014/2,014`**；`hardening` **`6/6`**；`run-aot-diff` **`200/200`**；Linux ELF `182` / `25,734 B` / `0 callq` / `54 dual_jmp` |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | Done | `dev` @ `a6eb7fb4`（四轨合入 `9a388a5f` + 跨轨修复 `a6eb7fb4`） | **`suites-tsfg` `GM22`: `vm-stencil 3.064 ms`（`3.15x`）、`vm-fast 5.012 ms`（`2.85x`）**；`suites` `GM22`: `vm-stencil 6.442 ms`；`runtime` **`2,141/2,141`**（`+41` 缓存共 `2,182`）；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`200/200`**；500 轮 `--gc-stress` **`30/30 BAD=0`**；Linux ELF `182` / **`25,734 B`** / `0 callq` / `54 dual_jmp` |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | Done | `dev` @ `0cfa9958`（合入 `feat/v9-cv` `6a174204` + `feat/v9-oop` `de4a5cca` + `feat/v9-col` `2c187e2f`） | **`suites-tsfg` `GM22`: `vm-stencil 2.569 ms`、`GM23 2.584 ms`**；`suites` `GM22`: `vm-stencil 5.300 ms`；`vec3d-trs-skinning` `2.931 ms`；`clbg-binary-trees` `0.146 ms`；`awfy-storage` `0.632 ms`；`awfy-list` `1.084 ms`；`100k ECS` `auto 5.653 ms`；`compile_ns` `8.455 / 1.330 ms`；`runtime` **`2,263/2,263`**；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`200/200`**；`--gc-stress` **`36/36 BAD=0`**；Linux ELF `182` / **`26,970 B`** / `0 callq` / `54 dual_jmp` |
| **Phase 3（Wave V10）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | In Progress | `dev` @ `2c5504bd`（合入 `feat/v10-gc` `620ee1bb` + `feat/v10-cb` `0de34e65` + `feat/v10-oq` `8b9c9842`） | **`suites-tsfg` `GM22`: `vm-stencil 2.215 ms`、`GM23 2.248 ms`（达标并超越 `2.50 ms` 冲刺线）**；`awfy-deltablue` `0.950 ms`（`2.26x`）；`awfy-queens` `0.220 ms`（`8.67x`）；`awfy-richards` `8.510 ms`（`1.23x`）；`awfy-havlak` `511.930 ms`（`1.25x`）；`compile_ns` 冷 `6.921 / 1.084 ms`、热 **`2.469 / 0.684 ms`**；`runtime` **`2,298/2,298`**；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`22/22` (`BAD=0`)**；`--gc-stress` **`20/20 BAD=0`**；Linux ELF `182` / **`26,970 B`** / `0 callq` / `54 dual_jmp` |

## 关键指标快照（Wave 3 合入 `2c5504bd`，独占 CPU-0）

- `suites-tsfg` `GM21 / GM22 / GM23`（对照 Wave 2 `0cfa9958`）：
  - `vm-norm`（`--release=safe`）：`5.474 / 5.357 / 5.359 ms`（`5.433 / 5.314 / 5.298 ms`）
  - `vm-fast`（`--release=fast`）：`5.253 / 5.128 / 5.125 ms`（`5.197 / 5.072 / 5.054 ms`）
  - `vm-stencil`：**`2.237 / 2.215 / 2.248 ms`**（`2.615 / 2.569 / 2.584 ms`）
- `suites`（JS-compat）`GM21 / GM22 / GM23`（对照 Wave 2 `0cfa9958`）：
  - `vm-fast`：`14.238 / 13.204 / 12.665 ms`（`14.133 / 13.101 / 12.524 ms`）
  - `vm-stencil`：**`5.454 / 5.043 / 4.939 ms`**（`5.756 / 5.300 / 5.164 ms`）
- `100k x 60f ECS SoA`（CPU-0 五次中位，SHA-256 `1d87e2c9...` 逐位一致）：`auto` `vmVcol=6.026 ms`（`aotV2=5.665 ms`、`aotAvx2=4.470 ms`、`vm/aotV2=1.064x`、`vm/aotAvx2=1.348x`）；`v2` `vmVcol=6.620 ms`（`aotV2=5.630 ms`、`aotAvx2=4.741 ms`）
- 23 模块 Stencil 编译耗时（CPU-0）：冷 CLI 五次中位总计 **`6.921 ms`**（`6,920,600 ns`）、最大 **`1.084 ms`**（`awfy-deltablue`）；热进程内十五次中位总计 **`2.469 ms`**（`2,468,800 ns < 2.50 ms`）、最大 **`0.684 ms`**（`awfy-deltablue` `77/78` 函数，`awfy-cd` `0.584 ms` `48/49`）
- `DISPATCH_TABLE*.run`（Linux ELF `x86_64_v2`）：`182` 项 / **`26,970 B <= 32,768 B`**、`callq=0`、`dual_jmp=54`、`fma=0`、`ymm_zmm=0`、`vex=0`；Win64 PE（fast / safe `tsfg-vm.exe` & `tsfg_runtime.dll`）：`fma=0`、`ymm_zmm=0`、`vex=0`
- 门禁：`runtime` 单测 **`2,298/2,298`**（`17/17` 步骤，0 泄漏）；`tsfgc` 单测 **`64/64`**；`hardening-and-release-gates` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200 MATCH`**；4 模 `.tbc` 差分 **`22/22`**（`CHK_BAD=0, FUEL_BAD=0`，已知 `awfy-list` 历史 `insns` 差 `1319453/2479693`）；`--gc-stress`（9 项 `500`r + `havlak` `5`r，`pure` + `--stencil`）**`20/20 OK`（`BAD=0`）**

## 会话接力入口

1. Wave 3 三轨（`feat/v10-gc` `620ee1bb`、`feat/v10-cb` `0de34e65`、`feat/v10-oq` `8b9c9842`）零冲突合入 `dev` @ `2c5504bd`（`tree 1bab8f3a`），`contracts/**` 与 `compiler/core-ir/sources.json` `0` diff；3 个 Wave 3 临时工作树、分支与构建目录已回收。
2. 全量双布局重建（25 对初始同步 + `runtime --release=safe` 刷新 8 对，`HASH_MISMATCH=0`）、全部门禁与独占 CPU-0 矩阵完成；仓内无残留 `.zig-cache`。
3. 剩余北极星细微缺口（供 Wave 3B 收敛评估）：`awfy-richards`（`8.510` vs `8.50 ms`，`+0.010 ms`）、`awfy-storage`（`0.601` vs `0.52 ms`，`+0.081 ms`）、`100k ECS auto`（`6.026` vs `5.90 ms`，`+0.126 ms`，同轮 `aotV2`/`aotAvx2` 亦波动 `+2.5%~+4.0%`）、冷 CLI `compile_ns`（`6.921 / 1.084 ms` vs `< 2.50 / < 0.50 ms`）、热进程内 `compile_ns` 单模块最大（`0.684 ms` vs `< 0.50 ms`）、以及 3 项整核 Tile 旁路噪声平手（`20/23` `st <= fast`）。
