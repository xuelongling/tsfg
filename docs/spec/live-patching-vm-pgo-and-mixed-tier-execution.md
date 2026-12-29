<!-- SPDX-License-Identifier: MIT -->

# tsfg 宿主解耦、批次热重载、`.tpak` 线上热更与解释器 PGO / 首版混合执行技术规格（ECP 2026-0013 + ECP 2026-0014）

状态：planned（Phase 0 源码审计、[`ECP 2026-0013`](../proposals/2026-0013-host-delegation-batch-hot-reload-and-live-patching.md) 与 [`ECP 2026-0014`](../proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md) 草案已就绪）
日期：2026-12-14
涉及仓库：`tcfg`（自研主产品仓，`dev` 基线 `8e98f4b0`）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，`dev` 基线 `e1c870e8de`）
关联基线：[`docs/tsfg-architecture.md`](../tsfg-architecture.md)、[`docs/r01-language-contract.md`](../r01-language-contract.md)、[`docs/r00-engineering-charter.md`](../r00-engineering-charter.md)、[`docs/interpreter-execution-design.md`](../interpreter-execution-design.md)、[`docs/execution-boundary-acceptance.md`](../execution-boundary-acceptance.md)
专项台账：[`docs/plans/active/2026-12-live-patching-and-mixed-tier-vm/plan.md`](../plans/active/2026-12-live-patching-and-mixed-tier-vm/plan.md)

---

## 1. 源码基线审计结论与总体合流架构

### 1.1 基于 `tcfg@8e98f4b0` 与 `typescript@e1c870e8de` 的真实基线校准

两份原始建议书编写于早期 `88c6114` 基线之上；经对当前双仓最新 `dev`（已合入零 Node Zig 主控 CLI `ADR-0023`、`v1.0.0-rc.2/rc.3` 及 `2026-12-v1-p2-p3-roadmap` P2/P3 全部提交）的逐文件源码核查，锁定以下 8 项决定实施方案的关键事实：

1. **生产构建已全量收敛至原生 Zig `tooling/tsfgc/`**：
   - `tooling/project/packager.mjs` 与 `generic-templates.mjs` 仅为 8 个历史 Node 回归测试保留，已退出 Binary SDK；真实 `.tpkg` 打包与挂载位于 `tooling/tsfgc/pkg-manager.zig`（755 LOC）、`pkg-deps.zig`（369 LOC）与 `pkg-tmeta-policy.zig`（465 LOC），工作区构建与 `tsfgc build --watch` 位于 `tooling/tsfgc/workspace-build.zig`（2,264 LOC），热更监听服务位于 `tooling/tsfgc/watch/hot-reload-service.zig`（933 LOC）。
2. **存量高水位文件必须在增量开发前先行拆解（遵守 `<= 1,200` LOC 生产红线）**：
   - `runtime/c-abi/engine.zig`（1,992 LOC）、`runtime/core/values.zig`（1,223 LOC）、`runtime/vm/interpreter.zig`（1,181 LOC）、`compiler/core-ir/unified/bytecode/bc-lower-expr.cpp`（1,198 LOC）、`tooling/tsfgc/args.zig`（1,252 LOC）、`tooling/tsfgc/workspace-build.zig`（2,264 LOC）已越界或逼近上限，必须在 Phase 1 先做零语义变更的模块化拆解。
3. **VM 寄存器栈存在动态联合类型与水位线复用，必须采用"三平面 SoA 分栈"**：
   - `bc-builder.cpp` 当前不是从 MLIR 下沉，而是从 `HirProgram` 直接下沉 `RawFn` 并按作用域水位线复用寄存器编号，且 `bc-lower-stmt.cpp:573` 固定输出 `refRegMask = ~0ULL`。同时 TypeScript 联合类型（`T | null | undefined`、`i32 | string`）、`strict_eq`、`typeof` 与多态容器指令（`ScratchSpan<T>` vs `Array<T>` vs `Span<T>`）依赖运行期 `ValTag`。
   - 因此将 `24 B` `[]TypedVal` 拆为 **`scalar_regs: []align(16) u64`（8 B）+ `ref_regs: []?*GcObject`（8 B）+ `tag_regs: []ValTag`（1 B）** 三平面 SoA，并在 `FnCompiler` 引入标量/引用分池分配 + `predecode.zig` 静态 `may_hold_ref` 位图，既让热算术循环仅触碰 `8 B` `scalar_regs`（单 `64 B` 缓存行 8 个槽位）、纯标量帧在 `GenGc` 扫描中 O(1) 整帧跳过，又 100% 零破坏兼容全部既有 `TSFGR05B` v3 产物。
4. **热分发循环隐藏冷表抖动点**：
   - `runtime/vm/interpreter.zig:777` 当前在**每条指令**无条件读取 `ColdSideTable.origPcAt(pc)` 写 `self.cur_pc`，造成冷热表 L1d 交叉污染；推迟至函数调用、Trap 与 Abort 慢路径按需还原即可彻底消除。
5. **同引擎 `AOT <-> VM` 堆内存已 100% 指针同构，但存在三处状态分裂**：
   - 同一 `TsfgEngineHandle` 下的 `VmInstance` 与 `TsfgRt` AOT 模块已共享同一个 `R06Runtime`（`GenGc` + `ValueArena`），WTF-8 字符串（`.string_obj`）、数组（含 P3 紧凑 `ARRAY_FLAG_PACKED_U8`）、`@value` 盒（`1 + 2*F` scalars + `F` edges）、`Span<T>`（`.span_obj`）、闭包（`.closure_obj`）及 `Vec`/`ScratchSpan` 句柄在内存中完全一致，无需任何字符串重编码或深拷贝。
   - 真正阻碍首版混跑的三处缺陷是：① 模块全局变量分裂在 `vm_inst.globals[slot]` 与单一扁平 `eng.aot.globals[slot]`（且多 `hot-dll` 互相覆盖 `0..M-1`）；② `tsfg_engine_load_module_ex` 未给 VM 模块分配引擎全局 `cell_base`（导致 VM 闭包传入 AOT `call_indirect` 触发 `TRAP_INVALID_HANDLE`）；③ VM 将词法 `env_obj` 放在 `r0`（`param_count == argc + 1`），而 AOT `TsfgHotNativeFn` 通过 `arg1` (`void* env_obj`) 传递。
