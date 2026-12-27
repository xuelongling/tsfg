<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-nextgen-v5-v7`

- **当前状态**：**Done & Archived（Wave 6 全量收口验收通过，Phase 6 `r0/fp0` 经实测证伪丢弃并归档至 `docs/plans/archive/2026-12-vm-nextgen-v5-v7/`）**
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-zig-0-17-1-upgrade`](../2026-12-zig-0-17-1-upgrade/progress.md)（Phase 0 已完成，`ECP 2026-0018` / `ADR-0029`）
- **跨仓提交映射（`tcfg` / 本地 `dev`）**：
  - 实施基线（`V4-Zig0171`）：`619fe054f7db531cfa8941030979632deb949494`
  - Phase 1 初次集成（cherry-pick 自 `e1270af1`）：`80a4138ce33eb72235fcd21f19dcb3df1901f7e7`
  - Phase 1 终态修复（热路径回收 + 分臂防 `cmov` + `<= 22 KiB`）：`4ce142e09a15065743c4b119abe860e3d88e933c`
  - Phase 2 初版实现（`vregs[]` 第三平面、严格 SSE2、`VecStore` 惰性逃逸、`FASTCALL`、DAP/协程）：`abf742e70f8ca6196dc6c1b71f1247dc79b934fc`
  - Phase 2 审验修复与 SSE2 内联（`MAT4_*`/`QUAT_ROTATE_VEC3`/`checked_to_f32`）：`bfd4cb541483ffb1e440f3bb8595973ccadaf9b5`
  - Phase 2 终态修复（`quatMulArr` 精确 IEEE-754 分组 + `u16` 别名守卫，fast-forward 合入 `dev`）：`3d4b709cf92bd98f909d015d5adedba91a29e1f2`
  - Phase 3A（x86-64 `StencilCodeBuf 2.0` + Step 3.0 `VmCallFrame` 瘦身，fast-forward 合入 `dev`）：`77bb4739eadbfc81474e012e36b8c39ca2387efb`（含 `d4099e5d`、`1ac27c01`、`f9344302`）
  - Phase 3B（ARM64 `stencil-arm64.zig` 后端，独立分支合并）：`c3dae942648f17601f671360ba1ad3b5f8c62d02`（merge commit `affe2109`）
  - Wave 3 集成接线（`eng/build-inputs.json`、`eng/build-windows-sdk.mjs`、`runtime/tsfg-vm.zig`）：`2ac8d0f38772c3bc5a6cf6ab4abfec963865ecce`
  - Phase 4（Wave 4：零 JIT `64-Row` L1d Tile-SIMD 微内核 + `ScratchSpan` / `sc_epoch` + `ecs-fragmented-sub32`，fast-forward 合入 `dev`）：`f1f1ba63258cfd667b529ff60296de85d4d4962b`（含初版 `f49f58f2` 与审验修复 `f1f1ba63`）
  - Phase 5（Wave 5：ECP 2026-0019 + `tsfg.tmeta` `1.5.0` / `ADR-0030` + 编译器与运行时无装箱混跑合入 `dev`）：
    - ECP 2026-0019 接受提交：`b5c13049fb540fccd2f09f9bfae4a4891645ef87`
    - 契约与 Schema 升级（`tsfg.tmeta` `1.4.0 -> 1.5.0`、`ADR-0030`）：`e0a8ad4efeca2c4ddd7a231b29fb79b05f48225f`
    - `feat/vm-p5-compiler-aot`：`5cd12c9a8c489cd7ee7bd39cebf09357707c1af3`（merge commit `6bb60b2122d34da86613a12997b67cdb43f1f7cb`）
    - `feat/vm-p5-runtime-hybrid`：`9f6af42afbdb8736c7058457f10da3f29caa1e16`（merge commit `e46c19c66d6c7dcf690b508cbc697344bbb8ff8c`）
  - Wave 6 收口修复与最终审验（本地 `dev`）：
    - `cf5857063fa37957dfd40a8adcadf3edcef21e14`（`OP_ARRAY_SWAP_I32_IC`、`54` 双间接尾跳循环回边、`hash_is_hir_domain`、`kebab-case`、ADR-0030 SPDX、路径清理与 `runtime/README.md`）
    - `6a66f375ab8a0fb6094be4120e53da1688d378c3`（候选 `<bytecode>` 同目录 `.tmeta` 自动发现防污染修复 + `.ts` `--hybrid-aot` 接线 + 跨目录回归单测）
    - `1fb994797a1f7bfb6cafd2938e7af90c471393fb`（`--stencil` `OP_ARRAY_SWAP_I32_IC` `.scratch_i32`/`.arr_or_scratch_i32` + `scratch_cache` 预热 + `local_scratch_ek` `.scratch_u8` 提升 + `[0, 0]` `mid_block_deopts` 回归单测）
  - Phase 6（`r0/fp0` 累加器原型）：实测证伪并丢弃（未合入 `dev`，见下表与 `phases/phase-6-accumulators-and-signoff.md`）
  - 远端 push 状态：见最终收口提交记录（本地 `dev` 已含全部合并与归档）
- **工具链锁定状态**：Zig `0.17.1`（LLVM `22.1.8`）；`runtime/vm/dispatch-fast.zig` `TAIL_CC` 已切换至 `.{ .x86_64_preserve_none = .{} }` / `.{ .aarch64_preserve_none = .{} }`（参数映射 `ip=%r12, vals=%r13, tags=%r14, fuel_rem=%r15, fs=%rdi`，返回值 `%rax`）。

## 1. `V4-Zig0171` 权威起点基线（HEAD `619fe054f7db531cfa8941030979632deb949494`）

实测硬件与环境：AMD EPYC 9754（Windows x64 Tier-6，CPU-0 独占绑核 `--pin-cpu 0`，Zig `0.17.1`）。

### 核心指标与跨引擎对比表

