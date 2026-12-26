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

## 关键验证证据汇总

- **治理门禁**：`eng/ecp-gate.mjs --base c1457b0f --head 372187ca` -> `status="passed"`, `issues=[]`, `proposalChanges=[]`
- **Zig 单测**：`runtime` `1,651/1,651`（`17/17 steps`）；`tooling/tsfgc` `62/62`（`4/4 steps`）；均 `0` 警告 / `0` 泄漏
- **L1i 与尾调用审计**：`DISPATCH_TABLE*.run` 共 `181` 项，合计 **`30,613 B`**（`<= 32,768 B`，余量 `2,155 B`），`0` 非冷 `callq` 回退
- **Web / Wasm32**：`tests/web/*.test.mjs` **`24/24` PASS**（含 `wasm-repro` `3/3` 双工作区复现、`wasm-abi-probe` `3/3`、浏览器/小游戏 `18/18`）
- **R00 治理与启动器**：**`67/67` PASS**（`toolchain-lock` `2/2`、`windows-launcher-regressions` `11/11` 等；4 项 OS/环境门控跳过）
- **发布加固与原生复现**：`hardening-and-release-gates.test.mjs` **`6/6` PASS**（PE32+、ISA、ELF64 `<= GLIBC_2.36`、SPDX/SBOM、双目录复现、SDK E2E）
- **跨目标与 E2E**：
  - Debian 12 `glibc 2.36` 外部消费者链接 PASS；`arm64-platforms` `1/1` Win
  - `p0-p1` `4/4`；`zig-watch-and-audit` `5/5`；`abi` + `module-graph` `18/18`
  - `aot-multitype-cabi` `2/2`；`dialect-and-aot-dll` `2/2`；`s2-effect-guards` `6/6`；`diff-platform` `5/5`
  - `s10-vm-simd-e2e` `1/1`（`100k x 60f` SHA-256 `1d87e2c9...24b5`）；`churn-stress.mjs`（`SafeAllocator` `zeroLeaks=true`）
- **差分、表面探针与压测**：
  - AOT-vs-VM 差分 **`200/200` MATCH**；语言表面 **`391/391`**（`PASS 193 / GAP 0 / WRONG 0 / BUG 0`）
  - `500` 轮 `--gc-stress` 融合/非融合 PASS（各 `65,500` minor GC，`i32=984`）；`tsfgc bench` **`5/5` `allEquivalent=true`**

### 性能抽检（单运行器，Zig `0.17.1` / LLVM `22.1.8` 对比 Wave V4 `VM Norm`）

| 负载 | Checksum | `VM Norm` (ms) | V4 基线 (ms) | 变化 | 备注 |
| :--- | :--- | ---: | ---: | ---: | :--- |
| `fib(35)` | `9227465` | `1385.19` | — | — | `--stencil` `671.77 ms` (`2.06x`) |
| `awfy-sieve` | `6690` | `3.767` | `3.673` | `+2.55%` | 零退化 `> 5%` |
| `awfy-nbody` | `-169085989` | `455.61` | `450.40` | `+1.15%` | 零退化 `> 5%` |
| `awfy-deltablue` | `227449` | `3.946` | `4.264` | `-7.5%` | 更快 |
| `awfy-richards` | `729923` | `40.63` | `46.20` | `-12.1%` | 更快 |
| `awfy-json` | `2022701561` | `7.285` | `7.732` | `-5.8%` | 更快 |
| `game-ecs-boids` | `-1705226659` | `33.90` | `39.03` | `-13.1%` | 更快 |

## 后续接力方向

Phase 0 已收口归档。后续若启动 Phase 1 `preserve_none` 尾调用约定切换，需单独提交 ECP，
并原子同步 `TAIL_CC` 与 `StencilCodeBuf` 寄存器映射（整数参数 `<= 8`，关闭栈冲突探测）。
