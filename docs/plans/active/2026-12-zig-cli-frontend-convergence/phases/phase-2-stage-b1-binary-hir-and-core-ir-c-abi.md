<!-- SPDX-License-Identifier: MIT -->

# Phase 2（阶段 B1）：TSFGHIR2 二进制 HIR 与 libtsfg_core_ir C-ABI 库化（N4、N5）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../../spec/zig-cli-and-native-frontend-convergence.md)
状态：pending（`ECP: none`，依赖 Phase 1 `N2`）
涉及仓库：`typescript`（`dev`，`N4` 编码器）、`tcfg`（`dev`，`N4` 解码器与 `N5` C-ABI 库）

## 1. 切片 N4：`TSFGHIR2` 紧凑确定性二进制 HIR 编解码与双向对账

- **Owner / 仓库**：`ts-frontend`（`typescript` `dev`）+ `core-ir`（`tcfg` `feat/n4-binhir` → `dev`）
- **行数护栏**：`tcfg` 新建 C++ 文件 `<= 1,200` LOC（严禁塞入 `unified-hir.cpp`）；`typescript` 新建 `.go` 文件 `<= 1,500` LOC。
- **执行清单**：
  - [ ] `typescript/tsc/internal/tsfg/binhir/{spec.go,writer.go,encode_types.go,encode_code.go,binhir_test.go}`：实现 64 字节固定头 `TSFGHIR2`、去重排序 UTF-8 字符串池、定长 `Span`/`Diagnostic`/`TypeDecl`/`Global`/`Module`/`Function` 表与前序扁平化 `Stmt`/`Expr` 索引表编码器，接入 `--serve-native` (`CompileHirBin`) 与 CLI `--tsfg-hir-bin-v2`。
  - [ ] `tcfg/compiler/core-ir/unified/binhir/{binhir-format.h,binhir-decode.h,binhir-decode.cpp}`：实现严格边界/偏移/魔数/SHA-256/UTF-8 校验的单次预分配解码器，直接构造 `tsfg::unified::HirProgram`；登记至 `CMakeLists.txt`、`sources.json` 与 `eng/build-inputs.json`。
  - [ ] 对账与对抗性验收：
    - 全量 R01 一致性语料、官方 TS 非 JS 正例语料及 E1–E6 特性用例在 `tsfg.hir.v1 (JSON)` 与 `TSFGHIR2 (Binary)` 两条路径下产出的 `.tbc`、`.tmeta`、AOT `.obj` 与 `.spv` 100% 逐字节一致；
    - 250+ 轮 `TSFGHIR2` 截断、越界索引、非法 UTF-8、损坏 SHA-256 变异输入测试 `0` 崩溃、`0` ASan/UBSan 告警。

## 2. 切片 N5：`libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩发射

- **Owner / 仓库**：`core-ir` / `tcfg`（`feat/n5-core-ir-c-abi` → `dev`）
- **执行清单**：
  - [ ] `include/tsfg_core_ir.h` 与 `compiler/core-ir/c-abi/{core-ir-context.h,core-ir-context.cpp,core-ir-c-abi.cpp}`：封装跨轮次复用的 `TsfgCoreIrContext`（持有初始化后的 `MLIRContext`、Dialect 注册表与 LLVM TargetRegistry），实现 `tsfg_core_ir_compile_hir_bin` / `tsfg_core_ir_compile_hir_json` 内存缓冲直出 API（一次调用同时返回 `.tbc`、`.tmeta`、AOT `.obj`、AOT 入口 `.obj`、`.spv` 与 UTF-8 结构化错误）。
  - [ ] `compiler/core-ir/c-abi/aot-entry-emit.{h,cpp}`：直接在 LLVM IR 层生成调用 `tsfg_rt_*` C-ABI 的平台原生 `main` 入口目标文件（`TSFG_EMIT_AOT_ENTRY_OBJ`），彻底消除写临时 `.c` 文件再拉起 `clang-cl.exe` 的子进程与 C 头文件编译依赖。
  - [ ] `compiler/core-ir/CMakeLists.txt`：构建共享库/静态库目标 `tsfg_core_ir`（Windows `tsfg_core_ir.dll` + 导入库，Linux `libtsfg_core_ir.so`），并将 `tsfg-core-ir.exe` 重构为调用该 C-ABI 的 `< 200` LOC 薄 CLI 外壳。
  - [ ] 验收：连续 1,000 次同 `TsfgCoreIrContext` 编译调用零内存泄漏、产出摘要恒定；`VM === AOT(v2) === AOT(avx2)` 全套差分与 GPU SPIR-V 测试全绿；合入推送 `tcfg` `origin/dev` 并回收 `n5-core-ir-c-abi` 工作树。