| 指标 / 负载 | `V4-Zig0171` 基线值 | 对比参考 / 备注 | 后续阶段目标 |
| :--- | :--- | :--- | :--- |
| `tsfg-vm-norm` GM22 | **`20.857 ms`** | GM21 `22.629 ms` | 随 Phases 1/2/4 同步收益 |
| `tsfg-vm-fast` GM22（纯解释零 `PROT_EXEC`） | **`18.525 ms`** | GM21 `20.047 ms`；vs `quickjs` `61.951 ms` (`3.34x`)，vs `v8-jitless` `31.033 ms` (`1.68x`) | P1 `15.8–16.8` -> P2 `12.5–14.0` -> P4 `7.8–9.8` -> P6 `5.8–7.5 ms` |
| `tsfg-vm-fast --stencil` GM22（`W^X` Tier-0.5） | **`16.036 ms`** | GM21 `17.149 ms`；vs `luajit-interp` `18.090 ms` (`0.948x`) | P3 **`2.0–3.2 ms`**（超越 `luajit-jit` `3.153 ms`） |
| `tsfg-aot-v2` GM22 | **`1.306 ms`** | GM21 `1.394 ms` | 基准锚点 |
| `tsfg-aot-avx2` GM22（零 FMA） | **`0.750 ms`** | GM21 `0.827 ms`；vs `cpp-o2-v2` `0.891 ms` (`0.843x`)，vs `cpp-o3-native` `0.909 ms` (`0.825x`)，vs `v8-jit` `1.850 ms` (`2.47x`)，vs `luajit-jit` `3.153 ms` (`3.81x`) | Phase 5 `--hybrid-aot` 整帧目标 `0.78–1.05 ms` |
| `100k x 60f ECS SoA`（`vmVcol`） | **`27.688 ms`** | SHA-256 `1d87e2c9...24b5` 逐位一致 | P4 **`3.8–5.2 ms`**（`1.15x–1.60x` `aotAvx2`） |
| `100k x 60f ECS SoA`（`aotV2` / `aotAvx2`） | **`5.412 ms` / `4.282 ms`** | `aotAvx2` min `4.152 ms` | 原生上限锚点 |
| `vec3d-trs-skinning`（`vm-fast` / `--stencil`） | **`115.383 ms` / `118.926 ms`** | `aot-v2` `1.757 ms` / `aot-avx2` `1.726 ms` / `aot-avx2-fastmath` `1.553 ms`（`chk=1023377803`, `gcAllocs=0`） | P2 `9–12 ms`（纯解释）/ `4.5–6.0 ms`（Stencil） |
| `game-aabb-raycast` | **`34.656 ms`** | `V4-Zig0171` 起点锚点 | P2 解锁 Stencil，P3 `~3.5–6.0 ms` 区间压降 |
| `game-ecs-boids` | **`32.836 ms`** | `V4-Zig0171` 起点锚点 | P2 解锁 Stencil，P4 **`2.8–4.5 ms`** |
| `DISPATCH_TABLE*.run` `.text` | **`30,613 B`** | `181` 项，`<= 32,768 B`（余量 `2,155 B`），`0` 非冷 `callq` | P1 **`<= 22,528 B`（`22 KiB`）** |
| 基线测试门禁 | `runtime` `1,651/1,651`、`tsfgc` `62/62` | `200/200` AOT-vs-VM 差分、`391/391` 探针、`500` 轮 `--gc-stress` | 全程保持 `100%` 绿灯 |

## 2. 阶段看板

| 阶段 | 执行单 | 状态 | 提交 OID | 核心验收指标 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0**（已归档） | [phase-0-zig-0-17-1-upgrade.md](../2026-12-zig-0-17-1-upgrade/phases/phase-0-zig-0-17-1-upgrade.md) | Done & Archived | `372187ca` / `5c3c13a9` | Zig `0.17.1`、L1i `30,613 B`、`V4-Zig0171` 冻结 |
| **Phase 1** | [phase-1-preserve-none-l1i.md](phases/phase-1-preserve-none-l1i.md) | Done (local `dev`) | `80a4138c` + `4ce142e0` | `180` 项 / **`22,377 B`**（`<= 22,528 B`），`0 callq`，`31` 双臂 `jmpq`；`vm-norm` **`18.470 ms`**（`-11.44%`），`vm-fast` **`18.347 ms`**（`-0.96%`），`--stencil` **`16.116 ms`**（`+0.50%`）；`1,658/1,658`、`200/200`、`500/500` `--gc-stress` |
| **Phase 2** | [phase-2-vreg-plane-fastcall.md](phases/phase-2-vreg-plane-fastcall.md) | Done (local `dev`) | `abf742e7` + `bfd4cb54` + `3d4b709c` | `182` 项 / **`24,539 B`**（余量 `8,229 B`），`0 callq`，`0 FMA`；`vecStoreAllocs=0/0/0`；`vec3d-trs-skinning` **`16.939 / 15.178 / 12.181 ms`**（较 V4 `7.4x / 7.4x / 9.7x`）；`GM22` `23.603 / 21.454 / 18.409 ms`；`1,672/1,672`、`63/63`、`24/24`、`199/200`+`r11-11` 重跑 `1/1`、`4/4` `500` 轮 `--gc-stress` |
| **Phase 3** | [phase-3-stencil-2-x64-arm64.md](phases/phase-3-stencil-2-x64-arm64.md) | Done (local `dev`) | `77bb4739` + `c3dae942` + `affe2109` + `2ac8d0f3` | `182` 项 / **`24,673 B`**（余量 `8,095 B`），`0 callq`，`0 FMA`；`23/23` 模块 Stencil 覆盖（`380/392` 函数，编译总计 `7.492 ms`、`0.168–0.685 ms/module`）；`--stencil` GM22 **`18.131 ms`**（`1.370x` vs `fast` `24.839 ms`；`vec3d-trs-skinning` **`4.670 ms` / `2.985x`**）；`stencil-arm64.zig` `6/6` + 5 跨目标 `RC=0`；`1,784/1,784`、`63/63`、`24/24`、`200/200`；距 `2.0–3.2 ms` 伸展目标与 `< 1.5 ms` 编译预算留作后续迭代 |
| **Phase 4** | [phase-4-tile-simd-64row.md](phases/phase-4-tile-simd-64row.md) | Done (local `dev`) | `f49f58f2` + `f1f1ba63` | `182` 项 / **`24,673 B`**（余量 `8,095 B`），`0 callq`，`0 FMA`，`0 AVX`；`100k ECS` **`5.631 ms`**（`0.996x` vs `aotV2`，SHA-256 `1d87e2c9...24b5`）；`game-ecs-boids` **`4.004 / 3.371 ms`**（`suites-tsfg` `3.25 ms`）；`clbg-spectral-norm` **`1.225 / 1.213 ms`**（`suites-tsfg` **`42.4x`**）；`GM22` `20.207 / 18.746 / 14.355 ms`；`ecs-fragmented-sub32` `integrate 3.76–3.88x`、`branchingClamp 0.971–1.003x`；`1,800/1,800`、`63/63`、`24/24`、`6/6`、`200/200`、`12/12` `500` 轮 `--gc-stress` |
| **Phase 5** | [phase-5-hybrid-aot-unboxed-bridge.md](phases/phase-5-hybrid-aot-unboxed-bridge.md) | Done (local `dev`) | `b5c13049` + `e0a8ad4e` + `6bb60b21` (`5cd12c9a`) + `e46c19c6` (`9f6af42a`) | `TsfgUnboxedNativeFn` + `TsfgAotFnMetaEntry` (`48 B` / `40 B`) + `.tmeta` `1.5.0` `functionHashes`；`cross-tier-vec-pingpong` **`bridgeOverheadNs = 8.113 ns`**（`0` boxings / `0` `vec_store` allocs）；95%/5% 整帧 **`1.0654x`**（`<= 1.15x`）；`1,852/1,852`、`64/64`、`24/24`、`6/6`、`14/14`、`6/6`、`38/39`（`1` skip） |
| **Phase 6**（`r0/fp0` 原型 + 全专项收口） | [phase-6-accumulators-and-signoff.md](phases/phase-6-accumulators-and-signoff.md) | Discarded (ROI) / Archived | `cf585706` + `6a66f375` + `1fb99479` | `r0/fp0` 原型 `+2.22%` 退化（`GM22 18.382 -> 18.790 ms`, `26,808 B`）已丢弃；Wave 6 终态 `1fb99479`：`182` 项 / **`25,361 B`**, `0 callq`, `0 FMA`, `0 AVX`, `54 dual_jmp`, `suites-tsfg GM22 14.140 / 13.604 ms`, `1,867/1,867`, `64/64`, `200/200`, `6/6` |

