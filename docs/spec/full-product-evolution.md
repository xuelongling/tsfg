<!-- SPDX-License-Identifier: MIT -->

# tsfg 全栈产品演进与认证收口实施方案规格（E1–E10）

状态：ready-for-implementation（v1.0 — 全量覆盖值平面语言扩展、双后端极限性能、ECS/GPU v2、DX 工具链/10 万实体实战标杆与 R13 认证收口）
日期：2026-12-09
涉及仓库：`tcfg`（自研主产品仓，分支 `dev`，基线 `19da2bbb7f`）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，分支 `dev`，基线 `d8b44ab1cf`）
关联基线：[`docs/tsfg-architecture.md`](../tsfg-architecture.md)、[`docs/r01-language-contract.md`](../r01-language-contract.md)、[`docs/tsfg-roadmap.md`](../tsfg-roadmap.md)、[`docs/interpreter-execution-design.md`](../interpreter-execution-design.md)、[`docs/spec/jai-inspired-enhancements.md`](jai-inspired-enhancements.md)
专项台账：[`docs/plans/active/2026-12-full-product-evolution/plan.md`](../plans/active/2026-12-full-product-evolution/plan.md)

---

## 1. 背景、总体目标与架构不变量

### 1.1 专项目标概述

在 W0–W6 核心链路、2026-12 代码分层治理与 Jai `S1`–`S5` 工程增强全部验收归档的基础上，本专项将 `tsfg` 推进至兼具商业游戏生产力、极限双后端执行性能、高阶 ECS/GPU 数据导向计算、完整 IDE/CLI 开发者体验与跨平台发布级质量的产品形态，共划分为 **4 个实施阶段、10 个正交工程切片（`E1`–`E10`）**：

1. **Phase 1 — 语言值平面打通与 VM/AOT 执行性能跃迁（`E1`–`E4`）**：
   - `E1`：将 `S1` 已落地的运行时纪元保护线性暂存区（`ValueArena` / `ScratchSpan`）上浮至 TypeScript 语言层（`withScratch`、`ScratchArena`、`ScratchSpan<T>`、`ReadScratchSpan<T>`），由前端 `borrow` 防逃逸分析与运行期纪元校验双重守卫，且在 `@no_alloc` / `@no_gc` / `@system` 中零堆分配放行。
   - `E2`：新增固定布局值平面 SIMD 游戏数学原语（`Vec2f`、`Vec3f`、`Vec4f`、`Quatf`、`Mat4f`）及基于 `ReadSpan<u8>` / `Span<u8>` / `ScratchSpan<u8>` 的显式端序零分配二进制编解码器（`ByteReader` / `ByteWriter`）。
   - `E3`：为 AOT 后端引入基于静态读写证明的 LLVM `noalias` 标注、任意非负有界起点的区间边界消除、严格 IEEE-754 约束下的循环优化与向量化 Pass 管线，以及纯值计算 `@system` 内核的 `x86-64-v2` 基线 + `AVX2`（禁隐式 FMA）运行时 CPUID 多版本分派。
   - `E4`：在不改动磁盘 `.tbc` 契约的前提下，为 Zig 解释器落地加载期不可变预解码紧凑指令流与高频短序列超级指令（Superinstructions），并建设 `tsfgc bench` 标准化性能与内存水位基准套件。
2. **Phase 2 — ECS 表达力升级与 GPU Compute v2（`E5`–`E6`）**：
   - `E5`：扩展 ECS 查询拓扑与脏版本过滤器（`With<T>`、`Without<T>`、`Changed<T>` 每列单调 `change_tick`）以及多线程 Worker 无锁分段、波次屏障处按确定性全序归并提交的延迟结构变更 `CommandBuffer`。
   - `E6`：升级 `@gpu_kernel` 至 2D/3D 工作组维度、工作组共享内存（`WorkgroupShared<T>` + `gpuWorkgroupBarrier()`）、32 位整型确定性原子操作（`gpuAtomicAdd` 等 9 个算子），打通 `DynamicEcsWorld` SoA 列缓冲与多 Pass Vulkan Compute Pipeline 的批量同步桥接。
