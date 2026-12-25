<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-surpass-luajit-interp`

- **状态**：Wave V3.5 已通过全量 8 门禁验证并合入本地 `dev`（`vm-bc-v35` `154a85be` + `vm-core-v35` `8b47cb2e`；待 GCM 恢复交互认证后统一推送 `origin/dev`）；Overall (22) `tsfg-vm-fast` **`27.441 -> 21.402 -> 20.685 -> 19.722 -> 17.784 ms`（`1.543x` vs Base、`1.109x` vs V3）**，`tsfg-vm-norm` **`19.695 ms`（`1.388x` vs Base）**，21 项 LuaJIT 子集 **`19.282 ms`（`1.060x` vs `luajit-interp` `18.189 ms`，仅差 `6.0%`，6/21 反超 LuaJIT）**；**全部 22 基准 `opt-goals` 清零：`80 -> 68 -> 42 -> 41 -> 0`（`0/0/0/0`）**；**L1i `HotHandler.run`：`181` handlers / `31,552 B <= 32,768 B`、`0` `callq`、`0` 栈溢出、`0` FMA**。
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

## Wave V3.5 实测几何均值对比（ms，越低越快）

| 分类 | 项数 | Base `fast` | V3 `fast` | **V3.5 `fast`** | V3.5 / Base | V3.5 / V3 | V3.5 `norm` | `luajit-interp` | V3.5 `fast / luajit` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game | 5 | 30.730 | 21.917 | **19.635** | `1.565x` | `1.116x` | 21.170 | 70.339 | `0.28x` |
| CLBG | 3 | 36.476 | 25.079 | **22.750** | `1.603x` | `1.102x` | 25.408 | 13.888 | `1.64x` |
| AWFY Micro | 9 | 23.322 | 15.625 | **14.229** | `1.639x` | `1.098x` | 15.909 | 12.388 | `1.15x` |
| AWFY Macro | 5 | 27.686 | 23.367 | **20.761** | `1.334x` | `1.126x` | 23.094 | 14.468 | `1.44x` |
| **Overall (22)** | **22** | **27.441** | **19.722** | **17.784** | **`1.543x`** | **`1.109x`** | **19.695** | — | — |
| **LuaJIT Subset (21)** | **21** | **29.982** | **21.286** | **19.282** | **`1.555x`** | **`1.104x`** | **21.388** | **18.189** | **`1.060x`** |

### Wave V3.5 逐基准实测明细（CPU-0 绑核，ms）

| Benchmark | V3.5 Fast | V3.5 Norm | V3 Fast | V3 -> V3.5 | Base Fast | Base -> V3.5 | LuaJIT `-joff` | V3.5 / LJ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 3.274 | 3.579 | 4.209 | `1.286x` | 6.165 | `1.883x` | 4.910 | `0.667x` |
| `awfy-cd` | 6.508 | 7.091 | 8.309 | `1.277x` | 8.262 | `1.269x` | 3.523 | `1.847x` |
| `awfy-deltablue` | 2.996 | 3.323 | 3.117 | `1.040x` | 4.201 | `1.402x` | 1.952 | `1.535x` |
| `awfy-havlak` | 828.426 | 960.043 | 835.543 | `1.009x` | 1042.632 | `1.259x` | 694.031 | `1.194x` |
| `awfy-json` | 6.815 | 7.377 | 7.460 | `1.095x` | 8.018 | `1.176x` | 5.481 | `1.243x` |
| `awfy-list` | 6.812 | 7.613 | 7.777 | `1.142x` | 10.302 | `1.512x` | 3.531 | `1.929x` |
| `awfy-mandelbrot` | 276.572 | 322.887 | 276.203 | `0.999x` | 524.583 | `1.897x` | 228.416 | `1.211x` |
| `awfy-nbody` | 422.803 | 459.399 | 435.019 | `1.029x` | 710.440 | `1.680x` | 491.692 | `0.860x` |
| `awfy-permute` | 11.160 | 12.492 | 11.135 | `0.998x` | 21.243 | `1.903x` | 8.202 | `1.361x` |
| `awfy-queens` | 4.369 | 5.288 | 4.741 | `1.085x` | 6.659 | `1.524x` | 6.311 | `0.692x` |
| `awfy-richards` | 35.035 | 39.366 | 43.163 | `1.232x` | 56.074 | `1.601x` | 24.243 | `1.445x` |
| `awfy-sieve` | 3.323 | 3.660 | 3.335 | `1.004x` | 4.793 | `1.443x` | 1.975 | `1.683x` |
| `awfy-storage` | 1.794 | 1.883 | 2.126 | `1.185x` | 2.935 | `1.635x` | 2.223 | `0.807x` |
| `awfy-towers` | 31.536 | 35.469 | 37.695 | `1.195x` | 43.330 | `1.374x` | 15.531 | `2.030x` |
| `clbg-binary-trees` | 0.949 | 1.067 | 1.258 | `1.326x` | 1.664 | `1.753x` | 0.382 | `2.482x` |
| `clbg-fannkuch-redux` | 233.552 | 257.812 | 229.758 | `0.984x` | 398.358 | `1.706x` | 207.277 | `1.127x` |
| `clbg-spectral-norm` | 53.136 | 59.651 | 54.558 | `1.027x` | 73.224 | `1.378x` | 33.801 | `1.572x` |
| `game-aabb-raycast` | 33.720 | 37.456 | 38.699 | `1.148x` | 99.279 | `2.944x` | 19.667 | `1.715x` |
| `game-ecs-boids` | 31.937 | 33.608 | 38.056 | `1.192x` | 50.353 | `1.577x` | 297.329 | `0.107x` |
| `game-grid-astar` | 84.507 | 92.145 | 93.805 | `1.110x` | 118.786 | `1.406x` | 65.413 | `1.292x` |
| `game-host-c-abi` | 3.255 | 3.486 | 3.975 | `1.221x` | 4.274 | `1.313x` | — | — |
| `game-packet-codec` | 9.851 | 10.515 | 9.208 | `0.935x` | 10.797 | `1.096x` | 63.995 | `0.154x` |

- **6/21 基准反超 `LuaJIT 2.1 -joff`**：`game-ecs-boids`（`0.107x`）、`game-packet-codec`（`0.154x`）、`awfy-bounce`（`0.667x`）、`awfy-queens`（`0.692x`）、`awfy-storage`（`0.807x`）、`awfy-nbody`（`0.860x`）。
- **Wave V3.5 验证结果（`vm-bc-v35` `154a85be` + `vm-core-v35` `8b47cb2e`）**：
  - **Gate 1**：PASS（0 受管文件 diff、0 未登记源文件、0 `LLVMipo`、策略与红线 5/5 通过）。
  - **Gate 2**：PASS（`runtime` **1,292/1,292** + `tooling/tsfgc` **51/51** = **1,343/1,343**，0 泄漏）。
  - **Gate 3**：PASS（22/22 跨档 Checksum 与 `unfused == norm` 燃料一致）。
  - **Gate 4**：PASS（**7/7** 代表基准精确 `fuel - 1` `r01-t-fuel` 与 `SourceSpan` 一致）。
  - **Gate 5**：PASS（`runtime-fast` 与 `runtime-safe` 均为 `0` 条 FMA；181 个 `HotHandler.run` 全员 `0` `callq`、`0` 栈溢出）。
  - **Gate 6**：PASS（CLI `--gc-stress` 实测 `clbg-binary-trees`/`awfy-cd`/`awfy-json`/`awfy-storage` 各 500 轮 + `awfy-havlak` 2 轮零崩溃、零漂移）。
  - **Gate 7**：全部 VM/bytecode/`.tpak`/S3/S4/S5/live-TS 套件通过（仅预存 `ts-live-hot-reload-regressions-b.test.mjs:520` `patch_native` SDK 导入库不匹配）。
  - **Gate 8**：PASS（`--assert-opt-goals --require-zero-poly --require-l1i-budget`：**`totalUnmet = 0`, `VM_POLYMORPHIC_REG_WEB = 0`, `VM_COLD_DISPATCH_FALLBACK = 0`, `DYNAMIC_ARRAY_KIND_SWITCH = 0`**；**L1i `HotHandler.run`：`181` 个、`31,552 B` / `30.81 KiB <= 32,768 B`，余量 `1,216 B`**）。

## 波次推进台账

| 波次 | 分支 / 提交 | 状态 | 备注 |
| :--- | :--- | :--- | :--- |
| Wave V1（规划/门禁/基线） | `swarm/vm-plan` (`ad5c7e58`) | Merged (`origin/dev`) | `plan.md` / `progress.md` / `phase-1-vm-wave-v1-v4.md` + `verify-vm-gates.mjs`（含 `--baseline-goals`）+ 基线与 V1 榜单 |
| Wave V1（`vm-bc`） | `swarm/vm-bc` (`5ae0c0b3`) | Merged (`origin/dev`) | 4 文件，`50` 个封闭类微方法内联 + 标量回退拆箱 |
| Wave V1（`vm-core`） | `swarm/vm-core` (`07945f58`) | Merged (`origin/dev`) | 18 文件，`TAIL_CC`、`OP_COLD_SIDECAR = 212`、`CompactObj8` + 内联 Nursery、`OP_CALL_INTRA_SCALAR_FAST` |
| Wave V2B（`vm-bc-v2`） | `swarm/vm-bc-v2` (`25726f81`) | Merged (`origin/dev`) | 4 文件，`regTypeTag` 临时槽分离、`span_set` 死 `mov` 折叠、常量 `int_wrap` 折叠 |
| Wave V2A（`vm-core-v2`） | `swarm/vm-core-v2` (`2e660039`) | Merged (`origin/dev`) | 8 文件，`CompactObj8` `super_field_*`、零 `pushq` 字段访问、去 `side16` 超级指令、严格零 FMA 浮点融合、CLI `--gc-stress` 与 `fuel *\| 256` |
| Wave V3B（`vm-bc-v3`） | `swarm/vm-bc-v3` (`abdaebb7`) | Merged (local `dev`) | 1 文件（`+587/-9`），流敏感 `Vec2f` 标量化、`OP_MOV` 折叠、三元合并与副本传播 |
| Wave V3A（`vm-core-v3`） | `swarm/vm-core-v3` (`6f586e54`) | Merged (local `dev`) | 7 文件（`+1873/-195`），定型数组 `_SS`/交换、`ScratchSpan` 快读/写、SwissTable `id29` 首桶探测、`can_elide_active_frame`、零 `callq` `31,200 B` L1i |
| Wave V3.5B（`vm-bc-v35`） | `swarm/vm-bc-v35` (`154a85be`) | Merged (local `dev`) | 8 文件（`+745/-69`），微构造器内联、`<192` 类型池分离、参数窄化、`field_get` CSE、清零剩余多态 Web（`40 -> 0`） |
| Wave V3.5A（`vm-core-v35`） | `swarm/vm-core-v35` (`8b47cb2e`) | Merged (local `dev`) | 7 文件（`+1328/-195`），零 `TypedVal` 返回、`call_ready_ref_mask`、`entry_tags_u64`、内联 `call_host`、非重叠快弹出、零栈溢出 `31,552 B` L1i |
| Wave V4（可选 `--stencil` / 最后 6% 冲刺） | 待立项 | Pending | 剩余 5 大差距（`binary-trees` `2.48x`、`towers` `2.03x`、`list` `1.93x`、`cd` `1.85x`、`aabb-raycast` `1.72x`）+ 可选第九章 Tier-0.5 `--stencil`（严格显式 opt-in） |

## 下一会话接力点

1. **纯解释器最终 `6.0%` 反超冲刺（`19.282 -> <= 18.189 ms`）**：聚焦剩余 5 大差距负载 `clbg-binary-trees`（`2.482x`）、`awfy-towers`（`2.030x`）、`awfy-list`（`1.929x`）、`awfy-cd`（`1.847x`）、`game-aabb-raycast`（`1.715x`）。
2. **可选 Wave V4（`--stencil` Copy-and-Patch 基线层）**：严格显式 opt-in（默认 `tsfg-vm-norm`/`tsfg-vm-fast` 保持 100% 纯字节码解释器）。
3. **远端同步**：用户完成 Git Credential Manager 交互登录后执行 `git push origin dev` 同步本地 Wave V3 + V3.5 提交。
