<!-- SPDX-License-Identifier: MIT -->

# `tsfg` 解释器/运行时性能攻坚与跨语言双基线 Benchmark 总体执行方案（`2026-12-vm-perf-and-cross-bench`）

## 1. 专项定位与权威规格

- **权威技术规格**：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../spec/vm-perf-and-cross-lang-bench.md)
- **实时进度看板**：[`progress.md`](progress.md)
- **基线范围**：
  - `tcfg`：`dev` 分支（立项基线 `cc7be2c7a2d07d19b87631d563e6d3e212a92331`）
  - `typescript`：`dev` 分支（立项基线 `d1019ecd3955e07a7079476cf9bb83328fbf2286`）
- **核心目标**：
  1. 搭建覆盖 **AreWeFastYet（`AWFY` 完整 14 项）** + **CLBG 补充集（3 项）** + **游戏计算与宿主 ABI 集（5 项）** 共 **22 个标准负载**的跨语言评测体系；
  2. 同时纳入 **纯解释器组**（`tsfg-vm` 多档位、QuickJS、V8 `--jitless`、LuaJIT `-joff`）、**主流 JIT 组**（Node.js V8 JIT、同源 `tsc` $\rightarrow$ V8 JIT、Bun JSC JIT、LuaJIT JIT）与 **原生编译组**（`tsfg-aot` `x86-64-v2`/`avx2`、`clang++ -O2 x86-64-v2`、`-O3 native`），**分别输出并固化 `tsfg-vm`（Interpreter）与 `tsfg-aot`（AOT）两套独立对标基线报表**（含规范 `ReleaseSafe` + 带 `Fuel` 列与免 `Fuel` / `ReleaseFast` 实验上限列）；
  3. 基于基线数据，分阶段落地 **解释器线程化分发与混合帧快路径、静态寄存器去 Tag 写、Fuel 寄存器驻留、非递归重叠窗口调用栈、有效调用点 IC、全标量数值数组拆箱（`Array<i32/u32/f32/f64>`）、字节码窥孔/微叶函数内联与 `GenGc` 单块对象 + 年轻代 Bump-Pointer Nursery**，全程死守 `VM === AOT` 100% 按位执行等价。

## 2. 分阶段切片规划（Phases 1–4 / Slices `P1`–`P9`）

| 切片 | 阶段 | 核心交付内容 | 归属仓库与主要目录 | 前置依赖 | ECP 治理分类 | 阶段执行单 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `P1` | Phase 1 | 跨语言评测编排器 `run-cross-bench.mjs`、同源 `ts-compat.ts` 垫片、三组运行时适配器（`tsfg-vm` 5 档 / `tsfg-aot` 2 档 / QuickJS / Node V8 JIT & `--jitless` / `tsc` / Bun JSC / LuaJIT / C++20）及双视角报表生成器 | `tcfg`：`tests/bench/` | 无 | `ECP: none` | [phase-1-cross-lang-bench-baseline.md](phases/phase-1-cross-lang-bench-baseline.md) |
| `P2` | Phase 1 | **完整 14 项 `AWFY` 标准负载**（5 Macro + 9 Micro）同源 `.ts` + C++20/Lua 对照实现与全语言 Checksum 对账 | `tcfg`：`tests/bench/suites/awfy/` | `P1` | `ECP: none` | [phase-1-cross-lang-bench-baseline.md](phases/phase-1-cross-lang-bench-baseline.md) |
| `P3` | Phase 1 | **CLBG 3 项 + 游戏计算/C-ABI 5 项**负载落地，全量首轮实测并冻结《v1.0-rc8 解释器 & AOT 双基线性能台账》 | `tcfg`：`tests/bench/suites/{clbg,game}/`、`docs/plans/active/2026-12-vm-perf-and-cross-bench/` | `P2` | `ECP: none` | [phase-1-cross-lang-bench-baseline.md](phases/phase-1-cross-lang-bench-baseline.md) |
| `P4` | Phase 2 | Labeled `switch` 线程化分发、回边块预算结算、`ReleaseSafe` 热循环零越界指针步进、混合帧标量内联快路径、静态寄存器免写 `tags[]` 与 `Fuel` 局部寄存器驻留（含 `enable_fuel_metering` 开关） | `tcfg`：`runtime/vm/{dispatch-fast,predecode,predecode-regtypes,types}.zig` | `P3` | `ECP: none` | [phase-2-vm-dispatch-frames-and-ic.md](phases/phase-2-vm-dispatch-frames-and-ic.md) |
| `P5` | Phase 2 | 显式非递归 `VmCallFrame` 调用栈、重叠寄存器窗口（零拷贝传参）、惰性跨层 Hook 物化与真正生效的函数级 Field / Vtable Method 调用点内联缓存 | `tcfg`：`runtime/vm/{call-frames,interpreter,dispatch-objects,types}.zig` | `P4` | `ECP: none` | [phase-2-vm-dispatch-frames-and-ic.md](phases/phase-2-vm-dispatch-frames-and-ic.md) |
| `P6` | Phase 3 | 全标量数值数组紧凑拆箱 `ARRAY_PACKED_SCALAR`（1/2/4/8 B 连续存储、0 GC 边）及 VM/AOT 数组与 `Span<Scalar>` 直读写快路径 | `tcfg`：`runtime/core/array-ops.zig`、`runtime/vm/dispatch-objects.zig`、`compiler/core-ir/` | `P3` | `ECP: none` | [phase-3-scalar-arrays-peephole-and-gc-nursery.md](phases/phase-3-scalar-arrays-peephole-and-gc-nursery.md) |
| `P7` | Phase 3 | Core IR 字节码微叶函数内联（非热更私有 `@no_gc` 小函数）、取反比较跳转折叠、块内常量寄存器复用与确定性宏指令默认下沉 | `tcfg`：`compiler/core-ir/unified/bytecode/bc-peephole-inline.{h,cpp}`、`sources.json` | `P4` | `ECP: none` | [phase-3-scalar-arrays-peephole-and-gc-nursery.md](phases/phase-3-scalar-arrays-peephole-and-gc-nursery.md) |
| `P8` | Phase 3 | `runtime/gen-gc.zig`（1,316 LOC）前置模块化拆解、单块变长连续对象布局（消除每对象 3~4 次 `malloc` 与纯数值类 `edges` 膨胀）及年轻代 Bump-Pointer Nursery | `tcfg`：`runtime/gen-gc.zig`、`runtime/gc/{nursery,major-mark,stackmap-roots}.zig` | `P3` | `ECP: none` | [phase-3-scalar-arrays-peephole-and-gc-nursery.md](phases/phase-3-scalar-arrays-peephole-and-gc-nursery.md) |
| `P9` | Phase 4 | 22 项全矩阵复测（Phase 1 基线 vs Phase 2 vs Phase 3 逐级收益归因）、性能回归门禁脚本固化、文档代码地图刷新与专项归档 | `tcfg`：`tests/bench/`、`docs/`、`runtime/README.md`、`compiler/README.md` | `P5`, `P6`, `P7`, `P8` | `ECP: none` | [phase-4-regression-gates-and-whitepaper.md](phases/phase-4-regression-gates-and-whitepaper.md) |

