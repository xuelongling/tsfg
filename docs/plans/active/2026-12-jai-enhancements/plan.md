<!-- SPDX-License-Identifier: MIT -->

# Jai 工程特性吸收与安全增强实施方案（S1–S5）

状态：in-progress（Phase 0 立项完成，Wave A 切片并行实施中）
权威规格：[docs/spec/jai-inspired-enhancements.md](../../../spec/jai-inspired-enhancements.md)
进度看板：[progress.md](progress.md)
覆盖仓库：`tcfg`（集成与远端审计分支 `dev`，基线 `b727f30`）、`typescript`（活跃开发分支 `dev`，基线 `6fb9e1c1db`）

## 1. 专项目标与双仓边界

本专项落地五项经过商业游戏工程验证的能力（S1–S5），同时将静态安全、双平面内存隔离与双后端（Zig 寄存器 VM === MLIR/LLVM AOT）按位等价固化为强制门禁：

- **`tcfg` 仓（`dev`）**：承载 C++ MLIR/LLVM 中后端 `compiler/core-ir/`、AOT 链接驱动 `compiler/aot/`、模块化 Zig 运行时 `runtime/`（由 `runtime/build.zig` 统一构建）、标准库前奏 `compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、深模块工具链 `tooling/` 及全套测试 `tests/`。
- **`typescript` 仓（`dev`）**：承载上游 Go TypeScript 7.0.2 前端 `tsc/cmd/tsfg-frontend/`（薄 CLI `< 100` LOC）与无环包 DAG `tsc/internal/tsfg/{prelude,types,schema,compat,borrow,hir,lsp,modulegraph}`。
- **只读边界**：`llvm-project` 零改动；`contracts/` 9 个注册契约族的 Schema、`semver` 与 `schemaHash` 零改动（`ECP: none`）；双仓独立提交与独立工作树，严禁跨仓混合提交。

## 2. 切片清单与执行拓扑

| 切片 | 名称 | 归属仓库与精确模块 | 前置依赖 | 阶段执行单 |
| :--- | :--- | :--- | :--- | :--- |
| `S1` | 受纪元保护的值平面帧/批次线性暂存区 | `tcfg`：`runtime/core/values.zig`、`runtime/c-abi/engine.zig`、`runtime/tsfg-runtime.zig`、`runtime/ecs/work-stealing-pool.zig`、`include/tsfg_runtime.h`、`tests/{abi,vm,ecs}/` | Phase 0 | [phase-1-tcfg-core-slices.md](phases/phase-1-tcfg-core-slices.md) |
| `S3` | `.tmeta` 双层列零胶水实时参数热调与 `--strip-reflection` | `tcfg`：`runtime/ecs/{archetype-storage,query-engine}.zig`、`runtime/tsfg-runtime-cli.zig`、`compiler/{protocols,ecs-query-compiler}.mjs`、`tooling/compiler-service/live-reload-session.mjs`、`tooling/project/{manifest,packager}.mjs`、`tooling/cli/{args,commands}.mjs`、`tests/{hot-reload,ecs,release}/` | Phase 0 | [phase-1-tcfg-core-slices.md](phases/phase-1-tcfg-core-slices.md) |
| `S4` | 固定 `fn_id`/全局槽原生热更极速链接与五段耗时分账 | `tcfg`：`compiler/core-ir/{unified-pipeline,unified-mlir-aot}.cpp`、`compiler/core-ir/unified/aot/{aot-module-ctx,aot-llvm-emit}.cpp`、`compiler/aot/{driver,link-windows}.mjs`、`tooling/compiler-service/compiler-service.mjs`、`tooling/cli/{args,commands}.mjs`、`tests/{aot,hot-reload,release}/` | Phase 0 | [phase-1-tcfg-core-slices.md](phases/phase-1-tcfg-core-slices.md) |
| `S2` | 业务热路径静态调用图效果门禁（`@no_alloc`/`@no_gc`/`@no_host_io`） | `typescript`：`internal/tsfg/{prelude,schema,hir/effect_guards.go,lsp}`<br>`tcfg`：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`tooling/project/{manifest,packager}.mjs`、`tooling/compiler-service/{hir-contract-diff,live-reload-session}.mjs`、`tests/{core-ir,devtools,hot-reload}/` | Phase 0（`S2-TCFG` 依赖 `S2-FE`） | [phase-2-dual-repo-guards.md](phases/phase-2-dual-repo-guards.md) |
| `S5` | `assertNever`、`@must_use`、单位步长静态边界消除与 `Query` 行视图防逃逸 | `typescript`：`internal/tsfg/{prelude,borrow/escape_check.go,hir/{effect_guards,expr_call}.go}`<br>`tcfg`：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`compiler/core-ir/unified/{aot,bytecode}/`、`compiler/ecs-query-compiler.mjs`、`tests/{diff,ecs,acceptance}/` | `S2`、`S4` | [phase-2-dual-repo-guards.md](phases/phase-2-dual-repo-guards.md) |

## 3. 架构红线与质量上限（强制）

1. **单文件行数上限**：`tcfg` 生产源码文件严格 `<= 1,200` LOC、测试文件 `<= 1,500` LOC；`typescript` 所有 `.go` 生产与测试文件严格 `<= 1,500` LOC，保持 `tsc/internal/tsfg/` 单向无环包 DAG。
2. **文件策略与契约保护**：全仓文件遵守无 BOM UTF-8、LF (`\n`) 换行、SPDX 头（`tcfg` 为 `MIT`，`typescript` 为 `Apache-2.0`）、ASCII 小写 kebab-case 路径、文档零本机绝对路径；`contracts/` 零改动（`ECP: none`）。
3. **双平面隔离与无旁路解析**：严禁将 `ValueArena` 指针包装为 `TAG_SPAN` 或传入 `*GcObject` C-ABI；严禁在 `tcfg` JS 驱动或 LSP 新增正则 AST 扫描器；严禁引入运行期编译器/LLVM/MLIR/TypeScript/JS-VM 依赖。
4. **构建输入集同步**：在 `tcfg` 新增任何 `compiler/`、`runtime/` 或 `tooling/` 生产源文件时，必须同步更新 `eng/build-inputs.json`、`eng/build-{windows,linux}-sdk.mjs`（以及 `compiler/core-ir/{CMakeLists.txt,sources.json}` 或 `runtime/build.zig`）。
5. **双端 Prelude AST 等价与产物确定性**：`typescript` `prelude.go` 与 `tcfg` `compiler/stdlib/tsfg-prelude.{d.ts,mjs}` 必须通过 `tests/devtools/module-graph-and-prelude-parity.test.mjs`；`--timings` 严格隔离于侧车输出，`--strip-reflection` 与标准模式双目录构建均满足 RF-01 逐字节一致。

## 4. 分阶段推进与最终验收门禁（DoD）

| 阶段 | 执行单 | 交付边界 |
| :--- | :--- | :--- |
| Phase 0 | 本目录立项 | 校准规格分支标记、建立 `docs/plans/active/2026-12-jai-enhancements/` 并合入推送 `tcfg` `origin/dev` |
| Phase 1 | [phase-1-tcfg-core-slices.md](phases/phase-1-tcfg-core-slices.md) | `S1`、`S3`、`S4` 独立工作树实现、独立评审、逐项合入 `tcfg` `dev`、推送并回收退役工作树 |
| Phase 2 | [phase-2-dual-repo-guards.md](phases/phase-2-dual-repo-guards.md) | `typescript` 侧 `S2`+`S5` 前端实现与验收，随后 `tcfg` 侧 `S2`+`S5` 同步集成与双后端差分验证 |
| Phase 3 | [phase-3-docs-gates-archive.md](phases/phase-3-docs-gates-archive.md) | 刷新 SDK 用户手册与子系统代码地图，跑通全量 DoD 门禁并经 `git mv` 归档至 `docs/plans/archive/2026-12-jai-enhancements/` |

**最终全量验收命令（Definition of Done）**：

1. `typescript/tsc`：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...`
2. `tcfg/runtime`：`zig build test`
3. `tcfg`：`pnpm run verify`
4. `tcfg`：`pnpm run test:all` 与 `pnpm run test:acceptance:aot-diff`
5. `tcfg`：`pnpm run test:linux-cross` 与 `pnpm run sdk:windows`
6. 治理复核：单文件 LOC 上限、零 GC 分配增量（S1 & S2）、`full`/`stripped` 与 `--timings` RF-01 字节级一致、`auditRuntimeDependencyClosure` 零编译器依赖。
