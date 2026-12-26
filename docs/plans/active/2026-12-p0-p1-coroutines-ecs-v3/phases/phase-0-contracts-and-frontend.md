<!-- SPDX-License-Identifier: MIT -->

# Phase 0 — Governance, Contracts (`1.4.0`/`0.15.0`), Prelude Parity & Core IR HIR Ingestion

- **状态**：In Progress（`w0-gov`）
- **前置基线**：`tcfg` `7c4c3604a4fd74e5536399de1021462ec66498cf` / `typescript` `d1019ecd3955e07a7079476cf9bb83328fbf2286`

## 任务清单

### Commit 0A（ECP 前置基线提交）
- [x] 新建 `docs/proposals/2026-0017-p0-p1-coroutines-ecs-v3-compartments.md`（`Status: accepted`，覆盖 `compatibility-window, contract-schema, durable-decision`，完整 10 节无占位符）
- [x] 新建 `docs/plans/active/2026-12-p0-p1-coroutines-ecs-v3/` 下 `plan.md`、`progress.md` 与 `phases/phase-{0..3}-*.md`
- [x] 在 `docs/plans/README.md` 注册活跃专项 `2026-12-p0-p1-coroutines-ecs-v3`

### Commit 0B（契约、ADR、Prelude 与 Unified HIR / BinHIR）
- [ ] 仅升级 3 个契约族：`tsfg.tmeta` (`1.3.0 -> 1.4.0`)、`tsfg.hir` (`0.14.0 -> 0.15.0`)、`tsfg.abi` (`1.3.0 -> 1.4.0`)；保持 `tsfg.r05-bytecode 3.1.0` 及其他 8 族不变
- [ ] 同步 `contracts/registry.json`、`runtime/identity.zig`、`compiler/tsfg-identity.mjs`、`compiler/protocols.mjs`、`runtime/protocols.zig`、`compiler/abi.mjs`、`runtime/abi.zig`、`tests/r00/contract-compatibility-fixtures.mjs`、`tests/fixtures/r04/valid.{tmeta,tsfgabi}`
- [ ] 新增 `tooling/tsfgc/pkg-tmeta-coroutines.zig` 并在 `tooling/tsfgc/pkg-tmeta-policy.zig` 集成 `coroutines` 反射节校验/规范化（保持单文件 `<= 1,200` 行）
- [ ] 新增 `docs/adr/0028-stackless-coroutines-ecs-v3-rollback-and-compartments.md`
- [ ] 与 Go 前端 `prelude.go` 对齐 `compiler/stdlib/tsfg-prelude.d.ts` 与 `tests/devtools/module-graph-and-prelude-parity.test.mjs`
- [ ] 扩展 `compiler/core-ir/unified-hir.{h,cpp}` 与 `compiler/core-ir/unified/binhir/{binhir-format.h,binhir-decode.cpp}` 解码 `tsfg.hir 0.15.0` 全量新增字段
- [ ] 新增受追踪文件登记到 `eng/build-inputs.json`（RFC 8785 JCS + `\n`）

## 验收命令
- `node eng/ecp-gate.mjs`（针对 `ECP_BASE_OID..HEAD`）
- `pnpm run typecheck`
- `node --test tests/r00/*.test.mjs`
- `node --test tests/abi/contract-kit.test.mjs tests/abi/protocols-and-rf01.test.mjs`
- `node --test tests/devtools/module-graph-and-prelude-parity.test.mjs`
- 锁定 MSVC/LLVM 闭包编译 `tsfg_core_ir` + `tsfg-core-ir`
- `runtime` 与 `tooling/tsfgc` `zig build test`
- `docs/benchmarks.md` Round 11 `9,798 B` 段未改动且 `git diff --check 7c4c3604..HEAD` 干净
