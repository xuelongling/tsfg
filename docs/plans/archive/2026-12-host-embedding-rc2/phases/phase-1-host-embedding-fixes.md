<!-- SPDX-License-Identifier: MIT -->

# Phase 1：宿主嵌入、FFI 与 `.tpkg` 链接 10 项修复执行单（`#1`–`#10`）

专项方案：[../plan.md](../plan.md)
实时看板：[../progress.md](../progress.md)
状态：verified

## 1. 分项改动清单与验收证据

### `#1`（HIGH）活动 AOT 调用内嵌套热回调 `max_depth` 保护
- **改动文件**：`runtime/hot-reload/manager.zig`、`runtime/hot-reload/cross-tier.zig`、`runtime/c-abi/engine.zig`、`runtime/c-abi/tests.zig`
- **实现摘要**：在 `HotReloadRuntime` 接入 `aot_cur_depth_ptr`，当 `unified_call_depth > 0` 或 `eng.aot.cur_depth > 0` 时使用 `enter_nested_budget` / `leave_nested_budget` 保护调用栈上限与异常/Trap 状态。
- **验收证据**：`runtime` 单元测试与 `tests/abi/host-embedding-rc2.test.mjs`（连续两轮 100x 动态回调不重置 `max_depth`，返回 `5050` 且 `trap == 0`）全绿。

### `#2`（HIGH）`declare function` 宿主 FFI（VM 与 AOT 统一语义）
- **改动文件**：`include/tsfg_runtime.h`、`runtime/**`、`compiler/core-ir/**`、`compiler/aot/c-entry-stub.mjs`、`tooling/debugger/tbc-disasm.mjs`、`typescript/tsc/internal/tsfg/**`
- **实现摘要**：运行时提供 `tsfg_rt_register_host_fn` / `tsfg_rt_call_host_fn`、`OP_CALL_HOST = 172` 与 `TsfgHostApi` 尾部槽位 `#97`（偏移 `784`、`struct_size = 792`）；反汇编表 `R05_OP_NAMES` 同步登记 `172: 'call_host'`；Core IR 对 `extern:*` 分别发射 `OP_CALL_HOST`（VM）与 `tsfg_rt_call_host_fn`（AOT），未注册调用确定性触发 `TSFG_TRAP_INVALID_HANDLE`（13），非 `extern:*` 未解析目标直接编译报错。
- **验收证据**：`host-embedding-rc2.test.mjs` 验证 `hostAdd` + `hostStrLenPlus` + `hostSumArray` 在 VM 与 AOT `hot-dll` 均返回 `80`，未注册 `hostUnregistered` 在双端均触发 `TSFG_TRAP_INVALID_HANDLE`（13）；`R12 Zero Opcode Drift` 零漂移通过。

### `#3`（MEDIUM）持久化 `.tbc` 模块燃料/深度与精确 Trap/异常同步
- **改动文件**：`runtime/tsfg-runtime.zig`
- **实现摘要**：`tsfg_module_eval_i32` 与 `tsfg_module_call` 遵守 `eng.aot.fuel` / `eng.aot.max_depth`（由 `tsfg_rt_reset_call` 配置），并将剩余燃料、精确 `TsfgTrapCode` 与受管异常写回引擎状态。
- **验收证据**：`host-embedding-rc2.test.mjs` 验证 `fuel = 50000` 执行 `burnFuel(8000, 7) == 8007`（突破历史 `4097` 硬编码），低燃料返回 `TSFG_TRAP_FUEL`（1），除零返回 `TSFG_TRAP_DIVIDE_ZERO`（3），越界返回 `TSFG_TRAP_BOUNDS`（4），`throw 777` 设置 `has_exc == 1` 且 `take_exc == 777`。

### `#4`（MEDIUM）按导出名多类型模块调用与 VM 热回调打通
- **改动文件**：`include/tsfg_runtime.h`、`runtime/tsfg-runtime.zig`
- **实现摘要**：新增 `tsfg_module_find_export` 与 `tsfg_module_call`，`tsfg_engine_load_module` 自动挂载 `hot_dispatch_hook` 与 `host_fn_hook`。
- **验收证据**：`host-embedding-rc2.test.mjs` 验证 `tsfg_module_find_export`（未命中返回 `-2`）及 `tsfg_module_call` 传入 `i32`/`f64`/`string`/`bool`/`closure`（经 `tsfg_rt_register_hot_native` 注册）返回 `226`。

### `#5`（MEDIUM）`.tpkg` 真实实现打包与下游 VM/AOT 链接
- **改动文件**：`tooling/tsfgc/{pkg-deps,pkg-manager,aot-linker,cmd-compile-run,tests}.zig`、`tooling/project/packager.mjs`、`typescript/tsc/internal/tsfg/{daemon/unified_intake,hir/stmt_fn_body,hir/module_graph,hir/finalize}.go`
- **实现摘要**：`.tpkg` v1 载荷新增可选 `entryModule` 与按相对 POSIX 路径排序的 `sourceModules`；`tsfgc build/run/aot/check` 自动发现 `tsfg.project.json` 并将 `.tpkg` 实现挂载到 `/node_modules/<pkgName>/...`（旧 v1 `.tpkg` 回退 `/__tpkg__/<pkgName>.d.ts`）；前端隔离 `/node_modules/` 导出避免污染消费方 `.tbc` 导出表。
- **验收证据**：`tooling/tsfgc` `zig build test` 通过；`host-embedding-rc2.test.mjs` 验证多文件 `math_lib.tpkg` 双构 `RF-01` 字节一致、`tsfgc pkg verify` (`sourceModuleCount == 2`)、删除源码后下游 `tsfgc build --aot --mode hot-dll`、`tsfgc run`、`tsfgc aot --mode hot-dll` 及 C 宿主执行 VM `.tbc` 与 AOT `hot-dll` 均返回 `44`。

