<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — Wave V9 长尾热点定点狙击

- **状态**：Done（已合入 `dev` @ `0cfa9958`，`tree 9d069dafe07a38707ce04acb8a9323060d5f3d71`）
- **基线参照**：Wave 1 `a6eb7fb4`（`suites-tsfg` `GM22`: `vm-fast 5.012 ms`, `vm-stencil 3.064 ms`, `GM23: 3.300 ms`）

## 三轨合入记录（零文件冲突）

1. **`feat/v9-cv`**（`6a174204` -> `2d48b3f4`）：`x86_64_sysv` TRS 蒙皮快路径、7 项整核 Tile 旁路跳过 Stencil 编译、直接 Slab 编译统计与 `initial_compile_ns`/`cumulative_compile_ns` 跟踪（`4` 文件）。
2. **`feat/v9-oop`**（`de4a5cca` -> `b026550d`）：内联新生代分配（拆分 `stencil-x64-alloc.zig`）、GC 对象字段读写快路径、pair-chase 与闭包 RAS；包含 verifier #830 修复（GC root mask、`call_indirect` sidecar、fuel/phys_ops 恢复、`field_set` guard）与 `R_R10/R_R11` 重置、`inline_masks` 扩容（`7` 文件）。
3. **`feat/v9-col`**（`2c187e2f` -> `0cfa9958`）：`Map`/`Set` `i32`/`ref` 探测快路径、中尺寸 4x 扩容、SSE2 字符串操作与类型化 `dispatch-collections`（`3` 文件）。

## 验收结果（`0cfa9958`，真实 Release 构建）

- **双布局 Canonical 构建**：`runtime`（`--release=safe`）、`runtime-release-fast`（`--release=fast`）、`runtime-linux-x64-fast`（`--release=fast`, `x86_64-linux-gnu.2.36`, `x86_64_v2`）、`tsfgc`（`--release=safe`）与 Windows SDK `bin/`（共 `18` 对 SHA-256 `HASH_MISMATCH=0`）；仓库内无残留 `.zig-cache`。
- **工作树回收**：移除 3 个 Wave 2 临时工作树、分支与构建目录，释放 **`+9.73 GB`**。
- **门禁**：
  - `runtime` `zig build test --summary all`：`17/17` 步骤、**`2,263/2,263`** 通过，`0` 失败、`0` 泄漏。
  - `tooling/tsfgc` `zig build test --summary all`：`4/4` 步骤、**`64/64`** 通过，`0` 失败。
  - `eng/ecp-gate.mjs`（`f9e70396..0cfa9958`）：`passed`，`issues=[]`；`contracts/**`、`compiler/core-ir/sources.json` `0` diff。
  - `tests/release/hardening-and-release-gates.test.mjs`：**`6/6`** 通过（并发初跑因临时目录 `EBUSY` 冲突重跑后全绿）。
  - Linux `x86_64_v2` ELF：`DISPATCH_TABLE*.run` `182` 项 / **`26,970 B <= 32,768 B`**、`callq=0`、`dual_jmp=54`、`fma=0`、`ymm_zmm=0`、`vex=0`；Win64 PE（fast / safe）：`fma=0`、`ymm_zmm=0`、`vex=0`。
  - `run-aot-diff.mjs`（200 探针）：**`200/200 MATCH`**。
  - 4 模 `.tbc` 差分（`vm-norm` / `vm-fast` / `vm-fast --stencil` / `vm-fast --stencil --no-fuel`，200 探针）：**`200/200 MATCH`**。
  - `--gc-stress`（17 项 `500`r + `awfy-havlak` `5`r，`pure` + `--stencil`）：**`36/36 PASSED`（`BAD=0`）**，校验和、fuel 与 GC 次数逐项一致。
- **独占 CPU-0 基准**：
  - `suites-tsfg` `GM21 / GM22 / GM23`：`vm-norm` `5.433 / 5.314 / 5.298 ms`、`vm-fast` `5.197 / 5.072 / 5.054 ms`、`vm-stencil` **`2.615 / 2.569 / 2.584 ms`**（**达标 `GM22 <= 3.20` 与 `GM23 <= 2.60`**，距冲刺 `2.50 ms` 差 `+0.069 ms`；`allChecksumsMatch=true`）。
  - `suites`（JS-compat）`GM21 / GM22 / GM23`：`vm-norm` `15.007 / 13.908 / 13.299 ms`、`vm-fast` `14.133 / 13.101 / 12.524 ms`、`vm-stencil` **`5.756 / 5.300 / 5.164 ms`**（`allChecksumsMatch=true`）。
  - 核心提速：`vec3d-trs-skinning` `2.931 ms`（`5.75x` vs W1）、`clbg-binary-trees` `0.146 ms`（`4.71x`）、`awfy-storage` `0.632 ms`（`2.75x`）、`awfy-list` `1.084 ms`（`1.91x`）、`awfy-cd` `1.691 ms`（`1.51x`）、`awfy-richards` `10.462 ms`（`1.17x`）、`awfy-towers` `7.351 ms`（`1.12x`）、`awfy-queens` `1.904 ms`（`1.07x`）、`awfy-havlak` `638.407 ms`（`1.06x`）。
  - `100k x 60f ECS SoA`（CPU-0 五次中位，SHA-256 `1d87e2c9...`）：`auto` **`vmVcol=5.653 ms`**（`aotV2=5.447 ms`、`aotAvx2=4.360 ms`、`vm/aotV2=1.038x`、`vm/aotAvx2=1.297x`）；`v2` `vmVcol=6.425 ms`。注：Zig `0.17.1` `build-exe` 中 `-O ReleaseFast -mcpu x86_64_v3` 需同时作用于 `-Mroot` 与 `-Mrt` 两个模块。
  - 23 模块 Stencil 编译耗时（CPU-0 五次中位，`initial == cumulative`）：总计 **`8.455 ms`**（`8,455,400 ns`），单模块最大 **`1.330 ms`**（`awfy-deltablue`），7 个整核 Tile 旁路模块为 `0 ns`，稳态 `vecStoreAllocs=0`。
- **Wave 3（Phase 3）收口重点**：
  - `suites-tsfg` 中 `st > fast` 仅剩 4 项整核 Tile 旁路噪声平手（`awfy-bounce` `+0.000 ms`、`awfy-nbody` `+0.035 ms`、`clbg-fannkuch-redux` `+0.005 ms`、`clbg-spectral-norm` `+0.005 ms`，均 `<= 0.5%`）。
  - 剩余单负载北极星缺口：`awfy-deltablue`（`2.148` vs `1.10 ms`）、`awfy-richards`（`10.462` vs `8.50 ms`）、`awfy-queens`（`1.904` vs `1.10 ms`）、`awfy-storage`（`0.632` vs `0.52 ms`）；以及 `game-grid-astar` 较 Wave 1 回退（`44.422` vs `38.579 ms`）与编译耗时（总计 `8.455` vs `< 2.50 ms`，最大 `1.330` vs `< 0.50 ms`）。
