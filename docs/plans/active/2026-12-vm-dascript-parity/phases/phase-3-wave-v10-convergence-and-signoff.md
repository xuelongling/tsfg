<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — Wave V10 全量收敛、验收与归档

- **状态**：Planned（前置依赖：Wave V9 达成北极星目标或完成 ROI 边界评估）

## 收口检查清单

1. **全量构建与反汇编审计**：
   - Linux ELF `DISPATCH_TABLE*.run <= 32,768 B`、`0 callq`、`0 FMA`、`0 AVX`。
   - Windows PE `0 FMA`、`0 AVX`；`aarch64-{linux-gnu,macos-none,windows-msvc}` 跨编 exit `0`、`0 x18`、`0 FMA`。
2. **正确性与安全门禁**：
   - `runtime` 全量单测（含 `VecStore` 16 轮 Major-GC 压力测试）、`tooling/tsfgc` 单测、`tests/abi`、`tests/web`、`hardening-and-release-gates`、`linux-cross-build`、`contract-compatibility-cli`。
   - `run-aot-diff.mjs` `200/200 MATCH`（含 `type-09` 四档 profile 校验）。
   - `500` 轮 `--gc-stress`（纯解释与 `--stencil` 双档）+ 实机 `--hybrid-lib` E2E。
   - `eng/ecp-gate.mjs` `passed`。
3. **基准与文档归档**：
   - 独占 CPU-0 刷新 `docs/benchmarks.md` 与 `runtime/README.md`，汇总提交 OID 与指标演化。
   - 使用 `git mv` 将本专项目录迁至 `docs/plans/archive/2026-12-vm-dascript-parity/`，同步 `docs/plans/README.md` 与 `docs/plans/archive/README.md`，推送 `origin/dev`。