3. **Phase 3 — 开发者工具链完整化与 10 万实体标杆实战 Showcase（`E7`–`E8`）**：
   - `E7`：新增 `tsfgc init` 标准项目脚手架与 `tsfgc trace` 统一 Perfetto / Chrome Tracing 火焰图导出；将 `tooling/vscode-tsfg/` 升级为具备持久双向 LSP 生命周期、函数效果 CodeLens、热更五段耗时实时状态栏、`.tbc`/`.tmeta` 反汇编检视与 `.tmeta` 可视化实时调参面板的完整扩展。
   - `E8`：交付 `examples/flagship-swarm-sim/` 10 万实体端到端群落物理与弹幕仿真实战工程（TypeScript 多模块核心 + C 原生宿主驱动 + 确定性帧哈希校验器），同场串联验证全部语言、ECS、零 GC 热路径、三阶段原生热更、双层列实时热调与 Vulkan GPU 加速能力。
4. **Phase 4 — R13 系统加固、对抗性 Fuzz 与跨平台发布认证闭环（`E9`–`E10`）**：
   - `E9`：消除 `tests/r00/windows-check.test.mjs` 对宿主机 `pwsh.exe` 的环境耦合（兼容 Windows PowerShell 5.1 与 PowerShell 7），落地固定种子可重放的对抗性 Fuzz 与并发长稳压力套件（损坏 `.tbc` 变异、预解码 VM===AOT 随机差分约简、高频热更 × 移动 GC × ECS 取消/OOM 压力）。
   - `E10`：对齐 Linux x64 与 Windows x64 双平台独立 SDK 打包清单，增强 `release-audit.mjs` 的 PE32+/ELF64 二进制依赖闭包与 ISA 指令集静态反汇编审计，刷新全套用户 SDK 手册与 R13 运行手册并归档专项。

### 1.2 架构红线与治理不变量（强制）

1. **双仓物理隔离与只读上游保护**：
   - `tcfg` 与 `typescript` 各自独立分支、独立工作树、独立提交并及时同步至各自 `origin/dev`；`llvm-project` 保持 100% 只读零修改。
   - `contracts/registry.json` 中 9 个注册契约族（26 个文件）的 Schema、`semver` 与 `schemaHash` 保持零破坏改动（`ECP: none`）。磁盘 `.tbc` 保持 `0.12.0` 编码，VM 预解码与超级指令仅存在于加载后运行时内存结构。
2. **单文件行数硬上限与强制子模块拆分纪律**：
   - `tcfg` 所有生产文件严格 `<= 1,200` LOC、测试文件 `<= 1,500` LOC；`typescript` 所有 `.go` 生产与测试文件严格 `<= 1,500` LOC。
   - 鉴于 `bc-lower-expr.cpp`（~1,150 LOC）、`live-reload-session.mjs`（1,189 LOC）、`unified-verify.cpp`（1,183 LOC）、`aot-expr-ops.cpp`（~1,140 LOC）、`expr_call.go`（~1,380 LOC）、`borrow/model.go`（~1,410 LOC）已逼近上限，本专项所有新增特性必须落入下表规定的**独立内聚新模块**，严禁向高水位文件堆积实现逻辑。
3. **双内存平面隔离与 `VM === AOT` 铁律**：
   - 值平面（`ValueArena`、`ScratchSpan`、`Vec2f..Mat4f`、`@component` SoA 列）严禁混入 `GenGc` `*GcObject` 指针或伪装为 `TAG_SPAN`；引用平面对象严禁向宿主或值平面暴露裸指针。
   - 任何 AOT 向量化、边界消除与 VM 超级指令融合必须 100% 保持整数回绕、严格 IEEE-754 单步舍入（禁用隐式 FMA 与重结合）、`Semantic Fuel` 计费点、调用深度上限及首个 `Trap Code` 与未优化基线逐位一致。
