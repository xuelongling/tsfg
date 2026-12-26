<!-- SPDX-License-Identifier: MIT -->

# Zig 0.16.0 -> 0.17.1 工具链升级专项方案（Phase 0）

- **专项代号**：`2026-12-zig-0-17-1-upgrade`
- **状态**：Completed & Archived（2026-12-26）
- **治理提案**：[ECP 2026-0018](../../../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md)（已落地 [ADR-0029](../../../adr/0029-zig-0-17-1-runtime-baseline.md)）
- **基线提交**：`tcfg` (`dev`): `92c10dc17c32573464d30d709ed253fe1ee56976`
- **实现终态**：`tcfg` (`dev`): `372187cab95a6f54da58833b3224f1aaa8268573`（归档提交见 Git 历史）

## 1. 目标与边界

本专项覆盖 **Phase 0（纯工具链升级与基线对齐）**：
将 `eng/toolchains.lock.json` 中锁定 Zig 工具链从 `0.16.0`（LLVM `21.1.0`）升级至官方稳定版
**`0.17.1`**（LLVM `22.1.8`），使运行时静态库与 `tsfg-aot` 统一到 LLVM `22.1.x` 后端，
并为 Phase 1 原生 `preserve_none` 切换做好基座准备。

### 明确红线
1. **锁定官方稳定版 `0.17.1`**：拒绝 `0.17.0` 早期回归版与 `0.18.0-dev` 开发版。
2. **严禁改动 `TAIL_CC` 与 `StencilCodeBuf`**：Phase 0 保持 `TAIL_CC = .{ .x86_64_sysv = .{} }` 与现有寄存器映射零变动。
3. **契约与附属锁文件零改动**：
   `contracts/**`、`eng/build-inputs.json`、`compiler/core-ir/sources.json` 及
   `eng/{frontend,go-ast,go}-toolchains.lock.json` 保持逐字节不变。
4. **策略合规**：遵守 `eng/workspace-policy.json`（无 BOM UTF-8、LF、首行 SPDX MIT、kebab-case 路径、无本机绝对路径）。

## 2. 交付步骤与结果

| 阶段 | 执行单 | 状态与产出 |
|---|---|---|
| **Commit 1（Stage 1A）** | [phase-0](phases/phase-0-zig-0-17-1-upgrade.md) | 已完成（`c1457b0f`）：冻结 `ECP 2026-0018`、立项登记 |
| **Commit 2+（Phase 0）** | [phase-0](phases/phase-0-zig-0-17-1-upgrade.md) | 已完成（`3c5589aa` -> `d90b048f` -> `f8326b9b` -> `58c811c2` -> `372187ca`） |

## 3. 核心风险处置结果

1. **Zig `0.17.1` 临时关闭 LLVM Loop Vectorizer**：
   单运行器基准抽检 7 项负载零退化 `> 5%`（`sieve` `+2.55%`、`nbody` `+1.15%`、
   `deltablue` `-7.5%`、`richards` `-12.1%`、`json` `-5.8%`、`game-ecs-boids` `-13.1%`）。
2. **双进程 Configurer/Maker 缓存路径变更**：
   `eng/build-command.mjs`、`eng/build-windows.mjs`、`eng/build-web.mjs` 已适配（含 Windows 双反斜杠 `!DIFile` 脱敏），
   `wasm-repro.test.mjs`（`3/3`）与 `hardening-and-release-gates.test.mjs`（`6/6`）复现通过。
3. **跨目标 Debian 12 `glibc 2.36` 符号漂移**：
   外部消费者 `build.zig` + `tsfg_sdk.zig` 交叉链接 `libtsfg_runtime.a` 通过，最大符号版本维持 `GLIBC_2.36`。
4. **后续 Phase 1 `preserve_none` 边界隔离**：
   `runtime/vm/dispatch-fast.zig:59` `TAIL_CC` 维持 `.{ .x86_64_sysv = .{} }`，
   `DISPATCH_TABLE*.run` 体积由 `31,968 B` 降至 `30,613 B`（`<= 32,768 B`，余量 `2,155 B`）。
