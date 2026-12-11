<!-- SPDX-License-Identifier: MIT -->

# Phase 3：SDK 文档同步、全量发布门禁与专项归档

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：done（SDK 文档与代码地图已刷新、全量 DoD 门禁验收完成并归档至 `docs/plans/archive/2026-12-jai-enhancements/`）
负责角色：`integrator`
涉及仓库：`tcfg`（`dev`）、`typescript`（`dev` 仅在新增内部包文件时同步 `README.md`）

## 1. 文档与代码地图刷新清单

- [x] 更新用户侧 SDK 文档（`docs/sdk/` 唯一随 SDK 发行，提交 `38a1f31`）：
  - `docs/sdk/language-guide.md`：记录 `@no_alloc`、`@no_gc`、`@no_host_io`、`@must_use`、`assertNever`、单位步长循环边界消除与 `Query` 行视图非逃逸规则及对应诊断码
  - `docs/sdk/cli-and-project.md`：记录 `tsfg.project.json` `effectPolicies` / `reflection`、`tsfgc build --strip-reflection` / `--timings`、`tsfgc aot --fast-dev --emit-only-fn-ids --timings` 与 `tsfgc service --tier three_phase --fast-link --tweak-file --tmeta`
  - `docs/sdk/embedding-c-abi.md`：记录 `TsfgArenaMark`、`TsfgScratchSpan`、8 个 `tsfg_rt_arena_*` 函数、`TsfgHostApi` 尾部扩展兼容规则与值平面隔离约束
- [x] 核查并刷新子系统 AI 代码地图（提交 `38a1f31` + `typescript` `3ed5f9c`）：
  - `tcfg/{compiler,runtime,tooling}/README.md`（登记 `aot-bounds-elision.{h,cpp}`、`tweak-tx.zig`、`serve-rpc.zig`、`tmeta-tweak-client.mjs`）
  - `tcfg/docs/README.md`
  - `typescript/tsc/internal/tsfg/README.md`
- [x] 复核 `eng/build-inputs.json`、`eng/build-windows-sdk.mjs`、`eng/build-linux-sdk.mjs`、`compiler/core-ir/{CMakeLists.txt,sources.json}` 与 `runtime/build.zig` 全量覆盖所有新增生产源文件。

## 2. 全量发布验收门禁（Definition of Done）

- [x] `typescript/tsc`：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...`（7/7 测试包 OK）
- [x] `tcfg/runtime`：`zig build test --summary all`（13/13 steps，83/83 PASS）
- [x] `tcfg`：`tsc --noEmit`（0 errors）与 R00/R01 套件（含 `ecp-gate`、`product-topology`、`workspace-policy-cli`、`upgrade-cli` 27/27 PASS；注：`tests/r00/windows-check.test.mjs` 3 项依赖宿主机 PowerShell 7 `pwsh.exe`，当前 PowerShell 5.1 环境未安装）
- [x] `tcfg`：`test:all` 全产品线与验收套件（全量核心/ABI/VM/AOT/Diff/Hot-Reload/ECS/GPU/Devtools/Release/Acceptance 108 cases + 353 probes + deep areas 通过；`tests/diff/s5-ergonomics-and-bounds-elision.test.mjs` 清理重试加固 `b166302` 后 4/4 PASS）
- [x] `tcfg`：AOT vs VM 差分验收（`Acceptance Regression: AOT vs VM differential parity` 184/184 curated PASS）
- [x] `tcfg`：`test:linux-cross`（2/2 PASS：ELF64 可执行/动态库 + 便携 Linux SDK + ELF64 闭包 + SPDX SBOM + Ed25519）
- [x] `tcfg`：`sdk:windows`（`node eng/build-windows-sdk.mjs --zip` PASS：3,408 文件，799,958,385 字节，`sdkDigest: sha256:6f6a67229cc11c74a421d5cc640e5495c2804290b08efe48200ef7078bfe0992`）
- [x] 专项治理红线核验：
  - `tcfg` 产品生产源码文件最大 `1,183` LOC（`<= 1,200`）、测试文件最大 `1,388` LOC（`<= 1,500`）；`typescript` `.go` 文件最大 `1,457` LOC（`<= 1,500`）
  - `contracts/` 与 `contracts/registry.json` 零修改（`ECP: none`）
  - S1 暂存区（10,000 次）与 S2 `@no_gc`（1,000 次 VM & AOT）运行期 `GenGc` 分配增量为 `0`
  - `full` / `stripped` 反射模式与 `--timings` 开关均满足双目录 RF-01 逐字节一致
  - `auditRuntimeDependencyClosure`（含实测 PE32+ 导入表审计）确认发布运行时零编译器/LLVM/MLIR/TypeScript/JS-VM 依赖

## 3. 归档与资源回收收口

- [x] 回填所有阶段与切片的双仓最终 commit OID 与实测指标到 `progress.md` 与 `phases/phase-*.md`
- [x] 核验所有附加工作树（`s1-arena`、`s3-tmeta-tweak`、`s4-fast-aot`、`s2-s5-tcfg`）均已按 `git worktree remove`（禁用 `--force`）回收完毕，且临时构建产物已清理
- [x] 执行 `git mv docs/plans/active/2026-12-jai-enhancements docs/plans/archive/2026-12-jai-enhancements`
- [x] 更新 `docs/plans/README.md`、`docs/plans/active/README.md`、`docs/plans/archive/README.md` 与 `docs/README.md`
- [x] 提交至 `tcfg` `dev` 并推送 `origin/dev`，核验远端 HEAD 与提交记录后汇报 `@coordinator`
