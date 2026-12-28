<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-dascript-parity`

- **当前状态**：**Archived — 全量验收通过并归档（2026-12-28；最终代码与 SDK HEAD `c329c473a592d470ee2c97877b31e7d83263b4a6`；纯 `.tbc` `TSFGR05B 3.1.0`，零 `.tmeta` / `--hybrid-*`）**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../2026-12-vm-nextgen-v5-v7/progress.md)
- **提交链（`tcfg` / `dev`）**：`f9e70396`（基线） → `daf1e03c`（Wave 0） → `a6eb7fb4`（Wave 1 / V8） → `0cfa9958`（Wave 2 / V9） → `2c5504bd`（Wave 3 / V10） → `2c984610`（`feat/v10b` 合入） → `1e5e6b0e`（`wasm32` `comptime` 守卫） → **`c329c473`**（双轴 `code-review` 修复）
- **工具链锁定**：Zig `0.17.1`（LLVM `22.1.8`），Windows x64 Tier-6 / Linux x64 `x86-64-v2` / ARM64 跨目标

## 阶段看板

| 阶段 | 执行单 | 状态 | 分支 / 提交 OID | 核心验收摘要 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | Done | `dev` @ `daf1e03c`（合入 `d8b4c9b8` + `fcf03e4a`） | 双轨零冲突合入；`HASH_MISMATCH=0`；`runtime` **`2,014/2,014`**；`hardening` **`6/6`**；`run-aot-diff` **`200/200`**；Linux ELF `182` / `25,734 B` / `0 callq` / `54 dual_jmp` |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | Done | `dev` @ `a6eb7fb4`（四轨合入 `9a388a5f` + 跨轨修复 `a6eb7fb4`） | **`suites-tsfg` `GM22`: `vm-stencil 3.064 ms`、`vm-fast 5.012 ms`**；`suites` `GM22`: `6.442 ms`；`runtime` **`2,141/2,141`**（`+41` 缓存共 `2,182`）；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`200/200`**；`--gc-stress` **`30/30 BAD=0`**；Linux ELF `182` / `25,734 B` / `0 callq` / `54 dual_jmp` |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | Done | `dev` @ `0cfa9958`（合入 `6a174204` + `de4a5cca` + `2c187e2f`） | **`suites-tsfg` `GM22`: `vm-stencil 2.569 ms`、`GM23 2.584 ms`**；`suites` `GM22`: `5.300 ms`；`vec3d-trs-skinning` `2.931 ms`；`100k ECS` `auto 5.653 ms`；`runtime` **`2,263/2,263`**；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`run-aot-diff` **`200/200`**；`--gc-stress` **`36/36 BAD=0`** |
| **Phase 3（Wave V10 + V10B + V10C）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | **Done (Archived)** | `dev` @ `c329c473`（`2c5504bd` + `2c984610` + `1e5e6b0e` + `c329c473`） | **`suites-tsfg` `GM22`: `vm-stencil 2.143 ms`（`GM21 2.160`、`GM23 2.173 ms`，快于 `v8-jit 2.608` 与 `luajit-jit 3.157`）、`vm-fast 5.054 ms`**；`suites` `GM22`: `4.863 ms`（`2.6586x` over `vm-fast 12.929`）；`awfy-list` 修复后 `1.0596 ms`（`insns=2479693/2479693`）；`100k ECS auto 5.693 ms`；热 `compile_ns` **`1.476 / 0.351 ms`**；`runtime` **`2,288/2,288`**（`1e5e6b0e`: `2,326/2,326`）；`tsfgc` **`64/64`**；`run-aot-diff` **`200/200`**；`tests/abi` **`15/15`**；`tests/web` **`24/24`**；`hardening` **`6/6`**；`linux-cross-build` **`3/3`**；`contract-compatibility-cli` **`14/14`**；`arm64-platforms` `1 pass/6 skip/0 fail`；4 模 `.tbc` **`22/22` 全字段精确对齐**；`--gc-stress` **`20/20 BAD=0`**；Linux ELF `182` / **`25,734 B`** / `0 callq` / `54 dualJmp`；`ecp-gate` `passed` |

## 最终指标快照（`1e5e6b0e` / `c329c473`，独占 CPU-0，纯 `.tbc`）

- `suites-tsfg` `GM21 / GM22 / GM23`（对照基线 `f9e70396`）：
  - `vm-norm`：`5.515 / 5.394 / 5.376 ms`（`16.483 / 15.372 / 15.373 ms`）
  - `vm-fast`：**`5.175 / 5.054 / 5.039 ms`**（`15.178 / 14.144 / 14.138 ms`，`2.80x` 提速）
  - `vm-stencil`：**`2.160 / 2.143 / 2.173 ms`**（`10.178 / 9.577 / 9.283 ms`，`4.47x` 提速）
- `suites`（JS-compat）`GM21 / GM22 / GM23`：`vm-fast` `13.956 / 12.929 / 12.929 ms`；`vm-stencil` **`5.289 / 4.863 / 4.863 ms`**（`2.6586x` over `vm-fast`）
- `100k x 60f ECS SoA`（SHA-256 `1d87e2c9...24b5`）：`auto` `vmVcol=5.693 / aotV2=5.051 / aotAvx2=3.905 ms`（per-run 中位比 `1.182x / 1.467x`）；`v2` `7.415 / 4.845 / 4.275 ms`（`1.511x / 1.734x`）
- `ecs-fragmented-sub32`：`integrate 3.8438x`（`4.336 vs 16.667 ms`, `parity=true`）；`branchingClamp 0.9958x`（`75.797 vs 75.481 ms`, `parity=true`）
- `cross-tier-vec-pingpong`：`totalCallNs=25.127`, `directAotFnNs=11.504`, `bridgeOverheadNs=13.623`, `0` boxings / `0/0/0` `vecStoreAllocs`, `95%/5%` **`1.0674x <= 1.15x`**
- 23 模块 Stencil `compile_ns`：热进程内 15r 中位总计 **`1.476 ms`** / 最大 **`0.351 ms`**（`awfy-json`）；冷 CLI 总计 **`5.757 ms`** / 最大 **`0.770 ms`**（`awfy-havlak`）；Wave 3B `v10b` 参考值 `1.402 / 0.245 ms`（热）、`5.672 / 0.711 ms`（冷）
- 分割 Windows SDK（`c329c473`）：`sdkDigest=sha256:470d718f30332b220ff0b151b74292495fbdbc75a1f2d748bebed4dfabb0988a`（`74` 文件，`112,541,132 B`，`HASH_MISMATCH=0`）；`tsfg-sdk-windows-x64.zip` `928776e6c2e1c072bc9a2e92ffac8337d7dabd679aee12b0cf436076daa430bf`；`tsfg-aot-toolchain-windows-x64.zip` `a2647c8667ff2f2238d2c60a32d61e49c2e3d5caf1aa0a6a6654d9ab4494205b`；`tsfgc.exe` 已三处对齐 `60FAEA0BE6971086E4CD2F84FDD77E201A6AF9EE48F688B14CB0594610B9F7E9`

## 双轴 Review & 已知独立后续项

1. **双轴 `code-review` 收口（`c329c473`）**：
   - **Spec 轴**：修复 `tryEmitInlineCompactPairChase`（`runtime/vm/stencil-x64-alloc.zig`）遗漏的 `blocks[3]`/`blocks[5]`/`blocks[8]`/`blocks[6]`/`blocks[11]` `phys_ops` 记账与 `phys_limit` 预提交回退，`awfy-list` 达逐指令精确对齐（`insns=2479693/2479693`），补齐 `22/22` 4 模全字段对齐。
   - **Standards 轴**：更新 `RasRange.kind` 文档注释包含 `4`；拆分 `norm_exit_desc_stub` Win64 SEH 区间为 `kind=4`（`add $8, %rsp` 前结束）与 `kind=0`（覆盖 `jmp *%rax` `FF E0`）。
2. **`suites-tsfg/awfy-havlak.v2.aot.exe --bench-iters` 既有 `0xC0000005`（独立 AOT 跟进项，零 VM/GC 介入）**：单次与 `--gc-stress`、`tsfg-aot-avx2`、`suites/awfy-havlak` `tsfg-aot-v2` 及全部 VM/Stencil 均通过；根因为 `LoopStructureGraph.createNewLoop`（`__tsfg_ub_fn_2`）将入参 `bb`（`%r9`/`%r13`）滞留未入根直至 `tsfg_rt_new_obj`（`new SimpleLoop`）触发 `collectMinor()` 后写回陈旧 From-Space 指针。
3. **`aarch64-windows-msvc` `-Dlib-only=true`**：上游 Zig `0.17.1` 标准库缺陷（`std/debug/SelfInfo/Windows.zig:668:9: @ptrCast increases pointer alignment`）；`aarch64-linux-gnu`（`13` fns）与 `aarch64-macos-none`（`14` fns）`stencil` 段均为 `0` `x18` / `0` FMA。

## 归档收口记录

- `docs/benchmarks.md` 已刷新并新增 `Wave V8–V10` 全矩阵章节（Round 11 原样保留 `9,798 B` / SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`）。
- `runtime/README.md`、`docs/README.md`、`docs/plans/README.md`、`docs/plans/archive/README.md` 已同步更新，并通过 `git mv` 迁入 `docs/plans/archive/2026-12-vm-dascript-parity`。
