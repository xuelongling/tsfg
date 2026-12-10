<!-- SPDX-License-Identifier: MIT -->

# Phase 2（阶段 B1）：TSFGHIR2 二进制 HIR 与 libtsfg_core_ir C-ABI 库化（N4、N5）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../../spec/zig-cli-and-native-frontend-convergence.md)
状态：**done（`ECP: none`，`typescript` `origin/dev` `a7ad43c469` 与 `tcfg` `origin/dev` `b3b09bb` 已双仓验收合入并推送）**
涉及仓库：`typescript`（`dev`，`N4` 编码器提交 `831e788319` + `a7ad43c469`）、`tcfg`（`dev`，`N4` 解码器与 `N5` C-ABI 库合并提交 `b3b09bb` ← `6ef36f7`）

## 1. 切片 N4：`TSFGHIR2` 紧凑确定性二进制 HIR 编解码与双向对账

- **Owner / 仓库**：`ts-frontend`（`typescript` `dev`）+ `core-ir`（`tcfg` `feat/n4-n5-core-ir` → `dev` `b3b09bb`）
- **行数护栏**：`tcfg` 新建 C++ 生产文件最大 `1,045` LOC（`<= 1,200`）；`typescript` `.go` 文件最大 `1,077` LOC（`<= 1,500`）。
- **执行清单**：
  - [x] `typescript/tsc/internal/tsfg/binhir/{spec.go,writer.go,encode_types.go,encode_code.go,binhir_test.go}`：实现 64 字节固定头 `TSFGHIR2`、去重排序 UTF-8 字符串池、定长 `Span`/`Diagnostic`/`TypeDecl`/`Global`/`Module`/`Function` 表与前序扁平化 `Stmt`/`Expr` 索引表编码器，接入 `--serve-native` (`CompileHirBin`) 与 CLI `--tsfg-hir-bin-v2`。
  - [x] `tcfg/compiler/core-ir/unified/binhir/{binhir-format.h,binhir-decode.h,binhir-decode.cpp}`：实现严格边界/偏移/魔数/SHA-256/UTF-8/单归属深度 512/放大预算校验的单次预分配解码器，直接构造 `tsfg::unified::HirProgram`；登记至 `CMakeLists.txt`、`sources.json` 与 `eng/build-inputs.json`。
  - [x] 对账与对抗性验收：
    - 实测 Go `tsfg-frontend.exe --tsfg-hir-bin-v2` 与 `--tsfg-hir-v1` JSON 在 `77/77` R01 验收、`20/20` AOT `.obj`、`flagship-swarm-sim`（5 模块）及 `kernels-gpu.ts` SPIR-V 1.3 下产出 `.tbc`/`.tmeta`/`.obj`/`.spv` 100% SHA-256 逐字节一致；
    - 380+ 轮带重算 SHA-256 的 `TSFGHIR2` 对抗变异 Fuzz 与 `nullarg` 探针 `0` 崩溃、`0` UB（`@verifier` #32 签收）。

## 2. 切片 N5：`libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩发射

- **Owner / 仓库**：`core-ir` / `tcfg`（`feat/n4-n5-core-ir` → `dev` `b3b09bb`）
- **执行清单**：
  - [x] `include/tsfg_core_ir.h` 与 `compiler/core-ir/c-abi/{core-ir-context.h,core-ir-context.cpp,core-ir-c-abi.cpp}`：封装跨轮次复用的 `TsfgCoreIrContext`（缓存 X86 target 初始化、`DialectRegistry` 与按 256 轮自动回收防 RSS 膨胀的 `MLIRContext`），实现全部 13 个 `tsfg_core_ir_*` 导出符号与内存缓冲直出 API。
  - [x] `compiler/core-ir/c-abi/{aot-entry-emit.h,aot-entry-emit.cpp,aot-shim-emit.cpp}`：直接在 LLVM IR → MC ObjectFile 层生成调用 `tsfg_rt_*` C-ABI 的 Win64 COFF / Linux ELF64 `main` 入口桩、热补丁转发桩与 DLL 桩（零 `clang-cl` 临时 `.c` 子进程）。
  - [x] `compiler/core-ir/CMakeLists.txt`：构建共享库/导入库/静态库 `tsfg_core_ir`（`tsfg_core_ir.dll`/`.lib` 与 `tsfg_core_ir_static.lib`）与 `tsfg-core-ir.exe`，并重建生产产物至 `<build-root>/core-ir-unified/` 与 `<build-root>/mlir-sdk/bin/`。
  - [x] 验收：3,000 次失败编译 `+0 KB` 泄漏、1,000 次上下文复用与跨越 256 轮回收产出 SHA-256 100% 恒定、4 线程并发 48/48 全绿、78/78 core-ir/vm/aot/gpu 回归全绿；已合入推送 `tcfg` `origin/dev` 并回收 `n4-n5-core-ir` 工作树（`@verifier` #32 签收）。
