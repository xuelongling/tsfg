<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — 高水位文件拆解、VM 三平面 SoA 分栈与回边预算外提（`S1`、`S2`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：done（`ECP 2026-0013` / `ECP 2026-0014` 已于 `0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8` 签批接受；`S1` 已于 `1685a64666cb7636985383eef7c7ecaf48f60c6d` 落地；`S2` 已完成并通过全量验收）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S1`：存量超限/临限文件零语义变更拆解（`<= 1,200` LOC 硬门禁前置，**Done**）

- [x] **运行时 C-ABI 与核心值类型拆解**：
  - `runtime/c-abi/engine.zig`：`1,992 -> 858` LOC；拆出模块加载与热调用至 `runtime/c-abi/loader-abi.zig`（`888` LOC），并将 Scratch Arena C-ABI 与统计/剖析接口迁入 `runtime/c-abi/vec-binary-abi.zig`（`188 -> 337` LOC）；全部 `152/152` 导出 `tsfg_*` C-ABI 符号保持一致。
  - `runtime/core/values.zig`：`1,223 -> 846` LOC；拆出宿主互操作/能力表/注册表/边界结构体至 `runtime/core/host-types.zig`（`426` LOC）并保留全部 `pub` 重导出。
  - `runtime/vm/interpreter.zig`：`1,181 -> 930` LOC；拆出 `DebugHook` 单步慢路径、Trap/Abort 栈帧采集与可重入调用入口至 `runtime/vm/debug-exec.zig`（`324` LOC）。
- [x] **Core IR 字节码下沉与 CLI 高水位拆解**：
  - `compiler/core-ir/unified/bytecode/bc-lower-expr.cpp`：`1,199 -> 721` LOC；拆出闭包、调用、构造、属性/ECS 访问、`seq` 与 `ecs_cmd` 下沉至 `compiler/core-ir/unified/bytecode/bc-lower-calls.cpp`（`522` LOC）与 `compiler/core-ir/unified/bytecode/bc-lower-calls.h`（`19` LOC），同步更新 `compiler/core-ir/sources.json`（`CMakeLists.txt` 动态读取 `sources.json`）。
  - `tooling/tsfgc/args.zig`：`1,253 -> 663` LOC；拆出子命令参数解析至 `tooling/tsfgc/args-subcommands.zig`（`597` LOC）。
  - `tooling/tsfgc/workspace-build.zig`：`2,265 -> 795` LOC；拆出清单解析 `tooling/tsfgc/workspace-manifest.zig`（`654` LOC）、依赖图拓扑排序 `tooling/tsfgc/workspace-graph.zig`（`359` LOC）、增量缓存 `tooling/tsfgc/workspace-cache.zig`（`219` LOC）与监听循环 `tooling/tsfgc/watch/workspace-watcher.zig`（`348` LOC）。
  - 同步将全部新增 `runtime/`、`compiler/core-ir/` 与 `tooling/tsfgc/` 生产源文件按规范排序注册至 `eng/build-inputs.json`（`335` 项）。
- [x] **`S1` 验证记录**：
  - 17 个触达/新增生产文件全部 `<= 930` LOC（均低于 `<= 1,000` 目标与 `<= 1,200` 硬门禁）。
  - Core IR CMake 重建通过（产出 `bc-lower-calls.cpp.o`、`libtsfg_core_ir.so` 与 `tsfg-core-ir`）。
  - `runtime/`：`zig build test` `188/188` pass（`15/15` steps）；`zig build` `10/10` steps pass；静态库 `152/152` `tsfg_*` 导出符号与拆解前完全一致。
  - `tooling/tsfgc/`：`zig build test` `24/24` pass（0 遗漏测试）；`zig build -Dtarget=x86_64-linux-gnu` `4/4` steps pass。
  - R00 门禁：`node --test tests/r00/ecp-gate.test.mjs tests/r00/workspace-policy-cli.test.mjs` `51/52` pass（`0` fail，`1` CI-only skip）；`eng/build-source-policy.mjs`（`verifyPortablePaths`、`verifyLineEndingAttributes`、`verifyTrackedText`、`verifyFirstPartyLicense`）与 `eng/ecp-gate.mjs` 0 错误。

## 2. 切片 `S2`：VM 三平面 SoA 寄存器文件、`may_hold_ref` 跳帧与回边物理预算外提（ECP-0014 `N1`，**Done**）

- [x] **编译期分池寄存器分配（`compiler/core-ir/unified/bytecode/bc-builder.{h,cpp}`、`bc-lower-stmt.cpp`）**：
  - 将 `FnCompiler` 单一临时寄存器水位线改造为标量槽位与通用/引用槽位隔离分配（`regBankUsed[512]`、`allocScalarReg` / `allocRefReg` / `allocTypedReg` / `rewindTempRegs`），避免同一局部临时槽位在标量与托管引用间交叉复用，并以不动点 `computeAccurateRefRegMask()` 输出真实 `refRegMask`（纯标量函数输出 `0`，消除旧 `~0ULL` 硬编码）。
- [x] **三平面 SoA `VmRegFile` 与零 UAF 移动 GC 扫描（`runtime/vm/reg-file.zig`、`types.zig`、`predecode.zig`、`interpreter.zig`、`dispatch-*.zig`、`debug-exec.zig`、`patch-manager.zig`）**：
  - 新建 `runtime/vm/reg-file.zig`（`599` LOC）：以 `scalars: []align(16) u64`（8 B）+ `refs: []?*gc_mod.GcObject`（8 B）+ `tags: []ValTag`（1 B）替代 `reg_stack: []TypedVal`（24 B），同步升级 `OverflowRegFrame` 与零拷贝 `CallArgs`。
  - 在 `runtime/vm/predecode.zig`（`882` LOC）扫描 `unfused_ops` 计算 `may_hold_ref: StaticBitSet(512)`、`max_ref_reg` 与 `is_pure_scalar_frame: bool`：
    - 写入非托管值到 `may_hold_ref` 槽位时置 `refs[base + dst] = null`；纯标量槽位热路径零 `refs` 写入；
    - 统一通过 `getManagedObj` / `getStringObj` 同时校验 `tags` 与 `refs != null`（消除 `const_null`/`i32` 覆写旧对象寄存器后的悬空指针风险）；
    - `VmInstance.visitVmRoots` -> `VmRegFile.visitRoots` 对 `is_pure_scalar_frame` 帧执行 O(1) 整帧跳过（`0` 槽位扫描），其余帧按 `@ctz` 稀疏遍历 `may_hold_ref` 置位槽位；支持多态调用返回托管对象时的 `promoteSlotToRef` 动态升格；
    - VM 内部调用直接通过三平面切片 `@memcpy` 传参，仅在 `HotDispatchHook` / `HostFnHook` / `ExecutionOutcome` / `DebugLocalSnapshot` 边界按需拼装 `TypedVal`。
- [x] **冷表解耦、基本块 `block_phys_cost` 外提与快速执行循环（`runtime/vm/predecode.zig`、`dispatch-fast.zig`、`interpreter.zig`、`dispatch-super.zig`）**：
  - 新建 `runtime/vm/dispatch-fast.zig`（`548` LOC）：提供纯标量零 `refs`/冷表访问快循环 `execFusedPureScalar`、通用融合块循环 `execFusedGeneralFrom` 与精确回退循环 `execUnfusedFrom`。
  - 移除每条指令的 `ColdSideTable.origPcAt(pc)` 访问，改为在子函数调用、冷 `noinline` `trapAt` / `trapAtOrigPc` / `abortAt` 前惰性还原 `self.cur_pc = origPcAt(pc) + sub_offset`（精确还原融合指令 `sub_offset > 0` Trap 的 `fail_pc` 与 `SourceSpan`）。
  - 在 `predecode.zig` 预计算融合基本块元数据 `BlockMeta`（`phys_cost` / `end_pc`），块首/回边一次检查物理预算并在 `phys_ops + blk_cost > physical_instructions` 时精确退回 `execUnfusedFrom`，实现 `physical_instructions`（`1..65` 穷举）与 `semantic_fuel`（`1..12`）与未融合流 100% 逐位一致。
  - 新建 `runtime/vm/tests-unboxing.zig`（`551` LOC），同步将 `runtime/vm/dispatch-fast.zig` 与 `runtime/vm/reg-file.zig` 注册至 `eng/build-inputs.json`（`337` 项）。

## 3. 验收门禁（Phase 1 全量通过）

1. [x] **Core IR 与运行时全量单测**：Core IR CMake 重建通过（`libtsfg_core_ir.so` 与 `tsfg-core-ir` 已同步）；`runtime/` `zig build test -j1` **`291/291` pass**（`15/15` steps，含 `tests-unboxing.zig` 6 项单测：3 平面不变量、70 轮移动 GC `Foo | null | i32` 覆写零 UAF 压测、O(1) 纯标量跳帧与 `>= 50%` 槽位扫描降幅、动态引用槽位升格、`physical_instructions` `1..65` / `semantic_fuel` `1..12` + `sub_offset > 0` 精确回退与数值热循环基准）；`tooling/tsfgc/` `zig build test -j1` **`24/24` pass**。
2. [x] **性能与 GC 实测**：
   - `ReleaseFast` 标量热循环（`2,000,000` 迭代 / `26,000,008` 字节码指令）：3 平面 SoA 融合纯标量路径 `41.274 ms`（`629.9 Mops/s`）vs 未融合基线 `413.973 ms`（`62.8 Mops/s`）= **`10.03x`**；
   - `ReleaseSafe` 实测编译 TypeScript `sumScalar`（`5 x 500,000` 迭代，`tsfg-frontend` -> `tsfg-core-ir` -> `tsfg-vm --bench`）：S2 后 `165.00 ms` vs S2 前 24B AoS 融合基线 `390.44 ms` = **`2.37x`**（超越 `>= 2.2x` 目标；较未融合 `733.90 ms` 提速 `4.45x`）；混合对象循环 `sumMixed` `414.98 ms` vs S2 前 `452.79 ms`（较未融合 `826.83 ms` 提速 `1.99x`）；
   - `GenGc` 根扫描降幅（11 帧混合栈含 9 纯标量帧 x 20 槽位，200 次移动 Minor GC）：`frames_visited = 2,200`、`frames_skipped_pure_scalar = 1,800`（纯标量帧 `0` 槽位扫描，`is_pure_scalar_frame == true`、`may_hold_ref.count() == 0`）、`slots_scanned = 600` / `total_live_slots = 39,600` = **`98.48%` 降幅**（远超 `>= 50%` 门禁）。
3. [x] **文件行数与源策略门禁**：全部 15 个 `S2` 新增/修改生产文件 `<= 1,068` LOC（最大 `interpreter.zig` 1,068、`bc-builder.cpp` 1,054），测试文件 `tests-unboxing.zig` 551 LOC；`eng/build-source-policy.mjs`、`tests/r00/ecp-gate.test.mjs` 与 `tests/r00/workspace-policy-cli.test.mjs` 0 错误。
