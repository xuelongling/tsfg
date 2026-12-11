<!-- SPDX-License-Identifier: MIT -->

# Jai 工程特性吸收与安全增强实施方案规格（S1–S5）

状态：ready-for-implementation（v1.2 — 已对齐 2026-12 代码重构治理后架构、深模块拆分与 Vibecoding 规约）
日期：2026-12-09
涉及仓库：`tcfg`（自研主产品仓，含 `compiler/core-ir/` C++ MLIR 后端、模块化 Zig `runtime/`、深模块 `tooling/` 与契约测试）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，`tsc/internal/tsfg/` 无环分层 DAG）
关联基线：[`docs/tsfg-architecture.md`](../tsfg-architecture.md)、[`docs/r01-language-contract.md`](../r01-language-contract.md)、[`docs/tsfg-roadmap.md`](../tsfg-roadmap.md)、[`docs/plans/README.md`](../plans/README.md)
代码地图：[`compiler/README.md`](../../compiler/README.md)、[`runtime/README.md`](../../runtime/README.md)、[`tooling/README.md`](../../tooling/README.md)、`../typescript/tsc/internal/tsfg/README.md`

---

## 1. 背景、设计目标与架构护栏

### 1.1 目标概述

本方案将 Jonathan Blow 的 Jai 语言在 25 万行商业游戏项目（*Order of the Sinking Star*）中验证成熟的五项高价值工程机制，转化为符合 `tsfg` 静态语义、双平面内存模型与双后端（Zig 寄存器字节码 VM + MLIR/LLVM AOT）一致性契约的可执行开发切片，同时将 Jai 在大规模工程中暴露的四项设计缺陷固化为静态编译与运行期护栏：

1. **S1 — 受纪元保护的值平面帧级/批次级线性暂存区（Epoch-Guarded Value-Plane Scratch Arena）**：在 `runtime/core/values.zig` 的 `ValueArena`、`runtime/c-abi/engine.zig` 宿主边界与 `runtime/ecs/work-stealing-pool.zig` Worker 线程中引入 `O(1)` 水位线 `mark / rewind / reset`、独立于用户载荷字节的 `ScratchSlotMeta` 槽表及按值传递的 `TsfgScratchSpan` 纪元句柄，彻底隔离引用平面 `GenGc` `*GcObject` 指针，消除高频短命缓冲对分代 GC 的压力并杜绝跨帧悬垂踩内存。
2. **S2 — 面向业务热路径的静态调用图效果门禁（Static Call-Graph Effect Guards）**：将内核级静态效果分析扩展至普通业务函数，双仓同步新增 `@no_alloc`、`@no_gc`、`@no_host_io` 编译期标记及 `tsfg.project.json` 入口效果策略，完整覆盖隐式闭包环境提升、`Map`/`Set` 迭代器快照分配等隐藏分配源，在 `tsfg-frontend`、`tsfgc` 与 `tsfg-lsp` 中输出违规调用链诊断。
3. **S3 — 基于 `.tmeta` 的双层列零胶水实时参数热调与发行期反射分级裁剪（Live Tweak & Reflection Stripping）**：在 `tsfg-runtime --serve` 与 `runtime/ecs/archetype-storage.zig` 的 `DynamicEcsWorld` 双层存储（16 字节对齐每字段 SoA 列 + 紧凑 AoS 镜像缓冲）上打通基于 `.tmeta` 的原子参数热刷新；新增 `--strip-reflection` 发行裁剪模式，在保持字段序号绑定与 `tsfg.tmeta` v1.0.0 契约不变的前提下剥离私有内部符号名。
4. **S4 — 原生热更极速链接通道与五段式编译耗时分账（Fast Dev Native Patch & 5-Stage Timing Telemetry）**：在 `tcfg/compiler/core-ir/unified/aot/` 锁定原模块 `FunctionId` 与全局槽序号不变的前提下，为开发态原生补丁提供最小变更函数生成与 `compiler/aot/link-windows.mjs` `/DEBUG:NONE` 快速链接通道，并在侧车构建结果中拆分五段耗时指标。
5. **S5 — 编译期穷尽守卫、必检返回值、静态单位步长区间边界消除与 `Query` 行视图防逃逸护栏**：双仓同步提供零开销 `assertNever` 与 `@must_use` 检查；在 `compiler/core-ir/unified/aot/` 对严格满足单位步长 `+1` 与非负有界证明的 `Span`/`Query` 循环消除重复边界分支；在前端 `borrow`/`hir` 层静态拒绝 `Query` 解构组件行视图逃逸当前批次作用域。

### 1.2 明确非目标与架构红线（Non-Goals & Guardrails）

1. **禁止合成跨步单元素胖指针**：吸取 Jai 在 Beta 中移除原生 `#soa` 的工程教训，所有 `@component` 列式存储元素仅在 `Query` 批次租约内以局部非逃逸行视图访问，禁止取持久元素地址或跨批次缓存行引用。
2. **禁止动态字符串代码注入、运行期装饰器与旁路正则解析**：严禁任何 `#insert` 式源码拼接生成或自定义装饰器函数执行；所有新增装饰器标记、模块图与 AST 语法检查必须在 `typescript/tsc/internal/tsfg/` 官方 Go TypeScript 7.0.2 前端中完成结构化分析，严禁在 `tcfg` 驱动或 LSP 层新增正则扫描器或恢复任何已退役的 R03 切片文件。
3. **禁止值平面裸指针伪装成引用平面 `GcObject*`**：严禁将 `ValueArena` 内部地址包装进 `TAG_SPAN` 或传给期望 `*GcObject` 的 `tsfg_rt_span_get` / `tsfg_rt_span_set`，严守唯一 `tsfg_rt_*` C-ABI 边界（已退役的 `tsfg_common_engine` 禁止恢复）。
4. **禁止隐式命名空间展平与不安全的裸边界开关**：严禁引入 Jai 式 `using` 作用域混合展平；严禁向源码开放 `#no_abc` 等可制造越界内存读写的开关；`release` 构建继续保留全部未获静态证明的边界与安全检查，所有优化均须保持 `VM === AOT` 执行等价（整数、首个 `Trap Code`、`Semantic Fuel`、控制流与严格 IEEE-754 浮点按位一致）。

### 1.3 重构后双仓边界、文件行数红线与 Vibecoding 治理不变量

