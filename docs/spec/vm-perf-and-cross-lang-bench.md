<!-- SPDX-License-Identifier: MIT -->

# `tsfg` 性能深水区优化（聚焦解释执行与 AOT 基线对齐）及跨语言权威 Benchmark 技术规格

状态：**已完成并归档（Phase 0–4 全量验收通过，2026-12-16）**
日期：2026-12-16
涉及仓库：`tcfg`（自研主产品仓，`dev` 基线 `cc7be2c7` $\rightarrow$ `feat/vm-perf-and-cross-bench`）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，`dev` 基线 `d1019ecd`）
关联基线：[`docs/tsfg-architecture.md`](../tsfg-architecture.md)、[`docs/r00-engineering-charter.md`](../r00-engineering-charter.md)、[`docs/r01-language-contract.md`](../r01-language-contract.md)、[`docs/interpreter-execution-design.md`](../interpreter-execution-design.md)、[`docs/execution-boundary-acceptance.md`](../execution-boundary-acceptance.md)、[`docs/adr/0007-set-tier-1-os-and-cpu-baselines.md`](../adr/0007-set-tier-1-os-and-cpu-baselines.md)、[`docs/adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md`](../adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)
归档台账：[`docs/plans/archive/2026-12-vm-perf-and-cross-bench/plan.md`](../plans/archive/2026-12-vm-perf-and-cross-bench/plan.md) · 终版双基线白皮书：[`phase-4-regression-gates-and-whitepaper.md`](../plans/archive/2026-12-vm-perf-and-cross-bench/phases/phase-4-regression-gates-and-whitepaper.md)

> **终验成果摘要（22 项标准负载 × 16 目标，0 Checksum 偏差，0 退化）**：
> - **`tsfg-vm-norm`（`ReleaseSafe` + `Fuel`）**：总 GeoMean `206.0 -> 112.7 -> 84.40 ms`（**`2.44x`** vs Phase 1，仅 `1.15x` QuickJS；`tsfg-vm-fast = 75.54 ms` = `1.03x` QuickJS；Fuel 损耗 `1.0%`、`ReleaseSafe` 损耗 `10.5%`）；Game 套件 **`4.09x`**（快于 QuickJS `1.89x`、V8 `--jitless` `1.67x`），CLBG 套件 **`3.27x`**（快于 QuickJS `1.05x`），**10/22 超越 QuickJS、9/22 超越 V8 `--jitless`**。
> - **`tsfg-aot-v2`**：总 GeoMean **`7.21x`**（21 项完赛 `287.1 -> 39.81 ms`，全 22 项含 `awfy-havlak` 为 `49.04 ms` 且 `0` 超时）；B10 + P8 根治使分配型 AOT 提速 **`199x–1,463x`**；C11 Host-ABI 驱动 `tsfg-aot (.so) = 6.60 ms`（快于 QuickJS C-API `1.57x`）。

---

## 1. 目标、范围与源码基线审计

### 1.1 核心工程目标

1. **建立权威、可复现的跨语言双基线评测体系（Interpreter 基线 + AOT 基线独立对标）**：
   - 完整引入跨语言标准基准 **AreWeFastYet（`AWFY` 完整 14 项）**，辅以 **CLBG 数值/GC 补充集（3 项）** 与 **`tsfg` 游戏计算/宿主 ABI 实战集（5 项）**，合计 **22 个确定性标准负载**。
   - 横向覆盖 **纯解释器组**（`tsfg-vm` 多配置、QuickJS `qjs`、V8 Ignition `node --jitless`、LuaJIT 解释模式 `luajit -joff`）、**主流 JIT 组**（Node.js V8 JIT、同源 `tsc` $\rightarrow$ V8 JIT、Bun JavaScriptCore JIT、LuaJIT Trace-JIT）与 **原生编译组**（`tsfg-aot` `x86-64-v2` / `avx2` / `release-lto`、`clang++ -O2 x86-64-v2`、`clang++ -O3 native`）。
   - **独立产出两套永久对标基线视图**：
     - **视角 A（`tsfg-vm` 解释器基线矩阵）**：度量 `tsfg-vm` 与顶尖纯解释器、主流 JIT、`tsfg-aot` 及 C++ 的差距，并量化拆解 `Fuel` 计量、`ReleaseSafe` 安全检查、Superinstruction/PGO 融合与核心分发开销；
     - **视角 B（`tsfg-aot` 原生编译基线矩阵）**：度量 `tsfg-aot` 与主流 JIT（冷启动/首帧 vs 稳态吞吐）及 C++ `-O2`/`-O3` 的比率，暴露容器装箱、GC 分配与边界检查消除的真实差距。
