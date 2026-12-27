<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-dascript-parity`

- **当前状态**：**Active — Wave 0（Track 0 Hygiene + Track D Modular Split）执行中**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../../archive/2026-12-vm-nextgen-v5-v7/progress.md)
- **基线提交（`tcfg` / 本地 `dev`）**：`f9e70396`（Wave 6：`47c776f8`）
- **工具链锁定**：Zig `0.17.1`（LLVM `22.1.8`），Windows x64 Tier-6 / Linux x64 `x86-64-v2` / ARM64 跨目标

## 阶段看板

| 阶段 | 执行单 | 状态 | 分支 / 提交 OID | 核心验收摘要 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | In Progress | `feat/v8-p0-hygiene`（Track 0 待复审） / `feat/v8-p0-modular`（base `f9e70396`） | Track 0 已验证：`runtime` `17/17`（`1,952/1,952` 执行 + `41` 缓存 = `1,993/1,993`）、`VecStore` 16 轮 GC 归零、`type-09` 四 Profile `fuelConsumed=3`、`run-aot-diff` **`200/200 MATCH`**、`0 libLLVMipo`；Track D 进行中 |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | Planned | 待 Wave 0 收口 | 四轨并行核心性能突破 |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | Planned | 待 Wave V8 收口 | 长尾热点定点狙击 |
| **Phase 3（Wave V10）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | Planned | 待 Wave V9 收口 | 全量验收、文档刷新、归档 |

## 关键基线指标（`f9e70396`）

- `suites-tsfg` `GM21 / GM22 / GM23`：
  - `vm-norm`：`16.483 / 15.372 / 15.373 ms`
  - `vm-fast`：`15.178 / 14.144 / 14.138 ms`
  - `vm-stencil`：`10.178 / 9.577 / 9.283 ms`
- `suites`（JS-compat）`GM21 / GM22 / GM23`：
  - `vm-norm`：`21.873 / 20.219 / 19.982 ms`
  - `vm-fast`：`20.221 / 18.689 / 18.457 ms`
  - `vm-stencil`：`14.482 / 13.495 / 12.887 ms`
- `DISPATCH_TABLE*.run`（Linux ELF）：`182` 项 / `25,193 B <= 32,768 B`、`0 callq`、`0 FMA`、`0 AVX`、`54 dual_jmp`
- `runtime` 单测：`1,986/1,986`（`17/17`）；`tooling/tsfgc`：`64/64`；`run-aot-diff`：`199/200`（`type-09` `fuelConsumed` `3 vs 2`）

## 会话接力入口

1. Wave 0 Track 0（`feat/v8-p0-hygiene`）完成后由 `v8-verifier` 独立复审。
2. Wave 0 Track D（`feat/v8-p0-modular`）完成后由 `v8-verifier` 独立复审。
3. 双轨合入 `dev` 后刷新本表提交 OID、验收指标与 `.swarm/LEADERBOARD.md`，随即并行启动 Wave V8 四轨。