6. **AOT 内联阻塞点与三档构建配置落点**：
   - `aot-dialect.h:193-208` 的 `TsfgFuncInlinerInterface` 因每个 `FnLowerer` 入口块含 4 条 `llvm.alloca` 阻止了循环体内（非入口块）MLIR 内联，且 `aot-loop-simd.cpp` 未在 `SROA`/`Mem2Reg` 消除 `alloca` 后挂载 LLVM `ModuleInlinerPass`。在 `release-patchable` 与 `release-lto` 中补齐 post-`SROA` LLVM 内联并以扁平 `PatchRedirectTable` 替代 `AutoHashMap + SpinLock` 的 `tsfg_rt_call_hot`，即可兼得原生内联吞吐与 O(1) 热修入口。
7. **`DynamicColumn` 双层 `SoA + AoS` 存储不变量与 `.tmeta` 组件字段缺口**：
   - `runtime/ecs/archetype-storage.zig`（`CHUNK_CAP = 64`，最多 64 组件掩码）中每个 `DynamicColumn` 同时维护 16B 对齐的 `field_buffers`（SoA）与紧凑 `data`（AoS），且 `col.field_specs` 直接借用 `world.schemas.items[comp_id].fields` 切片；而 `bc-encode-tbc.cpp:611` 当前在 `.tmeta` 中仅输出 `{ id, name, numericTypeId, layoutHash }`（未输出 `HirField` 列表），`pkg-tmeta-policy.zig` 亦将 `types` 置空。ECS 原地热迁移必须先补齐 `.tmeta` 组件字段表，并同步重排双层缓冲与 `field_specs` 引用。
8. **Go 前端 `@interpreted` 双门禁与 `TSFGHIR2` 免扩容复用**：
   - 新增 `@interpreted` 必须同步注册到 `compiler/stdlib/tsfg-prelude.d.ts`、`typescript/tsc/internal/tsfg/prelude/prelude.go` 及上游语法门禁 `typescript/tsc/internal/compiler/program.go:2245`（`IsOwnedTsfgFunctionDecorator`）与 `checker/grammarchecks.go`（允许带参 `@interpreted({...})`）；序列化侧可直接复用 `Function.Markers`（已在 `TSFGHIR2` `SECT_STR_REFS` 与 `contracts/hir.schema.json` `0.14.0` 中完整支持，无需改动 `116 B` `FunctionRec` 定长布局）。

### 1.2 统一目标架构图（ECP 2026-0013 × ECP 2026-0014 合流）

```mermaid
flowchart TD
    subgraph CLI ["tooling/tsfgc/ — Zig 0.16 主控 CLI"]
        WATCH["目录树 80ms 防抖监听 + 逆向依赖扩展<br/>(watch/workspace-watcher.zig + hot-reload-service.zig)"]
        PGO_OPT["离线字节码 PGO 重写器<br/>(cmd-optimize-tbc.zig: 内联 + Guard + 宏指令 + 寄存器重排)"]
        TPAK_PK["线上补丁打包与 Ed25519 签发<br/>(cmd-tpak.zig: tsfgc pack-patch)"]
    end

    subgraph CORE_IR ["compiler/core-ir/ — libtsfg_core_ir"]
        BC_EMIT["分池字节码与完整组件 .tmeta 发射<br/>(bc-builder + vcol_* 列算子下沉)"]
        AOT_EMIT["三档 AOT 与跨层跳板生成<br/>(dev-hotreload / release-patchable / release-lto)"]
    end

    subgraph ENGINE ["runtime/ — 纯 Zig 统一引擎底座 (TsfgEngineHandle)"]
        CT["runtime/cross-tier/<br/>统一 cell_base + ModuleGlobalBlock + 零拷贝 AOT<->VM Thunk"]
        VM3["runtime/vm/<br/>三平面 SoA 栈 (scalar/ref/tag) + 回边预算 + Macro + vcol_* SIMD"]
        HR["runtime/hot-reload/<br/>BatchReloadTx 帧末静止点提交 + PatchRedirectTable + .tpak 验签挂载"]
        ECS_MIG["runtime/ecs/ + runtime/gpu/<br/>SoA+AoS 双层原地扩列 + 宿主 Job 委托 + 外部 Vulkan 零拷贝"]
    end

    BC_EMIT --> PGO_OPT --> TPAK_PK
    AOT_EMIT --> ENGINE
    WATCH -->|"patch_batch_stage / patch_batch_native"| HR
    TPAK_PK -->|".tpak (Ed25519 verifyStrict)"| HR
    HR -->|"PatchRedirectTable / FunctionCell"| CT
    CT <-->|"共享 GenGc + ValueArena"| VM3
    HR -->|"帧末静止点迁移"| ECS_MIG
    VM3 ==>|"16B 对齐 field_buffers"| ECS_MIG
```

---

## 2. 模块拆解与单文件 `<= 1,200` LOC 硬边界规划

所有新增与重构模块严格遵守 `tcfg` 生产文件 `<= 1,200` LOC（测试 `<= 1,500` LOC）、`typescript` `.go` 文件 `<= 1,500` LOC：

