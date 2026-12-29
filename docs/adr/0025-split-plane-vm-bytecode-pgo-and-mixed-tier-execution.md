---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# 三平面分栈解释器、离线字节码 PGO、`vcol_*` 列向量算子与首版混合执行

Owner `@ifeuille` 于 2026-12-14 接受 [ECP 2026-0014](../proposals/2026-0014-vm-unboxing-bytecode-pgo-and-mixed-tier-execution.md)（基线 `tcfg@01d09bf8`、`typescript@e1c870e8de`），确立纯 Zig 字节码虚拟机作为 `W^X` 合规常驻生产执行层及首版 `AOT + VM` 混合打包架构的四项长期决策（详细规格见 [技术规格](../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)）：

1. **三平面 SoA 寄存器文件、静态引用位图与回边物理预算外提（`runtime/vm/{reg-file,predecode,dispatch-fast,debug-exec}.zig`、`compiler/core-ir/unified/bytecode/bc-builder.cpp`）**：
   - 将原 24 字节 AoS `[]TypedVal` 寄存器栈拆分为三条连续数组：`scalars: []align(16) u64`（8 B/槽，单条 64 B 缓存行容纳 8 个标量寄存器）、`refs: []?*GcObject`（8 B/槽）与 `tags: []ValTag`（1 B/槽），在保留 100% `TSFGR05B` v1/v2/v3 联合类型与多态指令兼容的同时降低 29% 槽位占用。
   - `FnCompiler` 隔离标量与引用临时寄存器水位线并计算不动点 `refRegMask`（消除旧 `~0ULL` 硬编码）；`predecode.zig` 推导 `may_hold_ref`（512 位静态位图）与 `is_pure_scalar_frame`。向 `may_hold_ref` 槽位写入非托管值时同步清零 `refs[slot] = null`，所有对象解引用同时校验 `tags[slot].isManagedRef()` 与 `refs[slot] != null`，确保移动 GC 零 UAF；纯标量帧在 `visitVmRoots` 中 O(1) 整帧跳过，实测混合栈 GC 槽位扫描量下降 `98.48%`（`600/39,600`）。
   - 热循环移除每条指令的 `ColdSideTable.origPcAt` 访问（改为调用/Trap/Abort 慢路径惰性还原），将 `DebugHook` 单步隔离至 `debug-exec.zig`，按基本块静态汇总 `block_phys_cost` 并在剩余预算不足时精准退化至 `execUnfusedFrom`，维持 `instructions_executed`、`r01-t-fuel` 优先级与 `TSFGDBG1` 源码锚点完全一致。实测 `ReleaseSafe` 编译 TS 标量热循环较 24 B AoS 融合基线提速 `2.37x`（`ReleaseFast` 融合纯标量路径较未融合基线 `10.03x`）。

2. **引擎级统一零拷贝跨层底座与 `.tpkg` / `@interpreted` 首版混跑（`runtime/cross-tier/{registry,module-globals,thunks}.zig`、`compiler/stdlib/tsfg-prelude.d.ts`、`typescript/tsc/internal/tsfg/`、`tooling/tsfgc/pkg-manager.zig`）**：
   - 将跨层基础设施提升为 `TsfgEngine` 直接拥有的 `CrossTierRegistry`：为静态 AOT `.obj`、动态 `hot-dll`/`hot-so` 与 `.tbc` 模块统一分配引擎全局不重叠 `cell_base`（`0x2000_0000+` AOT、`0x3000_0000+` VM、`0x1000_0000+` 动态槽位）与每模块隔离且同模块跨层共享的 `ModuleGlobalBlock`（由 `GenGc` 统一扫描），根治多补丁库全局槽位 0 覆盖与 VM 闭包传入 AOT `call_indirect` 触发 `TRAP_INVALID_HANDLE` 的结构分裂。
   - `aotToVmThunk` / `vmToAotThunk` / `vmToVmThunk` 依托共享 `R06Runtime`（`GenGc` + `ValueArena`）直接零拷贝传递托管对象指针（WTF-8 字符串、数组与紧凑 `Array<u8>`、`@value` 盒、`Span<T>`、`Map`/`Set`、闭包）与值平面句柄，自动完成词法环境 `env_obj <-> r0` 对齐、双向燃料与受管异常同步、`LocalRootSliceHook` 移动 GC 锚定及最多 8 层跨层混合 `TsfgTrapInfo` 回溯（64 轮强制移动 GC `AOT -> VM -> AOT` 压测零泄漏零 UAF）。
   - `tsfg.project.json` 与 `tsfg.package` `1.1.0`（`.tpkg`）引入 `"executionTier": "aot" | "vm"`（默认 `"aot"`，非法值报 `r12-execution-tier-invalid`）与 Caller-Tier 泛型单态化（`"aot"` 调用方实例化 `"vm"` 包中未标记 `@interpreted` 的泛型时直接原生特化）；前奏与 Go 前端引入 `@interpreted({ reason?, allowInHotLoop? })`（复用 `TSFGHIR2` `Function.Markers` 零结构扩容），与 `@gpu_kernel` 冲突报错 `TSFG-ERR-CONFLICTING-TIER`，热循环未显式许可跨层发出 `TSFG-WARN-HOT-TIER-CROSSING`。

