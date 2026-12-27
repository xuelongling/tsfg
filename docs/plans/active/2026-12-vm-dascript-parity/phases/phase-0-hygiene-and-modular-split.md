<!-- SPDX-License-Identifier: MIT -->

# Phase 0 — Wave 0 Hygiene & Modular Split

- **状态**：In Progress
- **基线提交**：`f9e70396`
- **子任务轨道**：
  - Track 0（`feat/v8-p0-hygiene`）：Vibecoding 与 `.swarm` 初始化、`VecStore` 逃逸槽 `GenGc` Mark-Sweep 回收、`type-09` `run-aot-diff.mjs` `200/200` 修复。
  - Track D（`feat/v8-p0-modular`）：`stencil-x64.zig` 与 `dispatch-tile-simd.zig` 等行为保持拆分为 `<= 2,500` 行子模块、预埋 `LoopFrameState` Wave 1 字段、`stencil-arm64*.zig` 闭环、`eng/build-inputs.json` 与 SDK 源列表同步。

## Track 0 改动与根因

1. **Vibecoding 与本地台账初始化**：
   - 新增 `docs/plans/active/2026-12-vm-dascript-parity/{plan.md,progress.md}` 与 4 份阶段执行单，并登记至 `docs/plans/README.md`。
   - 初始化本地 git-excluded `.swarm/DEAD_ENDS.md` 与 `.swarm/LEADERBOARD.md`。
2. **`VecStore` Escape-Slot `GenGc` Mark-Sweep 回收**：
   - `runtime/core/vec-math.zig`：新增每 Slab 存活标记位图（`vec4_marks`/`mat4_marks`）、空闲位图（`vec4_free_bits`/`mat4_free_bits`）与空闲 ID 列表（`free_vec4_ids`/`free_mat4_ids`），实现 `beginGcMark()`、`markVec4(id)`、`markMat4(id)`、`markVal(tag, payload)` 与 `sweepUnmarkedPinned()`；保持 `reclaimPinned()` 兼容；无 pinned 槽位时零开销跳过。
   - `runtime/gen-gc.zig`、`runtime/vm/interpreter.zig`、`runtime/c-abi/engine.zig`：在 Major GC 完成扫描后统一追踪全部活跃 `VmRegFile` 栈帧（含溢出帧）、`globals` 与 `shared_globals`、全部 `ModuleGlobalBlock`、`exc_val`、`HotRootState.static_typed`、无 StackMap `CAotShadowFrame`、存活 `young`/`old` `GcObject`（`class_instance`/`value_box`/`array_backing`/`closure_env`/`map_obj`/`set_obj`）与 `RegionArena` 存活对象，再执行 `sweepUnmarkedPinned()` 回收与尾部 Slab 释放。
   - `runtime/vm/tests-unboxing.zig`：新增 16 轮 Major GC、累计 `> 64,000` 逃逸 `Vec4f`/`Mat4f` 压力测试，验证槽位与 Slab 上界受控、零 `TRAP_OOM`、零泄漏、存活句柄逐位一致。
3. **`type-09` `run-aot-diff.mjs` `200/200` 修复**：
   - 根因定位：`compiler/core-ir/unified/hir-opt-sroa.cpp` 中 `emitExpandedCtorToFieldVars()` 展开类构造器 `new Box<i32>(7)` 时遗漏类构造器的 `fuel_tick` 语句（对照 `inlineExprCallsWithHoist()` 在 `!isMethodCall || !isValOwner` 时发射 `fuel_tick`），导致 `tsfg_hot_fn_0` 在 MLIR 阶段即丢失 1 次 `"tsfg.fuel"`（`1 + 1 = 2`，而 `dev-hotreload` 与 VM 为 `3`）。
   - 修复方案：在 `emitExpandedCtorToFieldVars()` 确认 `plan.ctorFn != nullptr` 且 `plan.td && plan.td->kind == "class"` 时补发 1 条 `fuel_tick`（`span = plan.ctorFn->span`），零新增 `.cpp`、零 `sources.json` diff、零 `libLLVMipo`。

## Track D 目标清单

- 拆分 `runtime/vm/stencil-x64.zig` 与 `runtime/vm/dispatch-tile-simd.zig`，确保全部 `runtime/vm/stencil-*.zig`、`dispatch-tile-simd.zig`、`tile-simd-match.zig`、`tests-simd.zig` 均 `<= 2,500` 行。
- 在 `runtime/vm/types.zig` `LoopFrameState` 预埋 `hoist_ptrs: [8]usize`、`hoist_lens: [8]u32`、`ras_root_rsp: usize`、`ras_depth: u32`、`ras_max_depth: u32`。
- 同步 `eng/build-inputs.json`（严格按 `path` 字典序规范化 JSON）及 `eng/build-{windows,linux}-sdk.mjs`。

## 验收记录（Track 0 — 已完成，待独立复审）

- **全量 `runtime` 单测**（`zig build test --summary all`）：**`17/17` 步骤通过、`2,007/2,007` 测试通过**（`test-core-runtime 41` + `test-vm 308` + `test-vm-predecode-super 156` + `test-ecs 296` + `test-gpu 296` + `test-hot-reload 296` + `test-cross-tier 318` + `test-runtime 296`，`0` 失败、`0` 泄漏），覆盖 16 轮 Major-GC `> 64,000` 逃逸 `Vec4f`/`Mat4f` 压力测试、`vec4_pinned_bits`/`mat4_pinned_bits` 非 pinned 槽位保活、映射 `union_active_ref` 栈帧追踪、`VmInstance` 销毁后 `HandleTable` 追踪、以及 `nursery.ensureBudget` 自动 Major-GC 回收（经 `major-mark.zig:finishMajorSweep` 统一调用）。
- **Core-IR 重建与审计**：`tsfg-core-ir.exe`（`57,262,592 B`）与 `tsfg_core_ir.dll`（`57,204,736 B`）Release 构建 exit `0`；`ctest` exit `0`（无注册用例）；`compiler/core-ir/` 源码、`build.ninja`/`CMakeCache.txt`/`*.rsp` 链接参数与双产物体内 `LLVMipo` / `libLLVMipo` 命中数均为 **`0`**。
- **`type-09` 四 Profile 语义一致性**（`run-aot-diff.mjs --id type-09 --profile <p>`）：`dev-hotreload`、`release-patchable`、`release`、`release-lto` 全部 **`MATCH fuelConsumed=3`**（`i32=7`，exit `0`）。
- **全量精选 `run-aot-diff.mjs`**（`profile=release`, `jobs=6`）：**`MATCH 200 / DIFF 0 / AOT_ERR 0 / VM_ERR 0 / SKIP_REJECT 0`**（耗时 `97.6s`，exit `0`）。
- **受控文件边界**：`contracts/**`、`compiler/core-ir/sources.json`、`eng/build-inputs.json` 相对 `f9e70396` 均 `0` 差异；新增/修改文档全部通过无 BOM UTF-8、LF、首行 SPDX MIT 头与零本地盘符路径检查。
- **Track D**：待 `feat/v8-p0-modular` 完成后回填。