| 仓库 / 路径 | 动作 | 目标职责与行数预算 |
| :--- | :--- | :--- |
| `runtime/c-abi/engine.zig` | 拆解瘦身 | 保留 `TsfgEngine` 生命周期、`AotExecState`、预算/Trap/Stats/Log（`1,992` -> `~820` LOC） |
| `runtime/c-abi/loader-abi.zig` | 新建（拆出） | `TsfgModule`、`loadModuleEx`、`loadHotLibraryEx`、`unloadModule`、`moduleCall`（`~750` LOC） |
| `runtime/c-abi/host-delegation-abi.zig` | 新建 | 自定义分配器、`tsfg_engine_set_job_dispatcher`、外部 Vulkan 设备与 `VkBuffer` 绑定 C-ABI（`~420` LOC） |
| `runtime/c-abi/hot-reload-abi.zig` | 新建 | `tsfg_engine_commit_pending_hot_reload`、`.tpak` 冷态挂载与回滚、PGO 采集开关 C-ABI（`~460` LOC） |
| `runtime/core/host-types.zig` | 新建（拆出） | 从 `values.zig`（`1,223` -> `~890` LOC）拆出 `TsfgHostApi`、`TsfgHotModuleDesc`、`TsfgTrapInfo`、`TsfgEngineStats`（`~350` LOC） |
| `runtime/vm/reg-file.zig` | 新建 | 三平面 SoA 寄存器栈（`scalar_regs`/`ref_regs`/`tag_regs`）、`OverflowRegFrame` 与零拷贝帧参数切片（`~380` LOC） |
| `runtime/vm/debug-exec.zig` | 新建（拆出） | 从 `interpreter.zig`（`1,181` -> `~780` LOC）拆出 `DebugHook` 单步未融合执行循环（`~320` LOC） |
| `runtime/vm/profiler-pgo.zig` | 新建 | `.tprof`（`TSFGTPRF`）零默认开销采样表与序列化器（`~420` LOC） |
| `runtime/vm/dispatch-macro.zig` | 新建 | `guard_fn_id`、`guard_shape` 与预置 ~64 条 `W^X` 游戏数学/ECS 复合宏指令执行器（`~650` LOC） |
| `runtime/vm/dispatch-simd.zig` | 新建 | `ecs_chunk_len` 与 `vcol_*` 双 ISA（`x86-64-v2` / `avx2`）严格非 FMA 列向量算子（`~720` LOC） |
| `runtime/cross-tier/registry.zig` | 新建 | 引擎级全局 `cell_base` 分配器、统一 `ModuleGlobalBlock` 与 `PatchRedirectTable` 管理（`~520` LOC） |
| `runtime/cross-tier/thunks.zig` | 新建 | 共享 `GenGc`/`ValueArena` 零拷贝 `aot_to_vm_thunk` 与 `vm_to_aot_thunk`（含 `env_obj <-> r0` 与异常/Trap 穿透，`~580` LOC） |
| `runtime/hot-reload/batch-publish.zig` | 新建 | `BatchReloadTx` 全批次预检、`pending_hot_batch` 暂存、帧末原子切槽与多模块拓扑提交（`~560` LOC） |
| `runtime/hot-reload/serve-rpc.zig` | 新建 | 从 `tsfg-runtime-cli.zig`（`1,151` LOC）分流 `patch_batch_stage`、`patch_batch_native` 与迁移 RPC（`~450` LOC） |
| `runtime/hot-reload/tpak-loader.zig` | 新建 | `.tpak` 二进制解包、`Ed25519.Signature.verifyStrict` 验签、冷态挂载与双槽熔断回滚（`~620` LOC） |
| `runtime/ecs/schema-migrate.zig` | 新建 | 基于 `.tmeta` 的 `DynamicEcsWorld` 双层 `SoA + AoS` 原地扩列、默认值填充与 OOM 回滚（`~520` LOC） |
| `runtime/gpu/external-device.zig` | 新建 | 借用宿主 `VkInstance`/`VkDevice`/`VkQueue` 与零拷贝外部 `VkBuffer` 导入（`~360` LOC） |
| `compiler/core-ir/unified/bytecode/bc-lower-calls.cpp` | 新建（拆出） | 从 `bc-lower-expr.cpp`（`1,198` -> `~760` LOC）拆出调用、闭包与 `vcol_*` 列循环下沉（`~580` LOC） |
| `tooling/tsfgc/args-subcommands.zig` | 新建（拆出） | 从 `args.zig`（`1,252` -> `~780` LOC）拆出子命令参数解析（含 `optimize-tbc`、`pack-patch`、`--profile`，`~560` LOC） |
| `tooling/tsfgc/watch/workspace-watcher.zig` | 新建 | 从 `workspace-build.zig`（`2,264` LOC）抽离并升级递归目录树监听、80ms 防抖与逆向依赖图计算（`~640` LOC） |
| `tooling/tsfgc/watch/ecs-schema-diff.zig` | 新建 | 新旧 `.tmeta` `@component` 字段差异与可迁移性静态预检（`~360` LOC） |
| `tooling/tsfgc/cmd-optimize-tbc.zig` | 新建 | `tsfgc optimize-tbc` 离线 PGO 内联、宏指令坍缩、热块拉直与 `TSFGDBG1` 重映射（`~880` LOC） |
| `tooling/tsfgc/cmd-tpak.zig` | 新建 | `tsfgc pack-patch` / `tpak keygen|verify` 线上补丁包构建与 Ed25519 离线签名（`~680` LOC） |

---

## 3. 核心子系统详细技术契约

### 3.1 解释器三平面 SoA 分栈与回边预算外提（ECP 2026-0014 `N1`）

