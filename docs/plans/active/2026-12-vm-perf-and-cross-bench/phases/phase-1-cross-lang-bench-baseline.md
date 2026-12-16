<!-- SPDX-License-Identifier: MIT -->

# Phase 1 执行单 — 跨语言权威 Benchmark 体系搭建与双基线首测（`P1`–`P3`）

涉及仓库：`tcfg`（`feat/vm-perf-and-cross-bench`）
关联规格：[`docs/spec/vm-perf-and-cross-lang-bench.md`](../../../../spec/vm-perf-and-cross-lang-bench.md) §2

## 1. 切片 `P1`：跨语言统一评测编排器、同源垫片与多运行时适配器

- [ ] **运行时环境准备与版本锁定探测（`tests/bench/env-probe.mjs`）**：
  - 自动探测并记录宿主机 CPU 型号、核心拓扑、频率策略、OS/Kernel/glibc 版本，以及被测工具链精确版本：
    - `tsfg` 内部档位：`tsfg-vm-norm`（`ReleaseSafe` + Fused + `Fuel`）、`tsfg-vm-unfused`、`tsfg-vm-pgo`、`tsfg-vm-nofuel`（预留免 Fuel 档）、`tsfg-vm-fast`（`ReleaseFast` 实验上限档）、`tsfg-aot-v2`、`tsfg-aot-avx2`；
    - 外部解释器与 JIT：`quickjs`（`qjs`）、`v8-jitless`（`node --jitless`）、`v8-jit`（`node`）、`ts-v8-jit`（`tsc` + `node`）、`luajit-interp`（`luajit -joff`）、`luajit-jit`（`luajit`）、`jsc-jit`（`bun`，若环境可安装则自动激活）；
    - 原生 C++20 参照：`clang++ -std=c++20 -O2 -march=x86-64-v2 -fno-fast-math` 与 `clang++ -std=c++20 -O3 -march=native`。
- [ ] **同源 `.ts` 兼容垫片与各语言高精度计时包装器（`tests/bench/shims/`）**：
  - `ts-compat.ts`：提供零运行时副作用的 `tsfg` 标量类型别名、包装函数（`toI32`, `toF32`, `wrapU8`, `wrapU32`, `f32ToU32Bits`, `u32BitsToF32`）、装饰器空桩（`@value`, `@no_gc`, `@no_alloc`, `@no_host_io`）及 `Span`/`ReadSpan` 轻量视图适配，使同一份 `.ts` 基准源码同时通过 `tsfg` 与标准 `tsc` 编译；
  - `harness-node.mjs`、`harness-qjs.js`、`harness-luajit.lua`、`harness-cpp.hpp`、`harness-tsfg.mjs`：统一命令行契约 `--warmup <W> --iters <N> --inner <K>`，采集 `compileLoadMs`、`firstIterMs`、稳态每轮纳秒数组、`peakRssKb` 与确定性 `checksum`。
- [ ] **编排器与双独立基线报表生成器（`tests/bench/run-cross-bench.mjs`）**：
  - 支持 `--suite all|awfy|clbg|game`、`--filter <id>`、`--repeats <M>`、`--pin-cpu <core>`、`--perf-stat`；
  - 自动强制执行跨语言 `checksum` 一致性断言（任一运行时结果偏离立即标记 `CHECKSUM_MISMATCH` 并阻断出表）；
  - 输出结构化 JSON 原始数据至 `out/bench/baseline-report.json`，并自动渲染两份独立对标视图：
    1. **表 I：`tsfg-vm` 解释器跨语言基线矩阵**（对标 QuickJS、V8 `--jitless`、LuaJIT `-joff`、Node V8 JIT、Bun JSC JIT、LuaJIT JIT、`tsfg-aot-v2`、`C++ -O2 v2`，附 `Fuel` / `ReleaseSafe` / `Fusion` 损耗拆解列）；
    2. **表 II：`tsfg-aot` 原生编译跨语言基线矩阵**（对标 `C++ -O2 v2`、`C++ -O3 native` 及四大 JIT 的「冷启动+首帧」与「预热稳态」双维度）。

