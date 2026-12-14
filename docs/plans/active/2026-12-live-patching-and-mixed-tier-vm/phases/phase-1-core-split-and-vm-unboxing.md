<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — 高水位文件拆解、VM 三平面 SoA 分栈与回边预算外提（`S1`、`S2`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：in-progress（`ECP 2026-0013` / `ECP 2026-0014` 已于 `0b6f8ace0a19a394d72ea37e0b5a936a7bb0c0a8` 签批接受；`S1` 已完成，进入 `S2`）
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

## 2. 切片 `S2`：VM 三平面 SoA 寄存器文件、`may_hold_ref` 跳帧与回边物理预算外提（ECP-0014 `N1`）

- [ ] **编译期分池寄存器分配（`compiler/core-ir/unified/bytecode/bc-builder.{h,cpp}`、`bc-lower-stmt.cpp`）**：
  - 将 `FnCompiler` 单一临时寄存器水位线改造为标量槽位与通用/引用槽位隔离分配，避免同一局部临时槽位在标量与托管引用间交叉复用，并输出真实 `refRegMask`（替代当前 `~0ULL` 硬编码）。
- [ ] **三平面 SoA `VmRegFile` 与零 UAF 移动 GC 扫描（`runtime/vm/reg-file.zig`、`types.zig`、`predecode.zig`、`interpreter.zig`、`dispatch-*.zig`）**：
  - 新建 `runtime/vm/reg-file.zig`：以 `scalars: []align(16) u64`（8 B）+ `refs: []?*gc_mod.GcObject`（8 B）+ `tags: []ValTag`（1 B）替代 `reg_stack: []TypedVal`（24 B），同步升级 `OverflowRegFrame`。
  - 在 `predecode.zig` 扫描 `unfused_ops` 计算 `may_hold_ref: StaticBitSet(512)`、`max_ref_reg` 与 `is_pure_scalar_frame: bool`：
    - 写入非托管值到 `may_hold_ref` 槽位时置 `refs[base + dst] = null`；纯标量槽位热路径零 `refs` 写入；
    - 统一通过 `getManagedObj(base, r)` 同时校验 `tags[base + r].isManagedRef()` 与 `refs[base + r] != null`（消除 `const_null` 覆盖旧对象寄存器后的悬空指针风险）；
    - `VmInstance.visitVmRoots` 对 `is_pure_scalar_frame` 帧执行 O(1) 整帧跳过，其余帧仅扫描 `[base .. base + max_ref_reg + 1]` 活跃引用槽位；
    - VM 内部 `call_direct` / `call_method` / `call_vtable` 直接在三平面切片间 `@memcpy` 传参，仅在 `HotDispatchHook` / `HostFnHook` / `ExecutionOutcome` / `DebugLocalSnapshot` 边界按需拼装 `TypedVal`。
- [ ] **冷表解耦、基本块 `block_phys_cost` 外提与受控 `r0..r3` 钉死（`runtime/vm/predecode.zig`、`interpreter.zig`、`dispatch-super.zig`）**：
  - 移除 `interpreter.zig:777` 每条指令的 `ColdSideTable.origPcAt(pc)` 访问，改为在子函数调用、`setTrap` 与 `setAbort` 前惰性还原 `self.cur_pc = origPcAt(pc) + sub_offset`（同时修复融合指令 `sub_offset > 0` Trap 时的 `TSFGDBG1` 精确 PC 定位）。
  - 在 `predecode.zig` 预计算每个基本块的 `block_phys_cost: u16`：块首/回边一次检查并扣减 `self.phys_ops`；当剩余物理预算 `< block_phys_cost` 时立即切回 `unfused_stream` 逐条步进，确保 `r05-execution-abort-budget` 与 `r01-t-fuel` 触发点及 `instructions_executed` 与未融合流 100% 一致。
  - 实现并基准门禁验证 `r0..r3` 局部标量物理寄存器缓存（在 `a < 4` 的连续区间指令 `call_*`/`array_new`/`vec_op`/`scratch_write` 及出帧/GC 边界强制刷回）。

## 3. 验收门禁

1. `runtime/` `zig build test` 与 `tooling/tsfgc/` `zig build test` 100% 全绿（含 `dispatch-super.zig` 物理预算 `physical_instructions = 17` 精确回退测试、64+ 轮年轻代移动 GC 下联合类型 `Foo | null | i32` 覆写压测、DAP `DebugHook` 单步检查测试）。
2. 重新编译 `libtsfg_core_ir` 并通过 `tests/p2-build-watch-diag.test.mjs`、`tests/bindgen-exports.test.mjs`、`tests/packed-byte-array.test.mjs`。
3. 性能实测：`tsfgc bench` 标量与对象混合基准上单核 VM 吞吐较 `24 B TypedVal` 基线提升 **`>= 2.2x`**，纯标量/混合栈深度下 `GenGc.collectMinor` VM 根扫描耗时下降 **`>= 50%`**。
4. 本阶段新增与修改的全部 `tcfg` 生产文件 `<= 1,200` LOC，`tests/r00/workspace-policy-cli.test.mjs` 0 错误。