1. **双仓独立变更边界（`tsfg-core-ir` 已内聚于 `tcfg`）**：
   - `typescript` 仓（活跃开发分支 `dev`）：承载 `tsc/cmd/tsfg-frontend/`（56 行薄 CLI 传输层）与 `tsc/internal/tsfg/{prelude,types,schema,compat,borrow,hir,lsp,modulegraph}` 严格无环包 DAG，编译产出 `tsfg-frontend.exe`（公开 `--tsfg-hir-v1`、`--tsfg-lsp-v1 [--serve]`、`--tsfg-prelude-v1`、`--tsfg-module-graph-v1` 四个标准模式）。
   - `tcfg` 仓（日常集成与远端审计分支 `dev`）：承载统一 C++ MLIR 中后端 `compiler/core-ir/`（编译产出 `tsfg-core-ir.exe`）、AOT 链接驱动 `compiler/aot/`、由 `runtime/build.zig` 统一管理的模块化 Zig 运行时 `runtime/{core,c-abi,bytecode,vm,hot-reload,ecs,gpu}/`、深模块工具链 `tooling/{cli,project,lsp,debugger,compiler-service,conformance,diff-platform,contract-kit,release}/` 及全套验收测试 `tests/`。
   - 上游 `llvm-project` 仅提供只读锁定的 LLVM/MLIR 22.1.6 库与头文件归档，本方案全部 Core IR 与代码生成改动均位于 `tcfg/compiler/core-ir/`，零 `llvm-project` 仓修改。禁止跨仓混合提交或共用工作树。
2. **单文件行数上限与深模块分层纪律（强制）**：
   - `tcfg` 所有生产源码文件严格保持 **`<= 1,200` 行**（测试文件硬上限 `<= 1,500` 行）；鉴于 `compiler/core-ir/unified-verify.cpp` 当前已达 1,183 行，新增校验或降级逻辑必须拆入内聚子文件（如 `compiler/core-ir/unified/` 下独立 `.cpp`/`.h`），禁止将现有文件撑破 1,200 行阈值。
   - `typescript` 所有 `.go` 生产与测试文件严格保持 **`<= 1,500` 行**，且严守 `prelude / types / schema` 纯叶包 → `compat / borrow`（经窄 `Host` 接口解耦）→ `hir` → `lsp` 的单向无环依赖 DAG。
3. **双端 Prelude AST 一致性门禁（`--tsfg-prelude-v1`）**：
   - `typescript/tsc/internal/tsfg/prelude/prelude.go` 与 `tcfg/compiler/stdlib/tsfg-prelude.{d.ts,mjs}` 受 `tests/devtools/module-graph-and-prelude-parity.test.mjs` 双向 AST 等价测试锁定。任何前奏声明增补（`@no_alloc`、`@no_gc`、`@no_host_io`、`@must_use`、`assertNever`）必须双仓同步更新并通过该门禁。
4. **构建输入集与 SDK 打包同步纪律**：
   - 在 `tcfg` 新增任何 `compiler/`、`runtime/` 或 `tooling/` 生产源文件时，必须同步登记至 `eng/build-inputs.json`、`eng/build-windows-sdk.mjs`、`eng/build-linux-sdk.mjs`（若属 `compiler/core-ir/` 还须同步 `compiler/core-ir/CMakeLists.txt` 与 `compiler/core-ir/sources.json`；若属 `runtime/` 还须接入 `runtime/build.zig`）。
5. **契约零破坏（`ECP: none`）与 Vibecoding 立项规程**：
   - 全部切片保持 `contracts/registry.json` 中 9 个注册契约族的 Schema、`semver` 与 `schemaHash` 零改动（`ECP: none`）。
   - 正式进入编码实施前，按 [`docs/plans/README.md`](../plans/README.md) 在 `docs/plans/active/2026-12-jai-enhancements/` 建立 `plan.md`、`progress.md` 与 `phases/phase-*.md` 并提交入 Git；每阶段落地同步记录双仓 commit OID，全量验收后刷新子系统 `README.md` 代码地图并经 `git mv` 归档至 `docs/plans/archive/`。

---

## 2. 切片划分、重构后精确文件边界与并行拓扑

```mermaid
flowchart TD
    P0["Phase 0: Vibecoding 立项\n(tcfg: docs/plans/active/2026-12-jai-enhancements/)"]
    S1["S1: 纪元保护值平面暂存区\n(tcfg: runtime/core + runtime/c-abi + runtime/ecs)"]
    S2F["S2-FE: 前奏同步 + 效果闭包 + LSP Hover\n(typescript: internal/tsfg/prelude,hir,lsp)"]
    S2["S2-TCFG: 项目效果策略与热更契约上界\n(tcfg: stdlib + tooling/project + compiler-service)"]
    S3["S3: .tmeta 双层列原子热调与反射裁剪\n(tcfg: protocols + runtime/ecs + live-reload-session)"]
    S4["S4: 固定 fn_id 局部 AOT + 极速链接 + 五段耗时\n(tcfg: core-ir/unified/aot + compiler/aot + tooling/cli)"]
    S5F["S5-FE: assertNever / @must_use / Query 行防逃逸\n(typescript: internal/tsfg/prelude,borrow,hir)"]
    S5["S5-TCFG: Core IR 单位步长边界消除与双后端差分\n(tcfg: core-ir/unified/{aot,bytecode} + stdlib + tests)"]
    G["全量集成门禁\n(verify + zig build test + test:all + sdk:windows + release-audit)"]

    P0 --> S1
    P0 --> S2F
    P0 --> S3
    P0 --> S4
    S1 --> G
    S2F --> S2
    S2 --> G
    S3 --> G
    S4 --> G
    S2F --> S5F
    S4 --> S5
    S5F --> S5
    S5 --> G
```

