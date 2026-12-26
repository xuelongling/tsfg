<!-- SPDX-License-Identifier: MIT -->

# tsfg 宿主嵌入、FFI 与打包工程收口专项方案（v1.0.0-rc.2 / F1–F10）

状态：archived（Phase 1 `#1`–`#10` 与 `v1.0.0-rc.2` 零 Node SDK 全量验收通过并归档）
进度看板：[progress.md](progress.md)
阶段执行单：[phases/phase-1-host-embedding-fixes.md](phases/phase-1-host-embedding-fixes.md)
覆盖仓库：`tcfg`（集成与远端审计分支 `dev`）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，分支 `dev`）

## 1. 专项目标与双仓边界

本专项面向真实 C/C++ 游戏引擎宿主（如 `dong`）在 VM（`.tbc`）与 AOT（`--mode hot-dll` / `--mode hot-so`）双后端统一嵌入 `tsfg` 时的 10 项工程缺陷（`#1`–`#10`），实现宿主嵌入、原生 FFI、持久化模块调用、`.tpkg` 真实实现链接、性能采样导出、自包含静态库与非逃逸暂存区 FFI 的完整闭环：

- **`tcfg` 运行时与公开头文件（`include/tsfg_runtime.h`、`runtime/**`）**：修复 `#1`（活动 AOT 调用内嵌套热回调永久缩减 `max_depth`）、落地 `#2`（按名注册的 `host_native_fns` 表、`OP_CALL_HOST = 172` 与 `TsfgHostApi` 尾部槽位 `#97`）、修复 `#3`/`#4`（`tsfg_module_eval_i32` 遵守 `tsfg_rt_reset_call` 燃料/深度并同步精确 Trap/异常；新增 `tsfg_module_find_export` / `tsfg_module_call` 并在持久化 `.tbc` 模块挂载 `hot_dispatch_hook` 与 `host_fn_hook`）、落地 `#6`（`tsfg_engine_export_profile_json` / `tsfg_engine_free_buffer`）、修复 `#7`（`tsfg_runtime.lib` 启用 `bundle_compiler_rt = true` 自包含编译器内建函数）、落地 `#10`（零 GC、零 Trap 的 `tsfg_rt_string_copy_utf8_lossy`）。
- **`typescript` 前端仓（`tsc/internal/tsfg/**`）**：修复 `#9`（允许向非逃逸 `declare function` 宿主导入传入 `ScratchSpan<T>` / `ReadScratchSpan<T>`，保持真实逃逸 `r03-scratch-escape` 拦截）、对齐 `#2`（规范 `extern:<file>:<name>` HIR 元数据）、协同 `#5`（支持 `.tpkg` 虚拟实现模块解析与零 `r05-module-escape`）。
- **`tcfg` Core IR 编译后端（`compiler/**`）**：落地 `#2`（字节码发射 `OP_CALL_HOST = 172`、AOT 发射 `tsfg_rt_call_host_fn` 调用；拒绝静默发射 `undefined`）、同步 `TsfgHostApi` 尾部槽位 `#97`（`kHostApiFnCount = 98`、`struct_size = 792`、`abi_version = 1`）、对齐 `#9`（Core IR `verify-scratch-vec.cpp` 放行非逃逸 `extern:*` 暂存视图实参）。
- **`tcfg` 工具链、文档与测试（`tooling/**`、`docs/sdk/**`、`tests/**`）**：修复 `#5`（`.tpkg` v1 向后兼容嵌入 `entryModule` + 规范排序 `sourceModules`，并在 `tsfgc build/run/aot/check` 挂载真实实现参与 VM/AOT 全链路编译）、修复 `#8`（`tsfgc help` 与 `docs/sdk/cli-and-project.md` 完整记录 `--mode hot-dll` / `--mode hot-so`）、刷新 `#7`/`#8`/C-ABI/语言手册并补充覆盖全部 10 项修复的端到端回归测试 `tests/abi/host-embedding-rc2.test.mjs`。

## 2. 10 项修复全表（`#1`–`#10`）