## 3. `V5-P1` 实测结果（`HEAD 4ce142e09a15065743c4b119abe860e3d88e933c`）

| 指标 | `V4-Zig0171` | `V5-P1`（`4ce142e0`） | 变化 |
| :--- | :--- | :--- | :--- |
| `DISPATCH_TABLE*.run` `.text`（Linux ELF） | `30,613 B`（`181` 项） | **`22,377 B`**（`180` 项） | **`-8,236 B`（`-26.9%`）**，低于 `22,528 B` 门禁 `151 B` |
| 热处理器非冷 `callq`（Linux ELF & Win64 COFF） | `0` | **`0`** | 维持 `0` |
| 双臂独立间接尾跳转（Linux ELF & Win64 COFF） | `0` | **`31`** | 覆盖全部 `OP_COND_BR`/`OP_BR_IF_*`/`OP_FUEL_BR_IF_*`/`OP_BR_IF_NULL_FAST` |
| `tsfg-vm-norm` GM22（`--fuel 1000000000`，CPU-0） | `20.857 ms` | **`18.470 ms`** | **`-11.44%`**（`22/22` 为 `0.78x–0.95x`，`0` 失配） |
| `tsfg-vm-fast` GM22（`--no-fuel`，CPU-0） | `18.525 ms` | **`18.347 ms`** | **`-0.96%`**（vs 前代 V4 `19.188 ms` 为 `-4.38%`，`0` 失配） |
| `tsfg-vm-fast --stencil` GM22（CPU-0） | `16.036 ms` | **`16.116 ms`** | **`+0.50%`**（vs 前代 V4 `16.772 ms` 为 `-3.91%`，`0` 失配） |
| `runtime` Zig 单测 | `1,651/1,651` | **`1,658/1,658`** | `17/17` 步骤（含 `test-core-runtime` 40 项缓存 + 新增 ModRM/SIB 单测） |
| `500` 轮 `--gc-stress`（normal + `--stencil`） | PASS | **`500/500`** | `0 fail` |
| `AOT vs VM` 差分 | `200/200` | **`200/200`** | `diff=0, aotErr=0, vmErr=0, skipReject=0` |
| `wasm32-freestanding` ReleaseFast 编译 | PASS | **`exit 0`** | `TAIL_DISPATCH_SUPPORTED = false` 回退路径正常 |
| `tooling/tsfgc` / `tests/web` / `workspace-policy-cli` | PASS | `62/62` / `24/24` / `25/25`（`1` skip） | 于 `80a4138c` 验证，`4ce142e0` 未改动相关文件 |
| `eng/ecp-gate.mjs`（`452187ad..4ce142e0`） | PASS | **`passed`** | `issues=[]`, `requiredBoundaries=[]` |

注：`vm-fast` 原定区间目标 `15.8–16.8 ms` 中，Phase 1 通过 `preserve_none` 消除了燃料计数寄存器的溢出（`vm-norm` 仅比 `--no-fuel` 慢 `0.123 ms`），同时锁定 `>= 10 KiB` L1i 预算；剩余纯解释加速空间由 Phase 2（`vregs[]` 16B 第三平面）与 Phase 6（累加器）承接。

## 4. `V5-P2` 实测结果（`HEAD 3d4b709cf92bd98f909d015d5adedba91a29e1f2`）