## 2. 切片 `P2`：`AreWeFastYet`（`AWFY`）完整 14 项权威套件移植与对账

- [ ] **5 项 Macro 基准（`tests/bench/suites/awfy/`）**：
  - `awfy-deltablue.{ts,cpp,lua}`：增量约束求解器（`Planner`, `Variable`, `ScaleConstraint`, `EditConstraint`, `StayConstraint`）；
  - `awfy-richards.{ts,cpp,lua}`：OS 任务调度状态机（`TaskControlBlock`, `Packet`, Idle/Worker/Handler/Device 任务）；
  - `awfy-json.{ts,cpp,lua}`：纯字符串递归下降 JSON 解析器（零正则/零内置 `JSON.parse`）；
  - `awfy-cd.{ts,cpp,lua}`：航空碰撞检测（`RedBlackTree`, `Vector2D`, `Vector3D`, `Motion` 体素网格划分）；
  - `awfy-havlak.{ts,cpp,lua}`：控制流图循环识别（`BasicBlock`, `UnionFindNode`, `Map`/`Set`/`Array` 强连通与可归约循环统计）。
- [ ] **9 项 Micro 基准（`tests/bench/suites/awfy/`）**：
  - `awfy-bounce.{ts,cpp,lua}`、`awfy-list.{ts,cpp,lua}`、`awfy-mandelbrot.{ts,cpp,lua}`、`awfy-nbody.{ts,cpp,lua}`、`awfy-permute.{ts,cpp,lua}`、`awfy-queens.{ts,cpp,lua}`、`awfy-sieve.{ts,cpp,lua}`、`awfy-storage.{ts,cpp,lua}`、`awfy-towers.{ts,cpp,lua}`。
- [ ] **14 项全量 Oracle 校验**：全部 14 项严格对齐上游 `smarr/are-we-fast-yet` 标准 `verifyResult` 常量，且在 `tsfg-vm === tsfg-aot === v8 === qjs === luajit === cpp` 上 100% 一致。

## 3. 切片 `P3`：`CLBG` 补充集 + 游戏计算/宿主 ABI 集与首份双基线冻结

- [ ] **3 项 CLBG 数值与分代 GC 负载（`tests/bench/suites/clbg/`）**：
  - `clbg-spectral-norm.{ts,cpp,lua}`、`clbg-fannkuch-redux.{ts,cpp,lua}`、`clbg-binary-trees.{ts,cpp,lua}`。
- [ ] **5 项游戏引擎实战与宿主边界负载（`tests/bench/suites/game/`）**：
  - `game-ecs-boids`（AoS vs TypedArray SoA vs `tsfg` VM/AOT `@component` SoA vs C++ SoA）；
  - `game-grid-astar`（$128 \times 128$ 网格二叉堆 A* 寻路）；
  - `game-aabb-raycast`（`@value` + `Span<f32>` 零 GC 批量几何相交）；
  - `game-packet-codec`（紧凑 `Array<u8>` / `Span<u8>` 二进制协议编解码）；
  - `game-host-c-abi`（50,000 次 `Host <-> Script` C-ABI 调用与批命令缓冲吞吐）。
- [ ] **首轮全矩阵基线采集与瓶颈定量归因**：
  - 采集并核验全部 22 项在当前 `dev` 基线上的真实跑分，将关键基线汇总写入 `progress.md` 作为 Phase 2 与 Phase 3 所有优化项的唯一对照真源。

## 4. Phase 1 验收门禁

1. [ ] 22 个基准用例（含 AWFY 全部 14 项）在所有被测运行时上 `0` 崩溃、`0` Checksum 偏差；
2. [ ] `eng/build-inputs.json` 未被评测脚本污染，`tests/r00/workspace-policy-cli.test.mjs`、`tests/r00/ecp-gate.test.mjs` 全部通过；
3. [ ] 每个新增 `.ts` / `.mjs` / `.cpp` / `.lua` 文件均 `<= 1,000` LOC 且携带规范 SPDX `MIT` 标头。
