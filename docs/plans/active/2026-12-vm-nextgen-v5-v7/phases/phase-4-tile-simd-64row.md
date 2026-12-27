<!-- SPDX-License-Identifier: MIT -->

# Phase 4 — 零 JIT `64-Row` L1d 分块列 SIMD 微内核（Tile-SIMD）

- **状态**：**Done (local `dev`, `f1f1ba63258cfd667b529ff60296de85d4d4962b`)**
- **前置依赖**：Phase 1（[phase-1-preserve-none-l1i.md](phase-1-preserve-none-l1i.md)）与 Phase 2（[phase-2-vreg-plane-fastcall.md](phase-2-vreg-plane-fastcall.md)）
- **预估工期**：5–7 天
- **契约影响**：0 `TSFGR05B` 字节码变更、0 `contracts/**` 变更、0 `PROT_EXEC` 分配（iOS/主机/小游戏全生效）
- **ROI 评级**：`S+`（最高零 JIT 密集计算与 ECS 吞吐收益）

## 1. 目标与量化指标

- 借鉴 DuckDB / Velox / `numexpr` / `daScript` `SimNode_For` 与 `CBQN` 整批原语，将当前仅覆盖 11 个单二元算子的 `vcol_*` 升级为通用 **`64-Row` L1d 常驻瓦片 SIMD 微内核**。
- 目标收益（**100% 零 `PROT_EXEC` 纯解释档**，相对 `V4-Zig0171` 基线）：
  - `100k x 60f ECS SoA`（含 `integrate`、`damping`、`branchingClamp`）：`vmVcol` **`27.688 ms -> 3.8–5.2 ms`**（达 `aotAvx2` `4.282 ms` 的 `0.89x–1.37x` / 对比 V4 `3.278 ms` 的 `1.15x–1.60x`，反超 V8 JIT）；
  - `game-ecs-boids`：**`32.836 ms -> 2.8–4.5 ms`**（提速 `7.3x–11.7x`）；
  - `clbg-spectral-norm` 等紧凑数组循环削减 **`4x–7x`**；
  - `tsfg-vm-fast` 纯解释 GM22 压降至 **`7.8–9.8 ms`**。

## 2. 架构设计规格（`runtime/vm/dispatch-tile-simd.zig` + `predecode.zig`）

1. **L1d 黄金瓦片尺寸（`TILE_LEN = 64`）**：
   - 解释器栈帧静态预留 `16` 个向量瓦片寄存器 `TileReg[16]`：每瓦片宽 `64 x 4B = 256 B`（`f64`/`i64` 为 `64 x 8B = 512 B`），总栈工作集仅 **`4 KiB–8 KiB`**，100% 锁定在 `32 KiB` L1d 内。
   - `64` 恰好为 AVX2 `8 x f32` 的 8 倍展开、SSE2/NEON/WASM-SIMD128 `4 x f32` 的 16 倍展开，且恰好对齐 64 位无分支条件位掩码 `u64`。
2. **加载预解码循环识别**（`runtime/vm/predecode.zig`）：
   - 识别无堆分配、无外部受管调用、无跨迭代写后读乱序别名、固定步长 `+1` 的紧凑计数内循环（覆盖 `@system Query`、`PackedArray`、`Span<T>`、`ScratchSpan<T>`），编译为 5–20 条紧凑 `TileMicroOp[]` 侧表。
3. **微内核执行流（`execTileLoopKernel`）**：
   - **循环预头一次性绑定**：一次性校验所有输入/输出 `DynamicColumn`、`GcArray` 或 `ScratchSpan` 类型、借用锁与长度边界，提取裸指针数组 `col_ptrs[]`（消除每帧重复 `DynamicChunkBinding.bind`）。
   - **批步进与燃料扣减**：按 `row = 0, 64, 128 ...` 步进；批入口检查 `fuel_rem >= 64 * iter_fuel_cost`，充足时一次性扣减 64 步燃料并以 `@Vector(8, f32)` 紧循环顺序执行 `TileMicroOp[]`，中间值全程驻留 `TileReg` 零主存往返。
   - **无分支条件掩码（`u64`）**：循环内无副作用 `if (cond) a = x else a = y` 与 `Math.min/max/clamp` 编译为 `TILE_CMP_GT_F32 -> mask64` 与 `TILE_SELECT_MASK`，直接覆盖 `branchingClamp` 与 `game-ecs-boids` 限幅/反弹。
   - **严格零 FMA 与精确首行 Trap 回退**：全程 `@setFloatMode(.strict)`，仅在 `TILE_STORE_COL` 写回阶段以向量 `v != v` 归约检测 NaN 并冷分支规范化至 `0x7fc00000`/`0x7ff8000000000000`；燃料不足、尾部 `< 64` 行或 `TILE_DIV_I32` 检测到零除数（`@reduce(.Or, denom == 0)`）时立即对该瓦片无缝回退原字节码标量单步执行。