1. **三平面寄存器文件（`runtime/vm/reg-file.zig`）**：
   - `VmRegFile` 持有等长容量（默认 `4,096` 槽位，超限走三平面同步 `OverflowRegFrame`）的三个数组：
     - `scalars: []align(16) u64`（`8 B`/槽）：存放 `bool`、`i32`/`u32`、`i64`/`u64`、`f32`/`f64`（Canonical Quiet NaN 位模式）、`Vec2f` 内联位以及 `ScratchSpan`/`Vec3f..Mat4f`/`ByteReader`/`ByteWriter` 64 位句柄；
     - `refs: []?*gc_mod.GcObject`（`8 B`/槽）：专存引用平面托管对象指针（`.class_instance`、`.value_box`、`.closure_obj`、`.closure_env`、`.array_backing`、`.span_obj`、`.string_obj`、`.map_obj`、`.set_obj`）；
     - `tags: []ValTag`（`1 B`/槽）：维护精确运行期 `ValTag`（`17 B`/槽总占用，较 `24 B` `TypedVal` 缩减 `29%`，而纯标量算术热循环仅加载/写入 `scalars`，单 `64 B` 缓存行有效密度从 `2.6` 提升至 **`8` 个寄存器**）。
   - **编译期分池与预解码静态位图**：
     - `FnCompiler`（`bc-builder.cpp`）将局部临时寄存器水位线拆为 `scalarWatermark` 与 `generalWatermark`，禁止同一局部临时槽位在标量与托管引用之间交叉复用，并准确生成 `refRegMask`（前 64 槽精确掩码）。
     - `predecode.zig` 扫描 `unfused_ops` 计算 `may_hold_ref: std.bit_set.StaticBitSet(512)` 与 `is_pure_scalar_frame: bool`。
   - **移动 GC 零 UAF 黄金不变量**：
     - 凡向 `may_hold_ref.isSet(dst)` 为真的槽位写入非托管值（`const_null`、`const_undef`、`mov` 标量或任意标量指令），必须同步置 `refs[base + dst] = null`；纯标量槽位（`!may_hold_ref.isSet(dst)`）在帧入口已处于 `null` 且永不被写入非空指针，热算术指令无需触碰 `refs`。
     - 所有解引用对象的辅助函数 `getManagedObj(base, reg)` 必须同时校验 `tags[base + reg].isManagedRef()` 与 `refs[base + reg] != null`（修复当前 `field_get`、`clone_obj`、`call_vtable`、`env_get` 仅判 `obj_ptr != null` 的潜在悬空隐患）。
     - `VmInstance.visitVmRoots` 按活跃帧元数据扫描：若 `frame.is_pure_scalar_frame` 为真则 **O(1) 整帧跳过**；否则仅扫描该帧 `refs[base .. base + max_ref_reg + 1]` 中 `tags[i].isManagedRef()` 的非空槽位。
   - **VM 内部零拷贝传参**：同模块/跨 VM 模块 `call_direct`、`call_method`、`call_vtable` 直接在三平面切片间执行 `param_count` 长度 `@memcpy`，消除 `TypedVal[64]` 临时中转数组与帧进出双倍全量 `@memset`。
2. **冷表解耦与基本块物理预算外提（`runtime/vm/interpreter.zig` + `predecode.zig`）**：
   - 从主循环移除每条指令的 `self.cur_pc = func.predecoded.cold.origPcAt(pc)`，仅在跨函数调用、`setTrap` 与 `setAbort` 前按 `origPcAt(pc) + sub_offset` 惰性计算。
   - 将 `limits.debug_hook != null` 拆入 `debug-exec.zig:execUnfusedDebug`，确保 `execFusedFast` 主循环零调试分支。
   - `predecode.zig` 按基本块（入口/跳转目标至首条分支、调用或终止指令）静态汇总 `block_phys_cost: u16`：在块首检查 `if (self.phys_ops + block_phys_cost <= self.limits.physical_instructions)` 一次性累加；当剩余物理预算 `< block_phys_cost` 时，立即沿用既有无缝降级路径切回 `unfused_stream` 逐条步进，**100% 保持 `instructions_executed` 精确计数及 `r01-t-fuel` 相对 `r05-execution-abort-budget` 的优先触发语义**。

### 3.2 统一跨层底座与首版 `.tpkg` / `@interpreted` 混合执行（ECP 2026-0014 `N2`）

1. **`runtime/cross-tier/` 统一注册表与共享全局块（消除三处 Split-Brain）**：
   - `TsfgEngine` 直接持有 `CrossTierRegistry`（不再挂靠 `HotReloadRuntime.attached_vm`）：
     - **全局唯一 `cell_base`**：无论是静态链接 AOT `.obj`（`tsfg_aot_bootstrap`）、动态 `hot-dll`/`hot-so`（`tsfg_engine_load_hot_library_ex`），还是 `.tbc` 模块（`tsfg_engine_load_module_ex` / 内嵌混合 `.tbc` 段），加载时统一分配不重叠的 `[cell_base, cell_base + fn_count)` 引擎级槽位 ID，并写入 `VerifiedModule` / `VmInstance` 与 AOT `g_cell_map_ptr`。VM `OP_MAKE_CLOSURE` 统一发射 `(cell_base + local_fn_idx) | 0x8000_0000`，彻底修复 VM 闭包传入 AOT `call_indirect` 报 `TRAP_INVALID_HANDLE` 的缺陷。
     - **每模块独立且跨层共享的 `ModuleGlobalBlock`**：按 `module_id`（32B SHA-256 或加载序号）在 `TsfgEngine` 内分配 `ModuleGlobalBlock { slots: []TsfgVal, init_flags: []bool }`，由 `GenGc` 统一扫描一次。AOT 模块通过 shim 绑定 `g_global_base_offset`（修复多 `hot-dll` 共享 `0..M-1` 互相覆盖的 bug），同模块的 AOT 代码与 VM `VmInstance` 直接读写同一块 `ModuleGlobalBlock`（零标量拷贝同步）。
2. **零拷贝 `aot_to_vm_thunk` 与 `vm_to_aot_thunk`（`runtime/cross-tier/thunks.zig`）**：
   - 依托共享 `R06Runtime`（`GenGc` + `ValueArena`），所有托管对象指针（字符串、数组、紧凑 `Array<u8>`、`@value` 盒、`Span<T>`、`Map`/`Set`、闭包）与值平面句柄（`Vec2f..Mat4f`、`ScratchSpan<T>`、`ByteReader`/`ByteWriter`）直接按指针/64 位句柄原样传递，零深拷贝（同步统一 `tsfg_rt_alloc_obj` 在 `@value` 类型上标记 `.value_box`）。
   - **词法环境 `env_obj <-> r0` 对齐**：
     - `aot_to_vm_thunk`（签名匹配 `TsfgHotNativeFn`）：若目标 `VerifiedFunction` 带隐藏词法环境参数（`expects_env_param` / `param_count == argc + 1`），将 `arg1` (`env_obj`) 写入新 VM 帧槽位 `r0`，用户实参依次写入 `r1 .. r(argc)`；否则用户实参写入 `r0 .. r(argc-1)`。
     - `vm_to_aot_thunk`：若从闭包调用（`OP_CALL_INDIRECT`）进入则将 `closure.edges[0]` 作为 `env_obj` 传入 `TsfgHotNativeFn`；若从带捕获内部函数直调进入则剥离 `r0` 作为 `env_obj`，其余参数通过栈上 `TsfgVal` 缓冲配合 `LocalRootSliceHook` 锚定移动 GC 根后直调原生函数。
   - **统一 Fuel、受管异常与交替栈回溯**：调用前后双向同步 `eng.aot.fuel <-> vm_inst.fuel`；受管异常在 `vm_inst.exc_val` 与 `eng.aot.exc_val` 间无损桥接；语义 Trap 合并记录 AOT `TsfgAotShadowFrame` / 调试表与 VM `TSFGDBG1` 帧至同一 `TsfgTrapInfo`（最多 8 层跨 Tier 混合调用栈）。
