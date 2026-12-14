<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-v1-p2-p3-roadmap`

- **状态**：Phase 1（P2 1.1–1.3）、Phase 2（P3 2.1–2.3，含 `dong` 升级与 Godot 4.3+ GDExtension）及全量代码审查修复（Review & Fix）已全部在 Linux x64 完成实现与实测验收；`dong` Priority 1（`8f7f56b`）、Priority 3.3（`2dcbd37`）与 Review & Fix（`c89268e`）均已推送至 `origin/dev`；`tcfg` 本地 `dev` 提交（至 `38f07216` 及本进度更新）待有写权限凭据推送至 `origin/dev`（当前凭据推送 `xuelongling/tsfg.git` 返回 HTTP 403）
- **基线提交**：
  - `tcfg` (`origin/dev`): `6a4b42fbf23701c7b1e5571a3f444bbc37f40d85`（P2 启动基线）
  - `typescript` (`origin/dev`): `e1c870e8deecaef93c8db58e3250372bebb7ccdd`
  - 下游 `dong` (`origin/dev`): `8f7f56b7379d63bc23b9c88b4f04ab2633a69700` → `2dcbd37e66ddbdb66f42bbf09c26db7715469660` → `c89268e325b6e7c21459952ee19db6a0ff4635ab`

## 阶段看板

| 阶段 | 范围 | 状态 | 对应提交 OID | 验收结果 |
|---|---|---|---|---|
| **Priority 1 (`dong`)** | DevTools Overlay + `@dong/ui` `VirtualList` + `tsfg-rpg-hud` | Done (`origin/dev`) | `8f7f56b` (`dong` `origin/dev`) | Gate 1–3 全绿（26/26 + 42/42 + 800×600 VM===AOT 0 差） |
| **Phase 1.1 (`tcfg`)** | Workspace 增量构建、单次双产物 `--emit tbc,hot-dll/so` 与 `--watch --json-events` | Done (local `dev`, Linux x64) | `b909b30e` (local `dev`) | `tooling/tsfgc` `zig build test` PASS；`tests/p2-build-watch-diag.test.mjs` 3/3 PASS（Linux x64，`libtsfg_core_ir.so` `GLIBC_2.34 <= 2.36`）；政策门禁 0 错误；Windows `hot-dll` 留待 CI/本机复验 |
| **Phase 1.2 (`tcfg`)** | SDK 拆包瘦身、6 平台静态库矩阵、原生包描述与 `tsfgc audit --sdk` | Done (local `dev`, Linux x64) | `160bdb92` (local `dev`) | `runtime/` `zig build test` 132/132 PASS（含 Lavapipe Vulkan 1.3）；`tsfg-sdk-linux-x64.tar.gz` 27.2 MiB（`< 30 MB`）；`tsfgc audit --sdk --aot-toolchain` 0 违规；同级目录 AOT 链接自动探测 PASS；`pkg-config` + CMake `tsfg::runtime_static` 消费构建运行 PASS；6 平台静态库矩阵全绿（13.1 MiB）+ `SHA256SUMS.txt` 校验 OK；Windows `.zip` 打包留待 Windows CI/本机复验 |
| **Phase 1.3 (`tcfg` + `typescript`)** | 源码行号调试段（`TSFGDBG1`）、VM/AOT 调用栈回溯、日志回调与指标快照 | Done (local `dev`, Linux x64) | `e3664dc3` (local `dev`) | `typescript` `go test ./internal/tsfg/... ./cmd/tsfg-frontend/...` 11/11 PASS；`runtime/` `zig build test` 133/133 PASS；`tooling/tsfgc` `zig build test` PASS；`tests/p2-build-watch-diag.test.mjs` 4/4 PASS（VM `.tbc` + AOT `hot-so` 真实 `file`/`line`/`column`、双帧回溯 `inner->outer`、`tsfg_engine_set_log_callback`、`tsfg_engine_get_stats`）；政策门禁 0 错误 |
| **Phase 2.1 (`tcfg`)** | 双向 `tsfgc bindgen --exports` + 扁平值结构视图（C++20 + C99） | Done (local `dev`, Linux x64) | `41d88441` (local `dev`) | `tooling/tsfgc` `zig build test` PASS；`tests/bindgen-exports.test.mjs` PASS（C++20 + C11 双向互调、64 轮移动 GC 压力、多引擎隔离、VM===AOT）；政策门禁 0 错误 |
| **Phase 2.2 (`tcfg`)** | 紧凑 `Array<u8>`（`ARRAY_FLAG_PACKED_U8` 1B/元素、0 GC edges）与真零拷贝 `tsfg_rt_byte_array_data` | Done (local `dev`, Linux x64) | `3021b8a9` (local `dev`) | `runtime/` `zig build test` 134/134 PASS；`tooling/tsfgc` `zig build test` PASS；`tests/p2-build-watch-diag.test.mjs` + `tests/bindgen-exports.test.mjs` + `tests/packed-byte-array.test.mjs` 6/6 PASS（`ByteSlice.data == tsfg_rt_byte_array_data()` 零拷贝指针一致、0 GC 增量、1 MiB 堆 `< 4 MiB`、VM===AOT）；重打 `tsfg-sdk-linux-x64.tar.gz` 27.3 MiB（`< 30 MB`）+ `tsfgc audit --sdk --aot-toolchain` 0 违规；政策门禁 0 错误 |
| **Phase 2.3 (`dong`)** | `dong` 双向 `bindgen` / 零拷贝批命令 / 日志与燃料统计 + Godot 4.3+ GDExtension（Stage A） | Done (`origin/dev`, Linux x64) | `2dcbd37` (`dong` `origin/dev`) | `zig build tsfg-bindgen` PASS；`zig build tsfg-ui -Dtsfg-aot=true` 18/18 目标 VM+AOT PASS；`zig build dong-core -Dbackend=none -Doptimize=ReleaseFast` PASS；`tsfg_unit_tests --mode both` 26/26 PASS（VM/AOT trap 行列号断言 + 1000 帧 0-GC RPG-HUD/DevTools）；`core-unit-tests` 42/42 PASS；`libdong_godot.linux.template_release.x86_64.so` 链接 `godot-cpp` 4.3 + `libdong_core.a` 0 警告、`dlopen(RTLD_NOW)` PASS、`DT_NEEDED` 仅含 `libc`/`libm`/`ld-linux` |
| **Review & Fix (`tcfg`)** | P2/P3 全面代码审查与 33 项缺陷修复（Core IR、VM/AOT 调试段与栈回溯、workspace/watch/AOT 零 Zig 链接、bindgen 槽位序与 C99 兼容、packed `Array<u8>` 边界） | Done (local `dev`, Linux x64) | `38f07216` (local `dev`) | `runtime/` `zig build test` 188/188 PASS；`tooling/tsfgc/` `zig build test` 24/24 PASS；Node E2E 三套件 6/6 PASS（含乱序 `export type`、`g++ -std=c++20 -Werror -pedantic` 与 trap 后恢复）；重打 `tsfg-sdk-linux-x64.tar.gz`（28.6 MB `< 30 MB`）+ `tsfg-aot-toolchain-linux-x64.tar.gz`（66.6 MB），`tsfgc audit --sdk --aot-toolchain` 0 违规；零 Zig `PATH="/usr/bin:/bin" tsfgc aot --emit tbc,hot-so` 直连 `ld.lld` PASS；政策门禁 0 错误 |
| **Review & Fix (`dong`)** | Core/Script/DrawList/SDK 下载器与 Godot 4.3+ GDExtension 全面审查修复（批命令快照防重入/GC 悬空、共享 `ScriptEngine` 引用计数与模块归属移交、`emitHostEvent` 桥接、`DrawList` 字体表与基线指标、`res://` URI 保留、Godot Z-order/FontFile/直通 Alpha/CSS 渐变/1-based 鼠标键/HiDPI/`_has_point` 穿透/热键透传与多平台构建脚本） | Done (`origin/dev`, Linux x64) | `c89268e` (`dong` `origin/dev`) | `download_tsfg_sdk.py --verify-only` PASS；`zig build tsfg-bindgen` PASS（21 宿主函数 + 9 导出）；`zig build tsfg-ui -Dtsfg-aot=true` 18/18 VM+AOT PASS；`zig build dong-core -Dbackend=none -Doptimize=ReleaseFast` PASS；`css_anim_unit_tests` + `layout_render_unit_tests` + `core_hit_test_unit_tests`（19/19）全绿；`tsfg_unit_tests --mode both` 28/28 PASS（含 `p3_host_event_and_shared_script_lifetime` VM+AOT）；`libdong_godot.linux.template_release.x86_64.so` 0 警告、`DT_NEEDED` 仅 `libc`/`libm`/`ld-linux`、`dlopen` 解析 `dong_godot_library_init` PASS |

## 待人工 / 异构环境收尾项

1. **推送 `tcfg` 本地 `dev` 到 `origin/dev`**：使用有写权限的 GitHub 凭据推送 `tcfg` 本地 `dev`（包含 `b909b30e`..`38f07216` 及本进度提交）；`dev -> main` 发布合并由人工执行。
2. **Windows x64 补验**：在 Windows 主机或 CI 运行 `eng/build-windows-sdk.mjs`、`tests/bindgen.test.mjs`、`tests/host-embedding-rc3.test.mjs` 及 `dong` Windows `hot-dll` / D3D12 渲染与 Godot Windows 构建检查。
3. **Godot 4.3+ Editor 交互式验收**：在带图形界面的桌面环境用 Godot 4.3+ 打开 `dong/integrations/godot/demo_project/project.godot`，交互核验 2D HUD（`hud_2d.tscn`）、F12 DevTools 日志输出、透明点击穿透与 3D 终端双屏共享脚本（`gallery_3d.tscn`）。
4. **归档时机**：上述三项补验完成后，刷新 `tcfg` 子系统 `README.md` 并将 `docs/plans/active/2026-12-v1-p2-p3-roadmap/` 迁入 `docs/plans/archive/`。