| 切片编号 | 切片名称 | 重构后精确模块归属（Ownership） | 前置依赖 | 可并行组 |
| --- | --- | --- | --- | --- |
| `S1` | 纪元保护值平面帧/批次暂存区 | **仅 `tcfg`**：`runtime/core/values.zig`（经 `runtime/tsfg-core-runtime.zig` 导出）、`runtime/c-abi/engine.zig`（经 `runtime/tsfg-runtime.zig` 导出）、`runtime/ecs/work-stealing-pool.zig`、`include/tsfg_runtime.h`、`runtime/c-abi/tests.zig`、`tests/abi/`、`tests/vm/`、`tests/ecs/` | 无 | Wave A |
| `S2` | 业务热路径静态调用图效果门禁 | **`typescript`**：`tsc/internal/tsfg/prelude/prelude.go`、`tsc/internal/tsfg/schema/hir_schema.go`、`tsc/internal/tsfg/hir/effect_guards.go`（新建 `<= 1,500` 行）、`tsc/internal/tsfg/lsp/hover_def.go`<br>**`tcfg`**：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`tooling/project/{manifest.mjs,packager.mjs}`、`tooling/compiler-service/{hir-contract-diff.mjs,live-reload-session.mjs}`、`tests/core-ir/`、`tests/devtools/` | 无 | Wave A |
| `S3` | `.tmeta` 双层列零胶水热调与反射裁剪 | **仅 `tcfg`**：`compiler/protocols.mjs`、`compiler/ecs-query-compiler.mjs`、`runtime/ecs/archetype-storage.zig`、`runtime/tsfg-runtime-cli.zig`（`--serve` RPC）、`tooling/compiler-service/live-reload-session.mjs`、`tooling/project/{manifest.mjs,packager.mjs}`、`tooling/cli/{args.mjs,commands.mjs}`、`tests/hot-reload/`、`tests/release/` | 无 | Wave A |
| `S4` | 原生补丁极速链接与五段编译耗时分账 | **仅 `tcfg`**：`compiler/core-ir/{unified-pipeline.cpp,unified-mlir-aot.cpp}`、`compiler/core-ir/unified/aot/{aot-module-ctx.cpp,aot-llvm-emit.cpp}`、`compiler/aot/{driver.mjs,link-windows.mjs}`、`tooling/compiler-service/compiler-service.mjs`、`tooling/cli/{args.mjs,commands.mjs}`、`tests/aot/`、`tests/hot-reload/` | 无 | Wave A |
| `S5` | 穷尽守卫、`@must_use`、单位步长边界消除与 `Query` 防逃逸 | **`typescript`**：`tsc/internal/tsfg/prelude/prelude.go`、`tsc/internal/tsfg/borrow/escape_check.go`、`tsc/internal/tsfg/hir/{effect_guards.go,expr_call.go}`<br>**`tcfg`**：`compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、`compiler/core-ir/unified/aot/{aot-array-ops.cpp,aot-stdlib-calls.cpp}`、`compiler/core-ir/unified/bytecode/bc-lower-builtins.cpp`、`compiler/ecs-query-compiler.mjs`、`tests/diff/`、`tests/ecs/`、`tests/acceptance/` | `S2`、`S4` | Wave B |

> [!IMPORTANT]
> `S1`、`S3`、`S4` 完全落于 `tcfg` 单仓内且子目录正交（`runtime/core` vs `runtime/ecs` + `protocols` vs `compiler/core-ir` + `compiler/aot`），可在第一波直接并行落地并及时向 `dev` 集成推送。

---

## 3. 分切片详细技术规格

### 3.1 切片 S1：受纪元保护的值平面帧级/批次级线性暂存区（Epoch-Guarded Scratch Arena）

#### 3.1.1 现状与双平面隔离边界
1. `runtime/core/values.zig`（第 263–291 行）中的 `ValueArena` 当前仅含 `buf` 与 `offset`，无水位线 `ArenaMark` 与代数校验。
2. 引用平面的 `tsfg_rt_span_get` / `tsfg_rt_span_set` 操作 `GenGc` 管理的 `.span_obj`（`*GcObject`），且 `TAG_SPAN` 被 `gc_mod.isManagedValTag` 标记为需重定位 GC 指针。值平面暂存区采用**独立按值传递的纪元句柄 `TsfgScratchSpan`** 与预分配槽元数据表 `ScratchSlotMeta`（位于用户载荷字节之外），在触碰 `arena.buf` 前先完成槽位范围与单调代数核验，彻底杜绝 GC 根扫描崩溃与 `reset()` 后覆写造成的类型混淆。

#### 3.1.2 核心数据结构与接口设计

1. **`ValueArena` 纪元槽位表与水位线升级（`runtime/core/values.zig`）**：
   ```zig
   pub const ScratchSlotMeta = struct {
       generation: u64,
       byte_offset: u32,
       byte_len: u32,
   };

   pub const ArenaMark = extern struct {
       offset: usize,
       slot_count: u32,
       reserved: u32 = 0,
       mark_gen: u64,
   };

   pub const ScratchSpan = extern struct {
       slot_index: u32,
       len: u32,
       born_gen: u64,
       elem_tag: u16,   // 仅允许定宽标量 Tag（TAG_BOOL/I32/U32/I64/U64/F32/F64），拒绝受管引用 Tag
       is_mut: u16,     // 0 = 只读，1 = 可写
       reserved: u32 = 0,
   };
   ```
   - `ValueArena` 维护载荷区 `buf: []u8`、独立元数据槽数组 `slots: []ScratchSlotMeta`（默认随 `init` 预分配容量，与载荷字节物理隔离）、当前字节偏移 `offset: usize = 0`、活跃槽计数 `slot_count: u32 = 0`、单调代数计数器 `next_gen: u64 = 1` 与峰值水位 `peak_bytes: usize = 0`：
     - `mark()`：分配单调 `mark_gen` 并返回 `{ .offset = self.offset, .slot_count = self.slot_count, .mark_gen = mark_gen }`。
     - `rewindToMark(m: ArenaMark) RuntimeError!void`：核验 `m.slot_count <= self.slot_count`、`m.offset <= self.offset` 且水位代数有效（不满足返回 `error.SpanExpired`）；通过后以 `O(1)` 执行 `self.offset = m.offset; self.slot_count = m.slot_count;`。
     - `reset()`：`self.offset = 0; self.slot_count = 0; self.next_gen +%= 1; if (self.next_gen == 0) self.next_gen = 1;`。
     - **父子作用域精确存活语义**：访问 `ScratchSpan` 时先核验 `span.slot_index < self.slot_count` 且 `self.slots[span.slot_index].generation == span.born_gen`。子作用域 `rewindToMark(m)` 后，父作用域（`slot_index < m.slot_count`）视图继续合法读写；子作用域（`slot_index >= m.slot_count`）视图即便在后续新分配复用同一 `slot_index`（获得递增 `next_gen`）后，仍 100% 触发 `error.SpanExpired`（映射为 `TSFG_TRAP_SPAN_EXPIRED`）。

2. **C-ABI 与 `TsfgHostApi` 兼容扩展（`include/tsfg_runtime.h`、`runtime/c-abi/engine.zig`、`runtime/tsfg-runtime.zig`）**：
   - 保持 `TSFG_RUNTIME_ABI_VERSION = 1u`；新增导出函数并将同名函数指针追加在 `TsfgHostApi` 末尾（调用方通过 `host_api->struct_size` 判别版本，既有 `.tpatch` 补丁零破坏兼容）：
     ```c
     typedef struct TsfgArenaMark {
         size_t   offset;
         uint32_t slot_count;
         uint32_t reserved;
         uint64_t mark_gen;
     } TsfgArenaMark;

     typedef struct TsfgScratchSpan {
         uint32_t slot_index;
         uint32_t len;
         uint64_t born_gen;
         uint16_t elem_tag;
         uint16_t is_mut;
         uint32_t reserved;
     } TsfgScratchSpan;

     TsfgArenaMark   tsfg_rt_arena_mark(TsfgEngineHandle eng);
     int32_t         tsfg_rt_arena_rewind(TsfgEngineHandle eng, TsfgArenaMark mark);
     void            tsfg_rt_arena_reset(TsfgEngineHandle eng);
     size_t          tsfg_rt_arena_used_bytes(TsfgEngineHandle eng);
     size_t          tsfg_rt_arena_peak_bytes(TsfgEngineHandle eng);
     TsfgScratchSpan tsfg_rt_arena_alloc_span(TsfgEngineHandle eng, uint16_t elem_tag, uint32_t len, uint32_t is_mut);
     TsfgVal         tsfg_rt_arena_span_get(TsfgEngineHandle eng, TsfgScratchSpan span, uint32_t idx);
     void            tsfg_rt_arena_span_set(TsfgEngineHandle eng, TsfgScratchSpan span, uint32_t idx, TsfgVal val);
     ```
   - 传入受管引用 `elem_tag`（如 `TSFG_TAG_REF`、`TSFG_TAG_STRING`、`TSFG_TAG_ARRAY`）或写入受管 `TsfgVal` 时立即触发 `TSFG_TRAP_INVALID_HANDLE`；写入 `is_mut == 0` 视图触发 `TSFG_TRAP_SPAN_READONLY`；下标 `idx >= len` 触发 `TSFG_TRAP_BOUNDS`；超出字节或槽位容量触发 `TSFG_TRAP_OOM`。

3. **`tsfg-jobs` 每 Worker 独立批次暂存区（`runtime/ecs/work-stealing-pool.zig`）**：
   - 在 `PersistentThreadPool` 每个 Worker 线程上下文内初始化独立 `ValueArena`（默认 64 KiB，支持配置），在每个 Chunk 批次任务入口执行 `arena.reset()`，全程无锁、零 `GenGc` 触碰。

#### 3.1.3 正反例与验收标准
- **正例**：单帧 10,000 次 `tsfg_rt_arena_alloc_span` + 读写 + `reset`，断言 `eng.rt.gc` 分配计数增量为 `0`；嵌套 `m1 -> s1 -> m2 -> s2 -> rewind(m2) -> s3` 后 `s1` 读写完好、`s2` 稳定触发 `TSFG_TRAP_SPAN_EXPIRED`；4 线程 `PersistentThreadPool` 256 Chunks 暂存计算与标量 Oracle 按位一致。
- **负例**：回卷/重置后访问 `TsfgScratchSpan` 或传入过期 `TsfgArenaMark` → `TSFG_TRAP_SPAN_EXPIRED`；存入受管引用 Tag → `TSFG_TRAP_INVALID_HANDLE`；只读写入 → `TSFG_TRAP_SPAN_READONLY`；容量超限 → `TSFG_TRAP_OOM`。
- **验收命令**（在 `tcfg` 仓内执行）：
  - `zig build test`（在 `runtime/` 目录通过 `runtime/build.zig` 执行全套 73+ Zig 单元回归）
  - `node --test tests/abi/*.test.mjs tests/vm/*.test.mjs tests/ecs/*.test.mjs`

---

### 3.2 切片 S2：面向业务热路径的静态调用图效果门禁（Static Call-Graph Effect Guards）

#### 3.2.1 双仓分层落点与隐藏分配点全集
遵循重构后的 Go 前端无环包 DAG 与双端 Prelude 一致性门禁，在不修改 `contracts/hir.schema.json` 的前提下完成静态效果门禁：

1. **双端 Prelude 同步声明**：
   - 同步更新 `typescript/tsc/internal/tsfg/prelude/prelude.go` 与 `tcfg/compiler/stdlib/tsfg-prelude.{d.ts,mjs}`，新增：
     ```ts
     declare function no_alloc<F>(target: F, context?: unknown): void;
     declare function no_gc<F>(target: F, context?: unknown): void;
     declare function no_host_io<F>(target: F, context?: unknown): void;
     ```
2. **`typescript` 仓 `internal/tsfg/` 分层实现**：
   - `internal/tsfg/schema/hir_schema.go`：在 `Function` 结构复用已有 `Effects []string` 与 `DirectCalls []string`，可选增加 `Markers []string`（`json:"markers,omitempty"`）。
   - 新建独立模块 `internal/tsfg/hir/effect_guards.go`（控制文件体量远低于 1,500 行上限），精确收集三类原子效果位并求取调用图 SCC 不动点传递闭包：
     - `heap_alloc`（覆盖全部会调用 `GenGc.allocFull` 的显式与隐式分配源）：
       1. `new Class(args)` 与 `new Error(msg)`（未发生 `value_box` 装箱的 `@value` 栈内构造除外）；
       2. 数组字面量 `[a, b]`、数组展开语法、数组剩余解构绑定、对象展开拷贝，以及扩容/新建数组方法（`push`、`splice`、`slice`、`concat`、`map`、`filter`）；
       3. `new Map()` / `new Set()`、`map.set` / `set.add`，以及 `for (const x of map)` / `for (const x of set)` 与 `.keys()`/`.values()`/`.entries()` 迭代（底层调用 `tsfg_rt_map_entries` / `tsfg_rt_set_values` 分配快照数组）；
       4. 产生新受管字符串的操作：字符串 `+` 拼接、模板字符串插值、`slice`、`substring`、`repeat`、`trim`、`toUpperCase`、`toLowerCase`、`concat`、`split`、`padStart`、`padEnd`、`replace`、`charAt`、`String(x)` 及 `stringViewLossy(s)`（严格零复制视图 `stringView(s)` 不计入 `heap_alloc`）；
       5. 闭包对象创建（`alloc_closure`）以及**被内层闭包捕获可变局部变量引发的外层函数受管环境槽分配（`fn.NeedsEnv == true` -> `alloc_env`）**。
     - `gc_touch`：包含全部 `heap_alloc`，外加受管对象引用字段赋值（写屏障 `tsfg_rt_obj_set_ref`）与 `throw` 受管异常抛出。
     - `host_io`：`console.log`、`console.warn`、`console.error`、`console.assert` 及带宿主 I/O 语义的导入绑定。
   - `internal/tsfg/lsp/hover_def.go`：在 `textDocument/hover` 响应中展示函数推导效果标签（如 `Effects: pure (no_alloc, no_gc, no_host_io)`），并在 `--tsfg-lsp-v1 --serve` 实时输出带最短违规调用链（如 `mixAudio -> applyFilter -> buildLabel [heap_alloc: string_concat]`）的诊断。

3. **`tcfg` 仓项目级策略与热更契约联动**：
   - `tooling/project/manifest.mjs` & `tooling/project/packager.mjs`：支持 `tsfg.project.json` 可选 `"effectPolicies": [{ "entry": "tickFrame", "forbid": ["heap_alloc", "gc_touch", "host_io"] }]`；在 `.tpkg` 导出清单持久化导出函数的已验证效果集，支持跨包传递性校验。
   - `tooling/compiler-service/hir-contract-diff.mjs` & `live-reload-session.mjs`：热更补丁函数若突破既有 `Published Call Contract` 效果上界，在预检阶段直接拒绝发布并保留上一可用版本。
   - 稳定诊断码：`r03-effect-no-alloc`、`r03-effect-no-gc`、`r03-effect-no-host-io`。

#### 3.2.2 正反例与验收标准
- **正例**：`@no_gc @no_host_io` 函数执行标量算术、`Math.*`、`ReadSpan`/`Span` 原地计算与 `stringView(s).byteLength`，双后端通过，且运行 1,000 次前后 Zig `GenGc` 累计分配计数增量严格为 `0`；`module-graph-and-prelude-parity.test.mjs` 通过。
- **负例**：直接或跨模块三层间接分配、内层闭包捕获引发 `NeedsEnv == true`、`@no_alloc` 内 `for-of` 遍历 `Map`/`Set`、`@no_gc` 内写对象引用字段、`@no_host_io` 内调用 `console.warn` 及热更补丁突破零分配上界，均精准返回对应稳定诊断码与调用链路径。
- **验收命令**：
  - `typescript` 仓：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...`
  - `tcfg` 仓：`node --test tests/devtools/module-graph-and-prelude-parity.test.mjs tests/core-ir/*.test.mjs tests/devtools/*.test.mjs tests/hot-reload/*.test.mjs`

---

### 3.3 切片 S3：基于 `.tmeta` 的双层列零胶水实时参数热调与发行期反射分级裁剪

#### 3.3.1 重构后模块落点与双层列同步约束
1. `runtime/ecs/archetype-storage.zig` 中的 `DynamicColumn`（第 101–120 行）同时维护 16 字节对齐的每字段独立 SoA 列缓冲 `field_buffers: [][]align(16) u8` 与紧凑 AoS 字节镜像 `data: []u8`。参数热调必须**同时更新 `field_buffers[field_idx]` 并调用 `syncRowToPacked(row)`**。
2. `tooling/compiler-service/live-reload-session.mjs`（由薄门面 `ts-live-hot-reload.mjs` 导出）通过 `tsfg-runtime.exe --serve`（源码位于 `runtime/tsfg-runtime-cli.zig`）管理持久会话，参数热调经 `--serve` JSON-RPC 事务在 Zig 进程内原子执行。

#### 3.3.2 技术规格设计

1. **`DynamicEcsWorld` 原子参数热调与 `--serve` RPC（`runtime/ecs/archetype-storage.zig`、`runtime/tsfg-runtime-cli.zig`、`tooling/compiler-service/live-reload-session.mjs`）**：
   - 在 `DynamicEcsWorld` 实现 `applyComponentTweaks(tweaks: []const ComponentFieldTweak) EcsError!void`：
     - **阶段 A（排序加锁与全量预检）**：按 `(comp_id, chunk_idx)` 排序对涉及的 `DynamicColumn` 调用 `col.acquireWrite()`（冲突立即回退已获锁并返回 `error.BorrowConflict` -> `r01-t-borrow-conflict`）；逐项校验组件存在（否则 `r09-tweak-unknown-component`）、元数据未剥离（否则 `r09-tweak-stripped-metadata`）、字段存在（否则 `r09-tweak-unknown-field`）、`EntityHandle` 存活且 `generation` 匹配（否则 `r01-t-invalid-handle`）、数值类型与定宽范围合法（否则 `r09-tweak-type-range`）。任一校验失败则释放全部写锁，目标内存零字节修改。
     - **阶段 B（双层存储原子提交）**：写入 `col.field_buffers[field_idx][row * fsz .. (row + 1) * fsz]`，调用 `col.syncRowToPacked(row)` 同步刷新 `col.data` 对应行的 `row * col.stride + field.offset` 字节区间，最后释放全部列写锁。
   - `runtime/tsfg-runtime-cli.zig` `--serve` 新增 `"method": "tweak_components"`；`live-reload-session.mjs` 暴露 `applyTmetaTweak(packet)`；`tooling/cli/{args.mjs,commands.mjs}` 为 `tsfgc service` 扩展 `--tweak-file <params.json>` 监听热刷。

2. **发行期 `.tmeta` 反射分级裁剪（`compiler/protocols.mjs`、`compiler/ecs-query-compiler.mjs`、`tooling/project/{manifest.mjs,packager.mjs}`、`tooling/cli/{args.mjs,commands.mjs}`）**：
   - 保持 `contracts/tmeta.schema.json`（`tsfg.tmeta` v1.0.0）信封与九个固定 `payload` 键不变，确保 `contracts/registry.json` 的 `schemaHash` 零变化。
   - 固化 `ecs-query-compiler.mjs` 与 `runtime/ecs/query-engine.zig` 按规范化 `componentId` 与字段位置序号 `fieldIndex`（`0 .. N-1`）绑定 SoA 列缓冲，运行期调度零私有字段名字符串依赖。
   - `emitTmetaArtifact(spec, { reflectionMode: 'full' | 'stripped' })` 与 `tsfgc build --strip-reflection`（及 `tsfg.project.json` `"reflection": "full" | "stripped"`）：在 `stripped` 档位下保留导出函数名、`@abi` 类型字段名、物理 `size`/`align`/`offset`/标量标签与 `queries` 冲突图，将非 `@abi` 内部字段名归一化为 `"f0"` 至 `"fN"`，非导出函数名归一化为 `"fn_<ordinal>"`，按原 `reflectionDigestAlgorithm` 生成确定性摘要并通过 RF-01 双目录校验。

#### 3.3.3 正反例与验收标准
- **正例**：1,024 实体运行态会话热刷 `Velocity` JSON 后，下一帧 SIMD 批量 VM 与 4 线程向量化 AOT 内核均读取到新速度且 `field_buffers` 与 `data` 逐字节同步；双目录 `--strip-reflection` 产物逐字节一致、私有标识符零残留且正常调度 ECS Queries。
- **负例**：多字段批量热调中尾项越界或句柄过期时整批零写入回滚；对 `stripped` 制品按原私有字段名热调返回 `r09-tweak-stripped-metadata`。
- **验收命令**：
  - `zig build test`（在 `tcfg/runtime` 执行）
  - `node --test tests/hot-reload/*.test.mjs tests/ecs/*.test.mjs tests/release/*.test.mjs`

---

### 3.4 切片 S4：原生热更极速链接通道与五段式编译耗时分账

#### 3.4.1 重构后 `tcfg` 单仓内聚落点
重构后 `tsfg-core-ir.exe` 的 C++ 源码全部位于 `tcfg/compiler/core-ir/`，Windows AOT 链接器封装位于 `tcfg/compiler/aot/link-windows.mjs` 与 `driver.mjs`，因此 **`S4` 全链路均在 `tcfg` 单仓内闭环**，无需跨仓协调。

#### 3.4.2 技术规格设计

1. **`compiler/core-ir/` 固定全局符号表的局部函数发射**：
   - 在 `compiler/core-ir/unified-pipeline.cpp`、`unified-mlir-aot.cpp` 及 `unified/aot/{aot-module-ctx.cpp,aot-llvm-emit.cpp}` 支持可选参数 `--emit-only-fn-ids=<id1,id2>`（注意保持每个 `.cpp` 文件 `<= 1,200` 行）：
     - 先解析完整 `tsfg.hir.v1` 模块，**冻结完整模块的 `fn_id` 映射表、闭包捕获布局与全局变量 `slotIndex` 布局**，严禁局部重排；
     - 仅对指定变更函数（及其内层闭包）执行 MLIR → LLVM IR → COFF `.obj` 发射，对未重编兄弟函数的调用统一生成 `tsfg_rt_call_hot(eng, original_fn_id, env, args, argc, out_val)` 间接调用；
     - 配合 `--opt=O0` 保留严格 IEEE-754 浮点（禁 FMA）、`Semantic Fuel` 计费、`TsfgAotShadowFrame` 根帧与全部运行时 Trap。

2. **`compiler/aot/` 极速开发链接与五段耗时侧车（`compiler/aot/{driver.mjs,link-windows.mjs}`、`tooling/compiler-service/compiler-service.mjs`、`tooling/cli/{args.mjs,commands.mjs}`）**：
   - **极速开发链接（`--fast-dev` / `fastDevLink: true`）**：仅在 `tsfgc aot --fast-dev`、`tsfgc service --tier native --fast-link` 及 `live-reload-session.mjs` 后台原生补丁晋升时启用；`compiler/aot/link-windows.mjs` 在该模式下传入 `/DEBUG:NONE /INCREMENTAL:NO /OPT:NOREF /OPT:NOICF`。标准 `debug`/`release` 构建以及 `eng/build-windows-sdk.mjs`、`repro-check` 保持 `/DEBUG:FULL` + 分离 `.pdb` 不变，且正式打包入口显式拒绝 `--fast-dev`。
   - **五段单调时钟耗时侧车（`--timings`）**：通过 `process.hrtime.bigint()` 输出 `timingsMs: { frontendSnapshot, hirCoreIr, bytecodeEmit, mlirLlvmCodegen, lldLink, total }`，仅写入 CLI 终端 JSON 返回、侧车 `--report <path>` 与 `R09CompilerService` RPC 响应，**严禁写入任何制品字节流**。

#### 3.4.3 正反例与验收标准
- **正例**：20 函数含跨函数全局变量模块单函数热更补丁通过 `--emit-only-fn-ids` + `fastDevLink` 链接加载后，全局变量槽读写与未重编兄弟函数调用结果同全量编译及 VM 100% 一致；开关 `--timings` 前后 `.tbc`/`.tmeta`/`.tsfgabi`/`.tpkg` SHA-256 逐字节相等。
- **负例**：向正式发布打包或 `repro-check` 传入 `--fast-dev` 被确定性拒绝。
- **验收命令**：
  - 重新构建 `tsfg-core-ir.exe` 后运行：`node --test tests/aot/*.test.mjs tests/hot-reload/*.test.mjs tests/release/*.test.mjs`

---

### 3.5 切片 S5：穷尽守卫、`@must_use`、单位步长静态边界消除与 `Query` 防逃逸护栏

#### 3.5.1 数学健全性与契约兼容设计
1. 为保证 `contracts/hir.schema.json` 零改动（`ECP: none`），`assertNever` 在 HIR JSON 中复用标准内置调用表达（如同 `toI32`、`readSpan`），不引入破坏既有 Schema 的非标顶层结构。
2. 鉴于有符号 `i32` 加法按 32 位补码回绕，非单位步长（如 `i += 2`）在接近 `INT32_MAX` 时可回绕为负值并继续满足 `i < len`，因此静态区间边界消除**严格限定为精确单位步长 `+1` 且带 `i32` 非溢出上界预头守卫的规范循环**。

#### 3.5.2 双仓协同技术设计

1. **零开销穷尽守卫 `assertNever`**：
   - 双端 Prelude（`typescript/tsc/internal/tsfg/prelude/prelude.go` + `tcfg/compiler/stdlib/tsfg-prelude.{d.ts,mjs}`）同步声明：
     ```ts
     declare function assertNever(value: never, message?: string): never;
     ```
   - `typescript` `internal/tsfg/hir/expr_call.go`：由官方 TS 7.0.2 类型检查器校验 `never` 参数穷尽性（遗漏枚举或判别联合分支直接在编译期与 LSP 报错），发射内置调用节点并保留 UTF-16 源码锚点。
   - `tcfg` `compiler/core-ir/unified/bytecode/bc-lower-builtins.cpp` 与 `unified/aot/aot-stdlib-calls.cpp`：双后端统一降级为立即触发 `TSFG_TRAP_NARROW`（`r01-t-narrow`）的不可达陷门指令，零堆分配。

2. **必检返回值标记 `@must_use`**：
   - 双端 Prelude 同步声明 `declare function must_use<F>(target: F, context?: unknown): void;`。
   - `typescript` `internal/tsfg/hir/effect_guards.go`：当调用带有 `@must_use` 标记的函数或内置视图构造器（`readSpan`、`mutSpan`、`stringView`、`stringViewLossy`），且返回值在 `ExpressionStatement` 中被直接丢弃（未加显式 `void expr`）时，在 `tsfgc` 与 `tsfg-lsp` 统一报 `r01-must-use-ignored`。

3. **单位步长规范循环静态边界检查消除（`tcfg/compiler/core-ir/unified/aot/aot-array-ops.cpp` & `compiler/ecs-query-compiler.mjs`）**：
   - 仅当循环同时满足以下 **5 项完备静态条件** 时，消除循环体内 `view[i]` 的单次迭代越界分支（若需独立分析辅助函数，新建 `compiler/core-ir/unified/aot/aot-bounds-elision.cpp` 并同步登记 `CMakeLists.txt`、`sources.json` 与 `eng/build-inputs.json`，确保单文件 `<= 1,200` 行）：
     1. `view` 为局部不可重绑 `const` 绑定，静态类型为借用期内长度恒定的 `ReadSpan<T>`、`Span<T>`、`StorageReadBuffer<T>`、`StorageBuffer<T>` 或 `Query` 连续列切片；
     2. 归纳变量 `i` 为局部非闭包捕获（`Captured == false`）的 `u32`、`usize` 或 `i32` 变量，循环体内除末尾步进外无任何对 `i` 的写入；
     3. 循环入口初值静态可证为非负编译期常量 `c >= 0`；
     4. 循环条件精确为 `i < bound`（`bound` 为 `view.length` 或静态已知 `0 <= bound <= view.length` 的 `const` 量），且当 `i` 为 `i32` 时在循环预头验证 `bound <= 2147483647` 以排除 `i + 1` 有符号溢出回绕；
     5. 每次迭代步进精确为 `+1`（`i++`、`++i`、`i += 1`、`i = i + 1`），且被消除检查的访问精确为 `view[i]`。
   - 循环头的 `Semantic Fuel` 计费（每次条件求值耗 1 fuel）与失败退出顺序 100% 保留。

4. **`Query` 组件行视图非逃逸静态护栏（`typescript/tsc/internal/tsfg/borrow/escape_check.go` & `tcfg/compiler/ecs-query-compiler.mjs`）**：
   - 在 `Stmt.Kind == "ecs_for_query"` 循环体内，通过 `borrow` 包现有的无环 `Host` 接口校验解构出的组件行绑定仅用于直接字段读取 `row.field` 及（`Write<T>` 授权下的）直接字段赋值 `row.field = expr` / `row.field += expr`；
   - 任何赋值给外部变量/全局槽/容器元素、作为 `return` 返回、被闭包捕获、整行作为实参传给外部函数或对象展开拷贝，均在 `tsfgc` 与 `tsfg-lsp` 报稳定诊断码 `r10-query-row-escape`。

#### 3.5.3 正反例与验收标准
- **正例**：全覆盖 `switch` + `assertNever` 双后端零分配通过；规范 `ReadSpan<i32>` 单位步长循环在生成的 LLVM IR 循环体中消除重复越界分支，且在空切片、单元素、16,384 元素上与 VM 返回值及 `fuelConsumed` 完全一致。
- **负例**：步长 `i += 2` 或 `view[i + 1]` 越界保留边界检查并在同一迭代步触发 `r01-t-bounds`；丢弃 `@must_use` 或 `readSpan` 返回值报 `r01-must-use-ignored`；`Query` 行绑定外泄/闭包捕获/传参/展开报 `r10-query-row-escape`。
- **验收命令**：
  - `typescript` 仓：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...`
  - `tcfg` 仓：`node --test tests/devtools/module-graph-and-prelude-parity.test.mjs tests/diff/*.test.mjs tests/ecs/*.test.mjs tests/acceptance/*.test.mjs`

---

## 4. 诊断码与 Trap 码汇总对照表

### 4.1 新增编译期/工具链稳定诊断码

| 诊断码 | 所属切片 | 产生模块（重构后路径） | 触发条件 |
| --- | --- | --- | --- |
| `r03-effect-no-alloc` | `S2` | `typescript/tsc/internal/tsfg/hir/effect_guards.go`、`tcfg/tooling/project/`、`live-reload-session.mjs` | `@no_alloc` 或项目策略禁止 `heap_alloc` 的调用闭包内存在直接/间接堆分配（含 `NeedsEnv` 闭包环境、`Map`/`Set` 迭代快照、新建字符串等） |
| `r03-effect-no-gc` | `S2` | `typescript/tsc/internal/tsfg/hir/effect_guards.go`、`tcfg/tooling/project/`、`live-reload-session.mjs` | `@no_gc` 或项目策略禁止 `gc_touch` 的调用闭包内存在堆分配、写屏障引用写入或受管异常抛出 |
| `r03-effect-no-host-io` | `S2` | `typescript/tsc/internal/tsfg/hir/effect_guards.go`、`tcfg/tooling/project/`、`live-reload-session.mjs` | `@no_host_io` 或项目策略禁止 `host_io` 的调用闭包内存在控制台或宿主 I/O 调用 |
| `r09-tweak-unknown-component` | `S3` | `tcfg/runtime/ecs/archetype-storage.zig`、`tsfg-runtime-cli.zig` | 实时参数热调引用了 `.tmeta` / `DynamicEcsWorld` 中未注册的组件名 |
| `r09-tweak-unknown-field` | `S3` | `tcfg/runtime/ecs/archetype-storage.zig`、`tsfg-runtime-cli.zig` | 实时参数热调引用了组件布局中不存在的字段名 |
| `r09-tweak-type-range` | `S3` | `tcfg/runtime/ecs/archetype-storage.zig`、`tsfg-runtime-cli.zig` | 实时参数热调字段值类型不匹配、非有限数或超出目标定宽标量合法值域 |
| `r09-tweak-stripped-metadata` | `S3` | `tcfg/runtime/ecs/archetype-storage.zig`、`live-reload-session.mjs` | 对已开启 `--strip-reflection` 剥离私有字段名的制品按源码字段名发起开发期文本热调 |
| `r01-must-use-ignored` | `S5` | `typescript/tsc/internal/tsfg/hir/effect_guards.go`（`tsfgc` & `tsfg-lsp`） | 丢弃 `@must_use` 函数或内置借用视图构造器（`readSpan`/`mutSpan`/`stringView`/`stringViewLossy`）返回值 |
| `r10-query-row-escape` | `S5` | `typescript/tsc/internal/tsfg/borrow/escape_check.go`、`tcfg/compiler/ecs-query-compiler.mjs` | `@system` 内 `Query` 解构出的组件行视图逃逸当前迭代作用域 |

### 4.2 复用既有运行期 Trap 码（保持 `contracts/traps.json` 零修改）

| C 枚举名 | 规范 Trap 码 | 在本方案中的精确语义 |
| --- | --- | --- |
| `TSFG_TRAP_SPAN_EXPIRED` (`6`) | `r01-t-span-expired` | `S1` 访问已被 `rewindToMark` 或 `reset` 回卷失效的 `TsfgScratchSpan`，或传入失效 `TsfgArenaMark` |
| `TSFG_TRAP_SPAN_READONLY` (`7`) | `r01-t-span-readonly` | `S1` 向 `is_mut == 0` 的只读 `TsfgScratchSpan` 发起写入 |
| `TSFG_TRAP_INVALID_HANDLE` (`13`) | `r01-t-invalid-handle` | `S1` 试图在值平面 `TsfgScratchSpan` 存储受管 GC 引用类型；`S3` 参数热调目标实体 `generation` 已过期 |
| `TSFG_TRAP_OOM` (`12`) | `r05-execution-abort-oom` | `S1` 帧级/批次级 `ValueArena` 字节容量或元数据槽位耗尽 |
| `TSFG_TRAP_BORROW_CONFLICT` (`5`) | `r01-t-borrow-conflict` | `S3` 对正处于活跃 `Query` 读/写借用中的 `DynamicColumn` 发起运行期参数热调 |
| `TSFG_TRAP_NARROW` (`11`) | `r01-t-narrow` | `S5` `assertNever` 不可达守卫在运行期被异常触达 |
| `TSFG_TRAP_BOUNDS` (`4`) | `r01-t-bounds` | `S1` `TsfgScratchSpan` 下标越界；`S5` 所有未满足单位步长静态证明的越界访问 |

---

## 5. Vibecoding 执行流程、文档同步与全量验收门禁

### 5.1 标准分阶段推进与进度版本化流程

1. **Phase 0 — Vibecoding 专项立项（遵循 [`docs/plans/README.md`](../plans/README.md)）**：
   - 在 `tcfg/docs/plans/active/2026-12-jai-enhancements/` 建立 `plan.md`、`progress.md` 及 `phases/phase-1..3-*.md`，登记至 `docs/plans/README.md` 并先行提交。
2. **Phase 1 — `tcfg` 单仓正交切片并行落地（`S1` + `S3` + `S4`）**：
   - `S1`（Zig `runtime/core` + `c-abi` + `ecs/work-stealing-pool`）、`S3`（`protocols.mjs` + `ecs/archetype-storage` + `live-reload-session`）、`S4`（`compiler/core-ir` + `compiler/aot` + `tooling/cli`）全部在 `tcfg` 单仓内完成；每项通过单仓门禁后及时合入 `dev`、推送至 `origin/dev` 并在 `progress.md` 记录 commit OID。
3. **Phase 2 — `typescript` 与 `tcfg` 双仓协同切片落地（`S2` + `S5`）**：
   - 先在 `typescript` 仓（`dev`）完成 `prelude`、`borrow`、`hir`、`lsp` 扩展并通过全部 128+ Go 测试，构建更新 `tsfg-frontend.exe`；
   - 再在 `tcfg` 仓（`dev`）同步 `stdlib/tsfg-prelude.{d.ts,mjs}`、项目策略、`core-ir` 降级与双后端验收语料，通过 `module-graph-and-prelude-parity.test.mjs` 与 `test:acceptance:aot-diff`。
4. **Phase 3 — SDK 文档、AI 代码地图刷新与专项归档**：
   - 同步更新用户侧 SDK 文档 [`docs/sdk/language-guide.md`](../sdk/language-guide.md)、[`docs/sdk/cli-and-project.md`](../sdk/cli-and-project.md)、[`docs/sdk/embedding-c-abi.md`](../sdk/embedding-c-abi.md)；
   - 若新增了子模块文件，同步刷新 `{compiler,runtime,tooling}/README.md`、`typescript/tsc/internal/tsfg/README.md` 及 `eng/build-inputs.json` / SDK 打包清单；
   - 全量门禁通过后，使用 `git mv` 将 `docs/plans/active/2026-12-jai-enhancements` 归档至 `docs/plans/archive/2026-12-jai-enhancements`，并回收已完成使命的临时构建物与工作树。

### 5.2 全量完成验收门禁（Definition of Done）

1. **上游 Go 前端测试与单文件 `<= 1,500` 行核验（`typescript` 仓）**：
   ```powershell
   go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...
   ```
2. **Zig 运行时统一构建与单元回归（`tcfg/runtime` 目录）**：
   ```powershell
   zig build test
   ```
3. **工程策略、类型检查、SPDX 头、LF 换行、ECP 门禁与 R00/R01 基线（`tcfg` 仓）**：
   ```powershell
   pnpm run verify
   ```
4. **全产品线回归与迁入的一致性/双后端差分验收语料（`tcfg` 仓，含 `tests/acceptance/`）**：
   ```powershell
   pnpm run test:all
   pnpm run test:acceptance:aot-diff
   ```
5. **SDK 打包完整性、Linux 交叉构建与治理红线复核（`tcfg` 仓）**：
   ```powershell
   pnpm run test:linux-cross
   pnpm run sdk:windows
   ```
   - 核验全部 `tcfg` 生产源码单文件 `<= 1,200` 行（测试文件 `<= 1,500` 行），`typescript` `.go` 单文件 `<= 1,500` 行；
   - 核验 `@no_alloc` / `@no_gc` 与 `S1` 暂存区循环运行期 `GenGc` 分配计数增量为 `0`；
   - 核验 `full` / `stripped` 反射模式与 `--timings` 开关下双独立目录可复现构建字节级一致及 RF-01 一致；
   - 核验 `auditRuntimeDependencyClosure` 确认发布运行时零编译器/LLVM/MLIR/TypeScript/JS-VM 依赖。
