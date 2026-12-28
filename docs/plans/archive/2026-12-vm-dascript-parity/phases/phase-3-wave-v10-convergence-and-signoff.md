<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — Wave V10 全量收敛、验收与归档

- **状态**：Done（Archived 2026-12-28；最终代码与 SDK HEAD `c329c473a592d470ee2c97877b31e7d83263b4a6`；含 Wave 3 `2c5504bd` + Wave 3B `2c984610` + `wasm32` 守卫 `1e5e6b0e` + 双轴 review-fix `c329c473`）
- **基线参照**：Wave 2 `0cfa9958`（`suites-tsfg` `GM22`: `vm-fast 5.072 ms`, `vm-stencil 2.569 ms`, `GM23: 2.584 ms`）

## 三轨合入记录（零文件冲突）

1. **`feat/v10-gc`**（`620ee1bb`）：自适应新生代阈值（`8 MiB` 上限）、单遍 `remembered_scratch` 分区 Minor GC、Step 4 三色 `shadeOldGray` 与 `evacuateFullSlow` 快速搬迁（`2` 文件：`runtime/gc/nursery.zig`、`runtime/gen-gc.zig`）。
2. **`feat/v10-cb`**（`0de34e65`）：Stencil 编译耗时优化、紧凑 `5 B` 冷退出/未命中存根表与单前驱 `BlockCache` 保留（`3` 文件：`runtime/vm/stencil-x64-buf.zig`、`runtime/vm/stencil-x64-tests.zig`、`runtime/vm/stencil-x64.zig`）。
3. **`feat/v10-oq`**（`8b9c9842`）：递归 `ScratchSpan<u8>` 回溯内联、4 个零 VM 帧 `GcObject` 内联器、静态标量/`!can_ref` 字段读写快路径与 7-op 条件 getter `guard_fn_id` 精确 `phys_ops`/fuel/64-bit `type_id`/aliasing 校验（`3` 文件：`runtime/vm/stencil-x64-alloc.zig`、`runtime/vm/stencil-x64-inst.zig`、`runtime/vm/stencil-x64-oop.zig`）。

## 验收结果（`2c5504bd`，纯 `.tbc`，零 `.tmeta` / `--hybrid-*`）

- **边界与代码卫生**：`contracts/**` 与 `compiler/core-ir/sources.json` 对 `f9e70396` `0` diff；`compiler/core-ir/` `0` 处 `libLLVMipo`；全部 8 个修改文件 UTF-8 无 BOM、LF、首行 SPDX MIT；全部 11 个 `runtime/vm/stencil-*.zig <= 2,500` 行（最大 `2,498` 行，`stencil-x64-loop-plan.zig`）。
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

## Wave 3B (`2c984610`)、`wasm32` 守卫 (`1e5e6b0e`) 与双轴 Review-Fix (`c329c473`) 最终验收

1. **`2c984610`（`--no-ff feat/v10b` @ `e5bf746f`）**：热点门控延迟编译（大模块 `elig_cnt>12 && elig_ops>520` 二次调用升阶统一 RX Slab）、`ras_step_shift=7`（`65..128` 寄存器 + `fn_self_rec`）、`packed_ref` `fill-null` 批量循环、`emitSeedEntryTags` 直通阈值 `48 -> 80`、去除 `emitGcObjNurseryBumpCore` 3 条冗余清零写入、修复 RAS 循环退出 SEH 与 vtable 越界检查。
2. **`1e5e6b0e`（`wasm32` 守卫）**：以 `if (STENCIL_ENABLED_PLATFORM)` 保护 `runtime/vm/stencil-x64.zig:146-152` 中 x86-64 `WinUnwindInfoAlloc`/`RasCpuFrame`/`RasExitInfo` 尺寸 `comptime` 断言，解除 `tests/web` `21/24` 阻塞。
3. **`c329c473`（双轴 `code-review` 修复）**：
   - **Spec 轴**：`tryEmitInlineCompactPairChase`（`runtime/vm/stencil-x64-alloc.zig`, `2,487`L）补齐 `chase_cost = blocks[5]+blocks[8]+blocks[3]`、`ret_false_cost = blocks[11]`、`ret_true_cost = blocks[5]+blocks[6]` 及 `phys_limit` 预提交回退，`awfy-list` 恢复逐指令精确一致（`fuel=265542/265542`, `insns=2479693/2479693`）。
   - **Standards 轴**：`RasRange.kind`（`runtime/vm/stencil-x64.zig`, `2,484`L）文档补齐 `4`；`norm_exit_desc_stub`（`runtime/vm/stencil-x64-buf.zig`, `2,449`L）于 `add $8, %rsp` 后拆分为 `kind=4` 与 `kind=0`（覆盖 `jmp *%rax` `FF E0`）。
   - 新增回归单测：`v10c: tryEmitInlineCompactPairChase exact phys_ops parity and non-RAS norm_exit_desc_stub SEH`（`stencil-x64-tests.zig`, `2,211`L）。

### 最终门禁与 SDK 摘要（纯 `.tbc`，零 `.tmeta` / `--hybrid-*`）

