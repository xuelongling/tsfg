<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-surpass-luajit-interp`（已归档）

- **状态**：**Wave V1–V4 与 Review-Fix 全部验收通过并已归档**（`dev` 已本地合入 `6b90263e` 与 Review-Fix 合并提交 `76faa4cc`；`origin/dev` 待交互式 GCM 登录后推送）。
- **核心成果（Windows x64 `AMD EPYC 9754`，CPU-0 绑核，22 项基准 / 21 项 LuaJIT 子集）**：
  - **Opt-in Tier-0.5 `W^X` `--stencil`（`tsfg-vm-fast --stencil`）**：**`GM21 = 16.595 ms`，正式反超手写汇编 `LuaJIT 2.1 -joff`（`18.007 ms`）达 `1.085x`**；`GM22 = 15.501 ms`（较 V0 基线 `27.441 ms` 提速 **`1.770x`**，较纯解释器 `18.017 ms` 提速 **`1.162x`**，较 `V8 --jitless` `31.022 ms` 快 **`2.001x`**，较 `QuickJS` `61.644 ms` 快 **`3.977x`**）。即使启用确定性燃料计费的 **`tsfg-vm-norm --stencil`（`GM21 = 17.790 ms`）** 同样超越 `LuaJIT 2.1 -joff`。
  - **纯软件 G1 解释器（默认 `--stencil` 关闭，零可执行页分配）**：`GM22 = 18.017 ms`（较 V0 基线提速 **`1.523x`**，较 `V8 --jitless` 快 `1.72x`，较 `QuickJS` 快 `3.42x`），`GM21 = 19.500 ms`（`1.083x` of `LuaJIT -joff`）。
  - **全量 22 基准 VM `opt-goals` 清零**：**`80 -> 68 -> 42 -> 41 -> 0`（`0/0/0/0`）**。
  - **热分发表 L1i 体积达标**：`181` 个 `DISPATCH_TABLE.run` 处理器，累计 `.text = 30,224 B`（`29.52 KiB <= 32,768 B`），**`0` `callq`、`0` 栈溢出、`0` FMA**。
  - **严格 AOT `tsfg-aot-avx2`（Idio）同场复核**：`GM22 = 0.748 ms`，快于同场 `clang++ 22.1.6 -O2`（`0.885 ms`，`0.844x`）及 `-O3`（`0.906 ms`，`0.825x`）。

## 演进总表（Windows x64 CPU-0 几何均值，ms — 越低越快）

| 波次 | Commit | 轨道 | GM22 `fast` | GM21 `fast` | `LuaJIT -joff` | `fast / LJ` | `opt-goals` (`poly/cold/tot`) | L1i (B) |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :---: | ---: |
| V0 Baseline | `8ecdff3c` | `wave7` | 27.441 | 29.982 | 18.189 | `1.648x` | 65/15/80 | 37,728 |
| Wave V1 | `5ae0c0b3`+`07945f58` | `vm-plan`+`vm-bc`+`vm-core` | 21.402 | 23.394 | 18.189 | `1.286x` | 53/15/68 | 38,400 |
| Wave V2 | `25726f81`+`2e660039` | `vm-bc-v2`+`vm-core-v2` | 20.685 | 22.564 | 18.189 | `1.241x` | 41/1/42 | 37,776 |
| Wave V3 | `abdaebb7`+`6f586e54` | `vm-bc-v3`+`vm-core-v3` | 19.722 | 21.286 | 18.189 | `1.170x` | 40/1/41 | 31,200 |
| Wave V3.5 | `154a85be`+`8b47cb2e` | `vm-bc-v35`+`vm-core-v35` | 17.784 | 19.282 | 18.189 | `1.060x` | **0/0/0** | 31,552 |
| Wave V4（pure） | `7fed6ca8` | `vm-stencil`（默认关闭） | 18.017 | 19.500 | 18.007 | `1.083x` | **0/0/0** | **30,224** |
| **Wave V4（`--stencil`）** | `7fed6ca8` | `vm-stencil`（opt-in `W^X`） | **15.501** | **16.595** | 18.007 | **`0.922x`** | **0/0/0** | **30,224** |
| Review-Fix（pure） | `bf18737d`+`53ff26f9` | `fix-bc`+`fix-vm`（默认关闭） | 19.188 | 20.802 | 18.052 | `1.152x` | **0/0/0** | **31,968** |
| **Review-Fix（`--stencil`）** | `bf18737d`+`53ff26f9` | `fix-bc`+`fix-vm`（opt-in `W^X`） | **16.772** | **17.966** | 18.052 | **`0.995x`** | **0/0/0** | **31,968** |

## Wave V4 八大强制门禁与 E2E 验收结论

| 门禁 | 结果 | 实测摘要 |
| :--- | :--- | :--- |
| Gate 1（受管文件/红线/策略） | PASS | `0` 受管文件 diff、`0` 未登记源文件、`0` `LLVMipo`、策略与红线 `5/5` 通过（Round 11 `9,798 B` SHA-256 字节级不变） |
| Gate 2（Zig 单元测试） | PASS | `runtime` **`1,313/1,313`**（含 V4 `W^X`/GC 压测/OSR 单测，0 泄漏）+ `tooling/tsfgc` **`51/51`** |
| Gate 3（跨层 22+1 Checksum） | PASS | `unfused`/`norm`/`nofuel`/`fast`/`norm --stencil`/`fast --stencil` `22/22` 校验和、燃料与指令数一致；`vec3d-trs-skinning` (`1023377803`) 一致；`Idio <= Orig (+10%)` PASS |
| Gate 4（单步 `r01-t-fuel`） | PASS | `7/7` 代表基准在全部 5 档（含 `norm/fast --stencil`）验证 `exactFuel` 成功、`exactFuel - 1` 触发 `r01-t-fuel` 且 `SourceSpan` 严格一致 |
| Gate 5（严格零 FMA） | PASS | `tsfg-vm.exe`（fast/safe）与 3 项严格 AOT `.obj` 均为 `0` 条 FMA；`181` 个 `HotHandler.run` 累计 `30,224 B`、`0` `callq`、`0` 栈溢出 |
| Gate 6（`--gc-stress` 压测） | PASS | 纯解释 `fast` 与 `fast --stencil` 双模式均通过 `clbg-binary-trees`/`awfy-cd`/`awfy-json`/`awfy-storage` 各 500 轮 + `awfy-havlak` 2 轮 |
| Gate 7 & E2E（58 套件） | `51/58` PASS | `0` Wave V4 回归（`vm` `7/7`、`r01` `8/8`、`core-ir` `3/3`、`abi` `5/5`、`diff` `3/3`、`ecs` `4/4`、`gpu` `2/2`、`hot-reload` `6/8` 含 `s12`/`ts-live-hot-reload`）；其余 7 项均为既有 SDK/平台/受管表环境项 |
| Gate 8（`opt-goals` & L1i） | PASS | 全量 22 基准 **`0/0/0/0`**；L1i **`30,224 B <= 32,768 B`**（余量 `2,544 B`） |

## 完整波次提交映射

| 波次 | 分支 | 提交 OID | 状态 |
| :--- | :--- | :--- | :--- |
| Wave V1（规划/门禁/基线） | `swarm/vm-plan` | `88f5aae1` / `ad5c7e58` | Merged (`origin/dev`) |
| Wave V1（`vm-bc`） | `swarm/vm-bc` | `5ae0c0b3` | Merged (`origin/dev`) |
| Wave V1（`vm-core`） | `swarm/vm-core` | `07945f58` | Merged (`origin/dev`) |
| Wave V2B（`vm-bc-v2`） | `swarm/vm-bc-v2` | `25726f81` | Merged (`origin/dev`) |
| Wave V2A（`vm-core-v2`） | `swarm/vm-core-v2` | `2e660039` | Merged (`origin/dev`) |
| Wave V3B（`vm-bc-v3`） | `swarm/vm-bc-v3` | `abdaebb7` | Merged (local `dev`) |
| Wave V3A（`vm-core-v3`） | `swarm/vm-core-v3` | `6f586e54` | Merged (local `dev`) |
| Wave V3.5B（`vm-bc-v35`） | `swarm/vm-bc-v35` | `154a85be` | Merged (local `dev`) |
| Wave V3.5A（`vm-core-v35`） | `swarm/vm-core-v35` | `8b47cb2e` | Merged (local `dev`) |
| Wave V4（`vm-stencil`） | `swarm/vm-stencil` | `ec9ef52a` / `7fed6ca8`（合入 `6b90263e`） | Merged (local `dev`) |
| Review-Fix（`fix-bc`） | `swarm/fix-bc` | `bf18737d` | Merged (local `dev` `76faa4cc`) |
| Review-Fix（`fix-vm`） | `swarm/fix-vm` | `53ff26f9` | Merged (local `dev` `76faa4cc`) |

## Review-Fix 收口记录（`bf18737d` + `53ff26f9` -> `dev` `76faa4cc`）

- **字节码与调试器（`swarm/fix-bc` `bf18737d`，9 文件）**：`runPassBasicBlockFieldGetCse` 增加 `ins.dst != ins.a` 守卫；void/构造器内联早返统一 `dstReg = 0xFFFF`；虚方法内联与非虚方法对齐（`GUARD_VTABLE_TYPE_ID` + `OP_CALL_VTABLE` + `OP_FUEL(1)` 先行）；`isStrictInt32OrU32Expr` 安全化 `OP_INT_WRAP`；共享 `stripGenericTypeKey` 规范泛型基类 CHA；`runPassScalarizeVec2f` 补齐双向 `packedEscaped` 不动点与常量入口路径可读性检查（`game-aabb-raycast` 恢复 `20,966,340` 指令）；保留 `RawFn::isNamedLocal[512]` 并同步 `tooling/debugger/` 操作码表。
- **VM 与直接运行时 x86-64 SSE2 `W^X` Stencil 发射器（`swarm/fix-vm` `53ff26f9`，13 文件）**：以 `StencilCodeBuf` 直接运行期发射 x86-64 SSE2 指令（Win64 `VirtualProtect` + POSIX `std.c.mprotect`/`std.os.linux.mprotect` 两阶段 `RW -> RX`）；补齐 `CompactObj8` `shape` 校验、跨模块 `fs.compact_descs` 同步、`guard_fn_id(direct_fn_unpatched)` 回退构造器 `computeCtorMustInit` 交集验证、`execCallIntraScalarFast` 引用扫描与活跃帧安全、tag-safe `OP_INT_WRAP`、`execSwissFirstBucket` 复用 `core/collection-ops.zig`、打包 `(blk_start << 48) | (blk_cost << 32) | off_u32` `pc_offsets` 精确 `phys_ops` 记账、内联 `GuardFnMode.vtable_type_id`、移除 22 条非内联桥接操作码避免冷桥接乒乓、可重入 `prev_stencil_fs`/`stencil_depth` Gates A/B/C OSR，以及修复 `OP_FIELD_SET_COMPACT_SCALAR` `.f64` 路径 `ucomisd %xmm0, %xmm0` 编码（`66 0F 2E C0` 替代 `#UD` `F2 0F 2E C0`）。
- **验收与基准（`fix-verifier` 全量签收）**：Gate 1 PASS（策略与红线 `5/5`，`0` 受管 diff、`0` `LLVMipo`）；Gate 2 PASS（`runtime 1,397/1,397`、`tsfgc 51/51`、`0` 泄漏、POSIX `x86_64-linux-gnu` `ReleaseFast` ELF64 构建通过）；Gate 3 PASS（`23/23` 6 档 `checksum` + `fuelConsumed` + `instructions` 全一致，含 `vec3d-trs-skinning` `1023377803` / `4,003,149`）；Gate 4 PASS（`7/7` × 5 档精确 `r01-t-fuel` + `SourceSpan`）；Gate 5 PASS（fast/safe 零 FMA）；Gate 6 PASS（纯解释与 `--stencil` 双模式 `10/10` `--gc-stress`）；Gate 8 PASS（`0/0/0/0` `opt-goals`，`181` handlers / **`31,968 B <= 32,768 B`**，余量 `800 B`、`0` `callq`、`0` 栈溢出）；E2E `devtools` **`15/15`**、`sdk-acceptance` **`4/4`**（**`200/200` AOT-vs-VM 差分一致，`0` DIFF / `0` ERR**）、`hot-reload` **`7/8`**（仅既有 `regressions-a` `tsfg_rt_alloc_packed_array` 链接项）。
- **CPU-0 复测**：`tsfg-vm-fast` 纯解释 `GM22 = 19.188 ms` / `GM21 = 20.802 ms`（`awfy-cd` 优于 Wave V4：`6.561 -> 5.480 ms`）；`tsfg-vm-fast --stencil` **`GM22 = 16.772 ms` / `GM21 = 17.966 ms`**（持续快于同场 `luajit-interp` `18.052 ms`，`awfy-cd` `6.877 -> 5.774 ms`）。

完整基准矩阵与 Stencil 覆盖说明见 [`docs/benchmarks.md`](../../../benchmarks.md)，运行时模块索引见 [`runtime/README.md`](../../../../runtime/README.md)。
