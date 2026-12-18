<!-- SPDX-License-Identifier: MIT -->

# Jai 工程特性吸收与安全增强（S1–S5）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/jai-inspired-enhancements.md](../../../spec/jai-inspired-enhancements.md)
状态：**已完成并归档（Phase 0–Phase 3、S1–S5 全量验收通过并推送双仓 `origin/dev`）**
最后更新：2026-12-09

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Vibecoding 立项与规格校准 | `integrator` | done | `tcfg` (`dev`) | `99b4a9b` | 已推送 `origin/dev`；R00 53/53 pass (1 skip) |
| Phase 1 / `S1`：纪元保护值平面暂存区 | `s1-arena` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s1-arena` → `dev`) | `25105dd` / `3a5fc80` | `@verifier` #18 通过；`zig build test` 77/77、ABI/VM/ECS 51/51、`tsc` 0 err；已推送 `origin/dev` |
| Phase 1 / `S3`：`.tmeta` 双层列热调与反射裁剪 | `s3-tmeta-tweak` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s3-tmeta-tweak` → `dev`) | `9a1498f` / `a75dcfc` | `@verifier` #24 通过；`zig build test` 83/83、hot-reload/ECS/release/ABI 39/39、`tsc` 0 err；已推送 `origin/dev` |
| Phase 1 / `S4`：固定 `fn_id` 极速原生链接与五段耗时 | `s4-fast-aot` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s4-fast-aot` → `dev`) | `ed44398` / `a193772` | `@verifier` #25 通过；AOT/hot-reload/S3/S1 41/41、`tsc` 0 err；已推送 `origin/dev` |
| Phase 2 / `S2-FE + S5-FE`：Go 前端效果门禁与安全守卫 | `ts-frontend` → `verifier` | done | `typescript` (`dev`) | `3ed5f9c` | `@verifier` #10 通过；7/7 Go 测试包全绿；已推送 `typescript` `origin/dev` (#16) |
| Phase 2 / `S2-TCFG` + `S5-TCFG`：Wave B `tcfg` 侧联动 | `s2-s5-tcfg` → `verifier` → `integrator` | done | `tcfg` (`feat/jai-s2-s5-tcfg` → `dev`) | `aaf9a13` / `c46ab97` | `@verifier` #38 通过；S1–S5 组合回归 28/28、`tsc` 0 err；已推送 `origin/dev` |
| Phase 3：SDK 文档、代码地图、全量门禁与归档 | `integrator` | done | `tcfg` (`dev`) | `38a1f31`, `b166302`, `ba562c9` | SDK 文档与代码地图刷新、全量 DoD 门禁通过、归档至 `docs/plans/archive/2026-12-jai-enhancements/` |
| Post-Review 加固：代码评审 6 项缺陷与前端补齐 | `fix-tcfg-review`, `fix-ts-review` → `review-verifier` | done | `typescript` (`dev`) + `tcfg` (`dev`) | `typescript` `d8b44ab1cf`; `tcfg` `395dba8c7f`, `337f3dfea2` | `@review-verifier` #61 全绿：`go test` 7/7、`zig build test` 85/85、`tsc` 0 err、21 套 Node 门禁 80/80 + 最终发布门禁全绿 |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | `<worktrees-root>/s1-arena` | `feat/jai-s1-arena` | `s1-arena` | `S1` | `b727f30` | removed | 已合入 `3a5fc80` 推送并移除工作树与分支 |
| `tcfg` | `<worktrees-root>/s3-tmeta-tweak` | `feat/jai-s3-tmeta-tweak` | `s3-tmeta-tweak` | `S3` | `b727f30` | removed | 已合入 `a75dcfc` 推送并移除工作树与分支 |
| `tcfg` | `<worktrees-root>/s4-fast-aot` | `feat/jai-s4-fast-aot` | `s4-fast-aot` | `S4` | `b727f30` | removed | 已合入 `a193772` 推送并移除工作树、分支与临时构建物 |
| `tcfg` | `<worktrees-root>/s2-s5-tcfg` | `feat/jai-s2-s5-tcfg` | `s2-s5-tcfg` | `S2-TCFG + S5-TCFG` | `0ac58a7` | removed | 已合入 `c46ab97` 推送并移除工作树、分支与临时构建物 |
| `typescript` | 现有主检出（非附加 worktree） | `dev` | `ts-frontend` | `S2-FE + S5-FE` | `6fb9e1c1db` | done（主检出保留） | 已验收并推送 `3ed5f9c` 至 `typescript` `origin/dev`；临时 staged 前端副本已回收 |

## 3. 关键治理指标追踪

| 指标 | 基线（Phase 0） | 当前值 | 目标红线 |
| :--- | :--- | :--- | :--- |
| `tcfg` 生产文件最大行数 | `1,183` (`unified-verify.cpp`) | **`1,189`**（`live-reload-session.mjs`，0 生产文件超标） | `<= 1,200` |
| `tcfg` 测试文件最大行数 | `1,356` (`run-deep-areas.mjs`) | **`1,388`**（`run-deep-areas.mjs`；变更测试最大 `917` 行 `runtime/ecs/tests.zig`） | `<= 1,500` |
| `typescript` `.go` 文件最大行数 | `1,457` 生产 / `1,246` 测试 | **`1,457`** / **`1,246`**（0 `.go` 文件超标） | `<= 1,500` |
| `contracts/` 注册契约变更 | 0 改动（9 族 26 文件） | 0 改动 | `ECP: none`（零变更） |
| `S1` 暂存区 10,000 次循环 GC 增量 | pending | **`0`**（`25105dd` / `3a5fc80` 实测） | `0` |
| `S2` `@no_gc` 1,000 次循环 GC 增量 | pending | **`0`**（VM & AOT 双后端 `c46ab97` 实测） | `0` |
| `S3` / `S4` RF-01 双目录确定性 | pending | **`S3` & `S4` 逐字节一致**（`a75dcfc` / `a193772` 实测） | 逐字节一致 |

## 4. 集成日志与下一会话接力入口

- **2026-12-09（Phase 0，`99b4a9b`）**：校准 `docs/spec/jai-inspired-enhancements.md` 中 `typescript` 分支标记（`r03-unified` → `dev`），建立本专项计划中心并在 `docs/plans/README.md`、`docs/plans/active/README.md` 登记，推送 `origin/dev`。
- **2026-12-09（Phase 2 `ts-frontend`，`typescript` `3ed5f9c`）**：完成 S2+S5 Go 前端实现（23 files，max 1,457 LOC，7/7 Go 测试包全绿），经 `@verifier` #10 通过并推送 `typescript` `origin/dev`。
- **2026-12-09（Phase 1 `S1`，`tcfg` `25105dd` → `3a5fc80`）**：合入受纪元保护的值平面暂存区与 per-worker `ValueArena`；集成后 `tsc --noEmit` 0 err、`zig build test` 77/77 PASS、ABI/VM/ECS 51/51 PASS（含 10,000 次循环 0 GC 增量与全套 C11/PE 导出断言）；推送 `origin/dev` 并回收 `s1-arena` 工作树。
- **2026-12-09（Phase 1 `S3`，`tcfg` `9a1498f` → `a75dcfc`）**：合入 `.tmeta` 双层列原子热调、`--serve` JSON-RPC `tweak_components`、`--tweak-file` 与 `--strip-reflection`（仅解 `runtime/ecs/tests.zig` 1 处测试合并）；集成后 `tsc --noEmit` 0 err、`zig build test` 83/83 PASS、hot-reload/ECS/release/ABI 39/39 PASS；推送 `origin/dev` 并回收 `s3-tmeta-tweak` 工作树。
- **2026-12-09（Phase 1 `S4`，`tcfg` `ed44398` → `a193772`）**：合入 `--emit-only-fn-ids` 固定槽局部 AOT 发射、`--fast-dev`/`--fast-link` 快速开发链接与发布守卫、以及五段单调时钟 `timingsMs` 侧车（完成 `tooling/cli/{args,commands}.mjs` 与 `tooling/project/build-cache.mjs` 3 处 S3+S4 共用文件整合）；集成后 `tsc --noEmit` 0 err、AOT/hot-reload/S3/S1 41/41 PASS；推送 `origin/dev` 并回收 `s4-fast-aot` 工作树与临时构建目录。至此 Phase 1（S1、S3、S4）全量收口。
- **2026-12-09（Phase 2 Wave B `S2+S5`，`tcfg` `aaf9a13` → `c46ab97`）**：零冲突合入双端 Prelude 同步、`effectPolicies` 与 `.tpkg` 跨包效果契约、热更效果上界守卫、`assertNever`（VM+AOT `r01-t-narrow`）、单位步长 `+1` 静态循环边界消除与 `Query` 行视图防逃逸；同步更新开发二进制并用默认路径跑通 S1–S5 组合回归 28/28 PASS 与 `tsc --noEmit` 0 err；推送 `origin/dev` 并回收 `s2-s5-tcfg` 工作树。至此 Phase 2（S2、S5 双仓）全量收口。
- **2026-12-09（Phase 3 文档、全量门禁与归档，`tcfg` `38a1f31`、`b166302` 与归档提交）**：同步更新 `docs/sdk/{language-guide,cli-and-project,embedding-c-abi}.md` 与 `{compiler,runtime,tooling}/README.md`；加固 `tests/diff/s5-ergonomics-and-bounds-elision.test.mjs` Windows 清理重试并复验 4/4 PASS；通过全量 DoD 门禁（`typescript` `go test` 7/7 包 OK、`tcfg/runtime` `zig build test` 83/83 PASS、`tsc --noEmit` 0 err、全产品线/验收/AOT 差分 184/184/Linux 交叉构建/R13 PE32+ 零编译器闭包审计与 `upgrade-cli` 27/27 PASS、`sdk:windows` 3,408 文件打包通过；注：`tests/r00/windows-check.test.mjs` 3 项依赖宿主机 PATH 的 PowerShell 7 `pwsh.exe`，当前 PowerShell 5.1 环境未安装）；经 `git mv` 归档至 `docs/plans/archive/2026-12-jai-enhancements/` 并清理临时 SDK 构建目录。
- **2026-12-09（Post-Review 加固，`typescript` `d8b44ab1cf`；`tcfg` `395dba8c7f`、`337f3dfea2`）**：修复评审报告的全部缺陷与跨层隔离违规——`typescript` 补齐 `arr.sort()` 分配效果与调用/存储路径 `@value` 装箱效果检测并同步 `internal/tsfg/README.md` Invariant #5；`tcfg` 为单位步长边界消除引入词法绑定 ID 与 `for`-init 自遮蔽守卫、移除 `aot-bounds-elision.cpp` 中全部 `GcObject` 内部布局耦合改走 `tsfg_rt_span_{is_mutable,get_unchecked,set_unchecked}` 版本化 C-ABI、将 `ValueArena` 的 32 槽 FIFO `dead_ranges` 替换为精确 `active_marks` 栈、修复 `manifest.mjs` `string` 写屏障与 `sort` 效果、收敛 `ecs-query-compiler.mjs` 兄弟闭包扫描、接通 `tsfgc service --timings` 与统一 `opts.fastLink` 守卫，并同步更新 `docs/sdk/embedding-c-abi.md`。
- **最终状态**：`tcfg` 与 `typescript` 均已推送至 `origin/dev` 并核验远端 HEAD；`dev -> main` 发布留待人工决策处理。