| 编号 | 级别 | 修复主题 | 归属角色与核心改动面 | 验收门槛 |
| :--- | :--- | :--- | :--- | :--- |
| `#1` | HIGH | 嵌套热回调在活动 AOT 调用内永久缩减 `max_depth` | `tsfg-runtime`: `runtime/hot-reload/cross-tier.zig` | 活动 AOT 调用内连续 100 次 `tsfg_rt_register_dynamic_hot_fn` 回调，`max_depth` 不变、零 `r01-t-depth` |
| `#2` | HIGH | `declare function` 宿主 FFI（VM 与 AOT 统一语义） | `tsfg-runtime` + `tsfg-frontend` + `tsfg-compiler` | `tsfg_rt_register_host_fn` + `OP_CALL_HOST = 172` + `tsfg_rt_call_host_fn` 在 VM 与 AOT `hot-dll` 逐位一致；未注册触发 `TSFG_TRAP_INVALID_HANDLE` |
| `#3` | MEDIUM | 持久化 `.tbc` 模块遵守 `tsfg_rt_reset_call` 燃料/深度并回传精确 Trap/异常 | `tsfg-runtime`: `runtime/tsfg-runtime.zig` | 自定义 `fuel > 4097` 生效，精确回传 `TSFG_TRAP_BOUNDS`/`DIVIDE_ZERO`/`FUEL` 及 `tsfg_rt_has_exc`/`take_exc` |
| `#4` | MEDIUM | 按导出名多类型调用 `.tbc` 模块并打通 VM 热回调分发 | `tsfg-runtime`: `tsfg_module_find_export`、`tsfg_module_call` | `tsfg_module_call` 支持 `i32`/`f64`/`string`/`bool`/`closure` 实参，VM 可调用 `tsfg_rt_register_hot_native` 闭包 |
| `#5` | MEDIUM | `.tpkg` 真实实现链接（零 `r05-module-escape`、VM 与 AOT 均可执行） | `tsfg-tooling-docs` + `tsfg-frontend` + `tsfg-compiler` | `tsfgc build` 生成含 `sourceModules` 的 v1 兼容 `.tpkg`，下游导入函数与类在 VM `.tbc` 与 AOT `hot-dll` 真实执行，旧 `.tpkg` 仍通过 `pkg verify` |
| `#6` | MEDIUM | 运行时 Profiler Chrome Trace JSON 导出 C-ABI | `tsfg-runtime`: `tsfg_engine_export_profile_json`、`tsfg_engine_free_buffer` | 启用采样执行后导出合法 Chrome Trace JSON（含事件）并无泄漏释放 |
| `#7` | MEDIUM | Windows `tsfg_runtime.lib` 自包含（无需额外链接 `clang_rt.builtins`） | `tsfg-runtime` (`runtime/build.zig`) + `tsfg-tooling-docs` (`docs/sdk/`) | C 宿主直连 `tsfg_runtime.lib` 不传 `clang_rt.builtins-x86_64.lib` 零未解析符号 |
| `#8` | LOW | `--mode hot-dll` / `--mode hot-so` CLI 帮助与 SDK 文档补齐 | `tsfg-tooling-docs`: `tooling/tsfgc/args.zig`、`docs/sdk/cli-and-project.md` | `tsfgc help` 与文档清晰区分 `dll`/`so` 与 `hot-dll`/`hot-so`；产物导出 `tsfg_hot_bind_host_api` |
| `#9` | LOW | `withScratch` 向非逃逸 `declare function` 传入 `ScratchSpan`/`ReadScratchSpan` | `tsfg-frontend` + `tsfg-compiler` + `tsfg-tooling-docs` | 编译并在 VM + AOT 零 GC（`gcAllocDelta == 0`）执行，真实逃逸仍报 `r03-scratch-escape` |
| `#10` | LOW | 非 Trap 宽容 UTF-8 字符串拷贝辅助接口 | `tsfg-runtime`: `tsfg_rt_string_copy_utf8_lossy` | 孤立 UTF-16 代理项输出 U+FFFD，`tsfg_rt_get_trap == TSFG_TRAP_NONE` 且 `gcAllocDelta == 0` |

## 3. 工程质量门禁与不可变约束

1. **`ABI v1` 尾部稳定保证**：`TSFG_RUNTIME_ABI_VERSION` 与 `TSFG_HOST_API_ABI_VERSION` 均保持 `1u`；`TsfgHostApi` 新增槽位 `call_host_fn` 严格追加于索引 `#97`（偏移 `784` 字节，`struct_size = 792`），不修改任何既有槽位。
2. **策略合规（`eng/workspace-policy.json`）**：全部新增与修改文件遵守无 BOM UTF-8、LF (`\n`) 换行、SPDX 文件头、ASCII 小写 kebab-case 路径，且文档不写入本机盘符绝对路径。
3. **跨后端一致性与确定性**：`VM === AOT` 在 `#2`/`#5`/`#9` 全路径逐位等价；`.tpkg` 打包严格保持 `RF-01` 确定性且向后兼容既有 v1 `.tpkg` 信封格式。

## 4. 完结验收定义（Definition of Done）

1. `typescript/tsc`：`go test ./internal/tsfg/...` 100% 通过。
2. `tcfg/runtime`：`zig build test` 与 `zig build` 100% 通过，且无 `clang_rt.builtins` 直链 `tsfg_runtime.lib` 零未解析符号。
3. `tcfg/compiler/core-ir`：重新构建 `tsfg_core_ir.dll` 与 `tsfg-core-ir.exe`，`node --test tests/core-ir/*.test.mjs` 100% 通过。
4. `tcfg/tooling/tsfgc`：`zig build test` 与 `zig build` 100% 通过。
5. 端到端回归：`node --test tests/abi/host-embedding-rc2.test.mjs` 覆盖 `#1`–`#10` 100% 通过，存量核心测试集（`tests/abi/`、`tests/vm/`、`tests/aot/`、`tests/hot-reload/`、`tests/devtools/`）与 `npm run typecheck` 零回归。
