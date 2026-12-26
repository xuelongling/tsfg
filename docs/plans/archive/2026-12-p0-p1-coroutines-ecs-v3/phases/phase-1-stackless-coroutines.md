<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — Frame-Driven Stackless Coroutines (Core IR State Machine)

- **状态**：Completed
- **交付提交**：
  - `w1-coro-rt`: `26562a3d7b2fb81486b222f330bdba9965a16f4e`
  - `w1-coro-ir`: `5899f36c5791be3321dc78f0e9e02be6ae32d384`, `b972c211ace7e3db8472beffed88085161da2ac1`
  - `swarm/w1-verify` (signed off, 12 new files registered in `eng/build-inputs.json`, 425 entries): `2db1e1b2d871639b0a7f7f8b1937b5f107a7064b`

## 已完成交付清单

1. **Core IR 扁平状态机归一化 Pass**（`compiler/core-ir/unified/coro-{verify,liveness,lower,lower-calls}.{h,cpp}`，登记 `sources.json`）：
   - [x] ANF 表达式扁平化（严格左到右求值与首个 Trap 源码锚点）
   - [x] 结构化控制流降维（`if`/`while`/`for`/`switch`/`try-catch-finally` 与 `ACTION_CANCEL` 双路径合成）
   - [x] `yield*` DAG 内联委托与逆序取消链（先内后外 `finally`）
   - [x] 跨 `yield` 活跃变量干涉图着色、`RefSlot` 安全清零与 `ownEnvLocal`（`freshEnv` 闭包捕获环境）整指针持久化
   - [x] 8B 头 + `ref_slots[R]` + 对齐降序 `val_slots` 紧凑布局
2. **静态安全验证规则**：
   - [x] `r03-coro-borrow-across-yield`、`r03-coro-scratch-across-yield`、`r10-coro-ecs-escape`、`r03-coro-gpu-forbidden`、`r03-coro-value-ref-slot`、`r03-coro-recursive-delegate`、`r03-coro-map-iter-alloc`（`7/7` 负向诊断通过）
   - [x] 运行期重入保护（`STATE_RUNNING = 65532` -> `TSFG_TRAP_BORROW_CONFLICT`）、故障态恢复（`STATE_FAULTED = 65535` -> `TSFG_TRAP_INVALID_HANDLE`）
3. **双后端零新操作码生成与预算对齐**：
   - [x] `TSFGR05B` 维持 `3.1.0`（`globalMaxOp = 180 <= 195`，`IPO_HITS = 0`，`FMA_HITS = 0`），形态 A 满 15 槽位自动回退 `OP_NEW_OBJ_DYN`
   - [x] LLVM AOT 发射 `SwitchInst` + `GenGc` 写屏障协同 + 零机器栈悬垂
   - [x] 构造函数与恢复步进入口各计 1 Fuel；无 `finally` 的 `cancel()` 计 0 Fuel
4. **ECS 双层列批量推进与三档 `.tmeta 1.4.0` 热重载恢复**（`runtime/ecs/coro-scheduler.zig`, `runtime/hot-reload/coroutine-migrate.zig`）：
   - [x] 二补数回绕安全 SIMD `tickIfReady` 预筛与 `aos_dirty` 同步
   - [x] Tier 1（零搬移接管）、Tier 2（2-Phase 原地迁槽/拓宽）、Tier 3（开发期重置或生产 `.tpak` fail-closed）

## 验收结果
- `10/10` 协程端到端用例 `VM === VM(--gc-stress) === Native AOT`（含 `t01` `187` fuel `15`、`t05b` `477` fuel `22`、`t06` `r01-t-borrow-conflict` fuel `5`、`t07a`/`t07b` 值协程 `25` fuel `1` `gc=0/0`、`t08` 12,121 次移动 GC `8109` fuel `8126`）
- 进程内 `tsfg_core_ir.dll` C-ABI 与非协程 SROA 回归一致
- `eng/ecp-gate.mjs` `passed`，`tests/r00/{product-topology,contract-compatibility-cli}.test.mjs` `16/16`，`workspace-policy-cli.test.mjs` `38/38`
