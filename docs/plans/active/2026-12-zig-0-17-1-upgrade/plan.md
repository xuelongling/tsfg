<!-- SPDX-License-Identifier: MIT -->

# Zig 0.16.0 -> 0.17.1 工具链升级专项方案（Phase 0）

- **专项代号**：`2026-12-zig-0-17-1-upgrade`
- **治理提案**：[ECP 2026-0018](../../../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md)（待 Commit 2 落地 `ADR-0029`：`docs/adr/0029-zig-0-17-1-runtime-baseline.md`）
- **基线提交**：`tcfg` (`dev`): `92c10dc17c32573464d30d709ed253fe1ee56976`

## 1. 目标与边界

本专项仅覆盖 **Phase 0（纯工具链升级与基线对齐）**：将 `eng/toolchains.lock.json` 中的锁定 Zig 工具链从 `0.16.0`（内置 LLVM `21.1.0`）平滑升级至官方稳定版 **`0.17.1`**（内置 LLVM `22.1.8`），使运行时静态库与 `tsfg-aot` 统一到 LLVM `22.1.x` 同代后端，并为后续 Phase 1 原生 `preserve_none` 切换做好基座准备。

### 明确红线
1. **锁定官方稳定版 `0.17.1`**：拒绝 `0.17.0` 早期回归版与 `0.18.0-dev` 开发版。
2. **严禁改动 `TAIL_CC` 与 `StencilCodeBuf`**：Phase 0 保持 `TAIL_CC = .{ .x86_64_sysv = .{} }` 与现有 `StencilCodeBuf` 寄存器映射零变动，彻底隔离工具链变更与 VM 调用约定变更。
3. **契约与附属锁文件零改动**：`contracts/**`（12 契约族）、`eng/build-inputs.json`、`compiler/core-ir/sources.json`、`eng/frontend-toolchains.lock.json`、`eng/go-ast-toolchains.lock.json` 与 `eng/go-toolchains.lock.json` 保持逐字节不变。
4. **策略合规**：所有新增与修改文件遵守 `eng/workspace-policy.json`（无 BOM UTF-8、LF 换行、首行 SPDX MIT 头、ASCII 小写 kebab-case 路径、无本机绝对路径）。

## 2. 交付步骤

| 阶段 | 执行单 | 关键产出与硬门禁 |
|---|---|---|
| **Commit 1（Stage 1A）** | [phase-0-zig-0-17-1-upgrade.md](phases/phase-0-zig-0-17-1-upgrade.md) | 冻结 `ECP 2026-0018`（`Status: accepted`）、建立本专项目录并登记至 `docs/plans/README.md` |
| **Commit 2（Phase 0 实现）** | [phase-0-zig-0-17-1-upgrade.md](phases/phase-0-zig-0-17-1-upgrade.md) | 双平台官方 Zig `0.17.1` 验签解包与 `unpackedTreeSha256` 实测回填、`eng/toolchains.lock.json`、`docs/r00-engineering-charter.md` 第 6/9 节、`ADR-0029`、全仓 `.zig` 与 `eng/*.mjs` 迁移、`ecp-gate` / 单测 / `200/200` 差分 / 500 轮 `--gc-stress` / `repro` / `V4-Zig0171` 基线快照 |

## 3. 核心风险与缓解

1. **Zig `0.17.1` 临时关闭 LLVM Loop Vectorizer**：显式 `@Vector` 热路径不受影响；在 `V4-Zig0171` 基准复测中核查标量辅助循环，如出现可测退化则记录并在后续阶段或当前修补中改为显式 `@Vector` 切片循环。
2. **双进程 Configurer/Maker 缓存路径变更**：在 `eng/build-repro.mjs` 双次复现校验中校准 `eng/build-command.mjs` 与 `eng/build-web.mjs` 的缓存路径脱敏正则。
3. **跨目标 Debian 12 `glibc 2.36` 符号漂移**：通过外部消费者 `build.zig` + `tsfg_sdk.zig` 交叉链接 `libtsfg_runtime.a` 验证零新增高版本 glibc 符号依赖。
4. **后续 Phase 1 `preserve_none` 边界隔离**：Phase 0 不修改 `TAIL_CC`；Phase 1 切换时须原子更新 `StencilCodeBuf` 寄存器映射并限制整数参数 `<= 8` 且关闭栈冲突探测（规避 LLVM `#232957` 与 `#239045`）。
