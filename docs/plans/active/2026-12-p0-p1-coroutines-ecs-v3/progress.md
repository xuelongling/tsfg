<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-p0-p1-coroutines-ecs-v3`

- **当前状态**：Wave 0 + Wave 1 + Wave 2 已签收合流；Wave 3（`w3-rollback-net` + `w3-compartment` + `w3-det-math`）已在 `swarm/w3-verify` 合流完成构建清单登记与端到端交叉验证，待 `w3-compartment` 补齐 Spec §5.2 加载期 ECS 读写白名单静态拦截（`r05-verify-cap-denied`）。
- **基线与各波次提交身份**：
  - `tcfg` (`dev` baseline): `7c4c3604a4fd74e5536399de1021462ec66498cf`
  - `typescript` (`dev` baseline): `d1019ecd3955e07a7079476cf9bb83328fbf2286`
  - `ECP_BASE_OID` (Wave 0 Commit 0A): `99655c0b30d8ae6929c00dc503207bd9f26b28f7`
  - Wave 0 (`tcfg` Commit 0B): `b02ae3f34dad7553b8da4415002ca1c961970434`
  - Wave 0 (`typescript` Frontend): `4c21ba1586d3ee40a09ce94b628582d6d2d0abb8`, `507d08709d208ffd840d5962a1198b43f37c442f`
  - Wave 1 (`tcfg` `swarm/w1-verify` signed off): `2db1e1b2d871639b0a7f7f8b1937b5f107a7064b` (merging `w1-coro-rt` `26562a3d7b2fb81486b222f330bdba9965a16f4e` + `w1-coro-ir` `b972c211ace7e3db8472beffed88085161da2ac1`)
  - Wave 2 (`tcfg` `swarm/w2-verify` signed off): `610d2e367d85c028de5876635ddcc39c892e59ec` (merging `w2-ecs-v3` `3b5049574d8a2f6c9fc7ab6cdb1f4b77d0d714aa`, `w2-cli-test` `6cafbcba90fac4303ddc48387eb29bb1226c4703` + `3aecd4b43af20a4034bce59501f841cd466e1196`, `w2-val-compiler` `6473d3d2d5100ae6f18890aee90fb57a651d4a5c` + `f051bf25b3d3f730309b1d6f19c2965d2251d8c3`)
  - Wave 3 (`tcfg` branches merged into `swarm/w3-verify`):
    - `w3-rollback-net`: `126ce846b6fa88fb5e1855c5aa10f32c49a9d0da`
    - `w3-compartment`: `c8283108a212984ed8f175a2051cfad0ca045210`
    - `w3-det-math`: `0603264311604b67138e063afdc19b4eb03db663`
- **契约集合身份（`tsfg.tmeta 1.4.0` / `tsfg.hir 0.15.0` / `tsfg.abi 1.4.0`）**：
  - `Contract Set ID`: `sha256:da923c12324945369de37e7956c7992546635092a2426adb098c9b5f2e4e21c3`
  - `tsfg.tmeta` (`1.4.0`): `sha256:3c11359a9a7fe8fe428fa943161217fd7030d13884d26bfd7068ac79c0ceff92`
  - `tsfg.hir` (`0.15.0`): `sha256:e9bb96850052241521904f7c64184e078a73ef808ef2527c60e8bde92a0e7cb5`
  - `tsfg.abi` (`1.4.0`): `sha256:83f9245411a14fbc8a6924c677ae51b23f76fe96e36b8600d6bba839ee78cb41`

## 阶段看板

| 阶段 | 工作面 | 状态 | 备注 |
|---|---|---|---|
| **Phase 0** | 治理提案、契约 `1.4.0`/`0.15.0`、Prelude 一致性、Unified HIR/BinHIR 解码 | Completed | `tcfg` `99655c0b` + `b02ae3f3`；`typescript` `4c21ba1586` + `507d08709d`；ECP/R00/ABI/Prelude `3/3` 全绿 |
| **Phase 1** | 帧驱动无栈协程（Core IR 扁平状态机、零新操作码、热重载三档恢复） | Completed | `tcfg` `2db1e1b2`；10/10 `VM === VM(--gc-stress) === AOT`、7/7 负向诊断、`.tmeta 1.4.0` 三档迁移、`maxOp=180 <= 195` |
| **Phase 2** | ECS v3、值平面类型闭环（`FixedArray`/`@value` 联合/Codec）与 `tsfgc test` | Completed (`swarm/w2-verify`) | `610d2e36`；登记 19 个新文件至 `eng/build-inputs.json`（444 项）；`runtime` `1487/1487`、`tsfgc` `60/60`、Core IR `23/23` |
| **Phase 3** | 分页 CoW 回滚网码、跨平台确定性数学与 `TsfgCompartment` 隔离舱 | In Review (`swarm/w3-verify`) | 合流 `126ce846` + `c8283108` + `06032643` 并登记 9 个新文件至 `eng/build-inputs.json`（453 项）；`runtime` `1609/1609`、`tsfgc` `60/60`；待补齐 Spec §5.2 加载期 ECS 白名单拦截 |

## 下一会话接力点

1. `w3-compartment` 补齐 `Compartment.loadModule` / `verifier.zig` 的 Spec §5.2 加载期 ECS 读写白名单与字节码 ECS 写指令静态拦截（`r05-verify-cap-denied`），在 `swarm/w3-verify` 复验签收。
2. 完成 Phase 3 全量回归后合流至 `dev` 并按规程归档本专项。
