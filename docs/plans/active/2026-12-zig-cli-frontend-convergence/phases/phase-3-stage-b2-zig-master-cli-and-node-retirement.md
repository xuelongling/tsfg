<!-- SPDX-License-Identifier: MIT -->

# Phase 3（阶段 B2）：Zig 主控 CLI 合流、零 Node.js SDK 切流与契约收口（N6、N7、N8）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../../spec/zig-cli-and-native-frontend-convergence.md)
状态：pending（`N6`、`N7` 为 `ECP: none`；`N8` 切流以 [`ECP 2026-0012`](../../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md) `Status: accepted` 为硬前置）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 N6：Zig 主控 CLI（`tooling/tsfgc/`）核心编译、同进程 VM、AOT 链接与包/基准套件

- **Owner / 分支**：`zig-cli` / `feat/n6-zig-master-cli`（工作树 `<worktrees-root>/n6-zig-master-cli`）
- **行数与隔离护栏**：全部 `.zig` 文件 `<= 1,200` LOC；`tooling/tsfgc/build.zig` 可编译期复用 `runtime/bytecode/`、`runtime/vm/`、`runtime/core/` 与链接 `libtsfg_core_ir`，但**严禁反向污染** `runtime/build.zig` 的纯运行时目标（`tsfg_runtime`、`tsfg-runtime`、`tsfg-vm`）。
- **执行清单**：
  - [ ] `tooling/tsfgc/{build.zig,main.zig,args.zig,paths.zig,frontend_client.zig,core_ir_bridge.zig}`：完成跨平台（`x86_64-windows-msvc` / `x86_64-linux-gnu`，基线 `x86-64-v2`）`tsfgc` 构建图、自包含 SDK 路径发现、`TSFGIPC1` 常驻前端客户端与 `tsfg_core_ir.h` C-ABI 桥。
  - [ ] `tooling/tsfgc/{cmd_compile_run.zig,aot_linker.zig,pkg_manager.zig,cmd_init_bench_trace.zig}`：原生实现 `check`、`build`、`run`（进程内直接验证并执行 `.tbc`，保留完整 CLI `--args` 静态位宽校验）、`aot`（内存发射 `.obj` + 入口 `.obj` 直调 `lld-link` / `ld.lld`）、`pkg`（`tsfg.project.json` 图构建与 `.tpkg` 打包校验）、`lsp`（直转/监管 `tsfg-frontend --lsp`）、`init`、`bench` 与 `trace`。
  - [ ] 验收：所有子命令在输出协议、退出码、`timingsMs` 五段遥测与错误诊断码上 100% 兼容既有契约；单模块热增量编译 `< 15 ms`、冷启动 `tsfgc run hello.ts` `< 85 ms`。

## 2. 切片 N7：Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务

- **Owner / 分支**：`zig-cli` / `feat/n7-zig-dap-watch`（工作树 `<worktrees-root>/n7-zig-dap-watch`）
- **执行清单**：
  - [ ] `tooling/tsfgc/dap/{dap_protocol.zig,dap_server.zig,vm_inspector.zig}`：实现 `tsfgc dap` 原生 stdio DAP 服务，直挂 Zig VM `DebugHook` 支持源码行/字节码偏移断点、单步（自动回退未融合指令视图）、栈帧/寄存器/GC `Handle<T>` 对象检视与 `.tbc` 反汇编面板协议。
  - [ ] `tooling/tsfgc/watch/{hot_reload_service.zig,hir_contract_diff.zig,module_tx.zig,tweak_rpc.zig}`：实现 `tsfgc watch` 原生三阶段函数级热更新（Published Call Contract 静态效果与捕获布局门禁 → 内存直出 `.tbc` 切解释器 → 后台线程 `libtsfg_core_ir` `--emit-only-fn-ids` + `lld` 生成 `.tpatch` 切新原生代码）及 `.tmeta` 双层列实时热调。
  - [ ] 验收：VS Code 扩展联调、DAP 断点单步回归、热更三阶段切换与高频并发热更 × 移动 GC × ECS 压力测试 100% 通过。

## 3. 切片 N8：双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约刷新与 `ADR-0023`

- **Owner / 分支**：`integrator` / `feat/n8-sdk-cutover`（**硬前置**：`ECP 2026-0012` 已在 `dev` 基线处于 `Status: accepted`）
- **执行清单**：
  - [ ] `tooling/tsfgc/cmd_release_audit.zig` 与 Windows/Linux SDK 打包器：将 `bin/tsfgc(.exe)` 与 `bin/tsfg_core_ir(.dll/.so)` 纳入双平台 SDK，彻底从 SDK 打包清单剔除 `toolchain/node/`、`bin/tsfgc.cmd` Node 包装脚本、`compiler/*.mjs` 与 `tooling/**/*.mjs` 产品胶水，并在仓库内清理已退役的 `.mjs` 产品驱动模块。
  - [ ] `contracts/{hir.md,hir.schema.json,registry.json}` 与 `docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md`：按已批准 `ECP 2026-0012` 原子更新 `tsfg.hir` 版本及 9 个注册契约族的 `producer`/`consumer` 指针，正式落盘 `ADR-0023`。
  - [ ] `docs/sdk/*.md`、`{compiler,runtime,tooling}/README.md` 与 `docs/tsfg-architecture.md`：同步刷新全套用户 SDK 文档与 AI 子系统代码地图。
  - [ ] 全量终验与归档：
    - `eng/ecp-gate.mjs` 关联 `ECP: docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md` 验证通过；
    - Windows x64 与 Linux x64 解压 SDK 目录验证：`0` 个 `node` 二进制、`0` 个产品 `.mjs`、体积净减 `>= 70 MiB`、独立无仓环境 `tsfgc init/run/aot/pkg/bench/audit` + `flagship-swarm-sim` 全绿；
    - PE32+/ELF64 静态审计确认 `tsfg_runtime*` / `tsfg-vm*` 零编译器库依赖，RF-01 双目录逐字节一致；
    - 使用 `git mv` 将本专项目录归档至 `docs/plans/archive/2026-12-zig-cli-frontend-convergence/`。