| 指标 | `V5-P1`（`4ce142e0`） | `V5-P2`（`3d4b709c`） | 变化 / 备注 |
| :--- | :--- | :--- | :--- |
| `DISPATCH_TABLE*.run` `.text`（Linux ELF） | `22,377 B`（`180` 项） | **`24,539 B`**（`182` 项） | `+2,162 B`；低于 `32,768 B` 余量 **`8,229 B`** |
| 热处理器非冷 `callq` / FMA / 间接尾跳转（Linux ELF） | `0` / `0` / `31` 双臂 | **`0` / `0` / `217`** 间接 `jmp` | 维持 `0 callq` 与 `0 FMA` |
| `tsfg-vm-norm` GM22（`ReleaseSafe` + fuel，CPU-0） | `18.470 ms` | **`23.603 ms`** | `+5.133 ms`（`+27.8%`）；`GM21 = 25.693 ms` |
| `tsfg-vm-fast` GM22（`ReleaseFast` `--no-fuel`，CPU-0） | `18.347 ms` | **`21.454 ms`** | `+3.107 ms`（`+16.9%`）；`GM21 = 23.317 ms` |
| `tsfg-vm-fast --stencil` GM22（CPU-0） | `16.116 ms` | **`18.409 ms`** | `+2.293 ms`（`+14.2%`）；`GM21 = 19.802 ms` |
| `vec3d-trs-skinning`（`inner=64`，`chk=1023377803`） | `V4` `125.97 / 112.47 / 118.06 ms` | **`16.939 / 15.178 / 12.181 ms`** | **`7.4x / 7.4x / 9.7x` 提速**，`vecStoreAllocs=0/0/0` |
| `game-aabb-raycast`（`inner=4`，`chk=-2001084677`） | `V4` `37.92 / 33.57 / 33.91 ms` | **`63.221 / 55.270 / 45.184 ms`** | `vecStoreAllocs=0/0/0`（校验和一致） |
| `game-ecs-boids`（`inner=5`，`chk=-1705226659`） | `V4` `34.44 / 33.02 / 32.87 ms` | **`37.626 / 34.689 / 34.815 ms`** | `vecStoreAllocs=0/0/0`（校验和一致） |
| `runtime` Zig 单测（`ReleaseSafe`） | `1,658/1,658` | **`1,672/1,672`** | `17/17` 步骤（含 `vregs[]`、逃逸水位、`quatMulArr` 位精确） |
| `tooling/tsfgc` Zig 单测（`ReleaseSafe`） | `62/62` | **`63/63`** | `4/4` 步骤（含 DAP `vm-inspector` 向量检视） |
| `tests/web/*.test.mjs` | `24/24` | **`24/24`** | `0 fail, 0 skip` |
| `AOT vs VM` 差分（200 探针） | `200/200` | `199/200` + `r11-11` 重跑 `1/1` | `jobs=10` 批次仅 `r11-11` 瞬态 `r05-frontend-reject`；单跑 `MATCH`（`i32=1111`），`diff=0, aotErr=0, vmErr=0` |
| `500` 轮 `--gc-stress`（normal + `--stencil`） | `500/500` | **`4/4` PASS** | 覆盖 `awfy-storage`、`game-ecs-boids`、`game-aabb-raycast`、`vec3d-trs-skinning` |
| `wasm32-freestanding` ReleaseFast 编译 | `exit 0` | **`3/3` succeeded** | `wasm-single` 编译通过 |
| `eng/ecp-gate.mjs`（`16e51aef..3d4b709c`） | `passed` | **`passed`** | `issues=[]`, `requiredBoundaries=[]` |

同会话同参数 `16e51aef`（P1）vs `3d4b709c`（P2）`ReleaseFast --no-fuel` A/B（`task-747` / `task-756`）：
- 紧循环持平或小幅提速：`awfy-mandelbrot` `260.25 -> 259.43 ms`（`-0.3%`）、`awfy-nbody` `419.67 -> 410.69 ms`（`-2.1%`）、`clbg-fannkuch-redux` `364.24 -> 356.92 ms`（`-2.0%`，CPU-0）。
- 向量与碰撞：`game-aabb-raycast` `52.14 -> 54.30 ms`（`+4.1%`，CPU-0，`vecStoreAllocs=0`）；`vec3d-trs-skinning` `112.47 -> 15.178 ms`（`7.4x`），`--stencil` `118.06 -> 12.181 ms`（`9.7x`）。
- 调用密集标量负载开销：`awfy-permute` `16.05 -> 17.88 ms`（`+11.4%`）、`awfy-richards` `50.74 -> 54.45 ms`（`+7.3%`）、`awfy-storage` `2.26 -> 2.54 ms`（`+12.4%`）、`clbg-binary-trees` `1.16 -> 1.32 ms`（`+13.8%`），源于 `VmCallFrame` 新增 `48 B`（`vreg` 基址/步幅 + `VecStoreWatermark`）及无条件帧恢复同步。
- 跨会话基线差异注记：同机重编的 `16e51aef` 在 `clbg-fannkuch-redux`（`364.24 ms` vs `V4` `239.17 ms`）、`game-aabb-raycast`（`52.14 ms` vs `V4` `33.57 ms`）、`awfy-permute`（`16.05 ms` vs `V4` `11.44 ms`）与 `awfy-richards`（`50.74 ms` vs `V4` `36.19 ms`）已高于 `V4` 历史数值；`mandelbrot`/`nbody`/`spectral-norm` 与 `V4` 持平。

## 5. `V5-P3` 实测结果（Wave 3，`HEAD 2ac8d0f38772c3bc5a6cf6ab4abfec963865ecce`）