3. **`.tpkg` 包级 `executionTier` 与受控 `@interpreted` 装饰器**：
   - **`tsfg.project.json` 与 `.tpkg`**：支持 `"executionTier": "aot" | "vm"`（默认 `"aot"`）。当 `"aot"` 目标导入 `"vm"` `.tpkg` 包时：
     - 未显式标注 `@interpreted` 的纯泛型模板函数遵循 **Caller-Tier Monomorphization**，在调用方 AOT 编译单元内单态化为原生代码；
     - 普通导出函数与显式 `@interpreted` 函数在 `.tpkg` 中保留预验证 `.tbc` + `.tmeta`，`libtsfg_core_ir` 为 AOT 调用方生成同签名原生跳板符号并绑定至 `aot_to_vm_thunk`，`tsfgc build` 将所有 `"vm"` 包 `.tbc` 聚合封装进主产物旁路/内嵌只读段，在 `tsfg_engine_create` / 模块初始化阶段一次性预解码就绪。
   - **`@interpreted` 语言标记**：在 `compiler/stdlib/tsfg-prelude.d.ts` 与 `typescript/tsc/internal/tsfg/prelude/prelude.go` 声明 `interpreted(options?: { readonly reason?: string; readonly allowInHotLoop?: boolean })`，加入 `program.go:IsOwnedTsfgFunctionDecorator` 与 `grammarchecks.go` 白名单：
     - 与 `@gpu_kernel` 同时标注直接报错 `TSFG-ERR-CONFLICTING-TIER`；
     - 若未声明 `allowInHotLoop: true` 且被 AOT 层 `@system` 或 `@no_gc` 循环体同步调用，前端诊断器发出 `TSFG-WARN-HOT-TIER-CROSSING`；
     - 通过 `Function.Markers`（`"interpreted"` / `"interpreted:allow_hot_loop"`）经 `TSFGHIR2` `SECT_STR_REFS` 无缝传入 `libtsfg_core_ir`。

### 3.3 开发期目录树防抖、`BatchReloadTx` 帧末提交与 ECS `SoA+AoS` 原地热迁移（ECP 2026-0013 `M1 + M2`）

1. **目录树递归监听、80ms 滑动防抖与逆向依赖扩展（`tooling/tsfgc/watch/workspace-watcher.zig`）**：
   - 同时服务 `tsfgc watch` 与 `tsfgc build --watch`：递归纳入工作区源码目录树与全部子包 `tsfg.project.json`（Linux `inotify` / Windows `ReadDirectoryChangesW`，辅以 `(mtimeNs, size)` 快筛 + SHA-256 校验保底，解决当前 `hot-reload-service.zig` 仅监听单入口文件及新文件漏检问题）。
   - 采用 **80ms 滑动静默窗口（Sliding Quiet-Period Debounce）** 聚合批量写盘事件，向常驻 `tsfg-frontend --serve-native` 发送 `OpInvalidatePaths`，赋予单调递增 `batch_generation`。
   - 维护模块级逆向导入图（`callee -> callers`）：当某模块的导出函数签名、闭包捕获布局、效果集或 `@component` Schema 发生变更时，自动将受波及的上游调用方模块一并纳入本批次重编拓扑序列。
2. **`BatchReloadTx` 两阶段提交与帧末静止点 `tsfg_engine_commit_pending_hot_reload`**：
   - **Stage & Verify（后台全批次预检，零线上污染）**：
     - 以单次 `patch_batch_stage`（字节码批次）与 `patch_batch_native`（合并 `hot-dll`/`hot-so` 批次）替代原有的 `for (diff.changed)` 逐函数 RPC 循环：单批次仅执行 **1 次** `verifyAndPredecode` 或 **1 次** `openLibrary` + `tsfg_hot_bind_host_api` / `tsfg_hot_bind_cell_map`，所有目标槽位共享同一个引用计数 `OwnedBcModule` 或 `NativePatchHandle`。
     - 自动分级：纯函数实现变更走 **Fast-Path 批量切槽计划**；含静态状态、`@component` 或跨函数契约变更自动升级为按模块 DAG 拓扑排序的 **Multi-Module Reload Plan**（正式打通 `tooling/tsfgc/watch/module-tx.zig` 与 `runtime/hot-reload/schema-migrate.zig`）。
     - **All-or-Nothing 铁律**：任一函数校验失败、符号缺失或存在不可自动迁移的组件字段冲突，整批暂存立即丢弃并返回聚合诊断，线上 `FunctionCell` 零改动。
   - **Frame-End Quiescent Commit（ECS 帧末静止点原子翻页）**：
     - 预检通过的 `StagedBatch` 存入 `eng.hot.pending_batch` 原子槽。宿主主循环在帧末（所有 ECS 并行波结束、`cur_depth == 0`、帧级 Scratch Arena 重置后）调用新增 C-ABI：
       ```c
       int32_t tsfg_engine_commit_pending_hot_reload(TsfgEngineHandle engine);
       ```
     - 单次获取 `publish_lock`，递增 `global_epoch`，按序执行：① `DynamicEcsWorld` 双层 `SoA+AoS` 列迁移与 `ModuleGlobalBlock` 存活根迁移；② 一次性原子替换本批次全部 `FunctionCell.current` / `CrossTierRegistry` 槽位；③ 按模块依赖拓扑序执行幂等迁移钩子；④ 调用 `reclaimRetired()` 回收 `active_leases == 0` 的退役补丁库。
