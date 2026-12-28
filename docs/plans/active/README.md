<!-- SPDX-License-Identifier: MIT -->

# Active Plans

本目录存放当前进行中的多步骤或跨仓工程专项。

启动新专项时，在此建立 `<yyyy-mm-slug>/{plan.md,progress.md,phases/phase-*.md}` 并在 [`../README.md`](../README.md) 登记；专项全部验收通过后，经 `git mv` 归档至 [`../archive/`](../archive/README.md)。

## 当前活跃专项

- **`2026-12-v1-p2-p3-roadmap`**：`v1.0.0` 生产化收口与零拷贝 FFI，Linux x64 已全量实现、审查修复并同步双仓 `origin/dev`，待 Windows / Godot Editor 异构补验后归档（[plan.md](2026-12-v1-p2-p3-roadmap/plan.md) / [progress.md](2026-12-v1-p2-p3-roadmap/progress.md)）。
- **`2026-12-p4-productivity-gpu-ecosystem`**：`v1.x` 下一代生产力、跨端 GPU Compute v3、ECS v4 与 IDE 生态演进（P4，`D1`–`D6`），Wave P4-0 基线同步与 5 工具链验收完成，准备进入 Wave P4-1（[plan.md](2026-12-p4-productivity-gpu-ecosystem/plan.md) / [progress.md](2026-12-p4-productivity-gpu-ecosystem/progress.md)）。