| 指标 | `V5-P2`（`3d4b709c`） | `V5-P3`（`2ac8d0f3`） | 变化 / 备注 |
| :--- | :--- | :--- | :--- |
| `DISPATCH_TABLE*.run` `.text`（Linux ELF） | `24,539 B`（`182` 项） | **`24,673 B`**（`182` 项） | `+134 B`；低于 `32,768 B` 余量 **`8,095 B`** |
| 热处理器非冷 `callq` / FMA / 间接尾跳转（Linux ELF） | `0` / `0` / `217` | **`0` / `0` / `217`** | `execFusedThreaded`（`3,152 B`）`pushRbx/popRbx=true`；Win64 `FMA=0` |
| `tsfg-vm-norm` GM22 / GM21（CPU-0） | `23.603` / `25.693 ms` | **`27.251` / `29.902 ms`** | `allChecksumsMatch=true, anyFailure=false, anyTimeout=false` |
| `tsfg-vm-fast` GM22 / GM21（CPU-0） | `21.454` / `23.317 ms` | **`24.839` / `27.255 ms`** | 纯解释；Step 3.0 已将 `VmCallFrame` 瘦身至 `<= 120 B` + 惰性 `vreg_side` |
| `tsfg-vm-stencil` GM22 / GM21（CPU-0） | `18.409` / `19.802 ms` | **`18.131` / `19.710 ms`** | **`1.370x`** vs `fast` / **`1.503x`** vs `norm`；`15/22 >= 1.00x`（含 `vec3d` 为 `16/23`）；较 `2.0–3.2 ms` 伸展目标差 `14.9–16.1 ms` |
| `vec3d-trs-skinning`（`inner=64`，`chk=1023377803`） | `16.939 / 15.178 / 12.181 ms` | **`15.586 / 13.939 / 4.670 ms`** | `--stencil` **`2.985x`** vs `fast`（落入 `4.5–6.0 ms` 目标区间） |
| `game-aabb-raycast`（`inner=4`，`chk=-2001084677`） | `63.221 / 55.270 / 45.184 ms` | **`61.271 / 51.454 / 53.664 ms`** | `--stencil` `0.959x` vs `fast` |
| `game-ecs-boids`（`inner=5`，`chk=-1705226659`） | `37.626 / 34.689 / 34.815 ms` | **`68.769 / 57.186 / 55.498 ms`** | `--stencil` `1.030x` vs `fast`（Phase 4 瓦片核主攻目标） |
| Stencil 编译覆盖与耗时（`77bb4739` 实测） | `8/22` | **`23/23` 模块（`380/392` 函数）** | 总计 `7.492 ms`（`0.168–0.685 ms/module`；`fastBytes=569,104`, `coldBytes=237,010`） |
| `runtime` Zig 单测（`ReleaseSafe`） | `1,672/1,672` | **`1,784/1,784`** | `17/17` 步骤（含 `stencil-x64`、`nan-escape-bitcast`、Win64 SEH、`stencil-arm64` `6/6`） |
| `tooling/tsfgc` Zig 单测（`ReleaseSafe`） | `63/63` | **`63/63`** | `4/4` 步骤 |
| `tests/web/*.test.mjs` | `24/24` | **`24/24`** | `0 fail, 0 skip`（含双工作区 `wasm-repro` 逐字节一致） |
| `hardening-and-release-gates.test.mjs` | — | **`6/6` PASS**（清理 `.zig-cache` 后） | 初跑 `5/6` 仅因 SPDX 扫入 `runtime/.zig-cache` 与 `tooling/tsfgc/.zig-cache` 生成文件；清理后重跑 SPDX `1/1` PASS |
| `AOT vs VM` 差分（200 精选探针） | `199/200` + 重跑 `1/1` | **`200/200`** | `jobs=4`，`diff=0, aotErr=0, vmErr=0, skipReject=0`（`217.1s`） |
| `stencil-arm64.zig` 跨平台编译（`c3dae942`） | — | **`5/5` 跨目标 `RC=0`** | `aarch64_preserve_none` `x20..x24`、`x18_hits=0`、零 FMA、`MAP_JIT`、`16 KB` 对齐、`ios-arm64`/`wasm32` 禁用 |
| `eng/ecp-gate.mjs`（`5fc83de1..2ac8d0f3`） | `passed` | **`passed`** | `issues=[]`, `requiredBoundaries=[]` |

Wave 3 23 项基准明细（CPU-0，`--pin-cpu 0`，`run-cross-bench.mjs`，`allChecksumsMatch=true`）：
- 高收益负载：`clbg-spectral-norm` `52.723 -> 12.684 ms`（`4.157x`）、`awfy-nbody` `778.223 -> 207.871 ms`（`3.744x`）、`vec3d-trs-skinning` `13.939 -> 4.670 ms`（`2.985x`）、`awfy-mandelbrot` `259.659 -> 98.064 ms`（`2.648x`）、`awfy-json` `8.652 -> 4.413 ms`（`1.961x`）、`awfy-bounce` `7.351 -> 3.795 ms`（`1.937x`）、`awfy-list` `7.318 -> 4.451 ms`（`1.644x`）、`game-packet-codec` `27.441 -> 18.707 ms`（`1.467x`）、`awfy-queens` `13.895 -> 9.820 ms`（`1.415x`）、`clbg-binary-trees` `1.015 -> 0.741 ms`（`1.370x`）、`game-grid-astar` `134.733 -> 110.038 ms`（`1.224x`）、`awfy-permute` `17.268 -> 14.131 ms`（`1.222x`）、`awfy-towers` `38.531 -> 32.507 ms`（`1.185x`）、`awfy-cd` `6.011 -> 5.104 ms`（`1.178x`）、`game-host-c-abi` `3.537 -> 3.142 ms`（`1.126x`）、`game-ecs-boids` `57.186 -> 55.498 ms`（`1.030x`）。
- 7 项 `< 1.00x` 待续优化项：`clbg-fannkuch-redux` `222.164 ms`（`0.997x`）、`awfy-havlak` `1164.716 ms`（`0.977x`）、`game-aabb-raycast` `53.664 ms`（`0.959x`）、`awfy-richards` `45.742 ms`（`0.926x`）、`awfy-storage` `2.059 ms`（`0.894x`）、`awfy-deltablue` `4.394 ms`（`0.878x`）、`awfy-sieve` `7.151 ms`（`0.846x`）。

## 6. `V5-P4` 实测结果（Wave 4，`HEAD f1f1ba63258cfd667b529ff60296de85d4d4962b`）

