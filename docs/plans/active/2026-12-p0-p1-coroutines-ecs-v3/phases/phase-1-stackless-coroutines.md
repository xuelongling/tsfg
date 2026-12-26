<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — Frame-Driven Stackless Coroutines (Core IR State Machine)

- **状态**：Planned（依赖 Phase 0 完成）

## 目标交付清单

1. **Core IR 扁平状态机归一化 Pass**（`compiler/core-ir/unified/coro-lower.{h,cpp}`，登记 `sources.json`）：
   - ANF 表达式扁平化（严格左到右求值与首个 Trap 源码锚点）
   - 结构化控制流降维（`if`/`while`/`for`/`switch`/`try-catch-finally` 与 `ACTION_CANCEL` 双路径合成）
   - `yield*` DAG 内联委托与逆序取消链（先内后外 `finally`）
   - 跨 `yield` 活跃变量干涉图着色、`RefSlot` 安全清零与 `ownEnvLocal`（`freshEnv` 闭包捕获环境）整指针持久化
   - 8B 头 + `ref_slots[R]` + 对齐降序 `val_slots` 紧凑布局
2. **静态安全验证规则**：
   - `r03-coro-borrow-across-yield`、`r03-coro-scratch-across-yield`、`r10-coro-ecs-escape`、`r03-coro-gpu-forbidden`、`r03-coro-value-ref-slot`、`r03-coro-recursive-delegate`、`r03-coro-map-iter-alloc`
   - 运行期重入保护（`STATE_RUNNING = 65532` -> `TSFG_TRAP_BORROW_CONFLICT`）、故障态恢复（`STATE_FAULTED = 65535` -> `TSFG_TRAP_INVALID_HANDLE`）
3. **双后端零新操作码生成与预算对齐**：
   - `TSFGR05B` 维持 `3.1.0`（操作码 `0..195`），形态 A 满 15 槽位自动回退 `OP_NEW_OBJ_DYN`
   - LLVM AOT 发射 `SwitchInst` + `GenGc` 写屏障协同 + 零机器栈悬垂
   - 构造函数与恢复步进入口各计 1 Fuel；无 `finally` 的 `cancel()` 计 0 Fuel
4. **ECS 双层列批量推进与三档 `.tmeta 1.4.0` 热重载恢复**：
   - 二补数回绕安全 SIMD `tickIfReady` 预筛与 `aos_dirty` 同步
   - Tier 1（零搬移接管）、Tier 2（2-Phase 原地迁槽/拓宽）、Tier 3（开发期重置或生产 `.tpak` fail-closed）
