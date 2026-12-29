<!-- SPDX-License-Identifier: MIT -->

# tsfg-vm daScript 级性能追平专项方案（Wave V8–V10）

- **专项代号**：`2026-12-vm-dascript-parity`
- **状态**：Archived — 全量验收通过并归档（2026-12-28，最终代码/SDK HEAD `c329c473`）
- **实施基线提交**：`tcfg`（本地 `dev`）：`f9e70396`（Wave V5–V7 归档与 Review & Fix 基线；上一里程碑 Wave 6：`47c776f8` / `1fb99479`；终态提交：`c329c473`，含 `2c984610` + `1e5e6b0e` + `c329c473`）
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../2026-12-vm-nextgen-v5-v7/plan.md)（`ECP 2026-0019` / `ADR-0030`）
- **工具链基线**：Zig `0.17.1`（LLVM `22.1.8`）；`TAIL_CC` = `x86_64_preserve_none` / `aarch64_preserve_none`；纯 `.tbc`（`TSFGR05B 3.1.0`）零格式破坏

## 1. 基线快照（`f9e70396`，独占 CPU-0，AMD EPYC 9754）

| 指标 | Wave 6（`47c776f8` / `1fb99479`） | Review-Fix 基线（`f9e70396`） | 备注 |
| :--- | :--- | :--- | :--- |
| `suites-tsfg` `vm-norm` `GM21 / GM22 / GM23` | `16.415 / 15.313 / 15.324 ms` | `16.483 / 15.372 / 15.373 ms` | `--fuel` 计量 |
| `suites-tsfg` `vm-fast` `GM21 / GM22 / GM23` | `15.165 / 14.140 / 14.137 ms` | `15.178 / 14.144 / 14.138 ms` | 纯解释零 `PROT_EXEC` |
| `suites-tsfg` `vm-stencil` `GM21 / GM22 / GM23` | `14.668 / 13.604 / 12.985 ms` | `10.178 / 9.577 / 9.283 ms` | Tier-0.5 `W^X` |
| `suites`（JS-compat）`vm-stencil` `GM21 / GM22 / GM23` | `15.411 / 14.318 / 13.638 ms` | `14.482 / 13.495 / 12.887 ms` | 含完整动态语义基准 |
| `suites-tsfg` `awfy-sieve`（`--stencil`） | `40.591 ms` | `1.275 ms` | 已完成预头与 `Inst8` 修复 |
| `suites-tsfg` `clbg-fannkuch-redux`（`--stencil`） | `111.020 ms` | `111.087 ms` | 快于 `luajit-interp` |
| `suites-tsfg` `awfy-nbody`（`--stencil`） | — | `151.544 ms` | Wave V8 核心目标 |
| `suites-tsfg` `game-aabb-raycast`（`--stencil`） | — | `13.154 ms` | Wave V8 核心目标 |
| `suites-tsfg` `game-packet-codec`（`--stencil`） | — | `7.798 ms` | Wave V8 核心目标 |
| `suites-tsfg` `game-ecs-boids`（`--stencil`） | `3.493 ms` | `3.493 ms`（参考） | 64-Row Tile-SIMD |
| `suites-tsfg` `clbg-spectral-norm`（`--stencil`） | `1.207 ms` | `1.199 ms` | 64-Row Tile-SIMD |
| `suites-tsfg` `vec3d-trs-skinning`（`--stencil`） | `4.668 ms` | `4.669 ms` | 16B `vregs[]` 向量平面 |
| `100k x 60f ECS SoA`（`auto` / `v2`） | `5.855 / 6.590 ms` | `5.716 / 6.507 ms` | SHA-256 逐位一致 |
| `cross-tier-vec-pingpong`（`bridgeOverheadNs` / `95%/5%`） | `8.140 ns / 1.1119x` | `14.984 ns / 1.0343x` | `0` boxings / `0` `vec_store` allocs |
| `DISPATCH_TABLE*.run` `.text`（Linux ELF） | `25,361 B`（`182` 项） | **`25,193 B`**（`182` 项） | `<= 32,768 B`、`0 callq`、`54 dual_jmp` |
| `runtime` 单测 / `run-aot-diff` | `1,867/1,867` / `200/200` | `1,986/1,986` / `199/200` | `type-09` 待 Wave 0 修复至 `200/200` |

## 2. 北极星目标（North-Star Targets）

