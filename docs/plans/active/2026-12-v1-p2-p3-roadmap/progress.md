<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-v1-p2-p3-roadmap`

- **状态**：Phase 1（P2 1.1–1.3）已全部在 Linux x64 闭环验证并提交到本地 `dev`，进入 Phase 2（P3 双向 `bindgen` + 紧凑 `Array<u8>` 零拷贝 + `dong` Godot 4 GDExtension）；`origin/dev` 远端推送因 GitHub 账号权限返回 403，待有写权限凭据推送
- **基线提交**：
  - `tcfg` (`origin/dev`): `6a4b42fbf23701c7b1e5571a3f444bbc37f40d85`（P2 启动基线）
  - `typescript` (`origin/dev`): `e1c870e8deecaef93c8db58e3250372bebb7ccdd`
  - 下游 `dong` (`origin/dev`): `8f7f56b7379d63bc23b9c88b4f04ab2633a69700`（Priority 1 已完成：DevTools Overlay + `@dong/ui` `VirtualList` + `tsfg-rpg-hud`，Gate 1 构建/PE 导入隔离 + Gate 2 `tsfg_unit_tests` 26/26 & `core-unit-tests` 42/42 + Gate 3 800×600 VM===AOT `diffPixels=0`/`maxRgbDiff=0` 全绿）

## 阶段看板

| 阶段 | 范围 | 状态 | 对应提交 OID | 验收结果 |
|---|---|---|---|---|
| **Priority 1 (`dong`)** | DevTools Overlay + `@dong/ui` `VirtualList` + `tsfg-rpg-hud` | Done (`origin/dev`) | `8f7f56b` (`dong` `origin/dev`) | Gate 1–3 全绿（26/26 + 42/42 + 800×600 VM===AOT 0 差） |
| **Phase 1.1 (`tcfg`)** | Workspace 增量构建、单次双产物 `--emit tbc,hot-dll/so` 与 `--watch --json-events` | Done (local `dev`, Linux x64) | `b909b30e` (local `dev`) | `tooling/tsfgc` `zig build test` PASS；`tests/p2-build-watch-diag.test.mjs` 3/3 PASS（Linux x64，`libtsfg_core_ir.so` `GLIBC_2.34 <= 2.36`）；政策门禁 0 错误；Windows `hot-dll` 留待 CI/本机复验 |
| **Phase 1.2 (`tcfg`)** | SDK 拆包瘦身、6 平台静态库矩阵、原生包描述与 `tsfgc audit --sdk` | Done (local `dev`, Linux x64) | `160bdb92` (local `dev`) | `runtime/` `zig build test` 132/132 PASS（含 Lavapipe Vulkan 1.3）；`tsfg-sdk-linux-x64.tar.gz` 27.2 MiB（`< 30 MB`）；`tsfgc audit --sdk --aot-toolchain` 0 违规；同级目录 AOT 链接自动探测 PASS；`pkg-config` + CMake `tsfg::runtime_static` 消费构建运行 PASS；6 平台静态库矩阵（`linux-x64`/`linux-arm64`/`macos-arm64`/`android-arm64`/`ios-arm64`/`ohos-arm64`）全绿（13.1 MiB）+ `SHA256SUMS.txt` 校验 OK；Windows `.zip` 打包留待 Windows CI/本机复验 |
| **Phase 1.3 (`tcfg` + `typescript`)** | 源码行号调试段（`TSFGDBG1`）、VM/AOT 调用栈回溯、日志回调与指标快照 | Done (local `dev`, Linux x64) | `e3664dc3` (local `dev`) | `typescript` `go test ./internal/tsfg/... ./cmd/tsfg-frontend/...` 11/11 PASS；`runtime/` `zig build test` 133/133 PASS；`tooling/tsfgc` `zig build test` PASS；`tests/p2-build-watch-diag.test.mjs` 4/4 PASS（C11 宿主实测 VM `.tbc` + AOT `hot-so` 真实 `file`/`line`/`column`、双帧回溯 `inner->outer`、`tsfg_engine_set_log_callback` 与 `tsfg_engine_get_stats`）；政策门禁 0 错误 |
| **Phase 2 (Priority 3)** | P3 双向 `tsfgc bindgen --exports` 与紧凑 `Array<u8>` 零拷贝 `tsfg_rt_byte_array_data`（+ `dong` Godot 4 GDExtension） | In Progress | - | - |

## 下一会话接力入口

1. Priority 1（`dong` `8f7f56b` `origin/dev`）与 Priority 2 / Phase 1.1–1.3（`tcfg` `b909b30e` / `160bdb92` / `e3664dc3` local `dev`）均已通过 Linux x64 全量验收。
2. 当前进入 **Phase 2（Priority 3）**（[phase-2-p3-bidi-bindgen-packed-bytes.md](phases/phase-2-p3-bidi-bindgen-packed-bytes.md)）：2.1 双向 `tsfgc bindgen --exports` + 值结构视图 → 2.2 紧凑 `Array<u8>` 零拷贝 `tsfg_rt_byte_array_data` → 2.3 `dong` 升级 + Godot 4.3+ GDExtension。
3. 协同仓清单：`tcfg`（`dev`）、`typescript`（`dev`）、`dong`（`dev`，消费侧验收与 Priority 3 Godot 4 集成）。