4. **双端 Prelude AST 等价与构建输入集同步**：
   - `typescript/tsc/internal/tsfg/prelude/prelude.go` 与 `tcfg/compiler/stdlib/tsfg-prelude.{d.ts,mjs}` 的每次声明变更必须双仓同步并通过 `tests/devtools/module-graph-and-prelude-parity.test.mjs`。
   - `tcfg` 每新增一个生产源码文件，必须在同一提交内同步登记至 `eng/build-inputs.json`、`eng/build-windows-sdk.mjs`、`eng/build-linux-sdk.mjs`（C++ 文件同步 `compiler/core-ir/{CMakeLists.txt,sources.json}`；Zig 文件同步 `runtime/build.zig`）。

---

## 2. 切片拓扑、依赖图与精确模块归属

```mermaid
flowchart TD
    P0["Phase 0: Vibecoding 立项与规格锁定"]
    E1F["E1-FE + E2-FE: ScratchSpan / Vec2f..Mat4f / ByteCodec 前端与借用规则"]
    E1T["E1-TCFG: ScratchSpan 双后端降级与纪元守卫联动"]
    E2T["E2-TCFG: Vec2f..Mat4f 与 ByteReader/ByteWriter 双后端共享原语"]
    E3["E3: AOT noalias / 循环向量化管线 / x86-64-v2+AVX2 多版本分派"]
    E4["E4: Zig VM 加载期预解码 / 超级指令融合 / tsfgc bench"]
    E5F["E5-FE + E6-FE: ECS With/Without/Changed + CommandBuffer + GPU v2 前端"]
    E5T["E5-TCFG: ECS 过滤器 / change_tick / 并行确定性 CommandBuffer"]
    E6T["E6-TCFG: SPIR-V 3D/Shared/Atomics 与 ECS-Vulkan 桥接管线"]
    E7["E7: tsfgc init/trace 与 VS Code 扩展完整产品化"]
    E8["E8: 10 万实体端到端实战仿真标杆项目 flagship-swarm-sim"]
    E9["E9: PowerShell 5.1 门禁兼容与对抗性 Fuzz / 长稳压力套件"]
    E10["E10: Linux/Windows 双 SDK 对齐、二进制 ISA/闭包审计与完结归档"]

    P0 --> E1F
    P0 --> E3
    P0 --> E4
    P0 --> E9
    E1F --> E1T
    E1F --> E2T
    E1T --> E5F
    E2T --> E3
    E2T --> E5F
    E5F --> E5T
    E5F --> E6T
    E3 --> E8
    E4 --> E7
    E5T --> E8
    E6T --> E8
    E7 --> E8
    E8 --> E10
    E9 --> E10
```

