<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — Wave V10 全量收敛、验收与归档

- **状态**：In Progress（Wave 3 / V10 三轨已合入 `dev` @ `2c5504bd`，`tree 1bab8f3a2b28a9d90ae7c1a877c95835661496c7`；`GM22` `2.215 ms`、`GM23` `2.248 ms` 均达标，剩余 3 项细微负载差距与 `compile_ns` 交由 Wave 3B 决策/收口后归档）
- **基线参照**：Wave 2 `0cfa9958`（`suites-tsfg` `GM22`: `vm-fast 5.072 ms`, `vm-stencil 2.569 ms`, `GM23: 2.584 ms`）

## 三轨合入记录（零文件冲突）

1. **`feat/v10-gc`**（`620ee1bb`）：自适应新生代阈值（`8 MiB` 上限）、单遍 `remembered_scratch` 分区 Minor GC、Step 4 三色 `shadeOldGray` 与 `evacuateFullSlow` 快速搬迁（`2` 文件：`runtime/gc/nursery.zig`、`runtime/gen-gc.zig`）。
2. **`feat/v10-cb`**（`0de34e65`）：Stencil 编译耗时优化、紧凑 `5 B` 冷退出/未命中存根表与单前驱 `BlockCache` 保留（`3` 文件：`runtime/vm/stencil-x64-buf.zig`、`runtime/vm/stencil-x64-tests.zig`、`runtime/vm/stencil-x64.zig`）。
3. **`feat/v10-oq`**（`8b9c9842`）：递归 `ScratchSpan<u8>` 回溯内联、4 个零 VM 帧 `GcObject` 内联器、静态标量/`!can_ref` 字段读写快路径与 7-op 条件 getter `guard_fn_id` 精确 `phys_ops`/fuel/64-bit `type_id`/aliasing 校验（`3` 文件：`runtime/vm/stencil-x64-alloc.zig`、`runtime/vm/stencil-x64-inst.zig`、`runtime/vm/stencil-x64-oop.zig`）。

## 验收结果（`2c5504bd`，纯 `.tbc`，零 `.tmeta` / `--hybrid-*`）

- **边界与代码卫生**：`contracts/**` 与 `compiler/core-ir/sources.json` 对 `f9e70396` `0` diff；`compiler/core-ir/` `0` 处 `libLLVMipo`；全部 8 个修改文件 UTF-8 无 BOM、LF、首行 SPDX MIT；全部 `runtime/vm/stencil-*.zig <= 2,500` 行（最大 `2,497` 行）。
- **工作树回收**：移除 3 个 Wave 3 临时工作树、本地分支与构建目录，`git worktree list` 仅剩主检出。
- **双布局 Canonical 构建与同步**：`runtime`（`--release=safe`）、`runtime-release-fast`（`--release=fast`）、`runtime-linux-x64-fast`（`--release=fast`, `x86_64-linux-gnu`, `x86_64_v2`）、`tooling/tsfgc` 与 Windows SDK `bin/`+`lib/` 全量同步（初始 `25` 对 + `runtime --release=safe` 刷新 `8` 对，`HASH_MISMATCH=0`）；仓内无残留 `.zig-cache`。
- **门禁**：
  - `runtime` `zig build test --summary all`：`17/17` 步骤、**`2,298/2,298`** 通过，`0` 失败、`0` 泄漏。
  - `tooling/tsfgc` `zig build test --summary all`：`4/4` 步骤、**`64/64`** 通过，`0` 失败、`0` 泄漏。
  - Linux `x86_64_v2` ELF：`DISPATCH_TABLE*.run` `182` 项 / **`26,970 B <= 32,768 B`**、`callq=0`、`dual_jmp=54`、`fma=0`、`ymm_zmm=0`、`vex=0`；Win64 PE（fast 与 safe 的 `tsfg-vm.exe`、`tsfg_runtime.dll`）：`fma=0`、`ymm_zmm=0`、`vex=0`。
  - `eng/ecp-gate.mjs`（`f9e70396..2c5504bd`）：`status: "passed"`，`issues: []`。
  - `tests/release/hardening-and-release-gates.test.mjs`（独立运行）：**`6/6`** 通过。
  - `tests/acceptance/surface/run-aot-diff.mjs`（200 探针）：**`200/200 MATCH`**。
  - 4 模 `.tbc` 差分（22 个基准套件，`--release=safe` `vm-norm` / `vm-fast` / `vm-fast --stencil` / `vm-fast --stencil --no-fuel` + `exactFuel` / `exactFuel-1` `r01-t-fuel`）：**`22/22` `CHK_BAD=0`、`FUEL_BAD=0`**（`awfy-list` 历史 `insns` 差 `1319453/2479693`）。
  - Moving-GC `--gc-stress`（9 项 `500`r + `awfy-havlak` `5`r，`pure` + `--stencil`）：**`20/20 OK`（`GC_STRESS_BAD=0`）**。

