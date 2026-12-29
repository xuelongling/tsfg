<!-- SPDX-License-Identifier: MIT -->

# Phase 0 — Zig 0.16.0 -> 0.17.1 Toolchain Upgrade

- **状态**：Done & Archived（2026-12-26）
- **前置基线**：`tcfg` (`dev`) `92c10dc17c32573464d30d709ed253fe1ee56976`
- **实现终态**：`tcfg` (`dev`) `372187cab95a6f54da58833b3224f1aaa8268573`
- **治理依据**：[ECP 2026-0018](../../../../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md) / [ADR-0029](../../../../adr/0029-zig-0-17-1-runtime-baseline.md)

## 任务清单

### Commit 1（Stage 1A — ECP 前置基线提交，`c1457b0f`）
- [x] 新建 `docs/proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md`（`Status: accepted`，冻结零改动）
- [x] 核验 `contracts/registry.json` 全部 12 个契约族维持原 SemVer 与 Schema Hash
- [x] 新建 `docs/plans/active/2026-12-zig-0-17-1-upgrade/{plan.md,progress.md,phases/phase-0-zig-0-17-1-upgrade.md}`
- [x] 在 `docs/plans/README.md` 登记活跃专项 `2026-12-zig-0-17-1-upgrade`
- [x] 提交 Commit 1（`c1457b0fecd90e00b37213e85b802ff5ea710acc`）并冻结 `ECP 2026-0018`

### Commit 2+（Phase 0 实现与复核修复，`3c5589aa` -> `d90b048f` -> `f8326b9b` -> `58c811c2` -> `372187ca`）
- [x] 官方 Zig `0.17.1` 双平台验签解包并回填 `unpackedTreeSha256`（`win`: `12ca761a...`，`linux`: `9af7532a...`）
- [x] 更新 `eng/toolchains.lock.json` `tools.zig`、同步 `docs/r00-engineering-charter.md` 第 6/9 节，新增 `ADR-0029`
- [x] 保持 `contracts/**`、`eng/build-inputs.json`、`compiler/core-ir/sources.json`、非 Zig 锁文件与 `docs/benchmarks.md` 零改动
- [x] 适配 `runtime/build.zig`、`tooling/tsfgc/build.zig`、`tests/r00/smoke/zig/build.zig` 至 `std.lang.Optimize`
- [x] 全仓 `.zig` 迁移：
  `[_]T{v} ** N` -> `@splat`、`ArrayListUnmanaged` -> `ArrayList`、`StaticBitSet` -> `Static`、
  `DebugAllocator` -> `SafeAllocator`、`allocPrint` -> `alloc.print`、`dupeZ` -> `dupeSentinel`、
  `std.meta.Int` -> `@Int`、SoA `@typeInfo`、`extern` `@bitCast` 显式字段拷贝、`std.builtin` -> `std.lang` / `builtin.target.*`
- [x] 同步 `eng/*.mjs`、`eng/tsfg-build{,.cmd}`、`compiler/**`、`tooling/fuzz/churn-stress.mjs` 与 `tests/**`：
  `wasm32` `TAIL_DISPATCH_SUPPORTED` 门控、Maker `--zig-lib=` / `ZIG_GLOBAL_CACHE_DIR`、
  Windows 双反斜杠 LLVM IR DWARF 脱敏与 `resolveLockedClosureDir()` 替换旧哈希
- [x] 严格保持 `TAIL_CC = .{ .x86_64_sysv = .{} }` 与 `StencilCodeBuf` 不变

## 验收门禁

- [x] `eng/ecp-gate.mjs --base c1457b0f --head 372187ca` 返回 `status: "passed"`, `issues: []`, `proposalChanges: []`
- [x] `runtime`（`1,651/1,651`）与 `tooling/tsfgc`（`62/62`）`zig build test` 全量通过（`0` 警告 / `0` 泄漏），`wasm32` 编译通过
- [x] 外部消费者 `build.zig` + `tsfg_sdk.zig` 交叉链接 Debian 12 `glibc 2.36` `libtsfg_runtime.a` 通过（`<= GLIBC_2.36`）
- [x] `200/200` AOT-vs-VM 差分、`391/391` 语言表面探针（`PASS 193 / GAP 0 / WRONG 0 / BUG 0`）与 `500` 轮 `--gc-stress` 通过
- [x] `wasm-repro.test.mjs`（`3/3`）与 `hardening-and-release-gates.test.mjs`（`6/6`）双次复现通过（`tests/web` `24/24`、`tests/r00` `67/67`）
- [x] `DISPATCH_TABLE*.run` `.text` **`30,613 B`**（`<= 32,768 B`，`0` 非冷 `callq` 回退），7 项性能抽检零退化 `> 5%`