| 切片 | 阶段 | 切片名称 | 精确新增/修改模块边界（严控单文件 LOC） | 前置依赖 |
| :--- | :--- | :--- | :--- | :--- |
| `E1` | Phase 1 | 语言层纪元暂存区（`withScratch` / `ScratchSpan<T>`） | **`typescript`**：`internal/tsfg/prelude/prelude.go`、`internal/tsfg/borrow/scratch_escape.go`（新建）、`internal/tsfg/hir/vec_scratch_calls.go`（新建）<br>**`tcfg`**：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`compiler/core-ir/unified/verify-scratch-vec.cpp`（新建）、`compiler/core-ir/unified/bytecode/bc-lower-vec-scratch.cpp`（新建）、`compiler/core-ir/unified/aot/aot-vec-scratch.cpp`（新建）、`runtime/vm/dispatch-scratch-vec.zig`（新建）、`tests/{core-ir,vm,aot,diff}/` | Phase 0 |
| `E2` | Phase 1 | 值平面 SIMD 数学库与显式端序二进制编解码 | **`typescript`**：`internal/tsfg/prelude/prelude.go`、`internal/tsfg/compat/builtins_vec_binary.go`（新建）、`internal/tsfg/hir/vec_scratch_calls.go`<br>**`tcfg`**：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`runtime/core/{vec-math,binary-codec}.zig`（新建）、`runtime/c-abi/vec-binary-abi.zig`（新建）、`include/tsfg_runtime.h`、`compiler/core-ir/unified/{bytecode/bc-lower-vec-scratch.cpp,aot/aot-vec-scratch.cpp}`、`tests/diff/` | Phase 0 |
| `E3` | Phase 1 | AOT 别名证明、严格循环向量化与 `AVX2` 多版本分派 | **仅 `tcfg`**：`compiler/core-ir/unified/aot/{aot-loop-simd.h,aot-loop-simd.cpp,aot-bounds-elision.cpp,aot-llvm-emit.cpp}`、`runtime/tsfg-platform.zig`、`runtime/ecs/isa-dispatch.zig`（新建）、`tests/{aot,diff,ecs}/` | Phase 0（与 `E2` 联调向量核） |
| `E4` | Phase 1 | Zig VM 预解码、超级指令融合与 `tsfgc bench` | **仅 `tcfg`**：`runtime/vm/{predecode.zig,superinstructions.zig}`（新建）、`runtime/vm/interpreter.zig`、`tooling/cli/{args.mjs,commands.mjs,cmd-bench.mjs}`（新建）、`tests/{vm,diff,devtools}/` | Phase 0 |
| `E5` | Phase 2 | ECS `With/Without/Changed` 过滤与并行确定性 `CommandBuffer` | **`typescript`**：`internal/tsfg/prelude/prelude.go`、`internal/tsfg/hir/ecs_gpu_v2.go`（新建）<br>**`tcfg`**：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`compiler/ecs-query-compiler.mjs`、`runtime/ecs/{query-filters.zig,command-buffer.zig}`（新建）、`runtime/ecs/{archetype-storage.zig,query-engine.zig}`、`tests/ecs/` | `E1`、`E2` |
| `E6` | Phase 2 | GPU Compute v2（3D/Shared/Atomics）与 ECS↔Vulkan 桥接 | **`typescript`**：`internal/tsfg/prelude/prelude.go`、`internal/tsfg/hir/ecs_gpu_v2.go`<br>**`tcfg`**：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`compiler/gpu-kernel-compiler.mjs`、`compiler/core-ir/unified/spirv/spirv-shared-atomics.{h,cpp}`（新建）、`compiler/core-ir/unified-spirv.cpp`、`runtime/gpu/{shared-atomics.zig,ecs-gpu-bridge.zig}`（新建）、`tests/gpu/` | `E1`、`E2` |
| `E7` | Phase 3 | `tsfgc init / trace` 与 VS Code 扩展完整产品化 | **仅 `tcfg`**：`tooling/cli/cmd-init-trace.mjs`（新建）、`tooling/cli/{args.mjs,commands.mjs}`、`runtime/tsfg-profiler.zig`、`tooling/vscode-tsfg/{package.json,extension.js,lsp-client.js,status-telemetry.js,disasm-tweak-panel.js,syntaxes/tsfg.tmLanguage.json}`、`tests/devtools/` | `E4` |
| `E8` | Phase 3 | 10 万实体实战仿真标杆工程 `flagship-swarm-sim` | **仅 `tcfg`**：`examples/flagship-swarm-sim/{tsfg.project.json,tsconfig.json,README.md,src/*.ts,host/host_main.c,tweaks/live.tweak.json}`、`tests/acceptance/flagship-swarm-sim.test.mjs` | `E1`–`E7` |
| `E9` | Phase 4 | PowerShell 门禁兼容与对抗性 Fuzz / 长稳压力套件 | **仅 `tcfg`**：`tests/r00/windows-check.test.mjs`、`tooling/fuzz/adversarial-runner.mjs`（新建）、`tests/release/r13-adversarial-fuzz.test.mjs`（新建） | Phase 0（最终联调含 `E4`/`E5`） |
| `E10` | Phase 4 | 双平台 SDK 对齐、二进制 ISA/闭包审计、文档刷新与归档 | **仅 `tcfg`**：`eng/{build-windows-sdk.mjs,build-linux-sdk.mjs,build-inputs.json}`、`tooling/release/release-audit.mjs`、`docs/sdk/*.md`、`docs/r13-release-and-rollback-runbook.md`、`{compiler,runtime,tooling}/README.md` | `E1`–`E9` |