## 独占 CPU-0 北极星 `HIT / GAP` 矩阵

| 指标 | 目标 | 实测（ms） | 状态 |
| :--- | :--- | ---: | :---: |
| `suites-tsfg` `vm-stencil` `GM22` | `<= 3.20` | **2.215** | HIT |
| `suites-tsfg` `vm-stencil` `GM22` 冲刺 | `<= 2.50` | **2.215** | HIT |
| `suites-tsfg` `vm-stencil` `GM23` | `<= 2.60` | **2.248** | HIT |
| `suites` (JS-compat) `vm-stencil` `GM21 / GM22 / GM23` | 参考 | **5.454 / 5.043 / 4.939** | — |
| `awfy-sieve` | `<= 0.60` | **0.120** | HIT |
| `awfy-nbody` | `<= 85.0` | **11.621** | HIT |
| `game-aabb-raycast` | `<= 7.50` | **0.666** | HIT |
| `game-packet-codec` | `<= 2.20` | **0.411** | HIT |
| `awfy-bounce` | `<= 0.65` | **0.165** | HIT |
| `awfy-deltablue` | `<= 1.10` | **0.950** | HIT |
| `awfy-richards` | `<= 8.50` | 8.510 | GAP (`+0.010`) |
| `awfy-permute` | `<= 5.05` | **2.397** | HIT |
| `awfy-towers` | `<= 10.7` | **7.119** | HIT |
| `awfy-storage` | `<= 0.52` | 0.601 | GAP (`+0.081`) |
| `awfy-list` | `<= 1.77` | **1.068** | HIT |
| `awfy-queens` | `<= 1.10` | **0.220** | HIT |
| `clbg-spectral-norm` | `<= 1.25` | **0.880** | HIT |
| `game-ecs-boids` | `<= 2.60` | **1.264** | HIT |
| `vec3d-trs-skinning` | `<= 3.80` | **3.117** | HIT |
| `100k x 60f ECS SoA` `auto`（SHA-256 `1d87e2c9...`） | `<= 5.90` | 6.026 (`v2`: `6.620`) | GAP (`+0.126`) |
| 23 模块 `--stencil <= vm-fast` | `23/23` | 20/23 | GAP（3 项 Tile 旁路噪声平手：`nbody` `+0.020`, `sieve` `+0.001`, `fannkuch` `+0.116`） |
| 23 模块冷 CLI `compile_ns` 总计 / 最大 | `< 2.50 / < 0.50` | 6.921 / 1.084 (`awfy-deltablue`) | GAP |
| 23 模块热进程内 `compile_ns` 总计 / 最大 | `< 2.50 / < 0.50` | **2.469** / 0.684 (`awfy-deltablue`) | 总计 HIT / 最大 GAP |
| Tier-0 (`vm-fast`) `GM22` | `<= 6.50`（硬 `<= 7.50`） | **5.128** | HIT |
| Tier-0 (`vm-fast`) `vec3d-trs-skinning` | `<= 6.00` | **5.062** | HIT |
| Tier-0 (`vm-fast`) `game-aabb-raycast` | `<= 10.0` | **1.030** | HIT |
| Tier-0 (`vm-fast`) `awfy-sieve` | `<= 1.10` | **0.119** | HIT |
| Tier-0 (`vm-fast`) `game-packet-codec` | `<= 3.50` | **0.411** | HIT |

## Wave 3B / 归档前待办

1. 大模块 Stencil 编译耗时焦点：`awfy-deltablue`（冷 `1.084` / 热 `0.684 ms`, `77/78` 函数）、`awfy-cd`（冷 `0.960` / 热 `0.584 ms`, `48/49`）、`awfy-havlak`（冷 `0.835` / 热 `0.363 ms`, `39/40`）、`awfy-richards`（冷 `0.595` / 热 `0.216 ms`, `29/30`）、`awfy-json`（冷 `0.537` / 热 `0.182 ms`, `50/57`）。
2. 收口 `awfy-richards`（差 `0.010 ms`）、`awfy-storage`（差 `0.081 ms`）、`100k ECS auto` 复核及 3 项 Tile 旁路噪声平手；随后完成 ARM64 跨编审计、`docs/benchmarks.md` / `runtime/README.md` 刷新、`git mv` 归档与推送 `origin/dev`。
