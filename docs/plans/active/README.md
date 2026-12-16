<!-- SPDX-License-Identifier: MIT -->

# Active Plans

本目录存放当前进行中的多步骤或跨仓工程专项。

启动新专项时，在此建立 `<yyyy-mm-slug>/{plan.md,progress.md,phases/phase-*.md}` 并在 [`../README.md`](../README.md) 登记；专项全部验收通过后，经 `git mv` 归档至 [`../archive/`](../archive/README.md)。

## 当前活跃专项

- **`2026-12-v1-p2-p3-roadmap`**：`v1.0.0` 生产化收口与零拷贝 FFI，Linux x64 已全量实现、审查修复并同步双仓 `origin/dev`，待 Windows / Godot Editor 异构补验后归档（[plan.md](2026-12-v1-p2-p3-roadmap/plan.md) / [progress.md](2026-12-v1-p2-p3-roadmap/progress.md)）。
- **`2026-12-vm-perf-and-cross-bench`**：解释器/运行时性能深水区优化与跨语言双基线（`tsfg-vm` & `tsfg-aot` 独立对标解释器 / JIT / C++20，`AWFY` 完整 14 项 + `CLBG` 3 项 + 游戏计算 5 项），Phase 0 方案已锁定（[plan.md](2026-12-vm-perf-and-cross-bench/plan.md) / [progress.md](2026-12-vm-perf-and-cross-bench/progress.md) / 规格 [`../../spec/vm-perf-and-cross-lang-bench.md`](../../spec/vm-perf-and-cross-lang-bench.md)）。