---

## 3. 分切片关键技术契约与验收标准

### 3.1 `E1`：TypeScript 语言层纪元暂存区（`withScratch` / `ScratchSpan<T>`）

1. **语言表面与类型约束**：
   - 标准前奏声明 `ReadScratchSpan<T>`、`ScratchSpan<T>`、`ScratchArena`（含 `allocSpan<T>(length: u32): ScratchSpan<T>` 与 `allocReadSpan<T>(source: ReadSpan<T> | readonly T[]): ReadScratchSpan<T>`）及作用域入口 `withScratch<R>(body: (arena: ScratchArena) => R): R`。
   - `T` 仅允许定宽数值标量（`i8..u64`、`isize`/`usize`、`f16`/`f32`/`f64`/`bool`）；传入 `string`、普通 `class`、闭包、数组、`Map`/`Set` 等受管引用类型时前端直接报 `r01-scratch-managed-elem`。
2. **编译期防逃逸与零分配效果判定**：
   - `borrow/scratch_escape.go` 强制验证：`arena` 形参及由其分配的任何 `ScratchSpan` / `ReadScratchSpan` 严禁作为 `withScratch` 回调返回值、严禁赋值给外层词法变量或模块全局槽、严禁存入对象字段或数组元素、严禁被逃逸闭包捕获；违者报 `r03-scratch-escape`。
   - `hir/effect_guards.go` 将 `withScratch`、`arena.allocSpan`、`ScratchSpan` 下标读写标记为零 `heap_alloc`、零 `gc_touch`、零 `host_io`，在 `@no_alloc`、`@no_gc` 与 `@system` 函数内完全合法。
3. **双后端异常安全回卷与运行期纵深防御**：
   - 进入 `withScratch` 时调用 `ValueArena.mark()`，无论正常返回还是受管异常展开（`throw`）均在作用域出口必定执行 `rewindToMark(mark)`；在 `@system` 并行 Chunk 任务内自动绑定当前 Worker 线程的独立 `ValueArena`，零锁竞争。
   - 正反例验收：嵌套 `withScratch` 在 `@no_alloc @no_gc` 函数中循环 10,000 次 `GenGc` 分配增量为 `0` 且 `VM === AOT`；容量溢出稳定触发 `r01-t-oom`（`TSFG_TRAP_OOM`），越界触发 `r01-t-bounds`，任何逃逸代码在编译期与 LSP 被 `r03-scratch-escape` 拦截。

### 3.2 `E2`：值平面 SIMD 游戏数学原语与显式端序二进制编解码

1. **定宽值平面向量与矩阵（`Vec2f`、`Vec3f`、`Vec4f`、`Quatf`、`Mat4f`）**：
   - 均为不可变按值语义类型（零 GC 分配、允许放入 `@value` / `@component` 字段与 `@no_alloc` / `@no_gc` 热路径），内存对齐与 C/Zig/SPIR-V 标准布局严格一致（`Vec2f`: 8B、`Vec3f`: 12B/16B ABI 明确规范、`Vec4f`/`Quatf`: 16B 16-byte aligned、`Mat4f`: 64B 列主序 16-byte aligned）。
   - 提供纯函数构造与运算集：`vec2f/vec3f/vec4f/quatfIdentity/quatfFromAxisAngle/mat4fIdentity/mat4fPerspective/mat4fTRS`、`vecAdd/Sub/Mul/Scale/Dot/Cross/Length/LengthSq/Normalize/Lerp/Clamp`、`quatMul/Slerp/RotateVec3`、`mat4Mul/Transpose/TransformVec4`。
   - 严格浮点契约：`dot` 与矩阵乘法显式固定归约加括号顺序 `((x0*y0) + (x1*y1)) + ((x2*y2) + (x3*y3))` 且禁用隐式 FMA，确保 Zig VM、LLVM AOT（`x86-64-v2` 与 `AVX2`）及 CPU Oracle 对包括次正规数、`-0.0`、`NaN` 在内的全部输入按位一致。
