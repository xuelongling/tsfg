<!-- SPDX-License-Identifier: MIT -->

# Phase 1：语言值平面打通与 VM / AOT 执行性能跃迁（E1、E2、E3、E4）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/full-product-evolution.md](../../../../spec/full-product-evolution.md)
状态：done（Phase 1 全部切片 `E1`–`E4` 已合入推送双仓 `origin/dev`）
涉及仓库：`typescript`（`dev`，基线 `d8b44ab1cf`，`E1-FE + E2-FE` 已合入 `f60b11ac61`）、`tcfg`（`dev`，`E4` `155f6b080d`、`E3` `a45f9e481f`、`E1-TCFG + E2-TCFG` `575aec16dd`）

## 1. 上游 `typescript` 前端切片（E1-FE + E2-FE）

- **Owner / 检出**：`ts-frontend` / `typescript` 主检出 `dev`
- **行数与依赖护栏**：所有 `.go` 文件严格 `<= 1,500` LOC；由于 `borrow/model.go`（~1,410 LOC）与 `hir/expr_call.go`（~1,380 LOC）接近上限，新增逻辑必须拆入独立新文件 `borrow/scratch_escape.go`、`compat/builtins_vec_binary.go` 与 `hir/vec_scratch_calls.go`，保持单向无环包 DAG。
- **执行清单**（已完成并推送 `typescript` `origin/dev` @ `f60b11ac61`）：
  - [x] `tsc/internal/tsfg/prelude/prelude.go`：新增 `ReadScratchSpan<T>`、`ScratchSpan<T>`、`ScratchArena`、`withScratch`、`Vec2f`、`Vec3f`、`Vec4f`、`Quatf`、`Mat4f` 及向量/矩阵纯函数族、`ByteReader`、`ByteWriter`、`byteReader`、`byteWriter` 前奏声明。
  - [x] `tsc/internal/tsfg/borrow/scratch_escape.go` 与 `byte_view_conflict.go`：静态限制 `ScratchSpan<T>` 元素类型为定宽标量（受管引用元素报 `r01-scratch-managed-elem`）；追踪 `withScratch((arena) => body)` 词法作用域，静态拦截 `arena` 或 `ScratchSpan` 返回、外层赋值、字段/数组存入与逃逸闭包捕获（报 `r03-scratch-escape`）；将 `ByteReader`/`ByteWriter` 纳入活跃借用冲突保护。
  - [x] `tsc/internal/tsfg/compat/builtins_vec_binary.go` 与 `tsc/internal/tsfg/hir/{vec_scratch_calls.go,effect_guards.go}`：完成类型检查与 `tsfg.hir.v1` 降级，并将 `withScratch`、`ScratchSpan`、`Vec2f..Mat4f`、`ByteReader`/`ByteWriter` 全部标记为零 `heap_alloc`、零 `gc_touch`、零 `host_io`（在 `@no_alloc`、`@no_gc`、`@system` 中放行，且对 `Vec2f..Mat4f` 装箱施加 `value_box` 守卫）。
  - [x] 验收：在 `typescript/tsc` 执行 `go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` 全绿，重编 `tsfg-frontend.exe` 并推送 `typescript` `origin/dev`（`f60b11ac61ba2aa627f569ddd05ffe4715c5856c`）。

## 2. `tcfg` 侧值平面暂存区、向量数学与二进制编解码（E1-TCFG + E2-TCFG）

- **Owner / 分支**：`e1-e2-value` / `feat/e1-e2-value-plane`（工作树 `<worktrees-root>/e1-e2-value`，前置依赖 `E1-FE + E2-FE`）
- **行数护栏**：严禁扩写高水位文件 `bc-lower-expr.cpp`、`aot-expr-ops.cpp` 与 `unified-verify.cpp`；全部落入新建内聚子模块并同步登记构建输入清单。
- **执行清单**（已完成并合入推送 `tcfg` `origin/dev` @ `575aec16dd`）：
  - [x] `compiler/stdlib/tsfg-prelude.{d.ts,mjs}`：与 `typescript` `prelude.go` 逐声明对齐（含 E1/E2/E5/E6 完整前奏），`tests/devtools/module-graph-and-prelude-parity.test.mjs` 3/3 全绿。
  - [x] `runtime/core/{vec-math.zig,binary-codec.zig}`、`runtime/c-abi/vec-binary-abi.zig`、`include/tsfg_runtime.h`：实现遵循严格 IEEE-754 左结合顺序（禁隐式 FMA）的 `Vec2f..Mat4f` 共享运算及显式 LE/BE 端序 `ByteReader`/`ByteWriter`（越界零脏写并触发 `TSFG_TRAP_BOUNDS`）。
  - [x] `compiler/core-ir/unified/{verify-scratch-vec.{h,cpp},bytecode/bc-lower-vec-scratch.{h,cpp},aot/aot-vec-scratch.{h,cpp}}` 与 `runtime/vm/dispatch-scratch-vec.zig`：双后端统一实现 `withScratch` 作用域 `mark` + 正常/异常展开必达 `rewindToMark`（`@system` Worker 内绑定线程本地 `ValueArena`），已同步更新 `compiler/core-ir/{CMakeLists.txt,sources.json}`、`runtime/build.zig`、`eng/build-inputs.json` 与 `eng/build-{windows,linux}-sdk.mjs`。
  - [x] 正反例与差分验收：
    - `@no_alloc @no_gc` 函数内 10,000 次 `withScratch` + `Vec4f`/`Mat4f` 变换 + `ByteWriter`/`ByteReader` 往返在 VM 与 AOT 双后端 `GenGc` 分配增量均为 `0` 且按位一致（含 `-0.0`、`NaN`、次正规数）；
    - `withScratch` 内抛出受管异常并被外层 `catch` 捕获后，`ValueArena.used_bytes` 精确回退至进入前水位；
    - 负例覆盖：`r01-scratch-managed-elem`、`r03-scratch-escape`、`r05-execution-abort-oom`、`r01-t-bounds`、`r01-span-borrow-conflict` 与 64 位索引/复合赋值求值顺序回归；
    - `zig build test`（129/129）、`tsc --noEmit` 与 E1–E7 跨切片 38/38（含 `tests/diff/e1-e2-value-plane.test.mjs` 6/6）全绿，已重编主干 `tsfg-core-ir.exe` 与 Zig 运行时、合入推送 `tcfg` `origin/dev` 并回收工作树 `e1-e2-value`。