3. **完整 `.tmeta` 组件反射与 `DynamicEcsWorld` 双层 `SoA + AoS` 原地扩列（`runtime/ecs/schema-migrate.zig`）**：
   - 升级 `bc-encode-tbc.cpp` 与 `pkg-tmeta-policy.zig`，在 `.tmeta` 中完整输出每个 `@component` 的字段布局数组 `fields: [{ name, type, offset, byteSize, alignment, defaultVal }]`、`stride`、`alignment` 与 `layoutHash`。
   - 迁移执行规约（针对 `CHUNK_CAP = 64` 的每个含目标 `comp_id` 的 `DynamicArchetype` / `DynamicChunk`）：
     1. **借用冲突硬拦截**：预扫描若发现任意 `chunk.hasActiveBorrows() == true`，立即拒绝本批次迁移；
     2. **字段映射分类**：同名同类型字段整列 `memcpy`（`chunk.len * elem_size`）；新增字段填充 `.tmeta` 默认值（或零值）；删除字段丢弃旧列；可选安全数值拓宽（`i32 -> i64`、`f32 -> f64`）按列转换；不兼容突变（如 `f32 -> Handle<T>`）在预检阶段直接报错中止；
     3. **双层缓冲 OOM 安全准备与原子切换**：先为所有目标 `DynamicColumn` 分配新的 16B 对齐 `field_buffers` **以及**新的紧凑 `data`（`64 * new_stride`）；全部内存分配与数据拷贝成功后再统一更新 `world.schemas.items[comp_id]`、重绑所有 `col.field_specs` 切片指针、调用 `syncAllToPacked(chunk.len)` 并递增 `last_changed_tick`（保证 `countSoaPackedMismatches == 0`）；若中途任一分配 OOM，直接释放新建临时缓冲并返回错误，原世界 100% 完好。

### 3.4 宿主线程池委托、外部 Vulkan 1.3 零拷贝桥接与 W5 物理 GPU 门禁（ECP 2026-0013 `M3`）

1. **宿主并行波调度委托（`include/tsfg_runtime.h` + `runtime/c-abi/host-delegation-abi.zig`）**：
   ```c
   typedef void (*TsfgParallelRangeFn)(void* task_ctx, uint32_t batch_index, uint32_t worker_slot);

   typedef struct TsfgJobDispatcherDesc {
       uint32_t struct_size;
       uint32_t max_worker_slots; /* 1 .. 256 (WaveCommandQueue.MAX_PENDING_WORKERS) */
       void* host_user_data;
       void (*dispatch_and_wait)(
           void* host_user_data,
           uint32_t batch_count,
           TsfgParallelRangeFn range_fn,
           void* task_ctx
       );
   } TsfgJobDispatcherDesc;

   int32_t tsfg_engine_set_job_dispatcher(
       TsfgEngineHandle engine,
       const TsfgJobDispatcherDesc* dispatcher /* NULL restores internal WorkStealingJobSystem */
   );
   ```
   - 运行时按 `max_worker_slots`（上限 `256`）预分配独立 `ValueArena` 与 64B 对齐 `PaddedWorkerBuffer`。在 `range_fn` 跳板入口保存并绑定宿主线程当前 TLS `tls_current_worker_arena` 与 `tls_current_worker_id = worker_slot`（同时修复 `query-engine.zig:947` 单 worker 确定性分支漏绑 TLS Arena 的缺陷），退出时恢复原 TLS。并行波屏障处继续按 `CommandKey(system_idx, chunk_id, row_idx, local_seq)` 排序重放，确保宿主线程池与内置 `WorkStealingJobSystem` 的帧世界指纹 **100% 逐位一致**。
2. **外部 Vulkan 1.3 借用模式与零拷贝 `VkBuffer` 互操作（`runtime/gpu/external-device.zig`）**：
   ```c
   typedef struct TsfgExternalVulkanDesc {
       uint32_t struct_size;
       uint32_t queue_family_index;
       void* vk_instance;
       void* vk_physical_device;
       void* vk_device;
       void* vk_queue;
       void* get_instance_proc_addr; /* PFN_vkGetInstanceProcAddr */
       void* host_queue_lock_ctx;
       void (*lock_queue)(void* ctx);   /* optional host queue serialization hook */
       void (*unlock_queue)(void* ctx); /* optional host queue serialization hook */
   } TsfgExternalVulkanDesc;

   int32_t tsfg_engine_bind_external_vulkan(
       TsfgEngineHandle engine,
       const TsfgExternalVulkanDesc* vk_desc
   );

   int32_t tsfg_gpu_import_external_buffer(
       TsfgEngineHandle engine,
       void* vk_buffer,
       uint64_t offset_bytes,
       uint64_t size_bytes,
       uint32_t flags,
       uint32_t* out_buffer_handle
   );
   ```
   - `VulkanGpuDevice` 增加 `owns_loader`、`owns_instance`、`owns_device` 标志：借用模式下**严禁调用 `setEnv("VK_ICD_FILENAMES")`**，且 `deinit()` 仅销毁 `tsfg` 自建的 `VkDescriptorPool`、`VkCommandPool` 与 `VkPipelineCache`，绝不销毁宿主 `VkDevice` / `VkInstance`。外部 `VkBuffer` 直接包装为无自有 `VkDeviceMemory` 的 `BoundBuffer` 参与 `@gpu_kernel` 多趟计算派发。
   - **W5 物理 GPU 认证测试集**：保留 Mesa Lavapipe 作为无头 CI 必过门禁，新增物理驱动一致性套件（覆盖 `WorkgroupShared` 对齐、`gpuWorkgroupBarrier()` 可见性、`gpuAtomicAdd` 归约与多趟 SSBO 屏障），在 NVIDIA、AMD、Intel 真实硬件驱动上执行准入认证。

### 3.5 情景跑测字节码 PGO（`.tprof`）与 `DynamicChunk` 整列 SIMD 算子（ECP 2026-0014 `N3 + N4`）