2. **显式端序零分配二进制视图（`ByteReader` / `ByteWriter`）**：
   - 由 `byteReader(view: ReadSpan<u8> | ReadScratchSpan<u8>)` 与 `byteWriter(view: Span<u8> | ScratchSpan<u8>)` 构造的栈上值平面游标（同样受非逃逸借用生命周期约束），提供 `offset`、`remaining`、`seek` 及全套显式端序读写方法（`readU8`/`I8`、`readU16LE`/`BE`、`readI32LE`/`BE`、`readU32LE`/`BE`、`readI64LE`/`BE`、`readU64LE`/`BE`、`readF32LE`/`BE`、`readF64LE`/`BE` 与对应 `write*`）。
   - 剩余字节不足时确定性触发 `r01-t-bounds` 且游标与缓冲不发生部分脏写；全程 `0` 堆分配。

### 3.3 `E3`：AOT 别名证明、循环向量化管线与 `AVX2` 多版本分派

1. **静态不重叠别名元数据与广义区间边界消除**：
   - 对已通过前端读写冲突检查的 `@system` SoA 列指针参数及独占 `Span<T>` / `ScratchSpan<T>` 发射 LLVM `noalias` 参数/作用域元数据。
   - 将 `aot-bounds-elision.cpp` 扩展至支持任意非负有界初值 `initExpr`（预头验证 `0 <= init && bound <= view.length`）与循环不变量偏移 `view[i]`（覆盖 `Span`、`ReadSpan`、`ScratchSpan`、`ReadScratchSpan` 与 `@system` 列切片）。
2. **严格浮点保护下的 LLVM 循环优化与双 ISA 多版本生成**：
   - 在 `-O2` 下启用完整标量+循环+向量化优化管线（含 `LICM`、`LoopRotate`、`IndVarSimplify`、`LoopVectorize`、`SLPVectorizer`），全函数保留 `strictfp` / `FPOpFusion::Strict` 且无 `fast` 标志。
   - 对纯标量/向量 `@system` SoA 内核同时发射 `<sym>_v2`（`x86-64-v2`）与 `<sym>_avx2`（`+avx2,-fma`）两套机器码入口；`runtime/ecs/isa-dispatch.zig` 在启动期检测 CPUID `AVX2` 与 OS `XGETBV` YMM 状态自动择优绑定，支持 `TSFG_FORCE_ISA=x86-64-v2` 强制基线回退以供双后端/双 ISA 同机差分校验。

### 3.4 `E4`：Zig VM 加载期预解码、超级指令融合与 `tsfgc bench`

1. **预解码不可变执行流与安全融合**：
   - `VerifiedModule` 验证通过后一次性生成 8/16 字节对齐的紧凑 `PredecodedInst` 数组，将源映射行号与诊断偏移剥离至冷旁表。
   - 内部融合不少于 6 类高频热点短序列（如 `local_add_i32`、`local_cmp_jmp_lt`、`for_inc_lt_backedge`、`span_get_unchecked_local`、`field_get_ic_add_f32`），满足：
     - 分支目标落入原序列中间位置时自动禁止跨标号融合；
     - 每次循环回边与函数调用扣除与未融合指令完全相等的 `Semantic Fuel`；
     - 挂载 `DebugHook`（DAP 单步/断点调试）时自动无缝切回未融合指令视图，断点命中行号与栈帧变量零偏差。
2. **`tsfgc bench` 标准化基准命令**：
   - 支持 `tsfgc bench [suite|dir] [--json] [--report <file>]`，内置标量密集循环、对象/闭包多态调用、`ScratchSpan` 零 GC 批处理、ECS 10 万行 SoA 积分与二进制编解码 5 组标准基准，自动对账 `VM === AOT(v2) === AOT(avx2)` 结果摘要并输出吞吐加速比、预解码展开内存与 GC 分配次数。

