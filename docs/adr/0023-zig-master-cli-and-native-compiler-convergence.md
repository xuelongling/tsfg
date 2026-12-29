---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# Zig 主控 CLI 与原生编译器合流

tsfg 以 Zig 0.16 原生主控 CLI `tsfgc`（`tooling/tsfgc/`，Windows `bin/tsfgc.exe`、Linux `bin/tsfgc`）作为唯一用户命令入口，直接串联常驻增量 Go TypeScript 7.0.2 前端（`tsfg-frontend --serve-native` 二进制帧守护与 `--lsp` 标准 JSON-RPC 2.0 语言服务）、`TSFGHIR2` 紧凑确定性二进制 HIR 与进程内 C-ABI 中后端 `libtsfg_core_ir`（`include/tsfg_core_ir.h`），并在同一进程内复用 `runtime/` 字节码校验器、VM、DAP `DebugHook`、profiler 与热更宿主；发行版 Binary SDK 随之移除 `toolchain/node/`、`bin/tsfgc.cmd` 与全部产品 `.mjs` 驱动。Owner `@ifeuille` 于 2026-12-10 接受 [ECP 2026-0012](../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)；切片拓扑、二进制格式与验收门槛见 [技术规格](../spec/zig-cli-and-native-frontend-convergence.md)。

该选择以维护 Zig CLI、二进制 HIR 编解码对账与 C-ABI 版本纪律为代价，换取消除四进程拉起与三重 JSON 编解码、解除 Node LSP 桥 `8 MiB` 上限、SDK 体积与供应链闭包缩减，以及与既有 Zig 运行时的编译期模块共享。它不替换官方 Go TypeScript 7.0.2 类型检查内核，不改变 R01 语言规则、`TSFGR05B` v3 字节码语义、`VM === AOT` 按位等价或 `include/tsfg_runtime.h` 宿主 C-ABI，也不新增或删除顶层目录。`tsfg.hir.v1` JSON 继续作为人类可读检视与一致性对照基准；`TSFGHIR2` 与 JSON 路径必须产出逐字节一致的 `.tbc`、`.tmeta`、AOT `.obj` 与 SPIR-V。

边界约束：发布运行时 `tsfg_runtime`（静态库与动态库）、`tsfg-runtime` 与 `tsfg-vm` 保持纯 Zig 且零 `tsfg_core_ir`、LLVM、MLIR 或 Go 依赖，由 PE32+ 导入表与 ELF64 `DT_NEEDED` 静态审计阻断；`runtime/build.zig` 目标不得依赖 `tooling/tsfgc` 或 `tsfg_core_ir`，依赖方向只允许 `tooling/tsfgc` 引用 `runtime/` 模块。`eng/` 仓库控制脚本在 R00/R13 治理过渡期可继续使用 Node.js，但仅限仓库 CI 控制面，不进入产品 Binary SDK 闭包。回退以单提交 `git revert` 恢复 SDK 打包与注册表指针，保留已验证的原生前端与 `libtsfg_core_ir` 库。
