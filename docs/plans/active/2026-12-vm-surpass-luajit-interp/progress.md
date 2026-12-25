<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-surpass-luajit-interp`

- **状态**：Wave V2 已通过全量门禁验证并合入 `dev`（`vm-bc-v2` `25726f81` + `vm-core-v2` `2e660039`）；Overall (22) `tsfg-vm-fast` **`27.441 -> 21.402 -> 20.685 ms`（`1.327x` vs Base、`1.035x` vs V1）**，`tsfg-vm-norm` **`27.336 -> 23.703 -> 22.748 ms`（`1.202x`）**，21 项 LuaJIT 子集 **`22.564 ms`（`1.241x` vs `luajit-interp`）**；`opt-goals` **`80 -> 68 -> 42`**（`cold: 15 -> 1`、`poly: 65 -> 53 -> 41`）。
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

## Wave V1 实测几何均值对比（ms，越低越快）

| 分类 | 项数 | Base `fast` | **V1 `fast`** | V1 / Base | Base `norm` | V1 `norm` | `quickjs` (Orig) | `v8-jitless` (Orig) | `luajit-interp` | V1 `fast / luajit` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game | 5 | 30.730 | **23.581** | `1.303x` | 30.708 | 25.965 | 133.789 | 80.465 | 70.339 | `0.34x` |
| CLBG | 3 | 36.476 | **26.925** | `1.355x` | 36.381 | 29.822 | 65.115 | 35.834 | 13.888 | `1.94x` |
| AWFY Micro | 9 | 23.322 | **17.975** | `1.297x` | 23.293 | 19.986 | 45.123 | 23.343 | 12.388 | `1.45x` |
| AWFY Macro | 5 | 27.686 | **23.169** | `1.195x` | 27.344 | 25.628 | 48.682 | 18.554 | 14.468 | `1.60x` |
| **Overall (22)** | **22** | **27.441** | **21.402** | **`1.282x`** | **27.336** | **23.703** | **61.786** | **31.119** | — | — |
| **LuaJIT Subset (21)** | **21** | **29.982** | **23.394** | **`1.282x`** | **29.842** | **25.927** | **66.054** | **33.109** | **18.189** | **`1.29x`** |

- **Wave V1 验证结果（`vm-bc` `5ae0c0b3` + `vm-core` `07945f58`）**：
  - **Gate 1**：PASS（0 受管文件 diff、0 未登记源文件、策略与红线 5/5 通过）。
  - **Gate 2**：PASS（`runtime` **1,194/1,194** + `tooling/tsfgc` **51/51** = **1,245/1,245**，0 泄漏）。
  - **Gate 3**：PASS（22/22 跨档 Checksum 与 `unfused == norm` 燃料一致；堆占用显著下降：`clbg-binary-trees` `7.00x`、`awfy-list` `7.00x`、`awfy-cd` `1.94x`、`awfy-storage` `1.62x`、`awfy-deltablue` `1.19x`）。
  - **Gate 4**：6/6 非上限基准 PASS（`SourceSpan` 完全一致）；`game-aabb-raycast` 仍受限于 `runtime/tsfg-vm-cli.zig` `fuel *| 64` 物理上限。
  - **Gate 5**：PASS（`runtime-fast` 与 `runtime-safe` 均为 `0` 条 FMA）。
  - **Gate 6**：单元测试覆盖 `gc_stress_interval = 1` 与 `gc_stress_mode = true`；CLI `--gc-stress` 待后续波次接线。
  - **Gate 7**：VM `patch_bytecode`/批次/类方法/闭包/`.tpak` 全过（仅预存 `patch_native` 测试桩 SDK 导入库不匹配）。
  - **Gate 8**：`--assert-opt-goals` 22/22 PASS（0 债务增加），`totalUnmet: 80 -> 68`（`VM_POLYMORPHIC_REG_WEB: 65 -> 53`，`VM_COLD_DISPATCH_FALLBACK: 15`，`DYNAMIC_ARRAY_KIND_SWITCH: 0`）；`HotHandler.run` 为 `131` 个、`38,400 B`（`37.50 KiB`，待 Wave V2/V3 压至 `<= 32,768 B`）。

## Wave V2 实测几何均值对比（ms，越低越快）

| 分类 | 项数 | Base `fast` | V1 `fast` | **V2 `fast`** | V2 / Base | V2 / V1 | V2 `norm` | `luajit-interp` | V2 `fast / luajit` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game | 5 | 30.730 | 23.581 | **24.126** | `1.274x` | `0.977x` | 26.203 | 70.339 | `0.34x` |
| CLBG | 3 | 36.476 | 26.925 | **27.295** | `1.336x` | `0.986x` | 29.570 | 13.888 | `1.97x` |
| AWFY Micro | 9 | 23.322 | 17.975 | **16.433** | `1.419x` | `1.094x` | 18.301 | 12.388 | `1.33x` |
| AWFY Macro | 5 | 27.686 | 23.169 | **22.722** | `1.219x` | `1.020x` | 24.959 | 14.468 | `1.57x` |
| **Overall (22)** | **22** | **27.441** | **21.402** | **20.685** | **`1.327x`** | **`1.035x`** | **22.748** | — | — |
| **LuaJIT Subset (21)** | **21** | **29.982** | **23.394** | **22.564** | **`1.329x`** | **`1.037x`** | **24.830** | **18.189** | **`1.24x`** |

- **Wave V2 验证结果（`vm-bc-v2` `25726f81` + `vm-core-v2` `2e660039`）**：
  - **Gate 1**：PASS（0 受管文件 diff、0 未登记源文件、0 `LLVMipo`、策略与红线 5/5 通过）。
  - **Gate 2**：PASS（`runtime` **1,222/1,222** + `tooling/tsfgc` **51/51** = **1,273/1,273**，0 泄漏）。
  - **Gate 3**：PASS（22/22 跨档 Checksum 与 `unfused == norm` 燃料一致）。
  - **Gate 4**：PASS（**7/7** 代表基准含 `game-aabb-raycast` 与 `awfy-sieve` 精确 `fuel - 1` `r01-t-fuel` 与 `SourceSpan` 一致）。
  - **Gate 5**：PASS（`runtime-fast` 与 `runtime-safe` 均为 `0` 条 FMA；165 个 `HotHandler.run` 全员 `0` 栈溢出）。
  - **Gate 6**：PASS（CLI `--gc-stress` 实测 `clbg-binary-trees`/`awfy-cd`/`awfy-json`/`awfy-storage` 各 500 轮 + `awfy-havlak` 2 轮零崩溃、零漂移）。
  - **Gate 8**：PASS（`totalUnmet: 80 -> 68 -> 42`、`VM_POLYMORPHIC_REG_WEB: 65 -> 53 -> 41`、`VM_COLD_DISPATCH_FALLBACK: 15 -> 15 -> 1`、`DYNAMIC_ARRAY_KIND_SWITCH: 0`；`HotHandler.run` 为 `165` 个、`37,776 B` / `36.89 KiB`，较 V1 缩减 `624 B`）。

## 波次推进台账

| 波次 | 分支 / 提交 | 状态 | 备注 |
| :--- | :--- | :--- | :--- |
| Wave V1（规划/门禁/基线） | `swarm/vm-plan` (`ad5c7e58`) | Merged (`dev`) | `plan.md` / `progress.md` / `phase-1-vm-wave-v1-v4.md` + `verify-vm-gates.mjs`（含 `--baseline-goals`）+ 基线与 V1 榜单 |
| Wave V1（`vm-bc`） | `swarm/vm-bc` (`5ae0c0b3`) | Merged (`dev`) | 4 文件，`50` 个封闭类微方法内联 + 标量回退拆箱 |
| Wave V1（`vm-core`） | `swarm/vm-core` (`07945f58`) | Merged (`dev`) | 18 文件，`TAIL_CC`、`OP_COLD_SIDECAR = 212`、`CompactObj8` + 内联 Nursery、`OP_CALL_INTRA_SCALAR_FAST` |
| Wave V2B（`vm-bc-v2`） | `swarm/vm-bc-v2` (`25726f81`) | Merged (`dev`) | 4 文件，`regTypeTag` 临时槽分离、`span_set` 死 `mov` 折叠、常量 `int_wrap` 折叠 |
| Wave V2A（`vm-core-v2`） | `swarm/vm-core-v2` (`2e660039`) | Merged (`dev`) | 8 文件，`CompactObj8` `super_field_*`、零 `pushq` 字段访问、去 `side16` 超级指令（含 18 种 `CmpKind` `u32`/浮点 `le`/`ge`）、严格零 FMA 浮点融合、CLI `--gc-stress` 与 `fuel *\| 256`、`cold: 15 -> 1` |
| Wave V3（P4 + L1i + 残余债务） | 待立项 | Pending | 定型数组 `_SS`、集合 `id29` 首桶探测、热叶 `<= 32,768 B`、`main(inner)` 与 `awfy-havlak` 债务清零 |
| Wave V4（可选 `--stencil`） | 待立项 | Pending | 第九章 Tier-0.5 Stencil，严格显式 opt-in |

## 下一会话接力点

1. **L1i `<= 32 KiB` 收口（`37,776 -> <= 32,768 B`）**：拆分下沉前 5 大 `DISPATCH_TABLE.run` 处理器（合计 `8,672 B`）中的冷回退分支，预期削减 `> 6 KiB`。
2. **冲击反超 `LuaJIT -joff`（`1.241x -> < 1.00x`）**：主攻差距最大的 5 项负载——`game-aabb-raycast`（`67.65 vs 19.67 ms`）、`clbg-binary-trees`（`1.29 vs 0.38 ms`）、`awfy-towers`（`37.83 vs 15.53 ms`）、`awfy-cd`（`8.20 vs 3.52 ms`）、`awfy-list`（`7.92 vs 3.53 ms`），叠加 Wave V3 定型数组 `_SS` 与 `Map/Set` `id29` 内联探测。
3. **清零残余 `opt-goals`（`42 -> 0`）**：支持导出 `main(inner: i32)` 入口标量类型推导（覆盖 `22/41` `VM_POLYMORPHIC_REG_WEB`）、`awfy-havlak`（`11`）及 `call_host`（`1`）。
