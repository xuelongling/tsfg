<!-- SPDX-License-Identifier: MIT -->

# Phase 0 — Wave 0 Hygiene & Modular Split

- **状态**：Done（已合入 `dev` @ `daf1e03c`）
- **基线提交**：`f9e70396`
- **子任务轨道**：
  - Track 0（`feat/v8-p0-hygiene` @ `d8b4c9b8`）：Vibecoding 与 `.swarm` 初始化、`VecStore` 逃逸槽 `GenGc` Mark-Sweep 回收、`type-09` `run-aot-diff.mjs` `200/200` 修复。
  - Track D（`feat/v8-p0-modular` @ `fcf03e4a`）：`stencil-x64.zig` 与 `dispatch-tile-simd.zig` 等行为保持拆分为 `<= 2,500` 行子模块、预埋 `LoopFrameState` Wave 1 字段、`stencil-arm64*.zig` 闭环、`eng/build-inputs.json` 与 SDK 源列表同步。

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

## 验收记录（Wave 0 合入 `dev` @ `daf1e03c` — 已完成）

- **合入记录**：`feat/v8-p0-hygiene`（`d8b4c9b8`）与 `feat/v8-p0-modular`（`fcf03e4a`）零文件冲突 `--no-ff` 合入 `dev` @ `daf1e03c15259b24bc0674edc9d9dbdb6896353f`；`contracts/**` 与 `compiler/core-ir/sources.json` 相对 `f9e70396` 均 `0` diff；临时工作树 `wt-v8-p0-{hygiene,modular}`、分支 `feat/v8-p0-{hygiene,modular}` 与 `wt-v8-p0-*-build`（回收 `3.05 GB`）均已清理。
- **Track 0（`d8b4c9b8`）**：
  - `VecStore` 4 项 GC 安全加固与回归全绿（16 轮 Major-GC `> 64,000` 逃逸 `Vec4f`/`Mat4f`、`vec4_pinned_bits`/`mat4_pinned_bits`、映射 `union_active_ref` 栈帧、`VmInstance` 销毁后 `HandleTable` 追踪、`nursery.ensureBudget` 自动 Major-GC 统一经 `major-mark.zig:finishMajorSweep`）。
  - Core-IR 重建与审计：`tsfg-core-ir.exe`（`57,262,592 B`）与 `tsfg_core_ir.dll`（`57,204,736 B`）Release 构建 exit `0`，`0` `LLVMipo`/`libLLVMipo` 命中；已双同步 stage 至 `mlir-sdk`、`core-ir-unified` 与 `sdk/bin`。
  - `type-09` 四 Profile 全部 `MATCH fuelConsumed=3`（`i32=7`）；全量精选 `run-aot-diff.mjs` **`MATCH 200 / DIFF 0 / AOT_ERR 0 / VM_ERR 0 / SKIP_REJECT 0`**。
- **Track D（`fcf03e4a`）**：
  - 13 个拆分/修改 `runtime/vm/*.zig` 文件全部 `<= 2,500` 行（`stencil-x64*.zig` max `2,354`、`dispatch-tile-simd.zig` `2,453`、`tile-simd-match.zig` `1,289`、`tests-simd.zig` `2,456`、`stencil-arm64.zig` `2,072`、`stencil-arm64-inst.zig` `585`），`0` `x18`，`0` FMA/AVX。
  - `LoopFrameState`（`runtime/vm/dispatch-fast.zig`）预埋 `hoist_ptrs[8]`、`hoist_lens[8]`、`ras_root_rsp`、`ras_depth`、`ras_max_depth`。
  - `eng/build-inputs.json` 严格排序规范化 JCS（`465` 条目）；`REQUIRED_RUNTIME_VM_SOURCES` 同步至 `eng/build-{windows,linux}-sdk.mjs`。
- **合入后全量门禁与双布局构建**：
  - **Canonical 双布局 SHA-256 校验**：`runtime`、`runtime-release-fast`、`runtime-linux-x64-fast`、`tsfgc`、`mlir-sdk`、`core-ir-unified`、`sdk/bin` 共 25 对 **`HASH_MISMATCH=0`**。
  - **全量 `runtime` 单测**（`zig build test --summary all`）：**`17/17` 步骤通过、`2,014/2,014` 测试通过**（`test-core-runtime 41` + `test-vm 309` + `test-vm-predecode-super 157` + `test-ecs 297` + `test-gpu 297` + `test-hot-reload 297` + `test-cross-tier 319` + `test-runtime 297`，`0` 失败、`0` 泄漏）。
  - **发布加固门禁**（`tests/release/hardening-and-release-gates.test.mjs`）：**`6/6` 通过**（含独立解包 Windows x64 SDK + 静态/动态 C Host 端到端）。
  - **ECP 门禁**（`eng/ecp-gate.mjs` `f9e70396..daf1e03c`）：`status="passed"`，`issues=[]`。
  - **Linux `x86_64_v2` ELF 审计**（`runtime-linux-x64-fast/tsfg-vm`）：`DISPATCH_TABLE*.run` **`182` 项 / `25,734 B <= 32,768 B`**、`callq=0`、`dual_jmp=54`、整包 `FMA=0`、`AVX=0`、`VEX=0`。
- **独占 CPU-0 基线（写入 `.swarm/BASELINE.json` 与 `.swarm/LEADERBOARD.md`）**：
  - `suites-tsfg` `GM21 / GM22 / GM23`：`vm-norm` `16.629 / 15.504 / 15.506 ms`、`vm-fast` `15.325 / 14.282 / 14.271 ms`、`vm-stencil` `10.254 / 9.654 / 9.353 ms`。
  - `suites`（JS-compat）`GM21 / GM22 / GM23`：`vm-norm` `21.585 / 19.976 / 19.754 ms`、`vm-fast` `19.892 / 18.413 / 18.195 ms`、`vm-stencil` `14.299 / 13.340 / 12.745 ms`。
  - `100k x 60f ECS SoA`（SHA-256 `1d87e2c9...` 逐位一致）：`auto` `vmVcol=5.431 ms` / `aotV2=4.835 ms` / `aotAvx2=3.121 ms`；`v2` `vmVcol=6.244 ms` / `aotV2=4.779 ms` / `aotAvx2=3.119 ms`。
  - 23 模块 Stencil 编译耗时：总计 `10.150 ms`（`10,149,800 ns`），单模块最大 `1.579 ms`（`1,579,300 ns`，`awfy-deltablue`），稳态 `vecStoreAllocs=0`。
