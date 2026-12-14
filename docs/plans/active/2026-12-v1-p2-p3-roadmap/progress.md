<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-v1-p2-p3-roadmap`

- **状态**：Ready for Phase 1（下游 `dong` Priority 1 已全量验收并推送 `origin/dev`，正式进入 `tsfg` Priority 2 实施）
- **基线提交**：
  - `tcfg` (`origin/dev`): `88c61146b8c894716d8a47de598826fe0ad6683d`（含 `v1.0.0-rc.3` 后 4 项评审修复）
  - `typescript` (`origin/dev`): `e1c870e8deecaef93c8db58e3250372bebb7ccdd`
  - 下游 `dong` (`origin/dev`): `8f7f56b7379d63bc23b9c88b4f04ab2633a69700`（Priority 1 已完成：DevTools Overlay + `@dong/ui` `VirtualList` + `tsfg-rpg-hud`，Gate 1 构建/PE 导入隔离 + Gate 2 `tsfg_unit_tests` 26/26 & `core-unit-tests` 42/42 + Gate 3 800×600 VM===AOT `diffPixels=0`/`maxRgbDiff=0` 全绿）

## 阶段看板

| 阶段 | 范围 | 状态 | 对应提交 OID | 验收结果 |
|---|---|---|---|---|
| **Priority 1 (`dong`)** | DevTools Overlay + `@dong/ui` `VirtualList` + `tsfg-rpg-hud` | Done | `8f7f56b` (`dong` `origin/dev`) | Gate 1–3 全绿（26/26 + 42/42 + 800×600 VM===AOT 0 差） |
| **Phase 1 (Priority 2)** | P2 增量/`--watch` 构建、SDK 瘦身/多平台、行号栈回溯与日志/指标钩子 | Pending | - | - |
| **Phase 2 (Priority 3)** | P3 双向 `tsfgc bindgen` 与紧凑字节数组零拷贝 `tsfg_rt_byte_array_data`（+ `dong` Godot 4 GDExtension） | Pending | - | - |

## 下一会话接力入口

1. Priority 1（`dong` 侧）已闭环并同步至 `origin/dev`（`8f7f56b`），无需重复执行。
2. 直接从 **Phase 1（Priority 2）** 启动，打开 [phase-1-p2-build-sdk-diag.md](phases/phase-1-p2-build-sdk-diag.md) 按 1.1 → 1.2 → 1.3 顺序实施，并在每个可独立交付单元通过验证后同步本看板与推送 `origin/dev`。
3. 协同仓清单：`tcfg`（`dev`）、`typescript`（`dev`）、`dong`（`dev`，消费侧验收与 Priority 3 Godot 4 集成）。
