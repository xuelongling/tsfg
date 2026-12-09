<!-- SPDX-License-Identifier: MIT -->

# Phase 3：超大单体文件拆分与深模块重构

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：pending
涉及仓库：`typescript`（`r03-unified`）、`tcfg`（`dev`）

## 目标

将横跨前端、Core IR 后端、Zig 运行时与工具链的超大单体文件按语义 Seam 拆分为内聚深模块，全部文件收敛至目标上限（生产代码 ≤ 1,200 行、硬上限 1,500 行；测试文件 ≤ 1,500 行），并彻底消除 VM 与 AOT 标准库双份实现。

## 3.1 `typescript` 前端超大文件拆分

| 原单体文件 | 基线行数 | 目标拆分模块（均 ≤ 1,200 行） |
| :--- | ---: | :--- |
| `tsfg_hir_lower.go` | 14,458 | `hir/{session,module_graph,monomorphize,layout_class,layout_closure}.go` |
| `tsfg_hir_stmt.go` | 10,874 | `hir/{stmt_control,stmt_binding,stmt_exception,narrowing}.go` |
| `tsfg_hir_expr.go` | 10,004 | `hir/{expr_primary,expr_ops,expr_call,intrinsic_array,intrinsic_string,intrinsic_collections}.go` |
| `tsfg_hir_borrow.go` | 6,507 | `borrow/{model,dataflow,conflict_check,escape_check}.go` |
| `tsfg_hir_compat.go` | 5,704 | `compat/{assignability,numeric_width,callable,cast_check}.go` |
| `tsfg_lsp.go` | 6,169 | `lsp/{server,overlay_fs,hover_def,completion,diagnostics,hot_reload_diff}.go` |
| `tsfg_hir_test.go` | 29,316 | `scalar_control`, `class_interface`, `closure_generic`, `array_string_map`, `exception_narrowing`, `borrow_span`, `lsp_service` `*_test.go` |

## 3.2 `tcfg/compiler/core-ir` 后端拆分

- `unified-mlir-aot.cpp`（7,356 行）→ `compiler/core-ir/unified/aot/`:
  `aot_module_ctx.{h,cpp}`、`aot_shadow_frame.{h,cpp}`、`aot_control_exc.{h,cpp}`、`aot_expr_ops.{h,cpp}`、`aot_stdlib_calls.{h,cpp}`、`aot_llvm_emit.{h,cpp}`。
- `unified-bytecode.cpp`（5,225 行）→ `compiler/core-ir/unified/bytecode/`:
  `bc_builder.{h,cpp}`、`bc_lower_stmt.cpp`、`bc_lower_expr.cpp`、`bc_lower_builtins.cpp`、`bc_encode_tbc.cpp`。

## 3.3 `tcfg/runtime` 共享标准库原语收敛与大文件拆分

1. **VM/AOT 共享标准库真源**：将 `Array`、`String`（WTF-8 / UTF-16 索引转换）、`Map`/`Set`、`Number`/`Math` 统一抽取至 `runtime/core/{array_ops,string_ops,collection_ops,numeric_ops}.zig`，VM 指令与 AOT `tsfg_rt_*` 共同调用。
2. **三大单体文件拆分**：
   - `hot-reload.zig`（5,478 行）→ `runtime/hot_reload/{function_cell,dll_lifecycle,schema_migrate,cross_tier}.zig`
   - `tsfg-vm.zig`（4,281 行）→ `runtime/vm/{interpreter,inline_cache,call_frame,debug_hooks}.zig`
   - `ecs-jobs.zig`（3,098 行）→ `runtime/ecs/{archetype_storage,query_engine,work_stealing_pool}.zig`

## 3.4 `tcfg/tooling` 与编译器驱动拆分

- `tooling/project-and-pkg.mjs`（3,811 行）→ `tooling/cli/{args,commands}.mjs` + `tooling/project/{manifest,dependency_graph,build_cache,packager}.mjs`
- `tooling/debugger/inspector-debugger.mjs`（3,017 行）→ `tooling/debugger/{tbc_disasm,debug_session,dap_protocol}.mjs`
- `compiler/tsfg-aot-driver.mjs`（1,924 行）→ `compiler/aot/{driver,c_entry_stub,link_windows,link_linux}.mjs`

## 验收门禁与证据

- 静态行数核验：双仓所有生产文件 ≤ 1,500 行（目标 ≤ 1,200 行），测试文件 ≤ 1,500 行。
- 行为零回退：`go test ./...`（`typescript`）、`zig build test`、`pnpm run verify`、`pnpm run test:product`、`pnpm run test:acceptance:aot-diff`。
- 提交 OID 与体量对比将在本阶段完成后回填。