| 指标 | `V5-P3`（`2ac8d0f3`） | `V5-P4`（`f1f1ba63`） | 变化 / 备注 |
| :--- | :--- | :--- | :--- |
| `DISPATCH_TABLE*.run` `.text`（Linux ELF） | `24,673 B`（`182` 项） | **`24,673 B`**（`182` 项） | `+0 B`；低于 `32,768 B` 余量 **`8,095 B`**（全部微内核 `noinline`） |
| 热处理器非冷 `callq` / FMA / AVX（ELF & Win64 PE） | `0` / `0` / `0` | **`0` / `0` / `0`** | `@setFloatMode(.strict)` 全覆盖；出货 `x86-64-v2` 零 AVX/YMM/ZMM、零 FMA |
| `tsfg-vm-norm` GM22 / GM21 / GM23（CPU-0） | `27.251` / `29.902 ms` / — | **`20.207` / `21.839` / `19.976 ms`** | **`-25.8%`** vs P3 `GM22`；`23/23` 校验和一致 |
| `tsfg-vm-fast` GM22 / GM21 / GM23（CPU-0） | `24.839` / `27.255 ms` / — | **`18.746` / `20.249` / `18.506 ms`** | **`-24.5%`** vs P3 `GM22`（纯解释零 `PROT_EXEC`） |
| `tsfg-vm-stencil` GM22 / GM21 / GM23（CPU-0） | `18.131` / `19.710 ms` / — | **`14.355` / `15.456` / `13.673 ms`** | **`-20.8%`** vs P3 `GM22` |
| `game-ecs-boids`（`suites/`, `chk=-1705226659`） | `68.769 / 57.186 / 55.498 ms` | **`4.479 / 4.004 / 3.371 ms`** | **`14.3x–16.5x` 提速**（落入 `2.8–4.5 ms` 目标区间） |
| `clbg-spectral-norm`（`suites/`, `chk=127422287`） | `52.723` / `12.684 ms` | **`1.219 / 1.225 / 1.213 ms`** | **`10.5x–43x` 提速**（校验和逐位一致） |
| `vec3d-trs-skinning`（`chk=1023377803`） | `15.586 / 13.939 / 4.670 ms` | **`15.500 / 13.941 / 4.686 ms`** | 持平（校验和逐位一致） |
| `game-aabb-raycast`（`chk=-2001084677`） | `61.271 / 51.454 / 53.664 ms` | **`60.465 / 51.864 / 53.042 ms`** | 持平（校验和逐位一致） |
| `game-host-c-abi`（`chk=-357437796`） | `3.537` / `3.142 ms` | **`3.956 / 3.710 / 3.042 ms`** | `--stencil` `-3.2%` |
| `100k x 60f ECS SoA`（`s10_harness.exe`，5-run 中位） | `V4` `27.688 ms` | **`5.631 ms`**（`auto`） / `6.307 ms`（`v2`） | **`0.996x`** vs `aotV2 = 5.651 ms`（`1.129x` vs `aotAvx2 = 4.988 ms`）；**`4.92x`** 快于 V4；SHA-256 `1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5` 逐位一致；出货 `x86-64-v2`（`avx=0`）+ 第 1 行次正规数构成硬件下限 |
| `suites-tsfg/` `ScratchSpan`（`spec_sc` / `boids_sc`） | 未加速 | `spec_sc` **`1.221 ms/iter`**（**`42.4x`**，`val=127422287`）；`boids_sc` **`2.836 ms/iter`**（**`7.17x`**，`val=1655428323`） | 预头校验 `sc_epoch = arena.rewind_epoch ^ @intFromPtr(arena)` + `finalizeInst8CrossFnHints` 跳过 `has_tile_program` 被调函数 |
| `ecs-fragmented-sub32`（`2,000` 原型 × `4–24` 实体） | — | `integrate` **`3.76–3.88x`**；`branchingClamp` **`1.0026x / 0.9792x / 0.9707x`**（校验 `1.0026x / 0.9993x`） | 已入库 `tests/bench/native-extra/ecs-fragmented-sub32.zig`（不入 `eng/build-inputs.json`） |
| `runtime` / `tsfgc` Zig 单测 | `1,784/1,784` / `63/63` | **`1,800/1,800`**（`17/17`） / **`63/63`**（`4/4`） | 覆盖 `prescanDivZeroI32`、全指令 SHA-256 匹配、`> 255` 列守卫、过期 `sc_epoch`、单步 `r01-t-fuel` |
| `tests/web/*.test.mjs` / `hardening-and-release-gates` | `24/24` / `6/6` | **`24/24`** / **`6/6`** | 含双工作区 `wasm-repro` 逐字节一致与独立解包 Windows x64 SDK E2E |
| `AOT vs VM` 差分（`run-aot-diff.mjs --jobs 4`） | `200/200` | **`200/200`** | `diff=0, aotErr=0, vmErr=0, skipReject=0`（`238.3s`） |
| `500` 轮 `--gc-stress`（normal + `--stencil`） | — | **`12/12` PASS** | 覆盖 4 基准 + `spec_sc` + `boids_sc`（`awfy-storage` `5,462,034` minor / `17` major） |
| `eng/ecp-gate.mjs`（`5f5b6533..f1f1ba63`） | `passed` | **`passed`** | `issues=[]`, `requiredBoundaries=[]`；`contracts/**`、`compiler/core-ir/**`、`tooling/tsfgc/**` `0` diff |

## 7. `V5-P5` 实测结果（Wave 5，`HEAD e46c19c66d6c7dcf690b508cbc697344bbb8ff8c`）

| 指标 | 结果 | 备注 |
| :--- | :--- | :--- |
| 契约与 Schema | `ECP 2026-0019` (`b5c13049`) + `tsfg.tmeta` `1.5.0` (`e0a8ad4e`) | `TSFGR05B` 字节码格式 `0` 改动；`16` 位小写十六进制 `fnSemanticHash` |
| C-ABI 无装箱入口与元数据表 | `TsfgUnboxedNativeFn` + `TsfgAotFnMetaEntry`（64 位 `48 B` / `wasm32` `40 B`） | 导出符号 `tsfg_aot_fn_meta_table` / `tsfg_aot_fn_meta_count`、`__tsfg_ub_fn_<i>` / `__tsfg_ub_<safeExportName>` |
| `cross-tier-vec-pingpong`（`100,000` 次，CPU-0） | **`bridgeOverheadNs = 8.113 ns`**（`totalCallNs = 18.589 ns`, `directAotFnNs = 10.476 ns`） | 校验器 `p5-verifier` 实测；`tsfgValBoxings=0`, `vecStoreAllocsSteady/Gc/Hybrid=0`, `gcRelocations=2`；`9f6af42a` 自测 `8.432 ns` / `1.0683x` |
| 95%-AOT / 5%-VM 混跑整帧 | `fullAotFrameMs = 98.9399 ms`, `hybrid95_5FrameMs = 105.4149 ms`, **`hybridToAotRatio = 1.0654x`** | `<= 1.15x`；`hybridAotKept=19`, `hybridVmRouted=1`, `hybridUnboxedCount=19` |
| SDK 实机 `--hybrid-lib --hybrid-tmeta` 冒烟 | `tsfg-runtime.exe` / `--stencil` / `tsfgc.exe` 全通过 | `status="ok"`, `i32=60`, `aotKept=2`, `vmRouted=2`, `unboxedCount=1`, `hashMatched=3`, `hashChanged=1` |
| `runtime` / `tooling/tsfgc` Zig 单测 | **`1,852/1,852`**（`17/17`） / **`64/64`**（`4/4`） | 覆盖 `call_direct`/`call_hot` 无装箱直调、`is_native_cell_fn`、`--stencil` 挂载钩子、`inferUniformRetTag` |
| 规范门禁（`e46c19c6`） | `contract-compatibility-cli` **`14/14`**, `protocols-and-rf01` **`6/6`**, `tests/web/*.test.mjs` **`24/24`**, `hardening-and-release-gates` **`6/6`**, `workspace-policy-cli` **`38/39`**（`1` skip） | `hardening-and-release-gates` 初跑 `5/6`（仅残留 `runtime/.zig-cache` 与 `tooling/tsfgc/.zig-cache`），清理后 SPDX 重跑 `1/1` PASS |
| `eng/ecp-gate.mjs` | 窗口 1（`6dd9c593..b5c13049`）& 窗口 2（`b5c13049..e46c19c6`）均 **`passed`** | `issues=[]`，`proposal.status="accepted"`，`proposalChanges=[]` |
| 规范产物与 SDK 打包 | `mlir-sdk/bin`、`core-ir-unified/bin`、`runtime`、`runtime-release-fast`、`runtime-linux-x64-fast`、`tsfgc` 全部 **`HASH_MISMATCH=0`** | `tsfg-sdk-windows-x64`（`74` 文件 / `109,730,745 B`，`sdkDigest: sha256:fbede49070717e48fdcd7212e9e61d96218ab100391d97fcbcce496d1dbf9c61`）；`tsfg-aot-toolchain-windows-x64`（`3,198` 文件 / `463,844,017 B`）；`tsfg-core-ir.exe` `A1E5F24D...74D40` / `tsfg_core_ir.dll` `A11A65DB...8AABF` |

