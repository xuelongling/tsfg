<!-- SPDX-License-Identifier: MIT -->

# Phase 3：SDK 文档同步、全量发布门禁与专项归档

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：pending（等待 Phase 1 与 Phase 2 全部切片合入 `origin/dev`）
负责角色：`integrator`
涉及仓库：`tcfg`（`dev`）、`typescript`（`dev` 仅在新增内部包文件时同步 `README.md`）

## 1. 文档与代码地图刷新清单

- [ ] 更新用户侧 SDK 文档（`docs/sdk/` 唯一随 SDK 发行）：
  - `docs/sdk/language-guide.md`：记录 `@no_alloc`、`@no_gc`、`@no_host_io`、`@must_use`、`assertNever` 与 `Query` 行视图非逃逸规则及对应诊断码
  - `docs/sdk/cli-and-project.md`：记录 `tsfg.project.json` `effectPolicies` / `reflection`、`tsfgc build --strip-reflection`、`tsfgc aot --fast-dev --timings` 与 `tsfgc service --tweak-file --fast-link`
  - `docs/sdk/embedding-c-abi.md`：记录 `TsfgArenaMark`、`TsfgScratchSpan`、8 个 `tsfg_rt_arena_*` 函数及 `TsfgHostApi` 尾部扩展兼容规则
- [ ] 核查并刷新子系统 AI 代码地图（如有新增模块文件）：
  - `tcfg/{compiler,runtime,tooling}/README.md`
  - `tcfg/docs/README.md`
  - `typescript/tsc/internal/tsfg/README.md`
- [ ] 复核 `eng/build-inputs.json`、`eng/build-windows-sdk.mjs`、`eng/build-linux-sdk.mjs`、`compiler/core-ir/{CMakeLists.txt,sources.json}` 与 `runtime/build.zig` 全量覆盖所有新增生产源文件。

## 2. 全量发布验收门禁（Definition of Done）

- [ ] `typescript/tsc`：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...`
- [ ] `tcfg/runtime`：`zig build test`
- [ ] `tcfg`：`pnpm run verify`
- [ ] `tcfg`：`pnpm run test:all`
- [ ] `tcfg`：`pnpm run test:acceptance:aot-diff`
- [ ] `tcfg`：`pnpm run test:linux-cross`
- [ ] `tcfg`：`pnpm run sdk:windows`
- [ ] 专项治理红线核验：
  - `tcfg` 全部生产源码文件 `<= 1,200` LOC、测试文件 `<= 1,500` LOC；`typescript` `.go` 文件 `<= 1,500` LOC
  - `contracts/` 与 `contracts/registry.json` 零修改（`ECP: none`）
  - S1 暂存区与 S2 `@no_gc` 运行期 `GenGc` 分配增量为 `0`
  - `full` / `stripped` 反射模式与 `--timings` 开关均满足双目录 RF-01 逐字节一致
  - `auditRuntimeDependencyClosure` 确认发布运行时零编译器/LLVM/MLIR/TypeScript/JS-VM 依赖

## 3. 归档与资源回收收口

- [ ] 回填所有阶段与切片的双仓最终 commit OID 与实测指标到 `progress.md` 与 `phases/phase-*.md`
- [ ] 核验所有附加工作树均已按 `git worktree remove` 回收完毕，且临时构建产物已清理
- [ ] 执行 `git mv docs/plans/active/2026-12-jai-enhancements docs/plans/archive/2026-12-jai-enhancements`
- [ ] 更新 `docs/plans/README.md`、`docs/plans/active/README.md`、`docs/plans/archive/README.md`
- [ ] 提交至 `tcfg` `dev` 并推送 `origin/dev`，核验远端 HEAD 与提交记录后汇报 `@coordinator`