## 3. 切片 E3：AOT 别名证明（`noalias`）、严格循环向量化与 `AVX2` 多版本分派

- **Owner / 分支**：`e3-aot-simd` / `feat/e3-aot-simd`（工作树 `<worktrees-root>/e3-aot-simd`，可与 `E1-FE` 并行启动）
- **执行清单**（已完成并合入推送 `tcfg` `origin/dev` @ `a45f9e481f`）：
  - [x] `compiler/core-ir/unified/aot/aot-loop-simd.{h,cpp}`、`aot-ecs-kernels.cpp`（新建并登记构建清单）与 `aot-bounds-elision.cpp`：为静态证明无写冲突的 `@system` SoA 列指针与借用视图注入 LLVM `noalias` 属性；将区间边界消除扩展至任意非负有界起点 `0 <= init <= i < bound`（覆盖 `Span`、`ReadSpan`、`ScratchSpan` 与列切片）。
  - [x] `compiler/core-ir/unified/aot/aot-llvm-emit.cpp`：在 `-O2` 下启用严格 IEEE-754 保护（`FPOpFusion::Strict`，禁用 fast-math 重结合）的循环优化与自动向量化 Pass 链（`SROA`、`EarlyCSE`、`LICM`、`LoopRotate`、`IndVarSimplify`、`LoopVectorize`、`SLPVectorizer`）；为纯值 `@system` SoA 内核生成 `<sym>_v2`（`x86-64-v2`）与 `<sym>_avx2`（`+avx2,-fma`）双入口。
  - [x] `runtime/tsfg-platform.zig` 与 `runtime/ecs/isa-dispatch.zig`（新建）：启动期检测 CPUID `AVX2` 与 OS `XGETBV` YMM 支持自动分派，支持 `TSFG_FORCE_ISA=x86-64-v2` 强制回退。
  - [x] 验收：LLVM IR 与反汇编审计确认 `@system` 热循环生成向量指令（`<4 x float>` / `<8 x float>`）且零 `fmuladd`/FMA 指令混入；同机 `VM === AOT(x86-64-v2) === AOT(avx2)` 在边界值、首个 Trap 位置与 `Semantic Fuel` 上 100% 一致（`zig build test` 107/107、aot/diff/ecs/core-ir 40/40 全绿）；已重编主干 `tsfg-core-ir.exe` 与 Zig 运行时、合入推送 `tcfg` `origin/dev` 并回收工作树 `e3-aot-simd`。

## 4. 切片 E4：Zig VM 加载期预解码、超级指令融合与 `tsfgc bench`

- **Owner / 分支**：`e4-vm-bench` / `feat/e4-vm-bench`（工作树 `<worktrees-root>/e4-vm-bench`，可与 `E1-FE`、`E3` 并行启动）
- **执行清单**（已完成并合入推送 `tcfg` `origin/dev` @ `155f6b080d`）：
  - [x] `runtime/vm/{predecode.zig,superinstructions.zig,dispatch-super.zig}`（新建）与 `runtime/vm/interpreter.zig`：保持磁盘 `.tbc` 格式零改动，在 `VerifiedModule` 验证后生成紧凑不可变 `PredecodedInst` 流与冷源映射旁表；融合 11 类热点序列（局部标量算术、局部比较条件跳转、归纳变量 `+1` 循环回边、局部 `Span` 读取、字段 IC 读取算术、ECS 列读取等），跨分支目标与异常边界自动禁止融合，挂载 `DebugHook` 时无缝回退至未融合单步视图。
  - [x] `tooling/cli/cmd-bench.mjs`（新建）与 `tooling/cli/{args.mjs,commands.mjs}`：新增 `tsfgc bench [filter] [--json] [--report <path>]`，内置 5 套标准基准（标量数值循环、多态对象/闭包、`ScratchSpan` 零 GC 批处理、ECS 10 万行 SoA 积分、端序二进制编解码），输出吞吐、展开内存、GC 次数与五段编译耗时。
  - [x] 验收：`zig build test`（101/101）、`tsc --noEmit`、`tests/vm/e4-predecode-and-superinstructions.test.mjs`（含 DAP 单步断点一致性回归）、`tests/devtools/e4-tsfgc-bench.test.mjs` 及 `tests/diff/diff-platform.test.mjs` 全绿；已重编主干 Zig 运行时、合入推送 `tcfg` `origin/dev` 并回收工作树 `e4-vm-bench`。

## 5. Phase 1 共享文件协调点

`E1-TCFG + E2-TCFG`、`E3`、`E4` 在 `eng/build-inputs.json`、`eng/build-{windows,linux}-sdk.mjs`、`compiler/core-ir/{CMakeLists.txt,sources.json}` 与 `runtime/build.zig` 存在登记交集。由 `integrator` 在 `tcfg` `dev` 按完成先后顺序逐项合入、重编对应原生二进制、复跑受影响测试并推送 `origin/dev`。
