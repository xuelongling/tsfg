<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-surpass-luajit-interp`

- **状态**：Wave V1 规划、8 项门禁校验脚本、干净 CPU-0 基线（22 项 + 21 项 LuaJIT 子集）与全量 22 基准 VM `opt-goals` 快照已就绪；Wave V1 代码轨道推进中。
- **基线提交**：`dev` `8ecdff3c46cf28438114a0a60bdb8ca48206b794`（受管红线锚点 `f864b3fdd2579b908a31e6238bfc18129a369c8e`）
- **实测平台**：Windows x64（MSVC ABI, CPU-0 绑核，3 repeats × warmup 2 × iters 9，`min-ms=120`, `max-sample-ms=2500`）

## 基线几何均值（ms，越低越快）

| 分类 | 项数 | `unfused` | `norm` (Fuel) | `nofuel` | `fast` | `quickjs` (Orig) | `v8-jitless` (Orig) | `luajit-interp` | `fast / luajit` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game | 5 | 148.040 | 30.708 | 30.792 | **30.730** | 133.789 | 80.465 | 70.339 | `0.44x` |
| CLBG | 3 | 158.007 | 36.381 | 36.791 | **36.476** | 65.115 | 35.834 | 13.888 | `2.63x` |
| AWFY Micro | 9 | 114.704 | 23.293 | 23.388 | **23.322** | 45.123 | 23.343 | 12.388 | `1.88x` |
| AWFY Macro | 5 | 83.859 | 27.344 | 27.410 | **27.687** | 48.682 | 18.554 | 14.468 | `1.91x` |
| **Overall (22)** | **22** | **118.253** | **27.336** | **27.456** | **27.442** | **61.786** | **31.119** | — | — |
| **LuaJIT Subset (21)** | **21** | **127.996** | **29.842** | **29.992** | **29.982** | **66.054** | **33.109** | **18.189** | **`1.65x`** |

> `tsfg-vm-*` 与 `luajit-interp` 为 `suites-tsfg` 全量新鲜 CPU-0 实测（0 Checksum 偏差）。`quickjs` 与 `v8-jitless` 在 `suites-tsfg` 上因 `vecMul`/`vecClamp` 缺失导致 2 项 `tsc` 失败且 `awfy-json` 性能异常退化，表中展示 `Orig`（`tests/bench/suites`）同机 CPU-0 口径。

## 基线 22 基准 `opt-goals` 与 L1i 审计

- **VM `opt-goals`（22 基准）**：`totalUnmet = 80`（`VM_POLYMORPHIC_REG_WEB = 65`、`VM_COLD_DISPATCH_FALLBACK = 15`、`DYNAMIC_ARRAY_KIND_SWITCH = 0`）。注：早期 10 基准快照基线为 `totalUnmet = 45`（`VM_POLYMORPHIC_REG_WEB = 44`、`VM_COLD_DISPATCH_FALLBACK = 1`）。
- **L1i `HotHandler.run` 体积审计（`tsfg_runtime.lib`）**：`123` 个处理器，合计 `37,728 B`（`36.84 KiB`），当前高于 `32,768 B` 目标预算，需在 Wave V3 结合冷逻辑下沉收口。
- **零 FMA 审计**：`runtime-fast` 与 `runtime-safe` 两个 `tsfg-vm.exe` 均为 **`0` 条** FMA 指令。

## 基线八门禁状态

| 门禁 | 基线状态 | 关键发现 |
| :--- | :--- | :--- |
| Gate 1（受管文件与策略） | PASS | 零受管文件 diff、零新增未登记源文件、`build-workspace-policy` 与 `check-redlines` 5/5 通过 |
| Gate 2（Zig 单测） | 待各波次运行 | 通过校验器 `--run-tests` 触发 `runtime` + `tooling/tsfgc` 全量单测 |
| Gate 3（22/22 Checksum） | PASS | `unfused`/`norm`/`nofuel`/`fast` 22/22 一致且 `unfused`/`norm` `fuelConsumed` 严格相等 |
| Gate 4（单步 `r01-t-fuel`） | FAIL (6/7) | 6/7 通过；`game-aabb-raycast` 在 `runtime/tsfg-vm-cli.zig` 因 `physical_instructions = fuel *\| 64` 低于实测比值（`28.8M / 331,359 ≈ 87x`）提前触发 `r05-execution-abort-budget`，三档 `SourceSpan` 仍完全一致（`1917:1942`） |
| Gate 5（严格零 FMA） | PASS | `runtime-fast` 与 `runtime-safe` 均为 `0` |
| Gate 6（500 轮 `--gc-stress`） | PENDING_CLI_FLAG | `runtime/tsfg-vm-cli.zig` 尚未暴露 `--gc-stress` 标志（`rt.gc.gc_stress_mode` 与 `RequestLimits.gc_stress_interval` 已存在），需在后续波次接线 |
| Gate 7（`tests/hot-reload/*`） | FAIL | 基线预存失败：`ts-live-hot-reload-regressions-b.test.mjs:520` 在 `clearTest`（`tsfg_hot_fn_3`）的 `patch_native` DLL 链接阶段被拒 |
| Gate 8（`opt-goals` & L1i） | BASELINE_CAPTURED | 22 基准全量快照已留档（`poly=65, cold=15, total=80`）；`HotHandler.run` 为 `37,728 B` |

## 波次推进台账

| 波次 | 分支 / 提交 | 状态 | 备注 |
| :--- | :--- | :--- | :--- |
| Wave V1（规划/门禁/基线） | `swarm/vm-plan` | Done（待审合入） | `plan.md` / `progress.md` / `phase-1-vm-wave-v1-v4.md` + `verify-vm-gates.mjs` + 基线台账与 22 基准 `opt-goals` 快照 |
| Wave V1（`vm-bc` 等轨道） | `swarm/vm-bc` 等 | 进行中 | 独立工作树推进并经 `vm-verifier` 验收后逐波合入 |
| Wave V2（P2 + P3） | 待立项 | Pending | `side16` 解耦、严格零 FMA 浮点融合、清零 `VM_POLYMORPHIC_REG_WEB` |
| Wave V3（P4 + L1i + GC CLI） | 待立项 | Pending | 定型数组 `_SS`、集合 `id29` 首桶探测、热叶 `<= 32 KiB`、`--gc-stress` CLI 接线 |
| Wave V4（可选 `--stencil`） | 待立项 | Pending | 第九章 Tier-0.5 Stencil，严格显式 opt-in |

## 下一会话接力点

1. 修复 `runtime/tsfg-vm-cli.zig` 中 `physical_instructions` 默认倍乘系数（覆盖 `game-aabb-raycast` `~87x` 物理/燃料比）并接线 `--gc-stress` / `--gc-stress-interval`。
2. 排查 `ts-live-hot-reload-regressions-b.test.mjs:520` 的 `patch_native` 链接失败，使 Gate 7 恢复全绿。
3. 完成 Wave V1 各实现轨道（`OP_COLD_SIDECAR`、`CompactObj8` 内联分配与字段读写、CHA 微方法内联、`popCalleeFrame` 去清零）并通过全量 8 门禁校验与 CPU-0 复测。