3. **零默认开销 `.tprof`（`TSFGTPRF` v1）采样与 `tsfgc optimize-tbc` 离线字节码 PGO（`runtime/vm/{profiler-pgo,dispatch-macro}.zig`、`tooling/tsfgc/{cmd-optimize-tbc,optimize-tbc-passes}.zig`）**：
   - 保持零运行期动态机器码生成（No Runtime JIT，`W^X` 100% 合规）。仅在显式开启 `--collect-profile` / PGO 采样时进入 `execUnfusedProfiled`，输出 116 字节 SHA-256 校验头的规范 `.tprof` 档案（记录热 PC、分支偏斜、单态调用目标与对象 `type_id` 形状、操作数标签及 ECS 列权重）。
   - `tsfgc optimize-tbc` 离线执行单态 Guard（`174` `guard_fn_id`、`175` `guard_shape`）+ 热叶函数内联、活性证明坍缩至 64 条预置严格非 FMA `W^X` 宏指令（`176..183`，每组 8 子码）、分支窥孔与局部寄存器紧缩，同步重映射 `ExceptionHandler` 与升序 `TSFGDBG1` 行号表并重算 48 B 字节码头 SHA-256。运行期 Guard Miss 零风险退化回 `unfused_stream` 精确原 PC，连续失配 8 次自动置位抗抖动粘滞位。实测宏坍缩热循环较 S2 融合再提速 `1.40x`（较未融合 `10.89x`），260 轮 `.tprof` + 260 轮 `.tbc` Fuzz 零崩溃。

4. **ECS `OP_ECS_CHUNK_LEN` 与 `DynamicChunk` 双 ISA 零 FMA `vcol_*` 列向量字节码算子（`runtime/tsfg-bytecode.zig`、`runtime/vm/dispatch-simd.zig`、`compiler/core-ir/unified/bytecode/`）**：
   - 在 `TSFGR05B` v3 分配磁盘操作码 `184..195`：`184` `ecs_chunk_len`（修复标量 VM `@system` 循环读取 `DynamicChunk.row_count`）与 11 条整列算子 `185` `vcol_add_f32`、`186` `vcol_sub_f32`、`187` `vcol_mul_f32`、`188` `vcol_div_f32`、`189` `vcol_mul_add_f32`、`190` `vcol_scale_add_f32`、`191` `vcol_add_i32`、`192` `vcol_sub_i32`、`193` `vcol_mul_i32`、`194` `vcol_div_i32`、`195` `vcol_add_f64`。
   - `dispatch-simd.zig` 直接在 16 字节对齐的 `DynamicColumn.field_buffers` 上通过 `isa_dispatch.activeIsa()` 分派 `x86-64-v2`（4 路）与 `avx2`（8 路），严格锁定 `@setFloatMode(.strict)` 两步独立非 FMA 舍入与冷分支 Canonical Quiet NaN 规范化，先验 `!col.writable`（`r01-t-borrow-conflict`）与切片部分重叠回退，在 `vcol_div_i32` 维持严格首行异常 Trap 顺序，并精确扣减与标量循环等价的 `N + 1` 点 Semantic Fuel，在 100% `W^X` 字节码形态下逼近原生 AOT SIMD 吞吐。

边界约束：全部离线 PGO 重写归属开发工具链 `tooling/tsfgc/`，发布运行时 `tsfg_runtime` 保持纯 Zig 零编译器依赖且禁止 `PROT_EXEC` 运行期代码生成；所有 PGO/宏/`vcol_*` 产物均须经 `verifyAndPredecode` 加载前全量校验，且可通过 `--no-pgo` 或 `use_superinstructions = false` 无损回退至未融合字节码语义。配套在 `contracts/registry.json` 正式注册 `tsfg.r05-bytecode` `3.1.0` 与 `tsfg.package` `1.1.0`。
