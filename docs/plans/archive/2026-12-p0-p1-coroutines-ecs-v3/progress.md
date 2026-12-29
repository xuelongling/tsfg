<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-p0-p1-coroutines-ecs-v3`

- **当前状态**：**已完成并归档**（Wave 0–4 全量合入本地 `dev`，全部验收门禁通过）。
- **跨仓提交映射**：
  - `tcfg` 基线（`dev`）：`7c4c3604a4fd74e5536399de1021462ec66498cf`
  - `tcfg` `ECP_BASE_OID`（Commit 0A，`ECP 2026-0017`）：`99655c0b30d8ae6929c00dc503207bd9f26b28f7`
  - `tcfg` Wave 0（Commit 0B，契约 `1.4.0`/`0.15.0`、`ADR-0028`、Prelude、BinHIR `28..32`）：`b02ae3f34dad7553b8da4415002ca1c961970434`
  - `tcfg` Wave 1（帧驱动无栈协程，合并 `w1-coro-rt` `26562a3d`、`w1-coro-ir` `5899f36c` + 8 项执行修复 `b972c211`）：`2db1e1b2d871639b0a7f7f8b1937b5f107a7064b`
  - `tcfg` Wave 2（ECS v3、值平面闭环、`bindgen` 拆分、`tsfgc test`，合并 `w2-ecs-v3` `3b504957`、`w2-cli-test` `6cafbcba`+`3aecd4b4`、`w2-val-compiler` `6473d3d2`+`f051bf25`）：`610d2e367d85c028de5876635ddcc39c892e59ec`
  - `tcfg` Wave 3（分页 CoW 回滚、确定性数学/定点/PRNG、`TsfgCompartment`，合并 `w3-rollback-net` `126ce846`、`w3-compartment` `c8283108`+`8f154849`、`w3-det-math` `06032643`）：`2efe6e75af7e6078ec021528b054f236501c4c3b`
  - `typescript` 基线（`dev`）：`d1019ecd3955e07a7079476cf9bb83328fbf2286`
  - `typescript` Wave 0 前端（Prelude、生成器、`TSFGHIR2` `28..32`）：`4c21ba1586d3ee40a09ce94b628582d6d2d0abb8`
  - `typescript` `fast_math`/`fastMath` 装饰器一致性修复：`507d08709d208ffd840d5962a1198b43f37c442f`
  - `typescript` Wave 4 可选 `__tsfgTypedArrayView?` 与包地图刷新：`aaf08290ef96f80bb9be18a0a9a30de627d844e8`
  - `typescript` Review & Fix 强化（装饰器委托、Form A 协程与 `@rollback_safe` 效果守卫、`Lookup` 逃逸守卫、`FixedArray` `readSpan`/`mutSpan`）：`8d7e9433bf269c55b7cc77b7ce4cd2a70f3f3120`
- **契约集合身份（`tsfg.tmeta 1.4.0` / `tsfg.hir 0.15.0` / `tsfg.abi 1.4.0`，`tsfg.r05-bytecode` 保持 `3.1.0`）**：
  - `Contract Set ID`: `sha256:da923c12324945369de37e7956c7992546635092a2426adb098c9b5f2e4e21c3`
  - `tsfg.tmeta` (`1.4.0`): `sha256:3c11359a9a7fe8fe428fa943161217fd7030d13884d26bfd7068ac79c0ceff92`
  - `tsfg.hir` (`0.15.0`): `sha256:e9bb96850052241521904f7c64184e078a73ef808ef2527c60e8bde92a0e7cb5`
  - `tsfg.abi` (`1.4.0`): `sha256:83f9245411a14fbc8a6924c677ae51b23f76fe96e36b8600d6bba839ee78cb41`

## 阶段看板

| 阶段 | 工作面 | 状态 | 关键验证结果 |
| :--- | :--- | :--- | :--- |
| **Phase 0** | 治理提案、契约 `1.4.0`/`0.15.0`、Prelude 一致性、Unified HIR/BinHIR `28..32` | Done | `ecp-gate` PASS；`typescript` 11/11 Go 包全过；`module-graph-and-prelude-parity` **3/3** |
| **Phase 1** | 帧驱动无栈协程（Form A/B、7 项诊断、零新操作码、SIMD 调度、三档热迁） | Done | `t01..t08` `10/10` `VM === GC-STR === AOT`（Form B `gc=0/0`）；10/10 `.tmeta 1.4.0` 交叉校验 |
| **Phase 2** | ECS v3、`FixedArray`/`@value` 标记联合、`SchemaCodec`、`bindgen` 拆分、`tsfgc test` | Done | `FixedArray` `Bag` `101/101` + `fixed_blob` 实迁；`tsfgc test` + `shrink=17`；`bindgen` C11/C++20 通过 |
| **Phase 3** | 分页 CoW 回滚网码、确定性数学/定点/PRNG、`TsfgCompartment` 隔离舱 | Done | 10 万实体快照 `318 ns` / 回滚 `4.21 us`；37/37 逐位一致；18/18 `tsfg_compartment_*` 导出；3/3 跨模块集成 |
| **Phase 4** | Wave 4 全量 E2E、修复 `jai-11`/`ecs-cli`/`net-delta-codec`、规范产物同步与归档 | Done | `runtime` **1,615/1,615**、`tsfgc` **60/60**、Linux x64 `--release=fast`、391 探针 `PASS 193 / WRONG 0 / BUG 0 / GAP 0`、`AOT vs VM 200/200`、`p0-p1-coroutines-ecs-v3` **3/3**、`s6` **2/2**、`s12` **2/2**、`s5` **3/3**、`hardening-and-release-gates` **6/6**、`ABI + parity` **13/13**、`DISPATCH_TABLE.run = 30,587 B <= 32,768 B`、`maxOp = 180 <= 195`、`FMA = 0` |
| **Review & Fix** | 双轴代码审查与全量修复（ECS 池化迁移/CoW/协程热迁、隔离舱熔断/规范 `.tmeta`/`watch` 跨分配器、无栈协程取消/`return yield*`/块级活跃性/`CoroStep` 实体化、ECS v3/`FixedArray` 值拷贝/联合收窄/`JsonCodec`/`BinaryCodec`/PRNG/规范违例） | Done | `runtime` **1,651/1,651**（0 泄漏）、`tsfgc` **62/62**（0 泄漏）、Go **11/11**、391 探针 `PASS 193 / WRONG 0 / BUG 0 / GAP 0`、`p0-p1-coroutines-ecs-v3` **4/4**、`zig-watch-and-audit` **5/5**、`ABI + parity` **18/18**、`DISPATCH_TABLE.run = 30,587 B <= 32,768 B`、`FMA = 0`、`IPO = 0` |