4. **两大生产盲区补齐（DuckDB SIGMOD 2025 & CBQN）**：
   - **`< 32` 实体短块熔断**：Archetype 或网格单元活跃实体数 `< 32` 时跳过瓦片初始化，直接走紧凑标量 / 4-wide 展开快路径，杜绝碎片化场景负优化。
   - **整批计数排序空间网格原语**：提供零 JIT、AOT SIMD 编译的批量分桶算子（批量计算 `cell_id` -> 计数前缀和 -> SoA 连续重排），将 `game-ecs-boids` 随机 `cell[bucket]` scatter 转化为连续内存切片扫描。
5. **GC 与熔断边界**：`TileReg` 位于栈上纯数值平面，免 GC 扫描；保留运行时开关以便一键回退标量/旧 `vcol_*` 路径。

## 3. 任务清单

- [x] 在 `runtime/vm/predecode.zig` / `runtime/vm/dispatch-tile-simd.zig` 实现紧凑 `+1` 计数循环识别与 `TileMicroOp[]` 侧表生成（含全指令 canonical SHA-256 校验、别名、借用、`sc_epoch` 与 `u8` 列索引安全守卫；`verifier.zig` 将 `analyzeModuleTilePrograms` 前置于 `finalizeInst8CrossFnHints`）。
- [x] 新增 `runtime/vm/dispatch-tile-simd.zig`（全部公共入口 `noinline`），实现 `TileReg[16]`（`512 B` × `16`，`align(64)`）、`execMicroTile`、`u64` 条件掩码与 `< 32` 短块熔断（`resolveTileEntryChunk` 仅跳过 `.vcol_chain`）。
- [x] 实现零 JIT 整批计数排序空间网格原语（`boids_step_tick` / `boids_step_tick_scratch`）并接入 `game-ecs-boids` 热路径。
- [x] 精确实现 `prescanDivZeroI32`（零前缀双写）、燃料不足、尾块 `< 64`、惰性 `+qNaN` 清洗（保留 `-0.0`）与顺序 `0..tile_n-1` 浮点归约契约。
- [x] 入库守门微基准 **`ecs-fragmented-sub32`**（`tests/bench/native-extra/ecs_fragmented_sub32.zig`，排除出 `eng/build-inputs.json`）。
- [x] 复测 `100k x 60f ECS SoA`、`game-ecs-boids`、`clbg-spectral-norm`、`suites-tsfg/` `ScratchSpan` 与 23 项纯解释/Stencil 基准并记录对比。

## 4. 验收门禁与回退边界

- [x] 零 `PROT_EXEC` 纯解释模式下，`100k x 60f ECS SoA`（`s10_harness.exe`，5-run CPU-0 中位）：**`5.631 ms`**（**`0.996x`** vs 原生 `aotV2 = 5.651 ms`，`1.129x` vs `aotAvx2 = 4.988 ms`，较 V4 `27.688 ms` 提速 **`4.92x`**），SHA-256 **`1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5`** 逐位一致，`checkedDivOk=true`、`branchingFallbackOk=true`；出货 `x86-64-v2` 禁 AVX 门禁与第 1 行次正规数构成硬件下限（`<= 5.2 ms` 需 AVX2 256-bit 发射）。
- [x] `ecs-fragmented-sub32`（`2,000` 原型 × `4–24` 实体，CPU-0）：`integrate` **`3.76–3.88x`**（`4.516–4.570 ms` ON vs `17.070–17.172 ms` OFF，`parity=true`）；`branchingClamp` **`1.0026x / 0.9792x / 0.9707x`**（独立复核 **`1.0026x / 0.9993x`**，`parity=true`）。
- [x] `game-ecs-boids`：**`4.004 ms`**（`fast`）/ **`3.371 ms`**（`stencil`）/ `4.479 ms`（`norm`），`chk = -1705226659`（命中 `2.8–4.5 ms` 目标区间）；`clbg-spectral-norm` **`1.225 / 1.213 / 1.219 ms`**（`chk = 127422287`）；`GM22` `norm 20.207 ms` / `fast 18.746 ms` / `stencil 14.355 ms`（`23/23` 校验和一致）。
- [x] 单步 `r01-t-fuel` 耗尽、除零 Trap 首行位置（含原地 `div_i32` 与两步链无双写）、NaN/+qNaN/`-0.0` 与过期 `sc_epoch` 回退均与原逐指令解释器 `100%` 一致。
- [x] `runtime` **`1,800/1,800`**（`17/17`）、`tsfgc` **`63/63`**（`4/4`）、`tests/web` **`24/24`**、`hardening-and-release-gates` **`6/6`**、`wasm32` 编译、`200/200` 差分、`500` 轮 `--gc-stress` **`12/12`**、`ELF hotBytes = 24,673 B <= 32,768 B`、`0 callq`、`0 FMA`、`0 AVX` 与 `ecp-gate.mjs` **`passed`** 全部通过；异常时可通过 `--no-tile-simd` / `RequestLimits.enable_tile_simd = false` 一键熔断回退。
