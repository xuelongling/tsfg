<!-- SPDX-License-Identifier: MIT -->

# tsfg Vibecoding Plans & Progress Hub

本目录是 tsfg 多仓工作区（`tcfg`、`typescript`、`.agents`）所有工程专项方案、分阶段执行单与实时进度的唯一 Git 版本化真源。

依据 [ADR-0001](../adr/0001-single-first-party-repository.md)，`tcfg` 是唯一自研主产品仓，且 `docs/**` 已被 `tests/r00/build-entry-native-identity.mjs` 排除出 `Build Input Set`，同时 `eng/build-windows-sdk.mjs` 仅打包 `docs/sdk/*`。因此在本目录维护方案与进度具有零重编开销、零 SDK 发版泄漏，并享有完整 Git 历史与远端备份。

## 目录结构

```text
docs/plans/
├── README.md                              # 本总台账与 Vibecoding 协作规约
├── active/                                # 进行中的工程专项
│   ├── README.md
│   └── <yyyy-mm-slug>/
│       ├── plan.md                        # 锁定的总体方案、边界、指标与门禁要求
│       ├── progress.md                    # 实时跨仓进度看板、commit OID、指标对比与接力入口
│       └── phases/
│           └── phase-<n>-<slug>.md        # 分阶段执行单、改动清单与验收证据
└── archive/                               # 已完结专项归档（由 active/ 经 git mv 迁入）
    ├── README.md
    └── <yyyy-mm-slug>/
```

## 活跃专项（Active）

| 专项 | 周期 | 当前阶段 | 入口 |
| :--- | :--- | :--- | :--- |
| tsfg `v1.0.0` 生产化收口与零拷贝 FFI（P2 + P3） | 2026-12 | Linux x64 全量验收与 Review & Fix 已同步 `origin/dev`（待异构补验归档） | [plan.md](active/2026-12-v1-p2-p3-roadmap/plan.md) / [progress.md](active/2026-12-v1-p2-p3-roadmap/progress.md) |

## 已归档专项（Archive）

