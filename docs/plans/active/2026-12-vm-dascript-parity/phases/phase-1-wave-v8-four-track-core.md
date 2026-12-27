<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — Wave V8 四轨并行核心优化

- **状态**：Planned（前置依赖：Wave 0 Track 0 与 Track D 合入 `dev`）
- **基线参照**：`f9e70396`（`suites-tsfg` `GM22`: `vm-fast 14.144 ms`, `vm-stencil 9.577 ms`）

## 并行赛道切分（基于 Wave 0 模块化后的零冲突边界）

1. **Track A — 循环多槽提升与寄存器常驻**（`runtime/vm/stencil-x64-loop-plan.zig`、`stencil-x64-loop-emit.zig`）：
   - 启用 `LoopFrameState` 预埋的 `hoist_ptrs[8]` / `hoist_lens[8]`，扩大定长数组/ScratchSpan 跨循环基址与长度提升覆盖，减少循环体内重复边界与指针重装。
2. **Track B — 栈上返回地址缓存（RAS）与 OOP/PIC 精修**（`runtime/vm/stencil-x64-oop.zig`、`stencil-x64-buf.zig`）：
   - 启用 `ras_root_rsp` / `ras_depth` / `ras_max_depth` 降低同 Slab 内部调用与返回开销，并精修 `CompactObj8` 字段与多态 vtable PIC。
3. **Track C — 预解码融合与 L1d Tile-SIMD 扩展**（`runtime/vm/tile-simd-match.zig`、`dispatch-tile-simd.zig`、`predecode*.zig`）：
   - 覆盖更多纯算子与规约形态，保持 `< 32` 实体短块熔断零退化与零 `PROT_EXEC`。
4. **Track E — 纯解释热点精修与 ARM64 同步**（`runtime/vm/dispatch-fast*.zig`、`stencil-arm64*.zig`）：
   - 严守 `DISPATCH_TABLE*.run <= 32,768 B`、`0 callq` 与零 `x18`/零 FMA，避免触碰 `.swarm/DEAD_ENDS.md` 已证伪方案。

## 验收门禁

- 每条赛道提交后执行 `runtime` 全量单测、ELF/PE 反汇编审计、独占 CPU-0 基准刷新至 `.swarm/LEADERBOARD.md`。
- 目标：`suites-tsfg` `vm-stencil GM22 <= 6.0 ms`、`vm-fast GM22 <= 12.8 ms`。
