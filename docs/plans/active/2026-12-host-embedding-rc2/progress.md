<!-- SPDX-License-Identifier: MIT -->

# tsfg 宿主嵌入、FFI 与打包工程收口（v1.0.0-rc.2 / F1–F10）— 实时进度看板

专项方案：[plan.md](plan.md)
当前阶段执行单：[phases/phase-1-host-embedding-fixes.md](phases/phase-1-host-embedding-fixes.md)
状态：**done（`tsfg-verifier` 6 门禁全量独立验收通过；双仓已同步 `origin/dev`，`dev -> main` 待人工处理）**
最后更新：2026-12-10

## 1. 工作流与角色进度总览

| 角色 / 工作包 | 负责范围 | 涉及仓库与分支 | 状态 | Commit OID | 验证与交付状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `tsfg-runtime` | `#1`、`#2`（运行时/字节码/VM）、`#3`、`#4`、`#6`、`#7`、`#10` | `tcfg` (`dev`) | done | `41a521d` | `#67` 签收：`runtime` `zig build test` & `zig build` 全绿、`llvm-nm` 验证 5 项 compiler-rt 与 7 项新 C-ABI 符号全部 `DEFINED`、无 `clang_rt.builtins` 实链通过 |
| `tsfg-frontend` | `#2`（HIR `extern:*`）、`#5`（`.tpkg` 虚拟模块解析与导出隔离）、`#9`（非逃逸 `ScratchSpan` 与 `@no_escape`） | `typescript` (`dev`) | done | `0d9af1e00a`（已同步 `origin/dev`） | `#67` 签收：`go test -count=1 ./internal/tsfg/... ./cmd/tsfg-frontend/...` **12/12 包全绿**；`tsfg-frontend` 已重建；16 文件 0 策略违规 |
| `tsfg-compiler` | `#2`（Core IR VM/AOT `extern:*` 降级）、`TsfgHostApi` 同步、`#5`、`#9` | `tcfg` (`dev`) | done | `41a521d` | `#67` 签收：`core-ir` Ninja 28/28 最新、`tests/core-ir/*.test.mjs` **13/13 全绿** |
| `tsfg-tooling-docs` | Vibecoding 计划、`#5`（`.tpkg` 真实实现打包与挂载）、`#7`/`#8` 文档与 CLI 帮助、10 项全量 E2E 回归测试 | `tcfg` (`dev`) | done | `41a521d` | `#67` 签收：`tooling/tsfgc` `zig build test` & `zig build` 全绿；`host-embedding-rc2` **3/3 全绿**；同步修复 `tbc-disasm.mjs`（`172: 'call_host'`）与 `test-helpers.mjs` 缓存失效判定 |
| `tsfg-verifier` | 6 门禁独立验收与 `workspace-policy.json` 审计 | `tcfg` (`dev`) + `typescript` (`dev`) | done | `#67` 终验签收 | 全量 **130/130** Node 回归测试 + **12/12** Go 包 + Zig 运行时/CLI + Core IR **13/13** + `npm run typecheck` + 60 文件（44 `tcfg` + 16 `typescript`）**0 策略错误** |

## 2. 冻结接口契约快照（`#57` / `#59` / `#60`）

- **字节码 v3 操作码**：`OP_CALL_HOST = 172`（`dst` 返回寄存器、`a` 实参基址、`b` 实参数、`imm32` 字符串常量池宿主函数名索引；`opCanThrow = true`；未注册触发 `r01-t-invalid-handle` / `TSFG_TRAP_INVALID_HANDLE = 13`）。
- **`TsfgHostApi`（`abi_version = 1u`）**：尾部新增槽位 `#97`（偏移 `784` 字节）`call_host_fn`，`kHostApiFnCount = 98u`，`struct_size = 792u`。
- **新增公开 C-ABI 函数（`include/tsfg_runtime.h`）**：
  - `tsfg_rt_register_host_fn` / `tsfg_rt_call_host_fn`
  - `tsfg_module_find_export` / `tsfg_module_call`
  - `tsfg_engine_export_profile_json` / `tsfg_engine_free_buffer`
  - `tsfg_rt_string_copy_utf8_lossy`
- **`.tpkg` v1 兼容扩展（`#5`）**：在 `tsfg.package` v1 载荷新增可选规范字段 `entryModule` 与按相对 POSIX 路径排序的 `sourceModules`，挂载至 `/node_modules/<pkgName>/...`；旧 v1 `.tpkg` 无此字段时继续通过 `pkg verify` 并回退 `.d.ts` 路径。

## 3. 独立验收结果与双仓交付状态

- **独立验收门禁（`tsfg-verifier` `#67` 全绿）**：
  1. Go 前端：`go test -count=1 ./internal/tsfg/... ./cmd/tsfg-frontend/...` — **12/12 PASS**（含 `TestScratchExternAndNoEscapeCallbacks`）。
  2. Zig 运行时：`zig build test` & `zig build` — **PASS**；`llvm-nm --defined-only` 验证自包含 `tsfg_runtime.lib` 含全部 5 项 compiler-rt 内建与 7 项新 C-ABI 符号，无 `clang_rt.builtins-x86_64.lib` 实链通过。
  3. Core IR C++：Ninja 构建最新，`node --test tests/core-ir/*.test.mjs` — **13/13 PASS**。
  4. Native Zig CLI：`tooling/tsfgc` `zig build test` & `zig build` — **PASS**。
  5. 端到端与存量回归：`tests/abi/host-embedding-rc2.test.mjs` **3/3 PASS**，`npm run typecheck` **PASS**，`tests/abi/*.test.mjs` **11/11**、`tests/devtools/*.test.mjs` **34/34**、`tests/hot-reload/*.test.mjs` **29/29**、`tests/vm/*.test.mjs` + `tests/aot/*.test.mjs` **56/56**（合计 **130/130 PASS**，零回归）。
  6. 策略与卫生审计：`tcfg` 44 文件 + `typescript` 16 文件 **0 错误**（无 BOM、纯 LF、完整 SPDX、kebab-case、文档零本机盘符绝对路径）。
- **双仓交付状态**：
  - `typescript` (`origin/dev`)：已推送 `0d9af1e00a`；
  - `tcfg` (`origin/dev`)：主代码与测试提交 `41a521d`，本进度台账同步提交随后推送至 `origin/dev`；`dev -> main` 按仓库规则保留由人工处理。
