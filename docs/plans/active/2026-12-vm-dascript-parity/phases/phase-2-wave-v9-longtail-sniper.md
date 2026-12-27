<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — Wave V9 长尾热点定点狙击

- **状态**：Planned（前置依赖：Wave V8 全轨收口与 CPU-0 Leaderboard 刷新）

## 工作方法

1. 基于 Wave V8 独占 CPU-0 基准报告，按单负载耗时贡献排序前 5 名长尾基准（候选重点：`awfy-nbody`、`clbg-fannkuch-redux`、`game-aabb-raycast`、`game-packet-codec`、`awfy-havlak`、`awfy-richards`）。
2. 每轮只针对经指令级/计数器画像定位的单个瓶颈提交最小可逆改动；若某原型引入退化或超 L1i 预算，立即丢弃并记入本地 `.swarm/DEAD_ENDS.md`。
3. 严守 8 项硬红线：零 `PROT_EXEC` 退化、零 FMA、零未守卫 AVX、单步精确 `r01-t-fuel`、`200/200` `run-aot-diff.mjs` 一致。

## 验收门禁

- 目标：`suites-tsfg` `vm-stencil GM22 <= 4.5 ms`、`vm-fast GM22 <= 11.5 ms`，全部基准 `allChecksumsMatch=true`。
