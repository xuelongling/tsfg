<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — 高水位文件拆解、VM 三平面 SoA 分栈与回边预算外提（`S1`、`S2`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：planned（`ECP: none`，零受管契约变更，可立即开工）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S1`：存量超限/临限文件零语义变更拆解（`<= 1,200` LOC 硬门禁前置）

- [ ] **运行时 C-ABI 与核心值类型拆解**：
  - 从 `runtime/c-abi/engine.zig`（当前 `1,992` LOC）拆出模块与动态库加载逻辑至 `runtime/c-abi/loader-abi.zig`（`TsfgModule`、`loadModuleEx`、`loadHotLibraryEx`、`unloadModule`、`moduleRunInit`、`moduleCall`、`callHot*`、`g_native_lib_refs`），并将 Scratch Arena C-ABI 迁入 `runtime/c-abi/vec-binary-abi.zig`，使 `engine.zig` 降至 `<= 850` LOC。
  - 从 `runtime/core/values.zig`（当前 `1,223` LOC）拆出外部宿主 ABI 结构体定义（`TsfgHostApi`、`TsfgHotModuleDesc`、`TsfgTrapInfo`、`TsfgEngineStats`）至 `runtime/core/host-types.zig`，使 `values.zig` 降至 `<= 900` LOC。
  - 从 `runtime/vm/interpreter.zig`（当前 `1,181` LOC）拆出 `DebugHook` 单步调试慢路径至 `runtime/vm/debug-exec.zig`（`execUnfusedDebug`），使 `interpreter.zig` 降至 `<= 800` LOC。
- [ ] **Core IR 字节码下沉与 CLI 高水位拆解**：
  - 从 `compiler/core-ir/unified/bytecode/bc-lower-expr.cpp`（当前 `1,198` LOC）拆出函数调用、闭包构造与 ECS 列表达式下沉至 `compiler/core-ir/unified/bytecode/bc-lower-calls.cpp`（同步更新 `compiler/core-ir/CMakeLists.txt` 与 `sources.json` / `eng/build-inputs.json`）。
  - 从 `tooling/tsfgc/args.zig`（当前 `1,252` LOC）拆出子命令参数解析至 `tooling/tsfgc/args-subcommands.zig`；从 `tooling/tsfgc/workspace-build.zig`（当前 `2,264` LOC）抽离监听循环骨架至 `tooling/tsfgc/watch/workspace-watcher.zig` 及缓存辅助模块，确保后续触达文件全部 `<= 1,200` LOC。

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
