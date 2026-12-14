<!-- SPDX-License-Identifier: MIT -->

# Active Plans

本目录存放当前进行中的多步骤或跨仓工程专项。

启动新专项时，在此建立 `<yyyy-mm-slug>/{plan.md,progress.md,phases/phase-*.md}` 并在 [`../README.md`](../README.md) 登记；专项全部验收通过后，经 `git mv` 归档至 [`../archive/`](../archive/README.md)。

## 当前活跃专项

- **`2026-12-live-patching-and-mixed-tier-vm`**（`ECP 2026-0013` + `ECP 2026-0014`）：宿主线程/Vulkan 委托、目录树防抖与 `BatchReloadTx` 帧末原子热重载、`.tmeta` `DynamicEcsWorld` 双层 `SoA+AoS` 原地扩列、签名 `.tpak` 商业线上热更及解释器三平面去胖化、`.tprof` PGO、`vcol_*` 列向量算子与首版 `AOT+VM` 混跑（[plan.md](2026-12-live-patching-and-mixed-tier-vm/plan.md) / [progress.md](2026-12-live-patching-and-mixed-tier-vm/progress.md)）。
- **`2026-12-v1-p2-p3-roadmap`**：`v1.0.0` 生产化收口与零拷贝 FFI，Linux x64 已全量实现、审查修复并同步双仓 `origin/dev`，待 Windows / Godot Editor 异构补验后归档（[plan.md](2026-12-v1-p2-p3-roadmap/plan.md) / [progress.md](2026-12-v1-p2-p3-roadmap/progress.md)）。