2. **在不破坏语言契约（`VM === AOT` 按位执行等价）与无运行时 LLVM/JIT 封闭边界的前提下，系统性突破解释执行与共享运行时性能瓶颈**：
   - 重点攻坚 Zig 解释器分发循环、混合帧标量快路径、静态寄存器去 Tag 写、Fuel 寄存器驻留、非递归重叠窗口调用栈、真实生效的 Field/Method 内联缓存、全标量数值数组拆箱（`Array<i32/u32/f32/f64>`）、Core IR 字节码窥孔/微叶函数内联，以及 `GenGc` 单块连续对象与 Bump-Pointer 年轻代 Nursery。

### 1.2 基于 `tcfg@cc7be2c7` 的源码审计事实与瓶颈根因

经对当前 `dev` 主干代码逐模块核查，确认既有基础（3 平面 SoA `VmRegFile`、16 B `PredecodedInst` + `ColdSideTable`、11 种加载期 Superinstruction、64 个离线 PGO 宏指令、12 个 `vcol_*` 列 SIMD 算子及 `ARRAY_FLAG_PACKED_U8`）之上，仍存在 **9 项决定解释执行与运行时上限的核心瓶颈**：

| 编号 | 模块与源码定位 | 真实瓶颈根因 | 影响范围 |
| :--- | :--- | :--- | :--- |
| **B1** | `runtime/vm/dispatch-fast.zig`（676 LOC） | ① `execFusedPureScalar` 采用双层 `while (pc < ops.len)` + `while (pc < blk_end)` 套单点巨型 `switch (op_e)`，所有指令汇聚至同一间接跳转点导致 BTB 严重误预测，且每条指令多一次 `pc < blk_end` 判断；<br>② **混合帧性能断崖**：`execFusedGeneralFrom` 未内联任何基础标量指令，函数中只要含一个 `Span`/数组/对象，内部每条 `add_i32`/`const_i32` 均跨函数调用 `execBaseOp` 并构造 `TrapCtx` + 解包 `StepOutcome`。 | 全部 VM 负载（尤其含容器/对象的常规函数） |
| **B2** | `runtime/vm/dispatch-fast.zig`、`reg-file.zig`（599 LOC） | 尽管指令与寄存器在验证期已具备静态标量类型，热循环每条算术指令仍向第二内存平面写 `tags[ins.dst] = .i32/.f32/.bool`，`readF64Scalar` 每次读还动态分支检查 `tags[r]`，使寄存器写 Store 压力翻倍。 | 算术与循环密集型 VM 负载 |
| **B3** | `runtime/vm/dispatch-fast.zig`、`interpreter.zig` | 每个循环回边与函数入口执行 `OP_FUEL` 时连续对内存结构体做 **3 次 64 位读改写**（`self.fuel -= 1; self.fuel_consumed += 1; self.rt.total_fuel_consumed +|= 1;`），在紧凑循环中占比高达 15%–25%。 | 全部紧凑循环 VM 负载 |
| **B4** | `runtime/vm/interpreter.zig`（1,096 LOC） | 每次 VM $\rightarrow$ VM 调用均递归调用宿主 Zig 函数 `execFunctionInModuleArgs`（消耗宿主 C 栈与 3 个 `defer` 清理块）、动态 `frames.append`、跨 3 平面 `@memcpy` 实参；且挂载 `hot_dispatch_hook` 时即使被调函数仍为字节码，也先物化 `[16]TypedVal` 调一次 hook。 | 递归与小函数调用（`Permute`, `Towers`, `List`, OOP 方法, `binary-codec`） |
| **B5** | `runtime/vm/dispatch-objects.zig`（670 LOC）、`interpreter.zig` | **内联缓存“只算不用”缺陷**：`field_get`/`field_set` 每次计算 64 位哈希混合 `effectiveCodeVersion` 并调用 `_ = self.field_caches[cslot].lookup(...)`，随后直接丢弃返回值照常查表；`call_method` 更新 `method_caches` 后同样未使用缓存结果，反而增加负向开销。 | OOP 属性读写与多态方法调用（`Richards`, `DeltaBlue`, `Bounce`, `CD`） |
| **B6** | `runtime/core/array-ops.zig`（221 LOC） | Phase 2.2 仅拆箱了 `Array<u8>`；其余所有数值数组（`i32[]`, `u32[]`, `f32[]`, `f64[]`）仍占用 `2 × u64`（`scalars` 16 B）+ `1 × ?*GcObject`（`edges` 8 B）= **24 B/元素（4 B 标量膨胀 6 倍）**，每次读写打包/解包 16 B `TsfgVal`、写触发 GC 写屏障、GC 遍历空 `edges`。 | **VM 与 AOT 共用瓶颈**（`Sieve`, `Fannkuch`, `SpectralNorm`, `Queens`, `Havlak`, `Span` 内核） |
| **B7** | `compiler/core-ir/unified/bytecode/bc-builder.cpp`（1,054 LOC） | 单遍树遍历发射大量 `cmp + bool_not + cond_br` 三连指令、同块重复 `const_i32 0` 与冗余 `mov`；64 个宏指令仅在离线手工运行 `optimize-tbc` 时生效；1~4 行私有 `@no_gc` 叶函数（如 `readU32LE`、`integrateStep`）在 VM 下未内联。 | 全部 `.tbc` 模块体积与 VM 执行指令数 |
| **B8** | `runtime/gen-gc.zig`（1,316 LOC） | `allocFull` 每分配一个对象（及每次 Minor GC 疏散每个存活年轻代对象）执行 **3~4 次独立 `allocator.alloc`/`create`**（对象头 + `scalars` + `edges` + `bytes`），且每个普通类字段固定消耗 24 B（含纯数值类的冗余 `edges` 槽）。 | **VM 与 AOT 共用瓶颈**（`Storage`, `BinaryTrees`, `CD`, `Json`, `DeltaBlue`, `Towers`） |
| **B9** | `runtime/vm/dispatch-fast.zig`、`runtime/build.zig` | 规范发布档使用 Zig `ReleaseSafe`；尽管 `verifier.zig` 已在加载期 100% 静态证明 `pc < ops.len`、寄存器索引 `< reg_count`、opcode 合法，热循环中的切片索引 `ops[pc]`、`blocks[pc]` 与 `@enumFromInt(ins.op)` 仍在每条指令插入运行时越界/枚举断言（S2 实测 `ReleaseSafe` 比 `ReleaseFast` 在纯标量热循环慢约 3x）。 | 规范 `ReleaseSafe` 档全部 VM 负载 |

