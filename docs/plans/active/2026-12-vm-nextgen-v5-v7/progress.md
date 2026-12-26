<!-- SPDX-License-Identifier: MIT -->

# Progress — `2026-12-vm-nextgen-v5-v7`

- **当前状态**：**Phase 1 已合入本地 `dev` 并通过全量门禁**（等待启动 **Phase 2** — `vregs[]` 16B 第三向量平面与 `FASTCALL`）。
- **实施方案入口**：[plan.md](plan.md)
- **前置归档专项**：[`2026-12-zig-0-17-1-upgrade`](../../archive/2026-12-zig-0-17-1-upgrade/progress.md)（Phase 0 已完成，`ECP 2026-0018` / `ADR-0029`）
- **跨仓提交映射（`tcfg` / 本地 `dev`）**：
  - 实施基线（`V4-Zig0171`）：`619fe054f7db531cfa8941030979632deb949494`
  - Phase 1 初次集成（cherry-pick 自 `e1270af1`）：`80a4138ce33eb72235fcd21f19dcb3df1901f7e7`
  - Phase 1 终态修复（热路径回收 + 分臂防 `cmov` + `<= 22 KiB`）：`4ce142e09a15065743c4b119abe860e3d88e933c`
  - Phase 1 远端 push 状态：仅本地 `dev` 提交（沿用 Phase 0 记录的远端邮箱校验 HTTP 403 限制，未 push `origin/dev`）
  - Phase 2–6 实现提交：待推进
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
| **Phase 0**（已归档） | [phase-0-zig-0-17-1-upgrade.md](../../archive/2026-12-zig-0-17-1-upgrade/phases/phase-0-zig-0-17-1-upgrade.md) | Done & Archived | `372187ca` / `5c3c13a9` | Zig `0.17.1`、L1i `30,613 B`、`V4-Zig0171` 冻结 |
| **Phase 1** | [phase-1-preserve-none-l1i.md](phases/phase-1-preserve-none-l1i.md) | Done (local `dev`) | `80a4138c` + `4ce142e0` | `180` 项 / **`22,377 B`**（`<= 22,528 B`），`0 callq`，`31` 双臂 `jmpq`；`vm-norm` **`18.470 ms`**（`-11.44%`），`vm-fast` **`18.347 ms`**（`-0.96%`），`--stencil` **`16.116 ms`**（`+0.50%`）；`1,658/1,658`、`200/200`、`500/500` `--gc-stress` |
| **Phase 2** | [phase-2-vreg-plane-fastcall.md](phases/phase-2-vreg-plane-fastcall.md) | Pending | — | `vregs[]` 16B 第三平面；热路径 `vec_store` 分配 `0`；`vec3d-trs-skinning` `9–12 / 4.5–6.0 ms` |
| **Phase 3** | [phase-3-stencil-2-x64-arm64.md](phases/phase-3-stencil-2-x64-arm64.md) | Pending | — | 拆出 `stencil-x64.zig`；`22/22` 覆盖；编译 `< 1.5 ms`；`--stencil` GM22 `<= 3.2 ms`；Phase 3B ARM64 NEON |
| **Phase 4** | [phase-4-tile-simd-64row.md](phases/phase-4-tile-simd-64row.md) | Pending | — | 零 `PROT_EXEC` 64-Row 瓦片核；100k ECS `<= 5.2 ms`；`game-ecs-boids` `2.8–4.5 ms`；`< 32` 熔断 |
| **Phase 5** | [phase-5-hybrid-aot-unboxed-bridge.md](phases/phase-5-hybrid-aot-unboxed-bridge.md) | Pending | — | `.tmeta` `fnSemanticHash`（契约 ECP）；`__tsfg_ub_*` `~2 ns` 往返；整帧 `0.78–1.05 ms` |
| **Phase 6**（可选） | [phase-6-accumulators-and-signoff.md](phases/phase-6-accumulators-and-signoff.md) | Pending | — | `r0`/`fp0` 累加器 + `256-bit FusionMask`；纯解释 GM22 `5.8–7.5 ms`；三项守门微基准收口归档 |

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

## 4. 下一会话接力入口

1. 按顺序读取 `docs/plans/active/2026-12-vm-nextgen-v5-v7/plan.md`、`progress.md` 与 `phases/phase-2-vreg-plane-fastcall.md`。
2. 基于当前 `DISPATCH_TABLE*.run = 22,377 B`（余量 `10,391 B` 直至 `32,768 B`）与 `x86_64_preserve_none` 寄存器布局（`%r12..%r15, %rdi`），启动 **Phase 2**。
3. 待远端 Git 邮箱验证恢复后，由人工或后续会话同步本地 `dev` 提交（`80a4138c`、`4ce142e0` 及本进度提交）至 `origin/dev`。
