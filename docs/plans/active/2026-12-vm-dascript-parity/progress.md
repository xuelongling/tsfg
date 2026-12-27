<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-dascript-parity`

- **当前状态**：**Active — Wave 0 已合入 `dev`（`daf1e03c`），准备并行启动 Wave V8 四轨**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../../archive/2026-12-vm-nextgen-v5-v7/progress.md)
- **基线提交（`tcfg` / 本地 `dev`）**：`f9e70396`（Wave 6：`47c776f8`；Wave 0 合入：`daf1e03c`）
- **工具链锁定**：Zig `0.17.1`（LLVM `22.1.8`），Windows x64 Tier-6 / Linux x64 `x86-64-v2` / ARM64 跨目标

## 阶段看板

| 阶段 | 执行单 | 状态 | 分支 / 提交 OID | 核心验收摘要 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | Done | `dev` @ `daf1e03c`（合入 `d8b4c9b8` + `fcf03e4a`） | 双轨零冲突合入；`HASH_MISMATCH=0`（25 对 SHA-256 一致，含 Core-IR）；`runtime` **`17/17`（`2,014/2,014`）**；`hardening-and-release-gates` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200 MATCH`**；Linux ELF `182` / **`25,734 B`** / `0 callq` / `54 dual_jmp` / `0 FMA/AVX/VEX`；独占 CPU-0 基线写入 `.swarm/BASELINE.json` |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | Ready | 待 Wave V8 开工 | 四轨并行核心性能突破 |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | Planned | 待 Wave V8 收口 | 长尾热点定点狙击 |
| **Phase 3（Wave V10）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | Planned | 待 Wave V9 收口 | 全量验收、文档刷新、归档 |

## 关键基线指标（Wave 0 合入 `daf1e03c`，独占 CPU-0）

- `suites-tsfg` `GM21 / GM22 / GM23`（对照 `f9e70396`）：
  - `vm-norm`：`16.629 / 15.504 / 15.506 ms`（`16.483 / 15.372 / 15.373 ms`）
  - `vm-fast`：`15.325 / 14.282 / 14.271 ms`（`15.178 / 14.144 / 14.138 ms`）
  - `vm-stencil`：`10.254 / 9.654 / 9.353 ms`（`10.178 / 9.577 / 9.283 ms`）
- `suites`（JS-compat）`GM21 / GM22 / GM23`（对照 `f9e70396`）：
  - `vm-norm`：`21.585 / 19.976 / 19.754 ms`（`21.873 / 20.219 / 19.982 ms`）
  - `vm-fast`：`19.892 / 18.413 / 18.195 ms`（`20.221 / 18.689 / 18.457 ms`）
  - `vm-stencil`：`14.299 / 13.340 / 12.745 ms`（`14.482 / 13.495 / 12.887 ms`）
- `100k x 60f ECS SoA`（SHA-256 `1d87e2c9...` 逐位一致）：`auto` `vmVcol=5.431 ms` / `aotV2=4.835 ms` / `aotAvx2=3.121 ms`；`v2` `vmVcol=6.244 ms` / `aotV2=4.779 ms` / `aotAvx2=3.119 ms`
- 23 模块 Stencil 编译耗时：总计 **`10.150 ms`**（`10,149,800 ns`），单模块最大 **`1.579 ms`**（`1,579,300 ns`，`awfy-deltablue`），稳态 `vecStoreAllocs=0`
- `DISPATCH_TABLE*.run`（Linux ELF）：`182` 项 / `25,734 B <= 32,768 B`、`0 callq`、`0 FMA`、`0 AVX`、`0 VEX`、`54 dual_jmp`
- 门禁：`runtime` 单测 **`2,014/2,014`**（`17/17`）；`hardening-and-release-gates` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200 MATCH`**

## 会话接力入口

1. Wave 0（`d8b4c9b8` + `fcf03e4a`）已合入 `dev` @ `daf1e03c`，双布局 canonical 产物、Core-IR staging、全部门禁与独占 CPU-0 基线（`.swarm/BASELINE.json`、`.swarm/LEADERBOARD.md`）均已收口。
2. 临时工作树 `wt-v8-p0-*`、临时分支 `feat/v8-p0-{hygiene,modular}` 与 `wt-v8-p0-*-build`（回收 `3.05 GB`）均已清理。
3. 下一阶段并行启动 Wave V8 四轨（Track A / B / C / E），基于 `daf1e03c` 建独立工作树与分片。
