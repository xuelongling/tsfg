<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-dascript-parity`

- **当前状态**：**Active — Wave 1（Wave V8）四轨与 `--stencil` 跨轨修复已合入 `dev`（`a6eb7fb4`），准备启动 Wave 2 长尾狙击**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-vm-nextgen-v5-v7`](../../archive/2026-12-vm-nextgen-v5-v7/progress.md)
- **基线提交（`tcfg` / 本地 `dev`）**：`f9e70396`（Wave 6：`47c776f8`；Wave 0：`daf1e03c`；Wave 1 合入与跨轨修复：`9a388a5f` -> `a6eb7fb4`）
- **工具链锁定**：Zig `0.17.1`（LLVM `22.1.8`），Windows x64 Tier-6 / Linux x64 `x86-64-v2` / ARM64 跨目标

## 阶段看板

| 阶段 | 执行单 | 状态 | 分支 / 提交 OID | 核心验收摘要 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0（Wave 0）** | [phase-0-hygiene-and-modular-split.md](phases/phase-0-hygiene-and-modular-split.md) | Done | `dev` @ `daf1e03c`（合入 `d8b4c9b8` + `fcf03e4a`） | 双轨零冲突合入；`HASH_MISMATCH=0`；`runtime` **`2,014/2,014`**；`hardening` **`6/6`**；`run-aot-diff` **`200/200`**；Linux ELF `182` / `25,734 B` / `0 callq` / `54 dual_jmp` |
| **Phase 1（Wave V8）** | [phase-1-wave-v8-four-track-core.md](phases/phase-1-wave-v8-four-track-core.md) | Done | `dev` @ `a6eb7fb4`（四轨合入 `9a388a5f` + 跨轨修复 `a6eb7fb4`） | **`suites-tsfg` `GM22`: `vm-stencil 3.064 ms`（`3.15x`，达标 `<= 3.5 ms`）、`vm-fast 5.012 ms`（`2.85x`，达标 `<= 11.5 ms`）**；`suites` `GM22`: `vm-stencil 6.442 ms`（`2.07x`）；`runtime` **`2,141/2,141`**（`+41` 缓存共 `2,182`）；`tsfgc` **`64/64`**；`hardening` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200`**；4 模 `.tbc` **`200/200`**；500 轮 `--gc-stress` **`15x2 BAD=0`**；Linux ELF `182` / **`25,734 B`** / `0 callq` / `54 dual_jmp` / `0 FMA/AVX/VEX` |
| **Phase 2（Wave V9）** | [phase-2-wave-v9-longtail-sniper.md](phases/phase-2-wave-v9-longtail-sniper.md) | Ready | 待 Wave V9 开工 | 长尾与回退项定点狙击（`vec3d-trs-skinning --stencil` `16.839 ms` vs `fast 4.533 ms`、`awfy-storage` `1.739 ms`、`awfy-havlak`、`awfy-json`、`compile_ns` Top 5） |
| **Phase 3（Wave V10）** | [phase-3-wave-v10-convergence-and-signoff.md](phases/phase-3-wave-v10-convergence-and-signoff.md) | Planned | 待 Wave V9 收口 | 全量验收、文档刷新、归档 |

## 关键指标快照（Wave 1 合入 `a6eb7fb4`，独占 CPU-0）

- `suites-tsfg` `GM21 / GM22 / GM23`（对照 Wave 0 `daf1e03c`）：
  - `vm-norm`：`5.393 / 5.279 / 5.260 ms`（`16.629 / 15.504 / 15.506 ms`）
  - `vm-fast`：`5.134 / 5.012 / 4.990 ms`（`15.325 / 14.282 / 14.271 ms`）
  - `vm-stencil`：`3.145 / 3.064 / 3.300 ms`（`10.254 / 9.654 / 9.353 ms`）
- `suites`（JS-compat）`GM21 / GM22 / GM23`（对照 Wave 0 `daf1e03c`）：
  - `vm-norm`：`15.304 / 14.163 / 13.522 ms`（`21.585 / 19.976 / 19.754 ms`）
  - `vm-fast`：`14.381 / 13.316 / 12.710 ms`（`19.892 / 18.413 / 18.195 ms`）
  - `vm-stencil`：`7.056 / 6.442 / 6.716 ms`（`14.299 / 13.340 / 12.745 ms`）
- `100k x 60f ECS SoA`（SHA-256 `1d87e2c9...` 逐位一致）：`auto` `vmVcol=5.819 ms`（`aotV2=6.934 ms`、`aotAvx2=4.331 ms`、`vm/aotV2=0.839x`、`vm/aotAvx2=1.343x`）；`v2` `vmVcol=6.446 ms`
- 23 模块 Stencil 编译耗时：总计 **`11.662 ms`**（`11,662,400 ns`），单模块最大 **`1.565 ms`**（`1,565,400 ns`，`awfy-deltablue`），稳态 `vecStoreAllocs=0`
- `DISPATCH_TABLE*.run`（Linux ELF `x86_64_v2`）：`182` 项 / `25,734 B <= 32,768 B`、`callq=0`、`dual_jmp=54`、`FMA=0`、`YMM/ZMM=0`、`VEX=0`；Win64 PE：`FMA=0`、`YMM/ZMM=0`、`VEX=0`
- 门禁：`runtime` 单测 **`2,141/2,141`**（`test-core-runtime` `41` 缓存共 `2,182`）；`tsfgc` 单测 **`64/64`**；`hardening-and-release-gates` **`6/6`**；`ecp-gate` `passed`；`run-aot-diff` **`200/200 MATCH`**；4 模 `.tbc` 差分 **`200/200 MATCH`**；500 轮 `--gc-stress`（15 项 `pure` + `--stencil`）**`30/30 BAD=0`**

## 会话接力入口

1. Wave 1 四轨（Track A `b52f9996`、Track B `059a37c7`、Track C1 `f2ff48c7`、Track C2 `f27baa32`）零冲突合入 `dev` @ `9a388a5f`，跨轨回归（`awfy-deltablue` 奇数 `base_sp`、`awfy-permute` `entry_tags` 截断）于 `a6eb7fb4` 根因修复并全门禁通过。
2. 4 个 Wave 1 临时工作树、临时分支、构建产物及本地缓存已回收（累计释放 `21.28+ GB`）。
3. Wave 2（Phase 2）重点狙击项：`vec3d-trs-skinning --stencil`（`16.839 ms` vs `vm-fast 4.533 ms`）、`awfy-storage`（`1.739 ms` vs Wave 0 `1.448 ms`）、`awfy-havlak`（`675.076 ms`）、`awfy-json`（`5.069 ms`），以及 `awfy-deltablue`/`awfy-cd`/`awfy-havlak`/`awfy-richards`/`awfy-json` Stencil 编译耗时优化与 `suites` JS-compat 尾项。