### `#6`（MEDIUM）Profiler Chrome Trace JSON 导出 C-ABI
- **改动文件**：`include/tsfg_runtime.h`、`runtime/tsfg-runtime.zig`
- **实现摘要**：新增 `tsfg_engine_export_profile_json`（NUL 结尾 `len + 1` 缓冲）与 `tsfg_engine_free_buffer`。
- **验收证据**：`host-embedding-rc2.test.mjs` 启用采样执行后成功导出含 `"traceEvents"` 与 `"ph"` 的合法 NUL 结尾 JSON 并释放。

### `#7`（MEDIUM）自包含 Windows `tsfg_runtime.lib`
- **改动文件**：`runtime/build.zig`、`docs/sdk/embedding-c-abi.md`、`docs/sdk/getting-started.md`
- **实现摘要**：静态库启用 `bundle_compiler_rt = true` 内嵌 128 位整除与 f16 转换内建符号，同步更新 SDK 静态链接文档。
- **验收证据**：`llvm-nm --defined-only` 验证 5 项 compiler-rt 符号与 7 项新 C-ABI 符号全部定义；`host-embedding-rc2.test.mjs` 使用 `clang-cl` + `lld-link` 直链 `tsfg_runtime.lib`（不传 `clang_rt.builtins-x86_64.lib`）调用 `round_f16`/`f16_to_u16_bits`/`u16_bits_to_f16`/`div_i64` 零未解析符号通过。

### `#8`（LOW）`--mode hot-dll` / `--mode hot-so` CLI 帮助与文档补齐
- **改动文件**：`tooling/tsfgc/args.zig`、`tooling/tsfgc/pkg-manager.zig`、`docs/sdk/cli-and-project.md`
- **实现摘要**：在 `tsfgc help`、`tsfgc aot --help`、`tsfgc build --help` 与 `docs/sdk/cli-and-project.md` 明确记录并区分 `dll`/`so`（独立私有运行时）与 `hot-dll`/`hot-so`（共享宿主 `TsfgEngineHandle` 与 `tsfg_hot_bind_host_api`），修正 `tsfgc build --aot --mode hot-dll` 输出后缀。
- **验收证据**：`host-embedding-rc2.test.mjs` 验证 CLI 帮助、文档文本与 `hot-dll` PE 导出表含 `tsfg_hot_bind_host_api`。

### `#9`（LOW）`withScratch` 向非逃逸 `declare function` 传递暂存切片
- **改动文件**：`typescript/tsc/internal/tsfg/borrow/{scratch_escape,dataflow}.go`、`compiler/core-ir/unified/verify-scratch-vec.cpp`、`docs/sdk/language-guide.md`
- **实现摘要**：允许向返回类型非暂存/非字节视图的 `declare function`（`extern:*`）传入 `ScratchSpan<T>` / `ReadScratchSpan<T>`（同时支持 `/* @no_escape */` 回调参数），继续静态拒绝所有真实逃逸路径。
- **验收证据**：`host-embedding-rc2.test.mjs` 验证 `runScratchFfi(10)` 在 VM 与 AOT 均返回 `46` 且 `gcAllocDelta == 0`，且负例返回 `ScratchSpan<u8>` 仍报 `r03-scratch-escape`。

### `#10`（LOW）零 GC 非 Trap 宽容 UTF-8 字符串拷贝接口
- **改动文件**：`include/tsfg_runtime.h`、`runtime/core/string-ops.zig`、`runtime/c-abi/collections.zig`、`runtime/tsfg-runtime.zig`
- **实现摘要**：新增 `tsfg_rt_string_copy_utf8_lossy`，孤立代理项替换为 U+FFFD（`0xEF 0xBF 0xBD`），零 Trap 且零 GC 分配。
- **验收证据**：`host-embedding-rc2.test.mjs` 对 `{'A', 0xD800, 'B'}` 实测输出 `5` 字节（含 `EF BF BD` 与 NUL）、`trap == 0`、`gcAllocDelta == 0`。

## 2. 独立终验命令与实测结果（`tsfg-verifier` `#67`）

| 门禁 | 命令 | 状态 | 实测结果 |
| :--- | :--- | :--- | :--- |
| Go 前端测试 | `go test -count=1 ./internal/tsfg/... ./cmd/tsfg-frontend/...` | pass | **12/12 包全绿**（`typescript` `0d9af1e00a`） |
| Zig 运行时测试与自包含审计 | `zig build test` + `zig build` + `llvm-nm --defined-only`（`runtime`） | pass | 全部通过，5 项 compiler-rt + 7 项新 C-ABI 符号 `DEFINED` |
| Core IR 回归 | `node --test tests/core-ir/*.test.mjs` | pass | **13/13 全绿** |
| Tooling CLI 测试 | `zig build test` + `zig build`（`tooling/tsfgc`） | pass | 全部通过 |
| 10 项全量 E2E 回归 | `node --test tests/abi/host-embedding-rc2.test.mjs` | pass | **3/3 全绿**（覆盖 `#1`–`#10`） |
| 全量产品回归与类型检查 | `tests/abi/` + `tests/devtools/` + `tests/hot-reload/` + `tests/vm/` + `tests/aot/` + `npm run typecheck` | pass | **130/130 全绿**（`abi` 11/11、`devtools` 34/34、`hot-reload` 29/29、`vm`+`aot` 56/56），`typecheck` 0 错误 |
| 策略与卫生审计 | `eng/workspace-policy.json` 全量核验 | pass | `tcfg` 44 文件 + `typescript` 16 文件 **0 错误** |
