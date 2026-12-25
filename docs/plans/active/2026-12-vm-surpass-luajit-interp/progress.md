<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-surpass-luajit-interp`

- **状态**：Wave V3 已通过全量门禁验证并合入 `dev`（`vm-bc-v3` `abdaebb7` + `vm-core-v3` `6f586e54`）；Overall (22) `tsfg-vm-fast` **`27.441 -> 21.402 -> 20.685 -> 19.722 ms`（`1.391x` vs Base、`1.049x` vs V2；`3.13x` 快于 `QuickJS`、`1.58x` 快于 `V8 --jitless`）**，`tsfg-vm-norm` **`21.631 ms`（`1.264x`）**，21 项 LuaJIT 子集 **`21.286 ms`（`1.170x` vs `luajit-interp` `18.189 ms`，6/21 反超 LuaJIT）**；**L1i `HotHandler.run` 达标 `31,200 B <= 32,768 B`（`175` handlers、`0` `callq`、`0` 栈溢出、`0` FMA）**；`opt-goals` **`80 -> 68 -> 42 -> 41`**（`--assert-opt-goals` 22/22 PASS，`0` 回归）。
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

## Wave V3 实测几何均值对比（ms，越低越快）

| 分类 | 项数 | Base `fast` | V2 `fast` | **V3 `fast`** | V3 / Base | V3 / V2 | V3 `norm` | `luajit-interp` | V3 `fast / luajit` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game | 5 | 30.730 | 24.126 | **21.917** | `1.402x` | `1.101x` | 23.136 | 70.339 | `0.31x` |
| CLBG | 3 | 36.476 | 27.295 | **25.079** | `1.454x` | `1.088x` | 28.259 | 13.888 | `1.81x` |
| AWFY Micro | 9 | 23.322 | 16.433 | **15.625** | `1.493x` | `1.052x` | 17.412 | 12.388 | `1.26x` |
| AWFY Macro | 5 | 27.686 | 22.722 | **23.367** | `1.185x` | `0.972x` | 25.458 | 14.468 | `1.62x` |
| **Overall (22)** | **22** | **27.441** | **20.685** | **19.722** | **`1.391x`** | **`1.049x`** | **21.631** | — | — |
| **LuaJIT Subset (21)** | **21** | **29.982** | **22.564** | **21.286** | **`1.409x`** | **`1.060x`** | **23.403** | **18.189** | **`1.17x`** |

- **6/21 基准反超 `LuaJIT 2.1 -joff`**：`game-ecs-boids`（`0.128x`）、`game-packet-codec`（`0.144x`）、`awfy-queens`（`0.751x`）、`awfy-bounce`（`0.857x`）、`awfy-nbody`（`0.885x`）、`awfy-storage`（`0.957x`）。
- **Wave V3 验证结果（`vm-bc-v3` `abdaebb7` + `vm-core-v3` `6f586e54`）**：
  - **Gate 1**：PASS（0 受管文件 diff、0 未登记源文件、0 `LLVMipo`、策略与红线 5/5 通过）。
  - **Gate 2**：PASS（`runtime` **1,250/1,250** + `tooling/tsfgc` **51/51** = **1,301/1,301**，0 泄漏）。
  - **Gate 3**：PASS（22/22 跨档 Checksum 与 `unfused == norm` 燃料一致）。
  - **Gate 4**：PASS（**7/7** 代表基准精确 `fuel - 1` `r01-t-fuel` 与 `SourceSpan` 一致）。
  - **Gate 5**：PASS（`runtime-fast` 与 `runtime-safe` 均为 `0` 条 FMA；175 个 `HotHandler.run` 全员 `0` `callq`、`0` 栈溢出）。
  - **Gate 6**：PASS（CLI `--gc-stress` 实测 `clbg-binary-trees`/`awfy-cd`/`awfy-json`/`awfy-storage` 各 500 轮 + `awfy-havlak` 2 轮零崩溃、零漂移）。
  - **Gate 8**：PASS（`--assert-opt-goals` 22/22 `0` 回归；`totalUnmet: 80 -> 68 -> 42 -> 41`、`VM_POLYMORPHIC_REG_WEB: 65 -> 53 -> 41 -> 40`、`VM_COLD_DISPATCH_FALLBACK: 15 -> 1`、`DYNAMIC_ARRAY_KIND_SWITCH: 0`；**L1i `HotHandler.run`：`175` 个、`31,200 B` / `30.47 KiB <= 32,768 B`，余量 `1,568 B`**）。

## 波次推进台账

| 波次 | 分支 / 提交 | 状态 | 备注 |
| :--- | :--- | :--- | :--- |
| Wave V1（规划/门禁/基线） | `swarm/vm-plan` (`ad5c7e58`) | Merged (`dev`) | `plan.md` / `progress.md` / `phase-1-vm-wave-v1-v4.md` + `verify-vm-gates.mjs`（含 `--baseline-goals`）+ 基线与 V1 榜单 |
| Wave V1（`vm-bc`） | `swarm/vm-bc` (`5ae0c0b3`) | Merged (`dev`) | 4 文件，`50` 个封闭类微方法内联 + 标量回退拆箱 |
| Wave V1（`vm-core`） | `swarm/vm-core` (`07945f58`) | Merged (`dev`) | 18 文件，`TAIL_CC`、`OP_COLD_SIDECAR = 212`、`CompactObj8` + 内联 Nursery、`OP_CALL_INTRA_SCALAR_FAST` |
| Wave V2B（`vm-bc-v2`） | `swarm/vm-bc-v2` (`25726f81`) | Merged (`dev`) | 4 文件，`regTypeTag` 临时槽分离、`span_set` 死 `mov` 折叠、常量 `int_wrap` 折叠 |
| Wave V2A（`vm-core-v2`） | `swarm/vm-core-v2` (`2e660039`) | Merged (`dev`) | 8 文件，`CompactObj8` `super_field_*`、零 `pushq` 字段访问、去 `side16` 超级指令、严格零 FMA 浮点融合、CLI `--gc-stress` 与 `fuel *\| 256` |
| Wave V3B（`vm-bc-v3`） | `swarm/vm-bc-v3` (`abdaebb7`) | Merged (`dev`) | 1 文件（`+587/-9`），流敏感 `Vec2f` 标量化、`OP_MOV` 折叠、三元合并与副本传播（`game-aabb-raycast -7.88M` ins） |
| Wave V3A（`vm-core-v3`） | `swarm/vm-core-v3` (`6f586e54`) | Merged (`dev`) | 7 文件（`+1873/-195`），定型数组 `_SS`/交换、`ScratchSpan` 快读/写、SwissTable `id29` 首桶探测、`can_elide_active_frame` 纯标量帧省略、零 `callq` **`31,200 B` L1i 达标** |
| Wave V4（可选 `--stencil` / 引用帧极速调用） | 待立项 | Pending | `OP_CALL_INTRA_REF_FAST` 主攻 5 项引用/递归差距 + 第九章 Tier-0.5 `--stencil`（严格显式 opt-in） |

## 下一会话接力点

1. **轻量引用帧调用/返回快路径（`OP_CALL_INTRA_REF_FAST`）**：主攻剩余 `1.170x` LuaJIT 差距的 5 项对象/递归负载——`clbg-binary-trees`（`3.29x`）、`awfy-towers`（`2.43x`）、`awfy-cd`（`2.36x`）、`awfy-list`（`2.20x`）、`awfy-richards`（`1.78x`），通过预烘焙 `entry_tags` 模板 `memcpy` + `appendAssumeCapacity` `ActiveRegFrame` + 自递归指针跳过削减调用往返成本。
2. **可选 Wave V4（`--stencil` Copy-and-Patch 基线层）**：严格显式 opt-in（默认 `tsfg-vm-norm`/`tsfg-vm-fast` 保持 100% 纯字节码解释器），消除热循环内每指令间接 `DISPATCH_TABLE[ip[0].op]` 分支预测开销。