## 8. Wave 6 最终收口验收（`HEAD 1fb994797a1f7bfb6cafd2938e7af90c471393fb`）

- **二进制反汇编审计**：Linux ELF `runtime-linux-x64-fast/bin/tsfg-vm` `182` 项 / **`25,361 B <= 32,768 B`**（余量 `7,407 B`）、`0 callq`、`0 vfmadd*`、`0 AVX`、`54` 双间接尾跳；Windows PE `runtime-release-fast/tsfg-vm.exe` `0 vfmadd*`、`0 AVX`；Round 11 `docs/benchmarks.md` 区块保持 `9,798 B` / SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`。
- **全量回归与守门**：`runtime` `1,867/1,867`（`17/17`）、`tooling/tsfgc` `64/64`（`4/4`）、Go `SKIP (no Go)`、`tests/r00` `52/53`（`1` skip）、`tests/abi` `8/8`、`tests/web` `24/24`、`hardening-and-release-gates` `6/6`、`linux-cross-build` `3/3`、`arm64-platforms` `1/7`（`6` Windows skip）、`run-aot-diff` `200/200`、`500`-round `--gc-stress` `26/26` + live `--hybrid-lib` `hot-dll` E2E（`2,000` minor GCs / `3,000` relocations）；`eng/ecp-gate.mjs`（`619fe054..b5c13049` 与 `b5c13049..1fb99479`）均 `passed`。
- **三项守门微基准（CPU-0）**：#1 `nan-escape-bitcast` PASS；#2 `ecs-fragmented-sub32` `integrate 3.7907x`（`parity=true`）、`branchingClamp 0.9859x`（`parity=true`）；#3 `cross-tier-vec-pingpong` **`bridgeOverheadNs = 8.140 ns`**（`0` boxings / `0/0/0` `vec_store` allocs）、`95%/5%` 混跑整帧 **`1.1119x <= 1.15x`**。
- **独占 CPU-0 最终基准矩阵（`allChecksumsMatch=true`）**：
  - `suites-tsfg` GeoMeans：`tsfg-vm-norm` `GM21 16.415 / GM22 15.313 / GM23 15.324 ms`；`tsfg-vm-fast` **`15.165 / 14.140 / 14.137 ms`**（`-23.7%` vs `V4-Zig0171`，`1.179x` 快于 `luajit-interp` `17.884 ms`）；`tsfg-vm-stencil` **`14.668 / 13.604 / 12.985 ms`**（`1.219x` 快于 `luajit-interp`）；`tsfg-aot-v2` `1.555 / 1.450 / 1.465 ms`；`tsfg-aot-avx2` `0.819 / 0.743 / 0.771 ms`。
  - `suites`（JS-compat）GeoMeans：`tsfg-vm-norm` `21.713 / 20.089 / 19.864 ms`；`tsfg-vm-fast` `20.084 / 18.577 / 18.355 ms`；`tsfg-vm-stencil` `15.411 / 14.318 / 13.638 ms`。
  - `100k x 60f ECS SoA`（5-run 中位，SHA-256 `1d87e2c9...24b5`）：`hostAvx2ZeroFma` **`5.855 ms`**（`4.73x` 快于 V4）、`shippingX86_64V2` **`6.590 ms`**（`1.1572x` vs `aotV2`）。
  - `clbg-fannkuch-redux`（`suites-tsfg`）：`--stencil` **`111.020 ms`**（较修复前 `2,351.2 ms` 提速 **`21.2x`**，`1.83x` 快于 `luajit-interp`）；`game-ecs-boids` `3.484 / 3.204 / 3.493 ms`；`clbg-spectral-norm` `1.196 / 1.207 / 1.207 ms`；`vec3d-trs-skinning` `15.569 / 14.054 / 4.668 ms`；残余跟进项：`suites-tsfg/awfy-sieve` `--stencil` `40.591 ms` vs `vm-fast` `3.032 ms`。
- **规范产物与 SDK**：`runtime`、`runtime-release-fast`、`runtime-linux-x64-fast`、`tsfgc` 全部 `HASH_MISMATCH=0`；SDK `<TSFG_BUILD_ROOT>/sdk/tsfg-sdk-windows-x64`（`74` 文件 / `109,763,313 B`，`sdkDigest: sha256:bf3c21ab12c4853b3ed1ec6df02b4bd0b0845b27eb516981e47deac664c447a3`），AOT 工具链 `3,198` 文件 / `463,844,017 B`。

## 9. Post-Archival Review & Fixes（归档后复审与修复，HEAD `c670c606`）

- **合并提交映射（`tcfg` / 本地 `dev`）**：
  - `40821c83`（`fix/rf-vm-stencil`，合并提交 `7049ad65`）：`stencil-arm64.zig`（`MAP_JIT` APRR、`StencilCache`、`emitFunctionArm64`、`Op.fuel` `-1` 扣费、`phys_ops`、slab 重试）与 `stencil-x64.zig` `array_new` `bcache` 修复。
  - `e93beab3`（`fix/rf-tile-simd`，合并提交 `88680cb7`）：`dispatch-tile-simd.zig` 与 `dispatch-fast.zig` 递归依赖、`col_count` UB 与 preheader 钩子修复。
  - `338aa256`（`fix/rf-hybrid-coreir`，合并提交 `bb13e8de`）：无装箱跨层参数/arity 守卫、名称优先 `.tmeta` 匹配、`call_vtable` CHA 哈希与 `loadAndBindHybridCliSession` 统一接线（含前期 `78c0c9d7b`）。
  - `c670c606`（`refactor(vm): reuse VecStore.loadSlots/storeSlots in VmRegFile`）：为 `VecStore.{loadSlots,storeSlots}` 新增 `canonF32` 并复用至 `VmRegFile.{unpackVecStoreToSlots,storeVecSlotsToStore}`（`.vec3f` lane-3 归零）。`VecStore.reclaimPinned` 保持不接入 `GenGc`/帧析构，因单调 `VecStore` ID 可存留于全局、堆对象、闭包环境、协程与宿主返回值中，未实现全量存活句柄追踪前不可安全回收。
- **`c670c606` 门禁与产物校验**：
  - **二进制反汇编审计**：Linux ELF `runtime-linux-x64-fast/tsfg-vm` `182` 项 / **`25,193 B <= 32,768 B`**（余量 `7,575 B`）、`callq=0`、`hotFma=0`、`hotAvx=0`、`dualJmp=54`、`fullFma=0`、`fullYmmZmm=0`、`fullVexFp=0`；Win64 PE `runtime-release-fast/tsfg-vm.exe` `fma=0`、`ymmZmm=0`、`vexFp=0`。
  - **SDK 与核心产物（`HASH_MISMATCH=0`）**：`tsfg-sdk-windows-x64.zip`（`74` 文件 / `110,336,505 B`，`sdkDigest: sha256:3d11a35ac234db8efc3bb93e5b15872ca48d46f9132ed715099d53cf0b4196d3`，SHA-256 `db0665f66d1420cb3fbf61b574d7328b483b62cf4f59a0e9c6aa28e180626595`）；`tsfg-aot-toolchain-windows-x64.zip`（`3,198` 文件 / `463,844,017 B`，SHA-256 `498730aa1b9b7e9e32c36cf77bce396f2ecee9d37e5a3caa6011c54a7ce54ed9`）。
  - **单测与回归**：`runtime` **`1,986/1,986`**（`17/17` 步骤，`0` fail、`0` leaks）、`tooling/tsfgc` **`64/64`**（`4/4` 步骤）、`aarch64-{linux-gnu,macos-none}` `-Dlib-only=true --release=fast` exit `0`、`contract-compatibility-cli` **`14/14`**（独立空闲复跑，`826.9 s`）、`tests/abi` **`15/15`**、`tests/web` **`24/24`**、`hardening-and-release-gates` **`6/6`**、`linux-cross-build` **`3/3`**、`arm64-platforms` **`1/7`**（`6` Windows skip，`0` fail）、`run-aot-diff` **`199/200`**（唯一差异 `type-09` `Box<i32>` 数值 `i32=7` 一致，源于既有 AOT post-SROA 内联燃料差异：`dev-hotreload` `fuelConsumed=3, gcAllocDelta=1, postSroaInlinedCalls=0` vs `release*` `fuelConsumed=2, gcAllocDelta=0, postSroaInlinedCalls=3`）、`500`-round `--gc-stress` **`5/5` `--stencil` + `5/5` pure**、实机 `--hybrid-lib` E2E **`PASS [1]-[6]`**（`gcMinor=4, gcRelocated=122, VM==hybrid (2582)`）、`eng/ecp-gate.mjs`（`619fe054..b5c13049` 与 `b5c13049..c670c606`）均 `passed`（`issues=[]`）。
- **独占 CPU-0 刷新基准（`allChecksumsMatch=true`，`vecStoreAllocsTotal=0/0/0`）**：
  - `suites-tsfg`：`tsfg-vm-stencil` **`GM21 10.178 / GM22 9.577 / GM23 9.283 ms`**（`awfyMicro 8.181, awfyMacro 20.961, clbg 4.610, game4 12.215, game5 9.011`）；`tsfg-vm-fast` `15.178 / 14.144 / 14.138 ms`；`tsfg-vm-norm` `16.483 / 15.372 / 15.373 ms`。
  - `suites`（JS-compat）：`tsfg-vm-stencil` **`GM21 14.482 / GM22 13.495 / GM23 12.887 ms`**；`tsfg-vm-fast` `20.221 / 18.689 / 18.457 ms`；`tsfg-vm-norm` `21.873 / 20.219 / 19.982 ms`。
  - 关键 `--stencil` 负载（`suites-tsfg`）：`awfy-sieve` **`1.275 ms`**、`awfy-nbody` **`151.544 ms`**、`awfy-bounce` **`1.370 ms`**、`awfy-queens` **`2.457 ms`**、`game-aabb-raycast` **`13.154 ms`**、`game-packet-codec` **`7.798 ms`**、`clbg-fannkuch-redux` **`111.087 ms`**、`clbg-spectral-norm` **`1.199 ms`**、`vec3d-trs-skinning` **`4.669 ms`**。
  - `100k x 60f ECS SoA`（5-run 中位，SHA-256 `1d87e2c9...24b5`）：`auto` `vmVcol 5.716 / aotV2 6.127 / aotAvx2 4.038 ms`；`v2` `vmVcol 6.507 / aotV2 6.752 / aotAvx2 4.451 ms`。
  - `ecs-fragmented-sub32`：`integrate` **`3.8531x`**（`4.621 / 17.806 ms`，`parity=true`）；`branchingClamp` **`1.0054x`**（`75.504 / 75.913 ms`，`parity=true`）。
  - `cross-tier-vec-pingpong`：`totalCallNs=25.433`、`directAotFnNs=10.449`、`bridgeOverheadNs=14.984`、`tsfgValBoxings=0`、`vecStoreAllocs=0/0/0`、`gcRelocations=2`；`95%/5%` 混跑整帧 `106.2769 ms` vs `102.7573 ms`（**`1.0343x <= 1.15x`**）。