| 专项 | 归档日期 | 最终状态 | 入口 |
| :--- | :--- | :--- | :--- |
| 代码质量与 Vibecoding 文档治理 | 2026-12-09 | Phase 0–4 全量验收通过 | [plan.md](archive/2026-12-codebase-governance/plan.md) / [progress.md](archive/2026-12-codebase-governance/progress.md) |
| Jai 工程特性吸收与安全增强（S1–S5） | 2026-12-09 | Phase 0–3 / S1–S5 全量验收通过 | [plan.md](archive/2026-12-jai-enhancements/plan.md) / [progress.md](archive/2026-12-jai-enhancements/progress.md) |
| tsfg 全栈产品演进与认证收口（E1–E10） | 2026-12-10 | Phase 0–4 / E1–E10 全量验收通过 | [plan.md](archive/2026-12-full-product-evolution/plan.md) / [progress.md](archive/2026-12-full-product-evolution/progress.md) |
| 原生增量前端、C-ABI 合流与 Zig 主控 CLI（N1–N8，阶段 A+B） | 2026-12-10 | Phase 0–3 / N1–N8 全量验收通过（零 Node SDK 切流与 `ADR-0023`） | [plan.md](archive/2026-12-zig-cli-frontend-convergence/plan.md) / [progress.md](archive/2026-12-zig-cli-frontend-convergence/progress.md) |
| tsfg 宿主嵌入、FFI 与打包工程收口（`v1.0.0-rc.2` / `#1`–`#10`） | 2026-12-10 | Phase 1 `#1`–`#10` + 零 Node Windows x64 SDK 全量 4/4 解包验收通过并打标 `v1.0.0-rc.2` | [plan.md](archive/2026-12-host-embedding-rc2/plan.md) / [progress.md](archive/2026-12-host-embedding-rc2/progress.md) |
| tsfg 宿主嵌入 P0 + P1 能力内化（`v1.0.0-rc.3`） | 2026-12-10 | 统一加载/自动初始化/`user_data`/`ScratchByteWriter`/`tsfgc bindgen` 全量验收通过并打标 `v1.0.0-rc.3` | [plan.md](archive/2026-12-host-embedding-rc3/plan.md) / [progress.md](archive/2026-12-host-embedding-rc3/progress.md) |
| 宿主解耦、批次热重载、`.tpak` 线上热更与解释器 PGO / 混合执行（`ECP 2026-0013` + `ECP 2026-0014`） | 2026-12-14 | Phase 0–6 / `S1`–`S12` + 12 契约族 + `ADR-0024`/`ADR-0025` + Linux x64 拆分 SDK 审计全量验收通过 | [plan.md](archive/2026-12-live-patching-and-mixed-tier-vm/plan.md) / [progress.md](archive/2026-12-live-patching-and-mixed-tier-vm/progress.md) |
| tsfg ARM64 多平台扩展（Tier 1 `linux-aarch64-gnu` + Tier 2 `macos-arm64` / `android-arm64` / `ios-arm64` + `ios-arm64-sim`，`ECP 2026-0016` / `ADR-0027`） | 2026-12-16 | Phase 1 契约 `1.3.0` + 9 目标运行时矩阵 + `v1.0.0-rc.7` 预发布（11/11 资产）+ `in-dreaming/dong` 全量与 `qemu-aarch64` 实机仿真验收通过 | [plan.md](archive/2026-12-arm64-linux-macos-mobile/plan.md) / [progress.md](archive/2026-12-arm64-linux-macos-mobile/progress.md) |
| tsfg 解释器/运行时性能攻坚与跨语言双基线 Benchmark（`P1`–`P9` + `B10`） | 2026-12-16 | Phase 0–4 全量验收通过：22 负载 × 16 目标 0 Checksum 偏差；VM 总 GeoMean `2.44x`（Game `4.09x`，10/22 超越 QuickJS），AOT 总 GeoMean `7.21x`（分配型 `199x–1,463x`） | [plan.md](archive/2026-12-vm-perf-and-cross-bench/plan.md) / [progress.md](archive/2026-12-vm-perf-and-cross-bench/progress.md) |
| `tsfg-vm` 解释执行引擎深度优化与超越 LuaJIT `-joff`（Wave V1–V4 + opt-in Tier-0.5 `--stencil`） | 2026-12-25 | Wave V1–V4 全量验收通过：纯解释 `GM22` `27.441 -> 18.017 ms` (`1.523x`)，opt-in `--stencil` `GM21` `16.595 ms` 反超 `LuaJIT 2.1 -joff` (`18.007 ms`) **`1.085x`**（`GM22` `15.501 ms` / `1.770x`）；`opt-goals 80 -> 0`；L1i `30,224 B <= 32 KiB` | [plan.md](archive/2026-12-vm-surpass-luajit-interp/plan.md) / [progress.md](archive/2026-12-vm-surpass-luajit-interp/progress.md) |
| tsfg P0–P1 核心特性演进与帧驱动无栈协程（ECS v3、值平面闭环、回滚数学与隔离舱，`ECP 2026-0017` / `ADR-0028`） | 2026-12-26 | Wave 0–4 全量验收通过：`tmeta 1.4.0` / `hir 0.15.0` / `abi 1.4.0`（`r05-bytecode 3.1.0` 零新操作码）；`runtime` `1,615/1,615`、`tsfgc` `60/60`、391 探针 `PASS 193 / WRONG 0 / BUG 0 / GAP 0`、`AOT vs VM 200/200`、18/18 隔离舱导出、L1i `30,587 B <= 32 KiB` | [plan.md](archive/2026-12-p0-p1-coroutines-ecs-v3/plan.md) / [progress.md](archive/2026-12-p0-p1-coroutines-ecs-v3/progress.md) |
| Zig `0.16.0 -> 0.17.1` 运行时与 CLI 工具链升级（Phase 0，`ECP 2026-0018` / `ADR-0029`） | 2026-12-26 | 全量验收通过：`runtime` `1,651/1,651`、`tsfgc` `62/62`、Web/Wasm32 `24/24`（含 `3/3` 复现）、R00 `67/67`、加固/原生复现 `6/6`、`AOT vs VM 200/200`、`391` 探针零缺口、L1i `30,613 B <= 32 KiB`、性能抽检零退化 `> 5%` | [plan.md](archive/2026-12-zig-0-17-1-upgrade/plan.md) / [progress.md](archive/2026-12-zig-0-17-1-upgrade/progress.md) |
| `tsfg-vm` 下一代性能优化专项（V5–V7 / Phases 1–6，`ECP 2026-0019` / `ADR-0030`） | 2026-12-27 | 全量验收通过并归档（`1fb99479`；Phase 6 `r0/fp0` 原型 `+2.22%` 丢弃）：`182` 项 / `25,361 B`、`0 callq`、`0 FMA`、`0 AVX`、`54 dual_jmp`；`suites-tsfg GM21 15.165 / 14.668 ms`（快于 `luajit-interp` `17.884 ms`）、`100k ECS` `5.855 ms`、`bridgeOverheadNs 8.140 ns`（`95%/5%` `1.1119x`）；`runtime` `1,867/1,867`、`tsfgc` `64/64`、`200/200`、`6/6` | [plan.md](archive/2026-12-vm-nextgen-v5-v7/plan.md) / [progress.md](archive/2026-12-vm-nextgen-v5-v7/progress.md) |
| `tsfg-vm` daScript 级性能追平专项（Wave V8–V10，纯 `.tbc`） | 2026-12-28 | 全量验收通过并归档（`c329c473`；`2c984610` + `1e5e6b0e` + `c329c473`）：`suites-tsfg` `vm-stencil GM22 2.143 ms`（`GM21 2.160 ms`，超越 `v8-jit 2.608` 与 `luajit-jit 3.157`）、`vm-fast GM22 5.054 ms`、`suites GM22 4.863 ms`、`100k ECS auto 5.693 ms`、热 `compile_ns 1.476 / 0.351 ms`、`DISPATCH_TABLE 182 / 25,734 B / 0 callq / 54 dualJmp`、`22/22` 4 模逐指令精确对齐、`run-aot-diff 200/200`、`runtime 2,288/2,288`（`1e5e6b0e`: `2,326/2,326`）、`tsfgc 64/64`、`tests/web 24/24`、`tests/abi 15/15`、`hardening 6/6`、`ecp-gate passed` | [plan.md](archive/2026-12-vm-dascript-parity/plan.md) / [progress.md](archive/2026-12-vm-dascript-parity/progress.md) |
| tsfg v1.x 生产力、跨端 GPU Compute v3、ECS v4 与 IDE 生态演进（P4，`D1`–`D6`，`ECP 2026-0020` / `ADR-0031`） | 2026-12-28 | Wave P4-0..P4-5 全量验收通过并归档：`TSFGR05B 3.1.0` 零新操作码（`0..195`）、`.tmeta 1.6.0`（`dodLayouts`/`gpuKernels`/`accumulateQueries`）；`runtime 2,439/2,439`、`tsfgc 77/77`、`ts` Go `11/11`、`run-aot-diff 200/200`、`p4-1 4/4`、`p4-2 3/3`、`p4-3 3/3`、`p4-4a 5/5`、`p4-4b 3/3`、`p4-4c 5/5`、`hardening 6/6`、`linux-cross-build 3/3`、`tests/web 24/24`、拆分 SDK `82`/`84` 文件 `17.92 MB`、`tsfgc audit` `0` 违规、`fma=0/avx=0`、`DISPATCH_TABLE 182 / 27,280 B / max 1,536 B / 0 callq` | [plan.md](archive/2026-12-p4-productivity-gpu-ecosystem/plan.md) / [progress.md](archive/2026-12-p4-productivity-gpu-ecosystem/progress.md) |