### 3.5 `E5`：ECS 查询过滤器（`With`/`Without`/`Changed`）与确定性 `CommandBuffer`

1. **拓扑与脏版本过滤**：
   - `Query<[Read<Pos>, Write<Vel>, With<Alive>, Without<Dead>, Changed<Config>]>`：`With<T>` 与 `Without<T>` 仅参与 Archetype 位掩码筛选，不产生解构元组列绑定，不引入读写冲突边；`Changed<T>` 比对 `DynamicColumn.last_changed_tick > system_last_run_tick` 在 Chunk 入口 O(1) 过滤，且在 `Write<T>` 系统或 S3 `.tmeta` 热调事务修改列时自动推进 `world.nextTick()`。
2. **并行确定性 `CommandBuffer`**：
   - `@system` 函数可选声明第二个系统上下文参数 `cmds: CommandBuffer`，支持在多线程 Worker 内部无锁记录 `cmds.spawn(components)`、`cmds.despawn(entity)`、`cmds.addComponent(entity, comp)`、`cmds.removeComponent<T>(entity)`。
   - 当前调度 Wave 全部并行任务完成后，主调度器按确定性复合键 `(system_index, chunk_id, row_index, local_seq)` 排序重放结构变更并刷新 Archetype 迁移；正例断言 1 线程与 8 线程运行 100 帧后的全部实体 `Handle` 代际与组件字节 SHA-256 100% 相同；负例断言对已失效 `Handle` 重复操作按确定性规则安全忽略或诊断。

### 3.6 `E6`：GPU Compute v2 与 ECS↔Vulkan 零胶水管线

1. **3D 工作组、共享内存与整型原子**：
   - `@gpu_kernel({ workgroupSize: [x, y, z] })`（校验 `x * y * z <= 1024` 且各维 `>= 1`），开放 `gpuLocalInvocationIdX/Y/Z()`、`gpuWorkgroupIdX/Y/Z()`、`gpuLocalInvocationIndex()`。
   - `declareWorkgroupShared<T>(count)`（`T` 限 32 位定宽标量或固定布局 `@value` 结构体）：静态汇总单 Kernel 全部共享内存字节数，超过 `16,384` 字节静态拒绝 `r11-gpu-shared-limit`；`gpuWorkgroupBarrier()` 发射 SPIR-V `OpControlBarrier(Workgroup, Workgroup, AcquireRelease | WorkgroupMemory)`。
   - 9 个 32 位整型原子内置函数（`gpuAtomicAdd/Sub/Min/Max/And/Or/Xor/Exchange/CompareExchange`）发射对应 SPIR-V `OpAtomic*` 指令；对 `f32`/`f64`/`bool` 调用原子操作静态报 `r11-gpu-atomic-type`。
2. **ECS↔GPU 多 Pass 计算桥接**：
   - `runtime/gpu/ecs-gpu-bridge.zig` 提供将指定 Archetype SoA 字段列直接映射上传至设备 `StorageBuffer`、按声明顺序执行多 Pass Compute Dispatch（含显式 `VkBufferMemoryBarrier` 同步）并回写同步双层列（SoA `field_buffers` + AoS 紧凑列 + `change_tick`）的完整事务，设备丢失或 OOM 时保证宿主 ECS 原数据零损毁回滚。

### 3.7 `E7`：`tsfgc init / trace` 与 VS Code 扩展完整产品化

1. **CLI 生产力闭环**：
   - `tsfgc init <dir> [--template minimal|ecs-game|c-host]`：一键生成立即可构建、运行、热更与 VS Code F5 调试的完整工程目录，拒绝非空冲突目录（除非显式 `--force`）。
   - `tsfgc trace <entry.ts> [--tier vm|aot] --out <trace.json>`：输出标准 Chrome Trace Event Format JSON（含 `ph: "X"` 完整时间跨度事件，覆盖编译五阶段、函数执行、GC Young/Old 周期、ECS 并行 Worker 任务与 GPU Kernel 提交耗时）。