### 1.3 存量高水位文件 LOC 审计与前置拆解红线

遵守全仓生产源文件 **`<= 1,200` LOC 硬门禁（目标 `<= 1,000` LOC）**：

- `runtime/gen-gc.zig` 当前 **`1,316` LOC**（存量超限）：在 Phase 3 触碰 GC 分配器前，**必须**先行零语义变更拆解为 `runtime/gc/nursery.zig`、`runtime/gc/major-mark.zig`、`runtime/gc/stackmap-roots.zig` 与门面 `runtime/gen-gc.zig`（每文件 `<= 750` LOC）。
- `runtime/vm/interpreter.zig`（`1,096` LOC）、`compiler/core-ir/unified/bytecode/bc-builder.cpp`（`1,054` LOC）、`runtime/vm/predecode.zig`（`1,036` LOC）均逼近水位线：新增的非递归调用栈、字节码窥孔/微内联 pass、静态寄存器类型表必须分别落入独立新模块 `runtime/vm/call-frames.zig`、`compiler/core-ir/unified/bytecode/bc-peephole-inline.{h,cpp}` 与 `runtime/vm/predecode-regtypes.zig`，严禁向 >1,000 LOC 文件继续堆叠实现。

---

## 2. 跨语言权威 Benchmark 架构设计（Phase 1 先行落地）

### 2.1 三组十三档被测运行时矩阵（含解释器、JIT 与原生 AOT）

为确保在统一硬件与输入规模下既能横向看清同级引擎差异，又能纵向剥离安全/计量机制成本，评测编排器统一支持以下 **3 组 13 个执行档位**（缺失的可选外部引擎自动探测并在报告中标注状态，核心必选引擎缺席则 fail-closed）：