1. **`.tprof`（`TSFGTPRF` v1）采集与 `tsfgc optimize-tbc` 离线重写**：
   - **零默认损耗采集**：仅当指定 `tsfgc run --collect-profile=<path.tprof>` 或调用 `tsfg_engine_enable_bytecode_pgo_capture(eng, 1)` 时切换到带计数器的采样循环（`profiler-pgo.zig`），记录每个函数的调用频次、基本块/4..16 指令 N-gram 热度、`cond_br` 跳转偏斜度、间接/虚调用目标 `function_id` 频次、字段访问 `numeric_type_id` 单态分布与 `@system` Chunk 迭代占比。
   - **离线 PGO 重写（`tooling/tsfgc/cmd-optimize-tbc.zig`）**：
     - **带守卫跨小函数内联**：对高频单态调用前置 `guard_fn_id` / `guard_shape`（新磁盘操作码 `174..175`）并内联展开被调体；一旦运行期未覆盖路径触发 Guard Miss，通过 `ColdSideTable.origPcAt(pc)` 零风险跳回 `unfused_stream`，并在连续失配达阈值（默认 8 次）后置位冷多态粘滞位防止反复退化抖动。
     - **预置 `W^X` 复合宏指令映射**：在 `runtime/vm/dispatch-macro.zig` 内置约 64 条高频游戏数学与 SoA 访存宏指令（磁盘操作码 `176..183` + `imm32` 子码，涵盖 `vec2/vec3` 无 FMA 乘加/点积、`clamp_lerp_f32`、`soa_load2_arith_store`），使线上 `.tpak` 无需修改已签名底包机器码即可获得多步寄存器融合吞吐。
     - **热块线性拉直与局部寄存器重编号**：仅对局部寄存器区间 `param_count .. reg_count - 1` 执行热度重排（严格保护 `0 .. param_count - 1` 调用约定与 `call_*`/`array_new`/`vec_op`/`scratch_write` 的连续操作数块 `[a .. a + k)`），同步重映射 `ExceptionHandler` 区间、按严格升序重排 `TSFGDBG1` 行号表并重算 48B 头 SHA-256，确保产物 100% 通过标准 `verifyAndPredecode`（含 3 色 DFS 燃料无环校验）。
2. **`DynamicChunk` 整列向量化字节码算子（`vcol_*`，磁盘操作码 `184..195`）**：
   - 修复 `bc-lower-stmt.cpp:318` 现存缺陷：新增 `OP_ECS_CHUNK_LEN`（`184`）读取 `VmInstance.ecs_chunks[chunk_ctx].row_count`，打通标量 VM `@system` 循环。
   - 当 Core IR 或 PGO 证明解释器层 `@system` 内层循环无跨行依赖且无 `GenGc` 分配时，下沉为列向量操作码：`vcol_add_f32`、`vcol_sub_f32`、`vcol_mul_f32`、`vcol_mad_f32`、`vcol_min_f32`、`vcol_max_f32`、`vcol_clamp_f32`、`vcol_integrate_2d_f32`、`vcol_integrate_3d_f32`、`vcol_dampen_vel_f32`、`vcol_cmp_mask`、`vcol_select_f32` 及带首行精确除零预检的 `vcol_div_i32`。
   - **严格 `VM === AOT` 位级等价与借用安全（`runtime/vm/dispatch-simd.zig`）**：
     - 校验 `!col.writable`（触发 `r01-t-borrow-conflict`）与输入输出列切片部分重叠别名（允许 `dst.ptr == a.ptr` 同址逐元素更新，其余重叠退回标量行序）。
     - 直接操作 `DynamicColumn.field_buffers`（`align(16)`，`stride == elem_size`；若遇外部 `stride != elem_size` 的 `EcsColSlice` 自动回退跨步标量循环），通过 `isa_dispatch.activeIsa()` 分派 `x86-64-v2`（4 路 `@Vector(4, f32)`）与 `avx2`（8 路 `@Vector(8, f32)`，置于独立 target-feature 函数内确保 `x86-64-v2` 机器零非法 YMM 指令）。
     - 全程 `@setFloatMode(.strict)`：**`vcol_mad_f32` 严格拆为先 `tmp = b * c` 单步舍入、再 `a + tmp` 单步舍入（严禁硬件 FMA）**；每批向量写入前执行 `@reduce(.Or, res != res)` 冷分支检查，将任何 NaN 通道规范化为 `0x7fc00000` / `0x7ff8000000000000`。
     - **精确 Semantic Fuel 对齐**：处理 `N` 行 Chunk 时精确扣减与标量 `ecs_for_query` 完全一致的 `N + 1` 点 Semantic Fuel；若剩余 `fuel < N + 1`，仅执行前 `fuel` 行并在第 `fuel` 行精确触发 `r01-t-fuel`。

### 3.6 三档 AOT 编译配置、`PatchRedirectTable` 与 `.tpak` 线上热更（ECP 2026-0013 `M4`）

1. **三档 AOT 编译配置（`--profile=dev-hotreload | release-patchable | release-lto`）**：
   - **`dev-hotreload`**：全函数经由 `CrossTierRegistry` / `FunctionCell` 间接槽位调用，支持任意内部或导出函数毫秒级开发热更。
   - **`release-patchable`（商业发版默认档）**：
     - 模块内部非导出辅助函数采用直接静态 `func::CallOp`，并在 `aot-loop-simd.cpp` 的 `SROA`/`Mem2Reg` 消除入口 `alloca` 之后运行 LLVM `ModuleInlinerPass`，彻底解锁热循环跨函数内联与 SSE2/AVX2 向量化；
     - 仅在 `@system` 核函数入口与模块导出函数边界生成静态缓存行对齐的扁平指针表 **`PatchRedirectTable`**（单次内存指针读取 `g_patch_redirect_table[slot_id](...)`，零 `AutoHashMap` 查找、零 `SpinLock` 租约开销，未打补丁时指向底包原生符号，稳态损耗 `<= 1.5%`）。
   - **`release-lto`**：全模块直接静态调用，非导出函数标记 `InternalLinkage` 参与跨函数内联、死代码消除与 LLD LTO，不生成 `PatchRedirectTable`（仅保留 `.tweak.json` 数据热调）。