| 维度 | 基线（`f9e70396`） | Wave V8–V10 目标 | 约束红线 |
| :--- | :--- | :--- | :--- |
| **`suites-tsfg` `vm-stencil` `GM22`** | `9.577 ms` | **`<= 4.5 ms`**（冲刺 `<= 3.5 ms`） | 严守 `W^X`、单步精确 `r01-t-fuel` |
| **`suites-tsfg` `vm-fast` `GM22`** | `14.144 ms` | **`<= 11.5 ms`**（纯解释零 `PROT_EXEC`） | `DISPATCH_TABLE*.run <= 32,768 B`、`0 callq` |
| **热点单体（`--stencil`）** | `nbody 151.5 ms` / `fannkuch 111.1 ms` / `aabb 13.2 ms` / `packet 7.8 ms` | 逼近 `luajit-jit` / `daScript` 解释器级量级（逐轮 Leaderboard 跟踪） | 零 FMA、零未守卫 AVX（`x86-64-v2`）、规范化 `+qNaN` |
| **内存与 GC 安全** | `VecStore` 逃逸槽仅单调增长 | `GenGc` Major GC 全根 Mark-Sweep 回收 + 空闲链表复用 + 尾部 Slab 释放 | `> 64,000` 逃逸向量 16 轮 Major GC 零泄漏零 OOM |
| **语义差分门禁** | `199/200`（`type-09` `fuelConsumed` `3 vs 2`） | **`200/200 MATCH`**（覆盖 `dev-hotreload` / `release-patchable` / `release` / `release-lto`） | `0` `contracts/**` / `sources.json` diff、`0` `libLLVMipo` |
| **模块化与可维护性** | `stencil-x64.zig` `13,598` 行、`dispatch-tile-simd.zig` `4,999` 行 | 所有 `runtime/vm/*.zig` 拆分子模块 **`<= 2,500` 行**，补齐 `stencil-arm64*.zig` 闭环 | `runtime` 单测 `>= 1,986`（零丢失）、`ecp-gate` `passed` |

## 3. 分阶段路线图

| 阶段 | 执行单 | 范围与核心产出 |
| :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | Track 0 Hygiene（Vibecoding 台账、`.swarm/{DEAD_ENDS,LEADERBOARD}.md`、`VecStore` Major-GC Mark-Sweep、`type-09` 构造器 `fuel_tick` 修复至 `200/200`）+ Track D Modular Split（`stencil-x64*.zig` / `dispatch-tile-simd.zig` / `stencil-arm64*.zig` 全员 `<= 2,500` 行、`LoopFrameState` 预埋字段、`eng/build-inputs.json` 与 SDK 列表同步） |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | 四轨并行无冲突攻坚：Track A 循环固定与多槽提升（`hoist_ptrs[8]`/`hoist_lens[8]`）、Track B 栈上返回地址缓存（`ras_*`）与 OOP/PIC 精修、Track C 预解码与瓦片核扩展、Track E 纯解释热点精修与 ARM64 同步 |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | 基于 CPU-0 Leaderboard 长尾定位，针对剩余 `< 1.5x` 慢点做定点狙击（`awfy-nbody`、`clbg-fannkuch-redux`、`game-aabb-raycast`、`game-packet-codec`、`awfy-havlak`、`awfy-richards` 等） |
| **Phase 3（Wave V10）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | 全量门禁复验（ELF/PE 反汇编、`runtime`/`tsfgc`/Web/R00/ABI、`200/200` AOT-vs-VM、`500` 轮 `--gc-stress`、ARM64 跨编）、文档与 `docs/benchmarks.md` 刷新、`dev` 同步与归档 |

## 4. 八项硬红线（Hard Red Lines）

1. `contracts/**`、`compiler/core-ir/sources.json` 零 diff；`compiler/core-ir/` 零 `libLLVMipo` 头文件与符号；`TSFGR05B 3.1.0` 纯字节码不变。
2. 零 FMA（全路径 `@setFloatMode(.strict)`）；`x86-64-v2` 出货产物零未守卫 AVX/YMM/ZMM。
3. `stencil-arm64*.zig` 零 `x18` 寄存器使用，保持 `16 KB` 页对齐与 `MAP_JIT`/`W^X` 指令缓存刷新。
4. `DISPATCH_TABLE*.run <= 32,768 B`、`0` 非冷 `callq`。
5. `VecStore` 逃逸回收严禁遗漏存活根（活跃栈帧、协程快照、模块全局与共享全局、C-ABI `HandleTable`、`CompactObj8`/`CompactObj16`、完整 `GcObject`、装箱数组、`closure_env`、`Map`/`Set`、AOT 影子帧及存活 `RegionArena` 对象）。
6. 全部新增/修改文件遵守 UTF-8 无 BOM、LF 换行、首行 SPDX MIT 头；`docs/**` 零本机盘符绝对路径。
7. 已证伪死路记录在本地 `.swarm/DEAD_ENDS.md`，禁止重复试错。
8. 每次改动完成验证后独立审验，及时合入本地/远端 `dev`；`dev -> main` 由人工处理。
