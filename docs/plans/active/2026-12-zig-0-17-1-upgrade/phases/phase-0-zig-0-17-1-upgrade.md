<!-- SPDX-License-Identifier: MIT -->

# Phase 0 — Zig 0.16.0 -> 0.17.1 Toolchain Upgrade

- **状态**：In Progress（Stage 1A 治理前置提交进行中）
- **前置基线**：`tcfg` (`dev`) `92c10dc17c32573464d30d709ed253fe1ee56976`
- **治理依据**：[ECP 2026-0018](../../../../proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md)

## 任务清单

### Commit 1（Stage 1A — ECP 前置基线提交）
- [x] 新建 `docs/proposals/2026-0018-zig-0-17-1-toolchain-upgrade.md`（`Status: accepted`，`Owner: @xuelongling`，`Affected boundaries: durable-decision, tier-1, toolchain-major-minor`，完整 10 节无占位符与禁用词）
- [x] 核验 `contracts/registry.json` 全部 12 个契约族维持原 SemVer 与 Schema Hash
- [x] 新建 `docs/plans/active/2026-12-zig-0-17-1-upgrade/{plan.md,progress.md,phases/phase-0-zig-0-17-1-upgrade.md}`
- [x] 在 `docs/plans/README.md` 登记活跃专项 `2026-12-zig-0-17-1-upgrade`
- [ ] 提交 Commit 1 并冻结 `ECP 2026-0018`（不推送，供 Commit 2 以 `ECP_BASE_OID` 为基线验证）

### Commit 2（Phase 0 实现 — 锁文件、治理文档与全仓适配）
- [ ] 下载并验签官方 Zig `0.17.1` 归档（`linux-x86_64-gnu` `57411036 B`、`windows-x86_64-msvc` `100343666 B`），调用 `eng/build-toolchain.mjs:hashTree(root)` 实测回填 `unpackedTreeSha256`
- [ ] 更新 `eng/toolchains.lock.json` 中 `tools.zig`（保持其余工具不变）、同步 `docs/r00-engineering-charter.md` 第 6/9 节，新增 `docs/adr/0029-zig-0-17-1-runtime-baseline.md`
- [ ] 保持 `contracts/**`、`eng/build-inputs.json`、`compiler/core-ir/sources.json`、`eng/frontend-toolchains.lock.json`、`eng/go-ast-toolchains.lock.json`、`eng/go-toolchains.lock.json` 零改动
- [ ] 适配 `runtime/build.zig`、`tooling/tsfgc/build.zig`、`tests/r00/smoke/zig/build.zig` 至 `std.lang.Optimize`（`.debug`/`.safe`/`.fast`/`.small`）
- [ ] 全仓 `.zig` 迁移：`[_]T{v} ** N` -> `@splat(0)`、`std.fmt.allocPrint` -> `alloc.print`、`runtime/abi-export.zig` SoA 反射字段、编译器指出的 `extern` `@bitCast`、`@hasDecl` `pub` 可见性与 `0.17` 弃用别名清理
- [ ] 同步 `eng/*.mjs` 与 `tests/vm/` 小写 `-Doptimize=`、`eng/build-command.mjs`/`eng/build-web.mjs` 复现路径脱敏正则、`eng/sdk-descriptors.mjs` 与 SDK 打包脚本中的 Zig `0.17.1` 引用
- [ ] 严格保持 `TAIL_CC = .{ .x86_64_sysv = .{} }` 与 `StencilCodeBuf` 不变

## 验收门禁

- [ ] `node eng/ecp-gate.mjs --base <ECP_BASE_OID> --head <COMMIT_2_OID>` 返回 `status: "passed"`
- [ ] `runtime` 与 `tooling/tsfgc` `zig build test` 全量通过（含零内存泄漏）与 `wasm-single`/`wasm-shared` 编译通过
- [ ] 外部消费者 `build.zig` + `tsfg_sdk.zig` 交叉链接 Debian 12 `glibc 2.36` `libtsfg_runtime.a` 冒烟通过
- [ ] `200/200` AOT-vs-VM 差分测试与 500 轮 `--gc-stress` 通过
- [ ] `eng/build-repro.mjs` 双次复现构建一致性校验通过
- [ ] `DISPATCH_TABLE.run` `.text` 体积 `<= 32,768 B`（零非预期调用），记录 `V4-Zig0171` 22 项基准与 100k ECS 快照并核查 Loop Vectorizer 影响
