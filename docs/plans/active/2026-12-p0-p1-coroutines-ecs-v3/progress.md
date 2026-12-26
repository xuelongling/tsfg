<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-p0-p1-coroutines-ecs-v3`

- **当前状态**：Wave 0 启动中（Commit 0A 治理提案与活跃专项立项）。
- **基线身份**：
  - `tcfg` (`dev` baseline): `7c4c3604a4fd74e5536399de1021462ec66498cf`
  - `typescript` (`dev` baseline): `d1019ecd3955e07a7079476cf9bb83328fbf2286`
  - `ECP_BASE_OID` (Commit 0A): 待 Commit 0A 完成后在 Commit 0B 记录

## 阶段看板

| 阶段 | 工作面 | 状态 | 备注 |
|---|---|---|---|
| **Phase 0** | 治理提案、契约 `1.4.0`/`0.15.0`、Prelude 一致性、Unified HIR/BinHIR 解码 | In Progress (`w0-gov`) | Commit 0A 落盘 `ECP 2026-0017`；Commit 0B 推进 3 契约族、`ADR-0028`、Prelude、BinHIR 与 `pkg-tmeta-coroutines.zig` |
| **Phase 1** | 帧驱动无栈协程（Core IR 扁平状态机、零新操作码、热重载三档恢复） | Planned | 依赖 Phase 0 契约与 HIR/BinHIR 就绪 |
| **Phase 2** | ECS v3、值平面类型闭环（`FixedArray`/`@value` 联合/Codec）与 `tsfgc test` | Planned | 依赖 Phase 0 契约与 HIR/BinHIR 就绪 |
| **Phase 3** | 分页 CoW 回滚网码、跨平台确定性数学与 `TsfgCompartment` 隔离舱 | Planned | 依赖 Phase 0–2 基础设施 |

## 下一会话接力点

1. 完成 Commit 0A 并记录 `ECP_BASE_OID`。
2. 完成 Commit 0B（`tsfg.tmeta 1.4.0`、`tsfg.hir 0.15.0`、`tsfg.abi 1.4.0`、`ADR-0028`、Prelude、Core IR HIR/BinHIR、`pkg-tmeta-coroutines.zig`、`tests/fixtures/r04/valid.*`）并跑通全套 Wave 0 门禁验证。
