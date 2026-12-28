<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — Wave V8 四轨并行核心优化

- **状态**：Done（已合入 `dev` @ `9a388a5f`，跨轨 `--stencil` 修复 @ `a6eb7fb4`）
- **基线参照**：`f9e70396` / Wave 0 `daf1e03c`（`suites-tsfg` `GM22`: `vm-fast 14.282 ms`, `vm-stencil 9.654 ms`）

## 并行赛道合入记录（零文件冲突，四轨 `git merge-tree` = `60abe445db50dc403cc2aa7bec0f83d359df430c`）

1. **Track A — 循环多槽提升与批量快路径**（`feat/v8-track-a` @ `b52f9996`）：
   - `runtime/vm/stencil-x64-{inst,loop-emit,loop-ops,loop-plan}.zig`（全部 `<= 2,500` 行）。
2. **Track B — 栈上返回地址缓存（RAS）与 OOP/PIC 精修**（`feat/v8-track-b` @ `059a37c7`）：
   - `runtime/vm/stencil-x64{,-buf,-oop,-tests}.zig`（全部 `<= 2,500` 行）。
3. **Track C1 — Tile-SIMD 2.0 结构化核**（`feat/v8-track-c1` @ `f2ff48c7`）：
   - `runtime/vm/{dispatch-tile-simd,tile-simd-match,tests-simd}.zig`（全部 `<= 2,500` 行）。
4. **Track C2 — 预解码融合、内联展平与字段读取 CSE**（`feat/v8-track-c2` @ `f27baa32`）：
   - `runtime/vm/{dispatch-fast-helpers,dispatch-macro,predecode,superinstructions}.zig`。
5. **跨轨 `--stencil` 回归修复**（`dev` @ `a6eb7fb4`）：
   - `awfy-deltablue --stencil`（奇数 `arg_base` 触发 `can_overlap` 奇数 `base_sp` 断言）：于 `dispatch-fast.zig:724,5145` 补齐偶数 `arg_base` 守卫。
   - `awfy-permute --stencil`（展平后 `entry_tags.len < reg_count` 跳过标签初始化）：新增 `OFF_FN_ENTRY_TAGS_LEN`（`stencil-x64.zig:837`），提取共享 `emitSeedEntryTags` 并在 `thunk_call_intra` 钳制拷贝长度与尾清零，补充 `#812-1`/`#812-2` 回归测试。

## 验收结果（`a6eb7fb4`，真实 Release 构建）

- **双布局 Canonical 构建**：`runtime`、`runtime-release-fast`、`runtime-linux-x64-fast`、`tsfgc` 与 Windows SDK `bin/`（共 `22` 对 SHA-256 `HASH_MISMATCH=0`）；清理临时工作树与构建缓存回收 `21.28+ GB`。
- **门禁**：
  - `runtime` `zig build test --summary all`：`17/17` 步骤、`2,141/2,141` 执行通过（`test-core-runtime` `41` 缓存共 `2,182`），`0` 失败、`0` 泄漏。
  - `tooling/tsfgc` `zig build test --summary all`：`4/4` 步骤、`64/64` 通过，`0` 失败。
  - `eng/ecp-gate.mjs`（`f9e70396..a6eb7fb4`）：`passed`，`issues=[]`；`contracts/**`、`compiler/core-ir/sources.json` `0` diff。
  - `tests/release/hardening-and-release-gates.test.mjs`：`6/6` 通过。
  - Linux `x86_64_v2` ELF：`DISPATCH_TABLE*.run` `182` 项 / **`25,734 B <= 32,768 B`**、`callq=0`、`dual_jmp=54`、`fma=0`、`ymm_zmm=0`、`vex=0`；Win64 PE：`fma=0`、`ymm_zmm=0`、`vex=0`。
  - 4 模 `.tbc` 差分（`vm-norm` / `vm-fast` / `vm-fast --stencil` / `vm-fast --stencil --no-fuel`，200 探针）：**`200/200 MATCH`**。
  - `run-aot-diff.mjs`（200 探针）：**`200/200 MATCH`**。
  - 500 轮 `--gc-stress`（15 项代表负载 `pure` + `--stencil`）：**`30/30 OK`（`BAD=0`）**，GC 次数逐项一致。
- **独占 CPU-0 基准**：
  - `suites-tsfg` `GM21 / GM22 / GM23`：`vm-norm` `5.393 / 5.279 / 5.260 ms`、`vm-fast` `5.134 / 5.012 / 4.990 ms`、`vm-stencil` **`3.145 / 3.064 / 3.300 ms`**（**达标 `vm-stencil GM22 <= 3.5 ms` 与 `vm-fast GM22 <= 11.5 ms`**）。
  - `suites`（JS-compat）`GM21 / GM22 / GM23`：`vm-norm` `15.304 / 14.163 / 13.522 ms`、`vm-fast` `14.381 / 13.316 / 12.710 ms`、`vm-stencil` **`7.056 / 6.442 / 6.716 ms`**。
  - `100k x 60f ECS SoA`（SHA-256 `1d87e2c9...`）：`auto` `vmVcol=5.819 ms`（`aotV2=6.934 ms`、`aotAvx2=4.331 ms`），`v2` `vmVcol=6.446 ms`。
  - 23 模块 Stencil 编译耗时：总计 `11.662 ms`（`11,662,400 ns`），单模块最大 `1.565 ms`（`awfy-deltablue`），稳态 `vecStoreAllocs=0`。
- **Wave 2（Phase 2）重点输入**：
  - `suites-tsfg` 中 `vm-stencil > vm-fast`：`vec3d-trs-skinning`（`16.839` vs `4.533 ms`，`0.28x` vs Wave 0）、`awfy-mandelbrot`（`20.080` vs `20.012 ms`）、`awfy-nbody`（`11.354` vs `11.293 ms`）、`awfy-bounce`（`0.171` vs `0.162 ms`）、`game-packet-codec`（`0.414` vs `0.406 ms`），以及较 Wave 0 回退项 `awfy-storage`（`1.739` vs `1.448 ms`）。
  - Stencil 编译耗时 Top 5：`awfy-deltablue`（`1.565 ms`）、`awfy-cd`（`1.558 ms`）、`awfy-havlak`（`1.134 ms`）、`awfy-richards`（`0.945 ms`）、`awfy-json`（`0.856 ms`）。