| 分组 | Target ID | 引擎 / 编译运行配置 | 角色定位与必选性 |
| :--- | :--- | :--- | :--- |
| **G1：纯解释器组**<br>*(无运行时机器码生成，适用 iOS/主机 `W^X` 与热更态)* | `tsfg-vm-norm` | `tsfg-vm`（`ReleaseSafe` + Fused Superinstructions + `Fuel` 开启） | **必选**：`tsfg` 规范安全解释器主基线 |
| | `tsfg-vm-unfused` | `tsfg-vm`（`ReleaseSafe` + `--unfused` + `Fuel` 开启） | **必选**：度量预解码融合净增益 |
| | `tsfg-vm-pgo` | `tsfgc optimize-tbc` 宏指令优化 `.tbc` + `tsfg-vm`（`ReleaseSafe` + `Fuel`） | **必选**：度量字节码宏指令/PGO 增益 |
| | `tsfg-vm-nofuel` | `tsfg-vm`（`ReleaseSafe` + Fused + 免 `Fuel` 计量模式） | **必选**：剥离沙箱 `Fuel` 计量的真实耗时成本 |
| | `tsfg-vm-fast` | `tsfg-vm`（`ReleaseFast` + Fused + 免 `Fuel` 实验上限档） | **必选**：剥离 Zig `ReleaseSafe` 检查后的纯架构上限 |
| | `quickjs` | QuickJS / `qjs` 纯 C 字节码解释器 | **必选**：嵌入式/游戏 UI 轻量 JS 解释器核心参照 |
| | `v8-jitless` | Node.js `node --jitless`（仅 V8 Ignition 寄存器解释器 + IC） | **必选**：工业级生产寄存器字节码解释器标尺 |
| | `luajit-interp` | LuaJIT `luajit -joff`（手写 x86_64 汇编字节码解释器） | 可选增强：纯软件解释器业界极限标尺 |
| **G2：主流 JIT 组**<br>*(动态多层编译 / Trace-JIT)* | `v8-jit` | Node.js 默认多层 JIT（Ignition $\rightarrow$ Sparkplug $\rightarrow$ Maglev $\rightarrow$ TurboFan） | **必选**：主流 JavaScript JIT 峰值与预热基准 |
| | `ts-v8-jit` | 同源 `.ts` 经 `tsc --target ES2022` 编译后于 Node.js V8 JIT 执行 | **必选**：TypeScript 全链路（含编译剥离冷启动 + V8 稳态）基准 |
| | `jsc-jit` | Bun（Apple JavaScriptCore LLInt $\rightarrow$ Baseline $\rightarrow$ DFG $\rightarrow$ FTL JIT） | 可选增强：第二主流 JS/TS 多层 JIT 独立交叉对照 |
| | `luajit-jit` | LuaJIT 默认开启 Trace-JIT | **必选**：游戏脚本领域最强嵌入式 JIT 标尺 |
| **G3：原生 AOT 组**<br>*(静态编译机器码)* | `tsfg-aot-v2` | `tsfgc aot --profile release`（`x86-64-v2`、MLIR/LLVM `-O2`、零 FMA 严格浮点） | **必选**：`tsfg` 规范 AOT 主基线（与 `tsfg-vm` 按位等价） |
| | `tsfg-aot-avx2` | `tsfgc aot`（`runtime-detected` AVX2 分派 + `release-lto` post-`SROA` 内联） | **必选**：`tsfg` 原生高性能档上限 |
| | `cpp-o2-v2` | `clang++ -std=c++20 -O2 -march=x86-64-v2 -fno-fast-math` | **必选**：与 ADR-0007 完全同 ISA / 同优化级的 C++ 公平标尺 |
| | `cpp-o3-native` | `clang++ -std=c++20 -O3 -march=native` | **必选**：宿主机物理硬件绝对天花板 |

### 2.2 双独立对标报告体系（`tsfg-vm` 与 `tsfg-aot` 分别建档作为长期基线）

每次运行基准套件必须同时生成**两张相互独立的权威基线矩阵表**，分别服务于解释器优化与 AOT 后端/运行时优化：

1. **基线表 I —— `tsfg-vm` 解释执行对标矩阵（Interpreter Baseline View）**：
   - 以 `tsfg-vm-norm` 为中心锚点，逐项输出：
     - **同级纯解释器相对倍率**：`vs QuickJS`、`vs V8 Ignition (--jitless)`、`vs LuaJIT (-joff)`；
     - **跨层相对倍率**：`vs Node V8 JIT`、`vs LuaJIT (JIT)`、`vs tsfg-aot-v2`（同语言 VM/AOT 减速比）、`vs C++ -O2 (x86-64-v2)`；
     - **内部损耗归因拆解**：`Unfused -> Fused` 加速比、`Fused -> PGO` 加速比、`Fuel 开启 -> 免 Fuel` 损耗百分比、`ReleaseSafe -> ReleaseFast` 边界检查损耗百分比、字节码吞吐率（`Mops/s`）。
2. **基线表 II —— `tsfg-aot` 原生编译对标矩阵（AOT Baseline View）**：
   - 以 `cpp-o2-v2 = 1.00x` 为中心锚点，逐项输出：
     - **`tsfg-aot-v2` / `tsfg-aot-avx2` 相对 `cpp-o2-v2` 与 `cpp-o3-native` 的耗时比**（定位 `1.0x` 零损耗达标项 vs 因 GC/装箱数组落后项）；
     - **`tsfg-aot` 相对主流 JIT（`ts-v8-jit`, `v8-jit`, `jsc-jit`, `luajit-jit`）的双维对比**：① **冷启动 + 首帧总延迟（`Compile/Load + Iter 1`）**；② **预热后稳态单轮耗时（`Steady-State Median`）**。

### 2.3 标准测试负载全集（`AWFY` 完整 14 项 + `CLBG` 3 项 + `Game` 5 项 = 22 项）

#### A. `AreWeFastYet`（`AWFY`）完整 14 项权威套件（零裁剪）

