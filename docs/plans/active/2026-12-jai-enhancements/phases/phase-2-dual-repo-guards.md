<!-- SPDX-License-Identifier: MIT -->

# Phase 2：`typescript` 与 `tcfg` 双仓静态安全门禁协同落地（S2、S5）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：in-progress（`typescript` 前端 Wave A 进行中，`tcfg` Wave B 待前端验收后衔接）
涉及仓库：`typescript`（`dev`，基线 `6fb9e1c1db`）、`tcfg`（`dev`）

## 1. 上游 `typescript` 前端实现（S2-FE + S5-FE）

- **Owner / 分支**：`ts-frontend` / `typescript` `dev`（独占修改，不建附加工作树）
- **架构不变量**：保持 `tsc/cmd/tsfg-frontend/` `< 100` LOC、无环包 DAG、`<= 1,500` LOC/文件、`// SPDX-License-Identifier: Apache-2.0`、UTF-8 无 BOM、LF。
- **任务清单**：
  - [x] `tsc/internal/tsfg/prelude/prelude.go`：新增 `no_alloc`、`no_gc`、`no_host_io`、`must_use` 与 `assertNever` 标准前奏声明
  - [x] `tsc/internal/tsfg/schema/hir_schema.go`：`Function` 新增 `Markers []string`（`json:"markers,omitempty"`），复用 `Effects` 与 `DirectCalls`
  - [x] `tsc/internal/tsfg/hir/effect_guards.go`（826 LOC，及测试 694 LOC）：收集 `heap_alloc`（含 `NeedsEnv == true` 闭包环境、`Map`/`Set` 迭代快照、新建字符串等全集）、`gc_touch`、`host_io`，执行 SCC 调用图不动点传递闭包，输出 `r03-effect-no-alloc` / `r03-effect-no-gc` / `r03-effect-no-host-io` 与最短调用链；实现 `@must_use` 及内置视图构造器丢弃检查（`r01-must-use-ignored`）
  - [x] `tsc/internal/tsfg/hir/expr_call.go`：类型检查器完成穷尽证明后，将 `assertNever(val, msg?)` 降级为契约兼容的内置调用节点（零 `hir.schema.json` 破坏）
  - [x] `tsc/internal/tsfg/borrow/escape_check.go`：`@system` `ecs_for_query` 解构组件行绑定严格词法白名单，拒绝外泄/返回/闭包捕获/传参/对象展开并输出 `r10-query-row-escape`
  - [x] `tsc/internal/tsfg/lsp/{hover_def,completion}.go`：`textDocument/hover` 展示推导效果摘要，`--tsfg-lsp-v1 --serve` 实时输出全部新增诊断码
  - [x] 在 `typescript/tsc` 执行 `go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` 全绿（7/7 包 OK），经 `@verifier [verified]`（#10）后提交 `3ed5f9c` 并推送 `typescript` `origin/dev`（#16）

## 2. `tcfg` 仓 Wave B — S2 联动（S2-TCFG）

- **前置依赖**：`S2-FE` 验收通过并产出新版 `tsfg-frontend.exe`。
- **任务清单**：
  - [ ] `compiler/stdlib/tsfg-prelude.{d.ts,mjs}`：与 `typescript` `prelude.go` 逐声明同步，通过 `tests/devtools/module-graph-and-prelude-parity.test.mjs`
  - [ ] `tooling/project/{manifest,packager}.mjs`：支持 `tsfg.project.json` 可选 `"effectPolicies"`；在 `.tpkg` 导出清单持久化已验证导出函数效果集并支持跨包传递性校验
  - [ ] `tooling/compiler-service/{hir-contract-diff,live-reload-session}.mjs`：热更补丁突破既有 `Published Call Contract` 效果上界时在预检阶段拒绝发布并保留旧版本
  - [ ] 回归测试：`node --test tests/devtools/module-graph-and-prelude-parity.test.mjs tests/core-ir/*.test.mjs tests/devtools/*.test.mjs tests/hot-reload/*.test.mjs`，核验 `@no_gc @no_host_io` 1,000 次执行 `GenGc` 分配增量为 `0`
  - [ ] `@verifier [verified]` 后合入 `tcfg` `dev`、推送 `origin/dev` 并记录双仓 commit OID

## 3. `tcfg` 仓 Wave B — S5 联动（S5-TCFG）

- **前置依赖**：`S5-FE`、`S2-TCFG` 与 `S4` 全部落地。
- **任务清单**：
  - [ ] `compiler/core-ir/unified/bytecode/bc-lower-builtins.cpp` 与 `unified/aot/aot-stdlib-calls.cpp`：`assertNever` 双后端统一降级为零堆分配 `TSFG_TRAP_NARROW`（`r01-t-narrow`）不可达陷门
  - [ ] `compiler/core-ir/unified/aot/aot-array-ops.cpp`（必要时拆分 `aot-bounds-elision.cpp` 并同步 `CMakeLists.txt`、`sources.json`、`eng/build-inputs.json`）与 `compiler/ecs-query-compiler.mjs`：严格满足 5 项完备静态条件的精确单位步长 `+1` 循环消除 `view[i]` 单次迭代越界分支，100% 保留 `Semantic Fuel` 与 `i32` 非溢出预头守卫
  - [ ] `compiler/ecs-query-compiler.mjs`：配合前端 `r10-query-row-escape` 护栏确保 `Query` 行视图非逃逸语义闭环
  - [ ] 双后端差分与负例验收：`node --test tests/devtools/module-graph-and-prelude-parity.test.mjs tests/diff/*.test.mjs tests/ecs/*.test.mjs tests/acceptance/*.test.mjs`，验证单位步长循环在 LLVM IR 消除重复边界检查且空切片/单元素/16,384 元素与 VM 返回值及 `fuelConsumed` 一致，非单位步长（`i += 2`）与 `view[i + 1]` 越界在同一步触发 `r01-t-bounds`
  - [ ] `@verifier [verified]` 后合入 `tcfg` `dev`、推送 `origin/dev` 并回收工作树