## 3. 强制工程纪律与门禁

1. **构建身份隔离**：`tests/bench/**` 仅作测试与评测输入，**不加入 `eng/build-inputs.json`**；任何新增于 `runtime/`、`compiler/core-ir/` 或 `tooling/tsfgc/` 的正式生产源文件则**必须**同步按字节序登记至 `eng/build-inputs.json`（及 `compiler/core-ir/sources.json`）。所有评测临时编译物与 JSON/Markdown 跑分输出写入未跟踪的 `out/bench/` 或工作区 `.scratch/bench/`。
2. **文件行数硬红线**：所有新增与修改的生产源文件严格 **`<= 1,200` LOC**（目标 `<= 1,000` LOC）。触碰 `runtime/gen-gc.zig`（1,316 LOC）前必须先完成 `P8` 第一步零语义变更模块化拆解。
3. **双后端等价与安全门禁**：每个性能优化切片合入前必须通过：
   - `runtime/` `zig build test` 全绿；
   - `tooling/tsfgc/` `zig build test` 全绿；
   - 差分平台与验收语料 `VM === AOT` 0 差异（含移动 GC 压测、物理指令配额 `1..65` 与 `Fuel` 精确边界）；
   - `node --experimental-test-module-mocks --test tests/r00/workspace-policy-cli.test.mjs tests/r00/contract-compatibility-cli.test.mjs tests/r00/ecp-gate.test.mjs` 0 错误。

## 4. 完结验收标准（Definition of Done）

1. **跨语言双基线套件完整性**：22 个标准负载（含完整 14 项 `AWFY`）在全部已启用运行时上 Checksum 100% 一致；一键产出 `tsfg-vm`（Interpreter）与 `tsfg-aot`（AOT）两套独立对标矩阵（同时涵盖冷启动/首帧延迟、稳态吞吐中位数/95% CI、峰值内存/GC 与规范档/实验上限档对比）。
2. **解释执行核心提速（相对 Phase 1 `tsfg-vm-norm` 基线）**：
   - 纯标量/控制流与混合 `Span` 循环类负载（`Mandelbrot`, `Sieve`, `Queens`, `FannkuchRedux`, `game-packet-codec`）规范档吞吐提升 **`>= 2.5x`**；
   - 高频递归与 OOP 多态分发类负载（`Permute`, `Towers`, `List`, `Richards`, `DeltaBlue`, `Bounce`）规范档吞吐提升 **`>= 2.5x ~ 4.5x`**；
   - GC 分配与容器密集型负载（`Storage`, `BinaryTrees`, `CD`, `Json`）VM 与 AOT 吞吐共同提升 **`>= 3.0x`**，数值数组内存占用下降 **`3x ~ 6x`**。
3. **治理与回归闭环**：全仓单测、差分验收、R00 仓库/ECP 策略门禁全绿，建立可重复执行的跨语言性能回归对比报告并完成归档准备。