严格遵循 Stefan Marr 等人 *Are We Fast Yet? (ACM DLS'16)* 的算法结构、PRNG 种子（确定性 Robert Jenkins / LCG 整数种子，禁用各语言非确定性内置 `Math.random()`）与 `verifyResult` 校验不变量：

| 序号 | 用例 ID | 类别 | 核心考察维度 | 默认内层规模 / 校验机制 |
| :---: | :--- | :---: | :--- | :--- |
| 1 | `awfy-deltablue` | Macro | 多层类继承、多态约束求解、虚方法 IC 命中率、动态数组遍历 | `inner = 1000` 约束链求解，精确刻度值断言 |
| 2 | `awfy-richards` | Macro | OS 任务调度状态机、高频对象字段读写、数据包队列流转 | `inner = 10` 完整调度周期，`queueCount/holdCount` 精确断言 |
| 3 | `awfy-json` | Macro | 纯递归下降 JSON 解析器、字符串 `charCodeAt`/`slice`、AST 树对象分配 | 标准复杂 JSON 载荷反复解析，节点计数与结构摘要断言 |
| 4 | `awfy-cd` | Macro | 航空 3D/2D 碰撞检测、红黑树插入查找、向量数学与中命对象 GC 回收 | `numAircrafts = 250` 帧模拟，精确碰撞对数断言 |
| 5 | `awfy-havlak` | Macro | 控制流图循环识别（Tarjan 强连通/并查集）、`Map`/`Set`/`Array` 重度组合 | 标准 CFG 图构造与循环分析，识别循环数精确断言 |
| 6 | `awfy-bounce` | Micro | 100 个球体 2D 盒内碰撞模拟、确定性整数随机、字段原地更新 | 50 步模拟，精确反弹次数 `bounceCount` 断言 |
| 7 | `awfy-list` | Micro | Boyer-Moore 链表构造（长 15/10/6）与递归 `tail` 遍历、指针追逐 | 单轮递归求值，结果链表长度 `== 10` 断言 |
| 8 | `awfy-mandelbrot` | Micro | 密集 `f64` 复平面迭代、位组装与条件跳转（零堆分配纯标量基线） | `size = 500`（或参数化 $N$），XOR 字节校验和精确断言 |
| 9 | `awfy-nbody` | Micro | 5 星体辛积分器、`Body` 对象 `f64` 字段密集读写、`Math.sqrt` 严格 IEEE-754 | `steps = 250000`，能量值在严格 IEEE-754 位/ULP 契约下断言 |
| 10 | `awfy-permute` | Micro | 高频递归排列生成与数组元素交换（专测调用栈压栈/退栈开销） | 6 元素全排列，`count == 8660` 精确断言 |
| 11 | `awfy-queens` | Micro | 八皇后回溯求解、布尔/整数一维数组多次读写与短路逻辑分支 | 10 次重复求解，解集合布尔真值断言 |
| 12 | `awfy-sieve` | Micro | 埃氏素数筛（容量 5000 数组反复清零与步进标记） | 素数计数 `== 669` 精确断言 |
| 13 | `awfy-storage` | Micro | 固定随机种子递归构造多叉数组树（专测年轻代 GC 分配器吞吐与停顿） | 深度 7 随机树，`count == 5461` 精确断言 |
| 14 | `awfy-towers` | Micro | 汉诺塔 13 层圆盘移动（链式圆盘节点入栈出栈 + 深度递归调用） | 移动步数 `== 8191` 精确断言 |

#### B. `CLBG` 经典数值与分代 GC 补充套件（3 项，与 AWFY 的 `NBody`/`Mandelbrot` 互补不重复）

| 序号 | 用例 ID | 核心考察维度 | 校验机制 |
| :---: | :--- | :--- | :--- |
| 15 | `clbg-spectral-norm` | 双层密集循环、`f64` 除法流水线与数组归约 | 特征值近似值精确格式化断言 |
| 16 | `clbg-fannkuch-redux` | 密集 `i32[]` 前缀翻转、高频不可预测分支 | `(checksum, maxFlips)` 双整数精确断言 |
| 17 | `clbg-binary-trees` | 长生命周期驻留树 + 多深度短命树并发淘汰（专测分代 GC 晋升与写屏障） | 各深度 check 值总和精确断言 |

#### C. `tsfg` 游戏计算与宿主互操作差异化套件（5 项）

| 序号 | 用例 ID | 核心考察维度 | 跨语言公平对照约定 |
| :---: | :--- | :--- | :--- |
| 18 | `game-ecs-boids` | 10,000 实体空间网格邻域力计算 + 速度位置积分（`@component` + SoA + `vcol_*`） | 同时对比：TS 惯用对象数组 AoS vs JS `Float32Array` 手写 SoA vs `tsfg` VM/AOT vs C++ SoA |
| 19 | `game-grid-astar` | $128 \times 128$ 障碍地图二叉堆 A* 寻路（游戏 AI 典型整数位运算与堆上浮下沉） | 同源 `.ts` / Lua / C++ 同一地图生成种子与最短路径代价断言 |
| 20 | `game-aabb-raycast` | 批量 2D 包围盒相交与射线步进（`@value` 扁平值结构 + `Span<f32>` 零 GC） | 度量值平面零分配相对 JS 对象分配的帧稳定性优势 |
| 21 | `game-packet-codec` | 网络帧快照小端/大端位打包编解码（紧凑 `Array<u8>` / `Span<u8>`） | 对比 JS `Uint8Array`/`DataView` vs `tsfg` vs C++，FNV-1a 32 位哈希断言 |
| 22 | `game-host-c-abi` | 每帧 50,000 次 `Host <-> Script` 双向调用与批量 UI 绘制命令缓冲读取 | 对比 `tsfg` C-ABI（VM & AOT 零封送）vs QuickJS C-API vs C++ 虚函数基线 |

### 2.4 同源 `.ts` 设计与统计严谨性规范

1. **同源 `.ts` + 薄兼容层（`tests/bench/shims/ts-compat.ts`）**：
   - 通用算法套件（`AWFY` 14 项、`CLBG` 3 项及 `game-grid-astar`/`game-packet-codec`）编写为严格合法的 `tsfg` `.ts` 源码；通过编译期注入 40 行无运行时副作用的 `ts-compat.ts`（定义 `type i32 = number; type f32 = number; type f64 = number;` 及 `toI32`、`toF32`、`wrapU32`、`mutSpan` 等内联映射），**同一份源码零改动编译为标准 JS/TS** 供 `tsc`、Node V8（JIT / `--jitless`）、Bun JSC 与 QuickJS 执行；LuaJIT 与 C++20 采用逐函数 1:1 语义镜像实现，并由编排器强制校验 **全语言返回 Checksum 100% 一致**。
2. **计时协议与统计置信度**：
   - 分离采集 **① 编译/加载预解码耗时 (`compileLoadMs`)**、**② 冷态首轮耗时 (`firstIterMs`)**、**③ 预热后稳态分布 (`medianMs`, `p95Ms`, `meanMs`, `ci95Ms`, `covPct`)**、**④ 峰值内存与 GC 计数 (`peakRssKb`, `gcAllocs`, `gcCollections`)**；
   - 每个被测进程内通过单调时钟（`CLOCK_MONOTONIC` / `std.Io.Timestamp` / `process.hrtime.bigint()`）包裹被测入口，动态传入命令行参数阻断编译期全常量折叠（Anti-DCE）；单次稳态采样窗口至少覆盖 $\ge 15$ 轮且累计有效时长 $\ge 200\text{ ms}$，进程外层独立重复 $\ge 3$ 次（正式出表 $\ge 5$ 次）。

---

## 3. `tsfg` 性能优化详细技术设计（Phase 2 & Phase 3）

### 3.1 Phase 2：Zig 解释器核心执行引擎提速（`runtime/vm/`）

遵循 [`docs/interpreter-execution-design.md`](../interpreter-execution-design.md) 的工程原则，所有优化均不引入运行时机器码生成或 LLVM 依赖，且对每个子项单独测量净收益：

1. **Zig Labeled `switch` 直接线程化分发 + 消除 `ReleaseSafe` 热循环冗余切片/枚举检查（解决 B1、B9）**：
   - 将双层 `while` + 中心 `switch` 重构为基于 Zig 0.16 **Labeled `switch`（`dispatch: switch (ip[0].op)` + 各 handler 尾部 `ip += 1; continue :dispatch ip[0].op;`）** 的直接线程化状态机；编译器在 x86_64 / aarch64 下为每个 handler 尾部生成独立的跳转表间接分支，激活 CPU 多点 BTB 预测。
   - **消除内层 `pc < blk_end` 每指令比较**：线性顺序指令直接 `ip += 1; continue :dispatch ip[0].op;`；仅在**块终结/跳转/回边/调用指令**（`br`、`cond_br`、`super_br_if_*`、`super_for_inc_lt_backedge`、`macro_branch_loop`、`call_*`、`ret`）处累加 `phys_ops += blk_cost` 并校验 `phys_ops > phys_limit`（超限时精确回退至 `execUnfusedFrom` 保持与未融合流逐指令相同的物理预算边界）。
   - **`ReleaseSafe` 零越界检查快路径**：依托 `verifier.zig` 在加载期已完成的 `pc` 范围、寄存器号 `< reg_count` 与 opcode 合法性静态证明（并在预解码流末尾追加 1 条哨兵 `.ret` 指令保底），热循环内使用多元素指针 `ip: [*]align(16) const PredecodedInst` 与全覆盖 `u8`（`0..255`）`switch`，在 **100% 保持 `ReleaseSafe` 编译选项**的前提下消除每条指令的切片边界检查与 `@enumFromInt` panic 检查。
2. **打通混合帧（General Frame）标量内联快路径 + 静态类型寄存器免写 `tags[]`（解决 B1、B2）**：
   - 利用 `FnCompiler` 已有的标量/引用分池寄存器分配（`regBankUsed`）与 `predecode.zig` 的 `may_hold_ref` 掩码：在预解码期生成 `static_reg_tags: []const ValTag` 及 `first_ref_reg` 分界点。
   - 对纯标量槽位（`!may_hold_ref.isSet(dst)` 且静态类型唯一确定），无论是 `PureScalar` 帧还是含对象/`Span` 的 `General` 帧：
     - **零 `refs[dst]` 写**（该槽位永不持有 GC 引用）；
     - **零热路径 `tags[dst]` 写**（预解码帧初始化或冷路径栈快照/跨通用 `TypedVal` 边界时按 `static_reg_tags[r]` O(1) 读取）；
     - `readF64Scalar` 对静态 `f64` 寄存器直接 `@bitCast(scalars[r])`，消除每次浮点运算的 `tags[r]` 分支。
   - 由此将 `execFusedGeneralFrom` 的标量算术/循环指令提升至与 `execFusedPureScalar` 完全一致的内联速度。
3. **`Fuel` 计量寄存器驻留与可选免 `Fuel` 模式（解决 B3）**：
   - 在解释器热循环栈帧局部变量中维护 `var fuel_rem: u64 = self.fuel;`；循环内 `OP_FUEL` 及融合回边仅执行单条寄存器级减法与零跳转（`if (fuel_rem == 0) ...; fuel_rem -= 1;`）。
   - 仅在发起子调用、触发 GC safepoint、异常/trap 或 `ret` 退栈时执行一次差值同步：
     $$
     \Delta = \text{fuel}_{\text{snapshot}} - \text{fuel}_{\text{rem}}, \quad \text{self.fuel} \leftarrow \text{fuel}_{\text{rem}}, \quad \text{self.fuel\_consumed} \mathrel{+}= \Delta
     $$
   - 在 `RequestLimits` 新增 `enable_fuel_metering: bool = true`（默认 `true` 保持现有全部沙箱契约不变；显式设为 `false` 时供受信宿主高吞吐模式与基准归因列 `tsfg-vm-nofuel` 使用）。
4. **显式非递归 `VmCallFrame` 调用栈 + 重叠寄存器窗口 + `FunctionCell` 快路径（解决 B4）**：
   - 新建 `runtime/vm/call-frames.zig`：在 `VmInstance` 中预分配连续 `call_frames: []VmCallFrame`（默认容量 128，按 `limits.call_depth` 边界保护）。
   - 同模块字节码直调（`call_direct` / 命中 IC 的 `call_method` / `call_vtable`）不再递归调用宿主 Zig 函数，而是在同一线程化分发循环内保存 `{ caller_func, return_ip, base_sp, dst_reg, borrow_mark }` 并直接切换 `(func, ip, scalars, refs, tags)`！
   - **重叠寄存器窗口（Zero-Copy Call Window）**：当调用方实参位于当前帧顶部连续区间 `[arg_base .. arg_base + argc)` 且无跨环境前置插入时，被调帧 `base_sp` 直接指向 `caller_base_sp + arg_base`，省去三平面 `@memcpy`（若局部槽位后续覆写参数槽，调用返回后调用方顶部临时实参槽原本即在 `rewindTempRegs` 中失效；对非临时局部直传场景由编译器标记或退回轻量单平面拷贝）。
   - **惰性跨层 Hook 物化**：在预解码期绑定本模块 `cell_idx`；调用时先 O(1) 检查对应槽位是否为原生补丁/AOT 层（`tier == .native`），**仅在真正跨入 Native 层时才物化 `[16]TypedVal`**，纯 VM 调用彻底绕过 `materializeTypedArgs`。
5. **真正生效的调用点内联缓存（Call-Site Field & Vtable Method IC，解决 B5）**：
   - 移除 `dispatch-objects.zig` 中 `field_get` / `field_set` 对 `_ = self.field_caches[cslot].lookup(...)` 与 `effectiveCodeVersion` 的无效哈希计算！
   - 对静态密封/单根偏移确定的类字段访问，预解码期按 `RawTypeEntry` 固化偏移与字段平面类别，直接走单指令偏移读写；对多态接口/继承虚方法（`call_vtable` / `call_method`），为每个函数分配紧凑的独立调用点 IC 数组（索引存入 `PredecodedInst.extra`），缓存 `{ expected_type_id, code_version_epoch, resolved_fn_idx }`，命中时单次 64 位整数比较直达显式帧压栈。

### 3.2 Phase 3：全标量数值数组拆箱、字节码窥孔/微内联与分代 GC 紧凑化

1. **全量紧凑数值数组 `ARRAY_PACKED_SCALAR` 与 `Span<Scalar>` 直访指令（解决 B6，VM + AOT 双收益）**：
   - 在 `runtime/core/array-ops.zig` 将 `ARRAY_FLAG_PACKED_U8` 扩展为紧凑元素布局编码（`elem_kind`：`u8/i8/bool` = 1 B、`i16/u16/f16` = 2 B、`i32/u32/f32` = 4 B、`i64/u64/f64` = 8 B，统一存储于 8 B 对齐的 `obj.bytes` 连续缓冲区，`obj.scalars.len == 0` 且 **`obj.edges.len == 0`**）。
   - 保持现有通用 `arrayGet` / `arraySet` / C-ABI 接口 100% 兼容（内部按 `elem_kind` 自动读写连续字节），同时在字节码预解码与 AOT 后端提供**无装箱标量直读写快路径**（4 B/8 B 直接对齐加载存入 `scalars[dst]` 或 LLVM SSA 寄存器，写操作零 GC 写屏障）。
2. **Core IR 字节码窥孔优化、默认静态宏融合与微叶函数内联（解决 B7）**：
   - 新建 `compiler/core-ir/unified/bytecode/bc-peephole-inline.{h,cpp}`（保持 `bc-builder.cpp <= 1,054` LOC 不膨胀）：
     - **AST/HIR 极小私有叶函数内联**：对满足「非 `export`、非 `@hot`/`@interpreted`、无闭包捕获环境分配、无 `try/finally`、语句/表达式节点数 $\le 16$ 且无递归」的同模块辅助函数（如 `readU32LE`、`writeU32LE`、`integrateStep`、`clamp`），在字节码下沉前执行卫生变量重命名内联；
     - **字节码发射后轻量 Peephole Pass**：折叠 `lt/le/gt/ge/strict_eq + bool_not + cond_br` 为单条比较条件跳转、复用基本块内重复标量常量寄存器、消除相邻写后即死的 `dst -> mov`；
     - **无 Profile 确定性宏指令默认下沉**：对不依赖动态类型猜测的确定性算术/循环宏指令（`macro_arith_i32`、`macro_branch_loop`），在常规 release 字节码编译时直接启用，无需手工运行两步 PGO。
3. **`GenGc` 模块拆解、单块变长对象头+载荷分配与年轻代 Bump-Pointer Nursery（解决 B8，VM + AOT 双收益）**：
   - **前置拆解（遵守 `<= 1,200` LOC）**：先将 `runtime/gen-gc.zig`（1,316 LOC）无行为变更拆分为 `runtime/gc/{nursery.zig,major-mark.zig,stackmap-roots.zig}` + `runtime/gen-gc.zig`。
   - **单块连续布局与字段去膨胀**：按 `RawTypeEntry` 区分 `scalar_count`（每标量槽 8 B 或带紧凑 1 B tag 数组，取代原 16 B 双 `u64`）与真实 `ref_edge_count`（纯数值类如 `Body`、`Vector3D`、`Circle` 的 `edges.len == 0`），并将对象头与尾随载荷合并为单次连续内存布局。
   - **Bump-Pointer 年轻代 Nursery**：为中小型年轻代对象（如总字节 $\le 4\text{ KiB}$）配置连续 2 MiB Arena Chunk 线性碰撞分配（`cursor += aligned_bytes`）；大对象或扩容缓冲区直入独立块列表。Minor GC 将存活对象紧凑复制至目标区或老年代单块对象后，O(1) 复位 Nursery 游标，同时完整保留现有移动 GC 地址重定位语义（通过既有 70+ 轮移动 GC 句柄/根压测）。

---

## 4. 治理边界、不变量与验收红线

1. **严格执行等价不变量（`Execution Equivalence`）**：
   - 任何 VM 分发、寄存器去 Tag、非递归调用栈、数组拆箱、字节码内联或 GC Nursery 改动，**必须**保证：
     - `runtime/` `zig build test`（全部存量 + 新增单测）100% 通过；
     - `tooling/tsfgc/` `zig build test` 100% 通过；
     - 340+ 项 `VM === AOT` 全量差分验收（整数、控制流、异常、Trap 行列号与栈回溯、Fuel 边界、IEEE-754 严格非 FMA 浮点按位一致）**0 差异**。
2. **ECP 与构建身份隔离红线**：
   - 跨语言 Benchmark 源码、垫片与编排脚本统一置于 `tests/bench/`，运行缓存与报告输出至未跟踪的 `out/bench/`（或工作区 `.scratch/bench/`），**不列入 `eng/build-inputs.json`**，确保产品发布包 `Build Identity` 与 `Reproducibility Set` 零变更、零第三方基准脚本打入 SDK。
   - 本专项 Phase 1–Phase 3 保持 `.tbc` `TSFGR05B` v3 磁盘格式向后兼容、不修改 `contracts/**` schema 或 `docs/r00-engineering-charter.md` 的公开 `Build Profile` 定义，全程符合 `ECP: none`；若后续决定将新增内部类型化数组快路径升级为磁盘新版本 opcode 或新增正式构建 profile，须按章程先行提交并获批独立 ECP。
3. **代码质量与仓库策略门禁**：
   - 所有新增与修改的生产源文件严格 `<= 1,200` LOC（目标 `<= 1,000` LOC）；
   - 所有受 Git 跟踪文件满足 UTF-8 无 BOM、LF 换行、首行 SPDX `MIT` 标头、ASCII 小写 kebab-case 路径，且不含任何本机绝对路径；每次提交前通过 `tests/r00/workspace-policy-cli.test.mjs`、`tests/r00/ecp-gate.test.mjs` 与 `tests/r00/contract-compatibility-cli.test.mjs`。