- **单测与门禁**：`runtime` **`2,288/2,288`**（`c329c473`，`17/17` 步骤，0 失败 0 泄漏；`1e5e6b0e` 报 `2,326/2,326`）、`tooling/tsfgc` **`64/64`**、`run-aot-diff` **`200/200 MATCH`**、`tests/abi` **`15/15`**、`tests/web` **`24/24`**、`hardening-and-release-gates` **`6/6`**、`linux-cross-build` **`3/3`**、`contract-compatibility-cli` **`14/14`**、`arm64-platforms` **`1 pass / 6 skip / 0 fail`**、`eng/ecp-gate.mjs`（`f9e70396..c329c473`）**`passed`**（`issues: []`）。
- **4 模 `.tbc` 差分（`c329c473`）**：**`22/22` `CHK_BAD=0, FUEL_BAD=0, INSN_OR_OTHER_BAD=0`**（`awfy-list`: `chk=100, fuel=265542/265542, insns=2479693/2479693, ef-1=trap:r01-t-fuel`）。
- **Moving-GC `--gc-stress`**：`20/20 OK`（`9` 项 `500r` + `awfy-havlak 5r`，`pure` + `--stencil`）；`c329c473` `awfy-list` `500r` `pure`/`stencil` 均 `ok chk=100`。
- **ISA 与 L1i**：Linux ELF `runtime-linux-x64-fast/bin/tsfg-vm` `DISPATCH_TABLE*.run` **`182` 项 / `25,734 B <= 32,768 B`**（直测 `llvm-objdump -t` 符号求和；Wave 2/3 旧脚本曾报 `26,970 B`）、`callq=0`、`dualJmp=54`、`fma=0`、`avx=0`、`vex=0`；Win64 PE `9/9 PASS`（`fma=0, avx=0, vex=0`）；`aarch64-linux-gnu`（`13` fns）与 `aarch64-macos-none`（`14` fns）`stencil` 段 `fma=0, x18=0`。
- **最终分割 Windows SDK（`c329c473`）**：`sdkDigest=sha256:470d718f30332b220ff0b151b74292495fbdbc75a1f2d748bebed4dfabb0988a`（`74` 文件，`112,541,132 B`，`HASH_MISMATCH=0`）；`tsfg-sdk-windows-x64.zip` `928776e6c2e1c072bc9a2e92ffac8337d7dabd679aee12b0cf436076daa430bf`；`tsfg-aot-toolchain-windows-x64.zip` `a2647c8667ff2f2238d2c60a32d61e49c2e3d5caf1aa0a6a6654d9ab4494205b`；`tsfgc.exe` 三处哈希一致 `60FAEA0BE6971086E4CD2F84FDD77E201A6AF9EE48F688B14CB0594610B9F7E9`。

### 最终独占 CPU-0 `HIT / GAP` 汇总（`1e5e6b0e` + `c329c473` `awfy-list`）

| 指标 | 基线（`f9e70396`） | 目标 | 最终实测 | 状态 |
| :--- | ---: | ---: | ---: | :---: |
| `suites-tsfg` `vm-stencil` `GM22` / `GM21` / `GM23` | `9.577 / 10.178 / 9.283 ms` | `<= 4.5`（冲刺 `<= 2.50`） | **`2.143 / 2.160 / 2.173 ms`** | **HIT** |
| `suites-tsfg` `vm-fast` `GM22` | `14.144 ms` | `<= 11.5 ms` | **`5.054 ms`** | **HIT** |
| `suites`（JS-compat）`vm-stencil` `GM22` | `13.495 ms` | 参考 | **`4.863 ms`**（`2.6586x` vs `vm-fast 12.929`） | — |
| `awfy-nbody` / `fannkuch` / `aabb` / `packet` | `151.5 / 111.1 / 13.2 / 7.8 ms` | 跟踪 `luajit-jit` | **`11.438 / 27.226 / 0.663 / 0.411 ms`**（全优于 `luajit-jit`） | **HIT** |
| `awfy-richards` / `awfy-storage` / `awfy-list` | — | `<= 8.50 / <= 0.52 / <= 1.77` | **`8.041 / 0.439 / 1.0596 ms`**（`-0.56%`） | **HIT** |
| `100k x 60f ECS SoA` `auto` / `v2`（`vmVcol`） | `5.716 / 6.507 ms` | `<= 5.90`（`auto`） | **`5.693 / 7.415 ms`** | **HIT** |
| `ecs-fragmented-sub32` `integrate` | `3.8531x` | `>= 3x` | **`3.8438x`**（`4.336 vs 16.667 ms`） | **HIT** |
| `cross-tier-vec-pingpong` `95%/5%` | `1.0343x` | `<= 1.15x` | **`1.0674x`**（`25.127 ns` / `13.623 ns` 开销） | **HIT** |
| 热 23 模块 `compile_ns` 总计 / 最大 | — | `< 2.50 / < 0.50 ms` | **`1.476 / 0.351 ms`**（`v10b`: `1.402 / 0.245 ms`） | **HIT** |
| 冷 CLI 23 模块 `compile_ns` 总计 / 最大 | `10.150 / 1.579 ms` | 跟踪 | `5.757 / 0.770 ms`（`v10b`: `5.672 / 0.711 ms`） | — |
| `aarch64-windows-msvc` `-Dlib-only=true` | — | 可行时验证 | Zig `0.17.1` `SelfInfo/Windows.zig:668` 阻塞 | **GAP (Zig std)** |
| `suites-tsfg/awfy-havlak.v2.aot.exe --bench-iters` | — | VM 范围外 | `0xC0000005`（`createNewLoop` `%r9`/`%r13` 未入根） | **GAP (AOT follow-up)** |

### 独立后续项与归档结论

- 文档、基准、架构地图已刷新（`docs/benchmarks.md`、`runtime/README.md`、`docs/README.md`、`docs/plans/README.md`、`docs/plans/archive/README.md`），本专项已归档至 `docs/plans/archive/2026-12-vm-dascript-parity`。
- 两个非 VM 独立跟进项保留清晰记录：`awfy-havlak.v2.aot.exe` `createNewLoop` 根序问题（`compiler/core-ir/`）与 `aarch64-windows-msvc` 上游 Zig `0.17.1` 标准库对齐缺陷。