完整归档索引见 [archive/README.md](archive/README.md)。

## Vibecoding 跨会话协作规约

1. **启动立项**：任何多步骤或跨仓工程专项开工前，在 `docs/plans/active/<yyyy-mm-slug>/` 建立 `plan.md`、`progress.md` 与 `phases/phase-*.md` 并提交入 Git。
2. **过程同步**：每完成一个阶段或独立交付单元，立即更新对应 `progress.md` 与 `phases/phase-*.md`，如实记录实际修改范围、`tcfg` / `typescript` / `.agents` commit OID、关键指标变化、验证命令与结果，以及下一会话的精确接力点。
3. **会话恢复**：新开 AI 会话按 `docs/plans/README.md` → `active/<effort>/progress.md` → 当前 `phases/phase-*.md` 顺序读取，即可直接衔接上下文。
4. **完结归档**：专项全部验收通过后，先同步校准架构文档与子系统 `README.md` 代码地图，再使用 `git mv` 将专项目录迁至 `docs/plans/archive/<yyyy-mm-slug>/` 并更新本索引表与 `archive/README.md`。
5. **`.scratch/` 边界**：未受 Git 管理的工作区 `.scratch/` 目录仅用于一次性临时草稿、复现脚本、临时构建日志与崩溃转储；正式方案、阶段计划与进度台账一律不放 `.scratch/`。
6. **仓库策略要求**：本目录下全部文件遵守 `eng/workspace-policy.json`：无 BOM UTF-8、LF (`\n`) 换行、首行 `<!-- SPDX-License-Identifier: MIT -->`、ASCII 小写 kebab-case 路径（`README.md` 除外），且不写入本机绝对路径或机密信息。
