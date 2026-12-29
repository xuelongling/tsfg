<!-- SPDX-License-Identifier: MIT -->

# Phase 3（阶段 B2）：Zig 主控 CLI 合流、零 Node.js SDK 切流与契约收口（N6、N7、N8）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../../spec/zig-cli-and-native-frontend-convergence.md)
状态：**done（`N6` `d225629`、`N7` `1d56ce2`、`N8` `e0f7bad` 全量验收合入 `origin/dev` 并归档）**
涉及仓库：`tcfg`（`dev`）

## 1. 切片 N6：Zig 主控 CLI（`tooling/tsfgc/`）核心编译、同进程 VM、AOT 链接与包/基准套件

- **Owner / 分支**：`zig-cli` / `zig-cli-2`（`feat/n6-n7-zig-cli` `0220a7e` → `dev` `d225629`，已回收工作树）
- **行数与隔离护栏**：全部 `.zig` 生产文件 `<= 961` LOC（上限 `1,200`）；`tooling/tsfgc/build.zig` 单向导入 `runtime/` 模块，`runtime/build.zig` 零反向依赖（129/129 运行时测试全绿）。
- **执行清单**：
  - [x] `tooling/tsfgc/{build.zig,main.zig,args.zig,paths.zig,frontend-client.zig,core-ir-bridge.zig}`：完成跨平台（`x86_64-windows-msvc` / `x86_64-linux-gnu`，基线 `x86-64-v2`）`tsfgc` 构建图、自包含 SDK 路径发现（支持 `TSFG_CORE_IR_DLL`/`TSFG_CORE_IR_LIB`）、`TSFGIPC1 op=1` 常驻二进制帧客户端与 `tsfg_core_ir.h` C-ABI 桥。
  - [x] `tooling/tsfgc/{cmd-compile-run.zig,aot-linker.zig,pkg-manager.zig,cmd-lsp.zig,cmd-init-bench-trace.zig}`：原生实现 `check`、`build`、`run`（进程内直接验证并执行 `.tbc`，保留 CLI `--args` 静态位宽校验）、`aot`（零 `clang-cl` 直调 `lld-link`/`ld.lld`）、`pkg`、`lsp`（直连 `tsfg-frontend --lsp`）、`init`、`bench`（5 套标准基准 `VM === AOT` + `--compiler-incremental`）与 `trace`。
  - [x] 验收：37/37 实测 E2E 全绿；单模块热增量编译中位数 **`0.783–0.806 ms`**（p95 `2.026–2.223 ms`，门槛 `< 15 ms`）、冷启动 `tsfgc run hello.ts` 中位数 **`73.16 ms`**（门槛 `< 85 ms`）；`@verifier` #39 签收并合入 `origin/dev`。

## 2. 切片 N7：Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务

- **Owner / 分支**：`zig-cli-2`（`dap/*` → `d225629`）+ `core-ir`（`feat/n7-zig-dap-watch` `4171f11` → `dev` `1d56ce2`，已回收工作树）
- **执行清单**：
  - [x] `tooling/tsfgc/dap/{dap-protocol.zig,dap-server.zig,vm-inspector.zig}`：实现 `tsfgc dap` 原生 stdio DAP 服务，直挂 Zig VM `DebugHook` 支持源码行/字节码偏移断点、单步（未融合指令视图）、栈帧/变量/求值与 `.tbc` 反汇编。
  - [x] `tooling/tsfgc/watch/{hot-reload-service.zig,hir-contract-diff.zig,module-tx.zig,tweak-rpc.zig}` 与 `tooling/tsfgc/cmd-release-audit.zig`：实现 `tsfgc watch` 原生三阶段热更（`.tbc` 语义指纹、`patch_bytecode` + 后台 `patch_native` + `cellMap` + `reclaim`、契约拒绝与恢复、`--tmeta` + `--tweak-file` 共存）及原生 `tsfgc audit`（零 Node.js、PE32+/ELF64 依赖隔离、流式 `llvm-objdump` `x86-64-v2` ISA 与 SPDX 2.3 SBOM）。
  - [x] 验收：合并后 `tooling/tsfgc/` `zig build test` **16/16 PASS**、`runtime/` **129/129 PASS**、实测 `tests/devtools/zig-watch-and-audit.test.mjs` **5/5 PASS**（`@verifier` #33/#39 签收并合入 `origin/dev`）。

## 3. 切片 N8：双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约刷新与 `ADR-0023`

- **Owner / 分支**：`integrator` / `feat/n3-n8-integration` (`eb2e0c9` → `dev` `e0f7bad`，`ECP 2026-0012` `9ef5189` 已接受，已回收工作树)
- **执行清单**：
  - [x] `tooling/tsfgc/cmd-release-audit.zig`、`tooling/release/{release-audit,isa-and-elf-audit}.mjs` 与 Windows/Linux SDK 打包器：将 `bin/tsfgc(.exe)` 与 `bin/tsfg_core_ir.dll`（及 Linux `libtsfg_core_ir.so` 按存在阶段化）纳入双平台 SDK，彻底剔除 `toolchain/node/`、`bin/tsfgc.cmd`、`compiler/`、`eng/`、`package.json` 与全部产品 `.mjs`（仓库内 `.mjs` 严格限定于 `eng/` 与 `tests/` 测试框架边界），并阻断 `tsfg_core_ir`/`tsfg-frontend`/`libgo` 运行时依赖。
  - [x] `contracts/{hir.md,hir.schema.json,registry.json}`、`runtime/identity.zig` 与 `docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md`：按已批准 `ECP 2026-0012` 原子推进 `tsfg.hir` 至 `0.14.0`、同步 `CURRENT_CONTRACT_SET_ID` 与 8 族契约 `producer`/`consumer` 指针，正式落盘 `ADR-0023`。
  - [x] `docs/sdk/*.md`、`{compiler,runtime,tooling}/README.md` 与 `docs/tsfg-architecture.md`：同步刷新全套用户 SDK 文档与 AI 子系统代码地图。
  - [x] 全量终验与归档（`@verifier` #51 签收）：
    - `eng/ecp-gate.mjs` 关联 `ECP: docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md` 验证通过（`0` issues）；
    - Windows x64 (`636.58 MiB`, 体积净减 `~90 MiB`) 与 Linux x64 (`60.37 MiB`) 解压 SDK 目录验证：`0` 个 `node` 二进制、`0` 个产品 `.mjs`、独立无仓环境 `tsfgc init/run/aot/bench/audit` + `flagship-swarm-sim` 全绿；
    - PE32+/ELF64 静态审计与流式 `llvm-objdump` ISA 审计确认 `tsfg_runtime*` / `tsfg-vm*` 零编译器库依赖与零 AVX/FMA 泄露，Win64 与 Linux64 RF-01 双目录 `sdk-manifest.json` 逐字节一致；
    - 使用 `git mv` 将本专项目录归档至 `docs/plans/archive/2026-12-zig-cli-frontend-convergence/`。