2. **`.tpak` 二进制补丁包格式、强制 Ed25519 验签与冷态挂载回滚**：
   - **二进制布局**：
     - `TpakHeader (64 B)`：魔数 `0x4B415054` (`"TPAK"`)、`format_version: u16 (1)`、`flags: u16`（平台掩码与可选原生段标志）、`patch_seq: u64`、各段 `(offset: u32, byte_len: u32)` 描述表；
     - `SignatureBlock (64 B)`：离线构建私钥对 `TpakHeader[0..64] + PatchManifest` 签发的 RFC 8032 Ed25519 签名；
     - `PatchManifest`：目标底包 `base_abi_hash: [32]u8`、最低 `TSFG_RUNTIME_ABI_VERSION`、受影响模块拓扑表、`slot_id -> patched_fn_id` 重定向映射表及 `BytecodeSection` / `MetadataSection` / `SignedNativeSection` 各自的 `SHA-256` 摘要；
     - `BytecodeSection`：所有热修/新增函数的 `TSFGR05B` v3 字节码（可经 3.5 节 PGO 与 `vcol_*` 列算子优化，全平台 `W^X` 通用）；
     - `MetadataSection`：完整或差分 `.tmeta`（含 `@component` 字段布局与参数表）；
     - `SignedNativeSection`（可选，仅开放平台）：iOS 与主机目标在 `tsfgc pack-patch` 与运行时编译期双重硬禁止。
   - **冷态挂载与熔断回滚 C-ABI**：
     ```c
     int32_t tsfg_engine_mount_patch_package(
         TsfgEngineHandle engine,
         const uint8_t* tpak_bytes,
         size_t tpak_len,
         const uint8_t ed25519_pubkey[32]
     );
     int32_t tsfg_engine_rollback_patch_package(TsfgEngineHandle engine);
     ```
     - 严格限定在 `DynamicEcsWorld` 实例化前（启动/登录大厅冷态）调用；按 **"头边界校验 -> `std.crypto.sign.Ed25519.Signature.verifyStrict` 验签 -> `base_abi_hash` 与单调 `patch_seq` 防降级校验 -> 各段 SHA-256 校验 -> 全量 `verifyAndPredecode` 字节码静态验证 -> 原子改写 `PatchRedirectTable` 至 `aot_to_vm_thunk`"** 顺序 fail-closed 执行。
     - 维护 `active_tpak` 与 `last_known_good_tpak`：若新补丁首次进入世界触发未捕获 `TsfgTrapCode` 或启动崩溃哨兵告警，可一键调用 `tsfg_engine_rollback_patch_package` 原子回退至上一良态补丁或纯净底包 AOT。
   - **跨平台 ARM64 帧同步前置规范**：所有严格确定性模式下的超越数学函数（`sin`、`cos`、`atan2`、`pow`、`sqrt` 等）统一收敛至 `runtime/core/numeric-ops.zig` 纯软件确定性实现（禁止直接透传宿主 OS `libm`），并在 ARM64 后端锁定 Canonical Quiet NaN、禁用隐式 FMA 与 FTZ/DAZ，保障 iOS（`.tpak` 字节码态）与 PC/Android（AOT 原生态）跨端联机 10,000+ 帧零漂移。

---

## 4. 分阶段实施路线、ECP 准入边界与全量验收矩阵

结合两份提案的底层依赖关系（先夯实三平面 VM 栈 → 打通统一跨层底座与首版混跑 → 落地开发期批次热重载与 ECS 原地扩列 → 开放宿主 Job/Vulkan 委托 → 叠加 `.tprof` PGO 与 `vcol_*` SIMD → 收口三档 AOT 与 `.tpak` 商业线上热更），划分为 **6 个正交阶段（12 个可独立交付切片 `S1`–`S12`）**：

| 阶段 | 切片 | 核心交付内容 | 对应提案节点 | ECP 门禁要求 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 1** | `S1`、`S2` | 高水位文件拆解（`<= 1,200` LOC）+ VM 三平面 SoA 分栈、`may_hold_ref` O(1) GC 跳帧、冷表解耦与回边预算外提 | ECP-0014 `N1` | `ECP: none` |
| **Phase 2** | `S3`、`S4` | `runtime/cross-tier/`（统一 `cell_base` + `ModuleGlobalBlock` + 零拷贝 `AOT<->VM` Thunk）+ `.tpkg` `executionTier` 与 `@interpreted` 首版混跑 | ECP-0014 `N2` | `ECP: none`（内部建设）；触及 `contracts/` 前须 `ECP 2026-0014` `accepted` |
| **Phase 3** | `S5`、`S6` | 目录树 80ms 防抖监听、`BatchReloadTx` 两阶段帧末静止点提交 + 完整 `.tmeta` 组件反射与 `DynamicColumn` `SoA+AoS` 原地热迁移 | ECP-0013 `M1`、`M2` | 触及 `contracts/tmeta.*` / `compiler-service.*` 前须 `ECP 2026-0013` `accepted` |
| **Phase 4** | `S7`、`S8` | 宿主线程池 `TsfgJobDispatcherDesc` 委托 + 外部 Vulkan 1.3 借用/零拷贝 `VkBuffer` 桥接与 W5 物理 GPU 验收套件 | ECP-0013 `M3` | `ECP: none`（若更新 `contracts/abi.*` 或 CI workflow 则引用已批 `ECP 2026-0013`） |
| **Phase 5** | `S9`、`S10` | `.tprof` 情景采样器、`tsfgc optimize-tbc` 离线 PGO（带 Guard 内联 + ~64 预置宏指令）+ `DynamicChunk` `vcol_*` 双 ISA 零 FMA 列向量算子 | ECP-0014 `N3`、`N4` | 引用已批 `ECP 2026-0014` |
| **Phase 6** | `S11`、`S12` | 三档 AOT（`dev-hotreload` / `release-patchable` `PatchRedirectTable` / `release-lto` post-`SROA` 内联）+ `tsfgc pack-patch` 与 `.tpak` Ed25519 冷态挂载/熔断回滚 + 双 ADR 归档 | ECP-0013 `M4` | 引用已批 `ECP 2026-0013` |

详细分阶段执行清单、改动文件列表与量化验收命令见 [`docs/plans/active/2026-12-live-patching-and-mixed-tier-vm/`](../plans/active/2026-12-live-patching-and-mixed-tier-vm/plan.md)。