2. **VS Code 扩展（`tooling/vscode-tsfg/`）**：
   - 实现标准 JSON-RPC Content-Length 帧协议持久 `LspClient`（支持 `initialize`、`didOpen`、`didChange`、`didSave`、`hover`、`definition`、`completion`、`codeLens` 与实时 `publishDiagnostics` 渲染），展示每个函数的推导效果与热更兼容性 CodeLens。
   - 集成热更状态栏（显示 `tsfg: Watching (VM/AOT) | Patch: 14ms`）、一键打开 `.tbc` / `.tmeta` 反汇编虚拟只读视图命令（`tsfg.inspectBytecode` / `tsfg.inspectTmeta`）与 `.tweak.json` 参数滑块实时推送面板。

### 3.8 `E8`：10 万实体实战仿真标杆工程（`examples/flagship-swarm-sim/`）

- 工程规模与特性覆盖：不少于 5 个模块化 `.ts` 源文件 + 1 个原生 C 宿主 `host/host_main.c`，在 100,000 个移动实体 + 动态弹体规模下完整跑通：
  1. `Vec2f` 物理积分与转向避障（`@system @no_alloc @no_gc`）；
  2. `withScratch` + `ScratchSpan<u32>` 构建帧内空间哈希计数桶（全程 `0` GC 分配）；
  3. `Query<[Read<Pos>, Write<Vel>, With<BoidTag>, Without<SleepingTag>, Changed<FlockParams>]>` 多波次并行 Work-Stealing 执行 + `CommandBuffer` 确定性生命周期更新；
  4. 运行中热替换群落行为函数（`native -> bytecode -> native` 三阶段不掉帧）与通过 `.tweak.json` 动态调整引力权重立即生效；
  5. 支持 `--gpu` 切换至使用 `WorkgroupShared` 分块归约的 `@gpu_kernel` Vulkan 计算路径，并提供 `--verify-determinism --frames 120` 输出固定帧状态摘要供自动化验收门禁断言。

### 3.9 `E9` & `E10`：R13 对抗性 Fuzz、环境收口与双平台 SDK 发布认证

1. **PowerShell 门禁自洽**：`tests/r00/windows-check.test.mjs` 优先探测 `pwsh.exe`，未安装时平滑使用宿主机 `powershell.exe -NoProfile -ExecutionPolicy Bypass` 执行等价语法与脚本验证，实现本机 R00 测试套件 `0 skip / 100% pass`。
2. **对抗性 Fuzz 与长稳压力（`r13-adversarial-fuzz.test.mjs`）**：
   - 固定种子（支持 `TSFG_FUZZ_SEED` 与迭代预算配置）覆盖：200 轮 `.tbc` 头部/指令流/异常表/常量池随机位翻转（断言 `verifier.zig` 100% 返回结构化错误且 0 崩溃/0 内存泄漏）；100 轮含 `ScratchSpan`/`Vec`/`Span` 循环的随机生成程序在预解码融合 VM 与 `-O2` AOT 双后端逐位对账（失败自动调用 `reducer.mjs` 最小化）；高频并发热更 + 强制每 16 次分配触发移动 GC + Worker 取消信号混合压力测试。
3. **双平台 SDK 与二进制 ISA/闭包机器审计**：
   - `eng/build-windows-sdk.mjs` 与 `eng/build-linux-sdk.mjs` 完整纳入新增头文件、标准库、工具链、VS Code 扩展包与 `examples/flagship-swarm-sim/`。
   - `tooling/release/release-audit.mjs` 增加：发布运行时二进制零编译器符号依赖核验、基线入口严格遵守 `x86-64-v2`（无意外 AVX/AVX-512 指令混入基线代码段）及多版本 `_avx2` 入口零隐式 FMA 指令审计、双目录 RF-01 逐字节重现、SPDX 2.3 SBOM 与 Ed25519 制品签名验签。
