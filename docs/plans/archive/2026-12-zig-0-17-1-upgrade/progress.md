<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-zig-0-17-1-upgrade`

- **当前状态**：Phase 0 全量验收通过并归档（2026-12-26），全部门禁 `100%` 绿灯。
- **跨仓提交映射（`tcfg` / `dev`）**：
  - 基线（升级前）：`92c10dc17c32573464d30d709ed253fe1ee56976`
  - `ECP_BASE_OID`（Commit 1，`ECP 2026-0018`）：`c1457b0fecd90e00b37213e85b802ff5ea710acc`
  - Stage 2 八爪鱼合并：`3c5589aa`（`f575dde4` eng/docs、`b32778cb` rt-core、`5ccb55bb` rt-vm-ecs、`482f45ab` cli/tests）
  - 集成修复（`dupeZ` -> `dupeSentinel`、`std.meta.Int` -> `@Int`）：`d90b048f`
  - Maker 参数与内联 Zig 修复（`build-windows.mjs` + 3 测试文件）：`f8326b9b`
  - D1–D4 复核修复（`wasm32`、启动器摘要、`churn-stress.mjs`、闭包解析）：`58c811c2`
  - `eng/build-web.mjs` Windows 双反斜杠 DWARF 路径脱敏修复：`372187cab95a6f54da58833b3224f1aaa8268573`
  - 归档提交与推阻说明：`8a57e402`、`283513b5`
  - `review&fix` 全量回归修复提交：`5c3c13a940c37e67df6681f4f2e95cee53bb97b9`（`bytecode-mutation.mjs`、`c-entry-stub.mjs`、`bindgen.mjs`、`web-demo/build-assets.mjs`、`SafeAllocator`、外部消费者 `GLIBC_2.36` 测试）
- **锁定工具链闭包摘要（`eng/toolchains.lock.json`，仅 `tools.zig` 升级至 `0.17.1`）**：
  - `windows-x86_64-msvc`: `sha256:12ca761a82cbf5f35525e9720df6a352473c94527ca6d2e44af2255f51d85bc4`
  - `linux-x86_64-gnu`: `sha256:9af7532a8a6b2f3a80e6cf7ef08a7cc24e85e2328ce5930413ff6b4a3814d5f5`
- **契约与红线核验**：
  - `contracts/**`、`eng/build-inputs.json`、`compiler/core-ir/sources.json` 较基线 `0` 字节变动
  - `eng/{frontend,go-ast,go}-toolchains.lock.json` 与 `docs/benchmarks.md` 较基线 `0` 字节变动
  - `docs/proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md` 较 `c1457b0f` `0` 字节变动
  - `runtime/vm/dispatch-fast.zig:59` `TAIL_CC` 保持 `.{ .x86_64_sysv = .{} }`，`StencilCodeBuf` 未改动

## 阶段看板

| 阶段 | 工作面 | 状态 | 关键验证结果 |
| :--- | :--- | :--- | :--- |
| **Commit 1 (Stage 1A)** | `ECP 2026-0018` 前置冻结与立项 | Done | `c1457b0f` |
| **Stage 2A–2D** | 锁文件/文档、`runtime` 核心、`vm`/`ecs`、`tsfgc`/测试并行迁移 | Done | `3c5589aa`（`f575dde4`, `b32778cb`, `5ccb55bb`, `482f45ab`） |
| **Stage 3A** | 集成修复、单测、三端产物重编与 D1–D4 / `build-web` 收口 | Done | `runtime` `1,651/1,651`、`tsfgc` `62/62`、`0` 警告/`0` 泄漏 |
| **Stage 3B** | 独立全量门禁、L1i 反汇编、复现、差分、探针、GC 压测与性能抽检 | Done | `ecp-gate` `passed`；全部门禁 `100%` 通过 |
| **Stage 4** | 台账归档、临时工作树回收与 `origin/dev` 推送 | Local Done / Push Blocked | 归档与回收已完成（本地 `8a57e402`）；`git push origin dev` 因 GitHub 账户邮箱未验证返回 HTTP 403 |
| **Post-Archive `review&fix`** | 双轴评审、全量 `116` JS + `13` Go 回归修复、`ReleaseFast`/SDK 重建与 22 项基准 | Done | `5c3c13a9`；全量回归通过，22 项 + `--stencil` + `nativeExtra` `0` 退化 |

## 关键验证证据汇总

- **治理门禁**：`eng/ecp-gate.mjs --base c1457b0f --head 5c3c13a9` -> `status="passed"`, `issues=[]`, `proposalChanges=[]`
- **Zig 单测**：`runtime` `1,651/1,651`（`17/17 steps`）；`tooling/tsfgc` `62/62`（`4/4 steps`）；均 `0` 警告 / `0` 泄漏
- **Go 前端单测（`typescript`）**：`13/13` 已测包通过，`202/202` PASS，`0` fail，`0` skip
- **L1i 与尾调用审计**：`DISPATCH_TABLE*.run` 共 `181` 项，合计 **`30,613 B`**（`<= 32,768 B`，余量 `2,155 B`），`0` 非冷 `callq` 回退
- **全量 JS 回归（`116` 文件 + 修复复测）**：
  - `Batch A`（`26` 文件）：修复 `op171_bad_byte_op` 后 `r13-adversarial-fuzz` **`4/4`**，`linux-cross-build` 含外部消费者 `GLIBC_2.36` **`1/1`**，其余全部通过（`type-09` 在 `release` 与 `release-patchable` 下均 `MATCH 1/1`）
  - `Batch B`（`90` 文件，`661` 用例）：修复 `c-entry-stub.mjs` 缺失 `tsfg_rt_alloc_packed_array` 与 `tsfg_rt_get_fuel` 后 `ts-live-hot-reload-regressions-a` **`7/7`**，`hot-reload-e2e` 重试 `3/3`（此前瞬态 `EBUSY`），其余全部通过
  - 关键专项：`tests/web` **`24/24`**（含 `wasm-repro` `3/3`）、`tests/r00` **`274/274`**（`65` OS/环境门控跳过）、`hardening-and-release-gates` **`6/6`**、`tests/vm` `45/45`、`tests/ecs` `16/16`、`tests/gpu` `9/9`、`tests/devtools` `34/34`、`tests/diff` `15/15`、`tests/abi` `15/15`、`bindgen` `3/3`、`p0-p1` `4/4`、`AOT-vs-VM` `200/200`、`surface` `391/391`、`500` 轮 `--gc-stress` 通过、`tsfgc bench` `5/5`

### `V4-Zig0171` 全量 22 项 + `--stencil` + 原生专项基准（AMD EPYC 9754，CPU-0 独占）

- **Checksum 预言机**：`0` `CHECKSUM_MISMATCH`，`0` 超时；`Idio <= Orig (+10%)`（`tsfg-aot-v2,tsfg-aot-avx2`）：**PASS**
- **vs Wave V4 基线**：`0` 项真实退化 `> 5%`（`tsfg-vm-fast` `-3.5%`，`tsfg-vm-fast --stencil` `-4.4%`，`tsfg-vm-norm` `-2.1%`，`tsfg-vm-nofuel` `-4.3%`，`tsfg-vm-pgo` `-25.4%`，`tsfg-vm-unfused` `-8.8%`）
- **核心几何均值（ms）**：
  - `tsfg-vm-norm` `20.857` / `22.629`（GM22 / GM21）；`tsfg-vm-fast` `18.525` / `20.047`（较 `quickjs` `61.951` 快 `3.34x`，较 `v8-jitless` `31.033` 快 `1.68x`）
  - `tsfg-vm-fast --stencil` **`16.036` / `17.149`**（GM21 vs `luajit-interp` `18.090` = **`0.948x`**）
  - `tsfg-aot-v2` `1.306` / `1.394`；`tsfg-aot-avx2` **`0.750` / `0.827`**（vs `cpp-o2-v2` `0.891` = **`0.843x`**，vs `cpp-o3-native` `0.909` = **`0.825x`**，较 `v8-jit` `1.850` 快 `2.47x`，较 `luajit-jit` `3.153` 快 `3.81x`）
- **原生专项（`nativeExtra`）**：
  - `100k ECS SoA`（`s10_harness.zig` + `systems.dll`，SHA-256 `1d87e2c9...24b5` 全路径逐位一致）：`vmVcol` `27.688 ms`、`aotV2` `5.412 ms`、`aotAvx2` `4.282 ms`（min `4.152 ms`）
  - `7-Mode Host C-ABI`（`chk=-357437796`）：`cpp-virt` `0.1005 ms`、`tsfg-vm` `11.7775` / `bindgen` `10.6330` / `eval-i32` `10.7522`、`tsfg-aot` `3.7377` / `bindgen` `2.8992` / `eval-i32` `2.8975 ms`
  - `3D TRS Skinning`（`chk=1023377803`, `gcAllocs=0`）：`vm-fast` `115.383 ms`、`--stencil` `118.926 ms`、`aot-v2` `1.757 ms`、`aot-avx2` `1.726 ms`、`aot-avx2-fastmath` `1.553 ms` (`chk=-73418614`)

## 后续接力方向

Phase 0 已收口归档。后续若启动 Phase 1 `preserve_none` 尾调用约定切换，需单独提交 ECP，
并原子同步 `TAIL_CC` 与 `StencilCodeBuf` 寄存器映射（整数参数 `<= 8`，关闭栈冲突探测）。
