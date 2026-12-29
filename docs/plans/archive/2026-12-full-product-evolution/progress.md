<!-- SPDX-License-Identifier: MIT -->

# tsfg 全栈产品演进与认证收口（E1–E10）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/full-product-evolution.md](../../../spec/full-product-evolution.md)
状态：**archived — Phase 0–4（E1–E10）全量验收通过、双仓已推送 `origin/dev` 并归档**
最后更新：2026-12-10

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Vibecoding 立项与全栈规格锁定 | `integrator` | done | `tcfg` (`dev`) | `d48580824a` | 已推送 `origin/dev`；`tsc --noEmit` 0 err、R00 策略/ECP/拓扑 72/72 pass、SPDX 228 文件审计全绿 |
| Phase 1 / `E1-FE + E2-FE`：前端 `ScratchSpan`、`Vec2f..Mat4f` 与 `ByteCodec` | `ts-frontend` | done | `typescript` (`dev`) | `f60b11ac61` | 已推送 `origin/dev` 并重编主干 `tsfg-frontend.exe`；`go vet` 与 `go test -count=1` 全包通过，DAG 无环、最大 `.go` 1,457 LOC |
| Phase 1 / `E1-TCFG + E2-TCFG`：值平面暂存区、SIMD 数学与二进制编解码双后端 | `e1-e2-value` | done | `tcfg` (`feat/e1-e2-value-plane` → `dev`) | `575aec16dd` | 已合入推送 `origin/dev` 并重编主干 `tsfg-core-ir.exe` 与 Zig 运行时；`zig build test` 129/129、`tsc --noEmit`、E1–E7 跨切片 38/38（含前奏对账 3/3、10,000 次 0 GC 增量）全绿，工作树已回收 |
| Phase 1 / `E3`：AOT `noalias`、严格循环向量化与 `AVX2` 多版本分派 | `e3-aot-simd` | done | `tcfg` (`feat/e3-aot-simd` → `dev`) | `a45f9e481f` | 已合入推送 `origin/dev` 并重编主干 `tsfg-core-ir.exe` 与 Zig 运行时；`zig build test` 107/107、`tsc --noEmit`、aot/diff/ecs/core-ir 40/40 全绿，工作树已回收 |
| Phase 1 / `E4`：Zig VM 加载期预解码、超级指令融合与 `tsfgc bench` | `e4-vm-bench` | done | `tcfg` (`feat/e4-vm-bench` → `dev`) | `155f6b080d` | 已合入并推送 `origin/dev` 并重编主干 Zig 运行时；`zig build test` 101/101、`tsc --noEmit`、R00 15/15、E4/diff 13/13 全绿，工作树已回收 |
| Phase 2 / `E5-FE + E6-FE`：前端 ECS 查询过滤/`CommandBuffer` 与 GPU v2 | `ts-frontend` | done | `typescript` (`dev`) | `ed7bf049a4` | 已推送 `origin/dev` 并重编主干 `tsfg-frontend.exe`；`go vet` 与 `go test -count=1` 全包通过，DAG 无环、最大 `.go` 1,457 LOC |
| Phase 2 / `E5-TCFG`：ECS 脏版本过滤与多线程确定性 `CommandBuffer` | `e5-ecs-v2` | done | `tcfg` (`feat/e5-ecs-v2` → `dev`) | `eac01583b5` | 已合入推送 `origin/dev` 并重编主干 `tsfg-core-ir.exe` 与 Zig 运行时；`zig build test` 121/121、`tsc --noEmit`、ecs/hot-reload/core-ir 55/55 全绿，工作树已回收 |
| Phase 2 / `E6-TCFG`：SPIR-V 3D/Shared/Atomics 与 ECS↔Vulkan 批量桥接 | `e6-gpu-v2` | done | `tcfg` (`feat/e6-gpu-v2` → `dev`) | `8c55378f74` | 已合入推送 `origin/dev` 并重编主干 `tsfg-core-ir.exe` 与 Zig 运行时；`zig build test` 125/125、`tsc --noEmit`、`tests/gpu` 9/9 全绿，工作树已回收 |
| Phase 3 / `E7`：`tsfgc init / trace` 与 VS Code 扩展完整产品化 | `e7-dx-vscode` | done | `tcfg` (`feat/e7-dx-vscode` → `dev`) | `6171ea986f` | 已合入推送 `origin/dev` 并重编主干 Zig 运行时；`zig build test` 112/112、`tsc --noEmit`、devtools 23/23 全绿，工作树已回收 |
| Phase 3 / `E8`：10 万实体实战仿真标杆工程 `flagship-swarm-sim` | `e8-flagship` | done | `tcfg` (`feat/e8-flagship` → `dev`) | `2ec3e77915` | 已合入推送 `origin/dev`；`tsc --noEmit` 与 `tests/acceptance/flagship-swarm-sim.test.mjs` 4/4（10 万实体 60 帧 0 GC、1T===4T、VM===v2===avx2+GPU、热更+热调）全绿，工作树已回收 |
| Phase 4 / `E9`：PowerShell 门禁兼容与对抗性 Fuzz / 长稳压力套件 | `e9-fuzz-r13` / `e9-fuzz-w2` | done | `tcfg` (`feat/e9-fuzz-r13` + `feat/e9-fuzz-wave2` → `dev`) | `d7a85adcd8` / `af0f2337ff` | Wave 1 + Wave 2 全部合入推送 `origin/dev`；`tsc --noEmit`、`windows-check` 3/3（`0 skip`）、`r13-adversarial-fuzz` + `diff-platform` 9/9（含 E1–E3 4 路差分、270 轮含 160..171 `.tbc` 变异与 E5 `CommandBuffer` 长稳压测）全绿，工作树已回收 |
| Phase 4 / `E10`：双平台 SDK 对齐、二进制 ISA/闭包审计、文档与归档 | `integrator` / `ts-frontend` / `e10-docs` / `e10-release-audit` | done | `typescript` (`b2026b0044`) + `tcfg` (`742b619dd7` / `efb4a6e64f`) | `b2026b0044` / `742b619dd7` / `efb4a6e64f` | 全量 DoD 终验通过：`go test` 全绿、`zig build test` 129/129、`verify` 400 pass / 0 fail（`windows-check` 3/3 `0 skip`）、`test:product` 202/202、`aot-diff-all` 310 MATCH / 0 DIFF、`bench --json` allEquivalent、`sdk:windows` 3,430 文件 + `sdk:linux` 228 文件（`<= GLIBC_2.28`、0 VEX/EVEX/AVX/FMA），已归档 |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。每次新建或回收工作树时同步更新本表。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | 主检出 | `dev` | `integrator` | Phase 0–4 全量集成与归档 | `efb4a6e64f` | active（主检出保留） | 常驻 `dev` 集成检出，不移除（全部专项工作树已清空） |
| `typescript` | 主检出 | `dev` | `ts-frontend` | 前端切片与 E10 文档收口 | `b2026b0044` | done（主检出保留） | 常驻 `dev` 主检出，全部前端切片与 `README.md` 已推送 `origin/dev` |
| `tcfg` | `<worktrees-root>/e10-release-audit` | `feat/e10-release-audit` | `e10-release-audit` | `E10-AUDIT` | `7632ffcb14` | removed（已合并 `efb4a6e64f`） | 已完成 `git worktree remove` 并删除 `feat/e10-release-audit` |
| `tcfg` | `<worktrees-root>/e10-docs` | `feat/e10-docs` | `e10-docs` | `E10-DOCS` | `7632ffcb14` | removed（已合并 `742b619dd7`） | 已完成 `git worktree remove` 并删除 `feat/e10-docs` |
| `tcfg` | `<worktrees-root>/e9-fuzz-w2` | `feat/e9-fuzz-wave2` | `e9-fuzz-w2` | `E9-Wave2` | `0dc4794b60` | removed（已合并 `af0f2337ff`） | 已完成 `git worktree remove` 并删除 `feat/e9-fuzz-wave2` |
| `tcfg` | `<worktrees-root>/e8-flagship` | `feat/e8-flagship` | `e8-flagship` | `E8` | `0dc4794b60` | removed（已合并 `2ec3e77915`） | 已完成 `git worktree remove` 并删除 `feat/e8-flagship` |
| `tcfg` | `<worktrees-root>/e1-e2-value` | `feat/e1-e2-value-plane` | `e1-e2-value` | `E1-TCFG + E2-TCFG` | `d051bdbe0a` | removed（已合并 `575aec16dd`） | 已完成 `git worktree remove` 并删除 `feat/e1-e2-value-plane` |
| `tcfg` | `<worktrees-root>/e6-gpu-v2` | `feat/e6-gpu-v2` | `e6-gpu-v2` | `E6-TCFG` | `b031d3ad32` | removed（已合并 `8c55378f74`） | 已完成 `git worktree remove` 并删除 `feat/e6-gpu-v2` |
| `tcfg` | `<worktrees-root>/e5-ecs-v2` | `feat/e5-ecs-v2` | `e5-ecs-v2` | `E5-TCFG` | `b031d3ad32` | removed（已合并 `eac01583b5`） | 已完成 `git worktree remove` 并删除 `feat/e5-ecs-v2` |
| `tcfg` | `<worktrees-root>/e7-dx-vscode` | `feat/e7-dx-vscode` | `e7-dx-vscode` | `E7` | `a7f2fb1a9b` | removed（已合并 `6171ea986f`） | 已完成 `git worktree remove` 并删除 `feat/e7-dx-vscode` |
| `tcfg` | `<worktrees-root>/e3-aot-simd` | `feat/e3-aot-simd` | `e3-aot-simd` | `E3` | `4685c60f8d` | removed（已合并 `a45f9e481f`） | 已完成 `git worktree remove` 并删除 `feat/e3-aot-simd` |
| `tcfg` | `<worktrees-root>/e4-vm-bench` | `feat/e4-vm-bench` | `e4-vm-bench` | `E4` | `4685c60f8d` | removed（已合并 `155f6b080d`） | 已完成 `git worktree remove` 并删除 `feat/e4-vm-bench` |
| `tcfg` | `<worktrees-root>/e9-fuzz-r13` | `feat/e9-fuzz-r13` | `e9-fuzz-r13` | `E9` | `4685c60f8d` | removed（已合并 `d7a85adcd8`） | 已完成 `git worktree remove` 并删除 `feat/e9-fuzz-r13` |

## 3. 关键治理与性能指标看板

| 指标 | 基线（Phase 0，`19da2bbb7f` / `d8b44ab1cf`） | 当前值 | 目标红线 / 验收门槛 |
| :--- | :--- | :--- | :--- |
| `tcfg` 生产文件最大行数 | `1,189` (`live-reload-session.mjs`) | `1,189`（本专项触达最大 `1,175` `aot-expr-ops.cpp`） | `<= 1,200`（0 文件超标） |
| `tcfg` 测试文件最大行数 | `1,388` (`run-deep-areas.mjs`) | `1,393` (`run-deep-areas.mjs`) | `<= 1,500`（0 文件超标） |
| `typescript` `.go` 文件最大行数 | `1,457` 生产 / `1,246` 测试 | `1,457` 生产 / `1,246` 测试（115 个 `.go` 全部达标） | `<= 1,500`（0 文件超标） |
| `contracts/` 注册契约变更 | 0 改动（9 族 26 文件） | 0 改动（`4685c60..HEAD` 零 diff） | `ECP: none`（零破坏） |
| R00 本机工程门禁通过率 | 53 pass / 1–3 skip（`pwsh` 环境跳过） | `verify` 400 pass / 0 fail，`windows-check` 3/3 pass / `0 skip` | **100% pass / `0 skip`**（`E9` 收口） |
| `E1` 语言层 `withScratch` 10,000 次循环 GC 增量 | pending | **`0`**（VM & AOT 双后端均实测 `gcAllocDelta === 0`，`arenaUsedBytes === 0`） | **`0`**（VM & AOT 双后端） |
| `E3` / `E4` 双后端 + 双 ISA 执行等价 | pending | **`VM(fused/unfused) === AOT(v2) === AOT(avx2)` 逐位一致**（`aot-diff-all` 310 MATCH / 0 DIFF） | **`VM === AOT(v2) === AOT(avx2)` 逐位一致** |
| `E5` 并行 `CommandBuffer` 1 线程 vs 8 线程 100 帧摘要 | pending | **SHA-256 100% 一致**（`E5-TCFG` 已合入） | **SHA-256 100% 一致** |
| `E8` 100,000 实体仿真帧内 GC 分配增量 | pending | **`0`**（100,000 实体 × 60 帧 C11 原生宿主实测 `gcAllocDelta === 0`，`arenaLeakedFrames === 0`） | **`0`** |
| `E10` Windows / Linux SDK RF-01 双目录重现 | Windows 已验证 | **双平台全绿**（Windows 3,430 文件 / Linux 228 文件、`<= GLIBC_2.28`、PE32+/ELF64 0 违规、`x86-64-v2` 0 VEX/EVEX/AVX/FMA） | **双平台逐字节一致 + ISA 边界审计全绿** |

## 4. 集成日志与下一会话接力入口

- **2026-12-09（Phase 0 立项）**：完成全仓现状摸底与高水位文件 LOC 盘点；建立权威技术规格 [`docs/spec/full-product-evolution.md`](../../../spec/full-product-evolution.md)、本专项总体方案 [`plan.md`](plan.md) 及 Phase 1–Phase 4 四份分阶段执行单，并在 [`docs/plans/README.md`](../../README.md)、[`docs/plans/archive/README.md`](../README.md) 与 [`docs/README.md`](../../../README.md) 登记。
- **2026-12-10（Phase 1 `E1-FE + E2-FE` 集成推送）**：`typescript` `dev` 完成 `E1-FE + E2-FE`（`cf2f6e0aa5` + `f60b11ac61`），通过独立评审与全量 `go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` 验收；已重编标准主干前端 `tsfg-frontend.exe`、推送 `typescript` `origin/dev`（`HEAD == origin/dev == f60b11ac61ba2aa627f569ddd05ffe4715c5856c`）并回收临时目录 `ts-frontend-bin`。
- **2026-12-10（Phase 4 `E9` 提前集成推送）**：合入 `feat/e9-fuzz-r13`（`979e5580d4`）至 `tcfg` `dev`（合并提交 `d7a85adcd8`）；合并后复跑 `tsc --noEmit`、`tests/r00/windows-check.test.mjs`（3/3 pass, `0 skip`）与 `tests/release/r13-adversarial-fuzz.test.mjs`（4/4 pass，含 240 轮 `.tbc` 变异 0 崩溃、100 轮随机差分 + reducer 自检与并发热更/GC/ECS 长稳压测）全绿，推送 `origin/dev` 并回收 `e9-fuzz-r13` 工作树与分支。
- **2026-12-10（Phase 1 `E4` 集成推送）**：合入 `feat/e4-vm-bench`（`8aebed10d0`）至 `tcfg` `dev`（合并提交 `155f6b080d`，同步规范合并 `eng/build-inputs.json` 与双平台 SDK 必检清单）；重编主干 ReleaseSafe Zig 运行时（`tsfg-runtime.exe`/`tsfg-vm.exe`/`tsfg_runtime.dll`/`tsfg_runtime.lib`），复跑 `zig build test`（101/101 pass）、`tsc --noEmit`、R00 拓扑/ECP（15/15 pass）、`e4-predecode-and-superinstructions`、`e4-tsfgc-bench` 与 `diff-platform` 5 路差分（13/13 pass）全绿，推送 `origin/dev` 并回收 `e4-vm-bench` 工作树与分支。
- **2026-12-10（Phase 1 `E3` 集成推送）**：合入 `feat/e3-aot-simd`（`34c96ac6a2`）至 `tcfg` `dev`（合并提交 `a45f9e481f`，合并 `eng/build-inputs.json` 达 250 条）；重编主干 `tsfg-core-ir.exe` 与 ReleaseSafe Zig 运行时，复跑 `zig build test`（107/107 pass）、`tsc --noEmit` 与 `tests/{aot,diff/s5,ecs,core-ir}`（40/40 pass，含 `E3.1`–`E3.5` 双 ISA 零 FMA / `VM === AOT(v2) === AOT(avx2)` / 广义边界消除与健全性回归）全绿，推送 `origin/dev` 并回收 `e3-aot-simd` 工作树与分支。
- **2026-12-10（Phase 2 `E5-FE + E6-FE` 集成推送）**：`typescript` `dev` 完成 `E5-FE + E6-FE`（`ed7bf049a4`），通过独立评审与全量 `go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` 验收；已重编标准主干前端 `tsfg-frontend.exe`（含 E1/E2/E5/E6 完整前奏）、推送 `typescript` `origin/dev`（`HEAD == origin/dev == ed7bf049a4df39edfca6260d8bb49d0ea5dd2ef9`）并回收临时目录 `ts-frontend-bin`。
- **2026-12-10（Phase 3 `E7` 集成推送）**：合入 `feat/e7-dx-vscode`（`ff77207234`）至 `tcfg` `dev`（合并提交 `6171ea986f`，合并 `eng/build-inputs.json` 达 257 条）；重编主干 ReleaseSafe Zig 运行时，复跑 `zig test runtime/tsfg-profiler.zig`（1/1）、`zig build test`（112/112 pass）、`tsc --noEmit` 与 `tests/devtools/{vscode-extension-and-cli-dx,e4-tsfgc-bench,devtools-and-game-e2e,devtools-tpkg-and-dap-regressions}`（23/23 pass）全绿，推送 `origin/dev` 并回收 `e7-dx-vscode` 工作树与分支。
- **2026-12-10（Phase 2 `E5-TCFG` 集成推送）**：合入 `feat/e5-ecs-v2`（`e33c3be4f7`）至 `tcfg` `dev`（合并提交 `eac01583b5`，合并 `eng/build-inputs.json` 达 262 条）；重编主干 `tsfg-core-ir.exe` 与 ReleaseSafe Zig 运行时，复跑 `zig build test`（121/121 pass）、`tsc --noEmit` 与 `tests/{ecs,hot-reload,core-ir}`（55/55 pass，含 `With`/`Without`/`Changed` 脏版本与 1T vs 8T 100 帧 `CommandBuffer` SHA-256 确定性验证）全绿，推送 `origin/dev` 并回收 `e5-ecs-v2` 工作树与分支。
- **2026-12-10（Phase 2 `E6-TCFG` 集成推送）**：合入 `feat/e6-gpu-v2`（`0de817f1ac`）至 `tcfg` `dev`（合并提交 `8c55378f74`，合并 `eng/build-inputs.json` 达 266 条、`unified-verify.cpp` 1,163 LOC）；重编主干 `tsfg-core-ir.exe` 与 ReleaseSafe Zig 运行时，复跑 `zig build test`（125/125 pass，E6↔E5 `last_changed_tick` 联动通过）、`tsc --noEmit` 与 `tests/gpu/*.test.mjs`（9/9 pass）全绿，推送 `origin/dev` 并回收 `e6-gpu-v2` 工作树与分支。
- **2026-12-10（Phase 1 `E1-TCFG + E2-TCFG` 集成推送 — Phase 1 & Phase 2 全部收口）**：合入 `feat/e1-e2-value-plane`（`e98589c6f9`）至 `tcfg` `dev`（合并提交 `575aec16dd`，合并 `eng/build-inputs.json` 达 276 条，同步完成 E1–E2 与 E4 预解码/超级指令分发、E5 TLS `worker_id`、E6 `isValueType` 非 GC SIMD 语义及 VM/AOT 64 KiB `ValueArena` 默认水位对齐；全仓生产文件均严格 `<= 1,200` LOC，`unified-verify.cpp` 1,165、`aot-expr-ops.cpp` 1,176、`bc-lower-expr.cpp` 1,167）；重编主干 `tsfg-core-ir.exe` 与 ReleaseSafe Zig 运行时，复跑 `zig build test`（129/129 pass）、`tsc --noEmit` 与 E1–E7 跨切片回归套件（38/38 pass，含 `tsfg-prelude.d.ts` 全量对账 3/3、E1+E2 10,000 次 0 GC 增量 6/6、E3 5/5、E4 8/8、E5 4/4、E6 4/4、devtools 8/8）全绿，推送 `origin/dev` 并回收 `e1-e2-value` 工作树与分支。
- **2026-12-10（Phase 3 `E8` 集成推送 — Phase 3 全部收口）**：合入 `feat/e8-flagship`（`7e55402732`）至 `tcfg` `dev`（合并提交 `2ec3e77915`，新增 `examples/flagship-swarm-sim/` 11 文件并登记 `eng/build-inputs.json` 达 287 条与双平台 SDK）；复跑 `tsc --noEmit` 与 `tests/acceptance/flagship-swarm-sim.test.mjs`（4/4 pass，覆盖 100,000 实体 × 60 帧 0 GC/0 泄漏、1T===4T 确定性、4,096 × 20 `VM === AOT(v2) === AOT(avx2)` + Vulkan/Lavapipe GPU 对账、三阶段热更与 `.tweak.json` 热调）全绿，推送 `origin/dev` 并回收 `e8-flagship` 工作树与分支。
- **2026-12-10（Phase 4 `E9-Wave2` + `E10-TS-DOCS` 集成推送）**：`typescript` `dev` 刷新 `tsc/internal/tsfg/README.md`（`b2026b0044`，83 个 `internal/tsfg` + 32 个 `cmd/tsfg-frontend` = 115 `.go` 文件全量 `<= 1,500` LOC，`go test -count=1` 全绿并推送 `origin/dev`）；`tcfg` `dev` 合入 `feat/e9-fuzz-wave2`（`3e108b8e07`，合并提交 `af0f2337ff`，`eng/build-inputs.json` 达 289 条），复跑 `tsc --noEmit` 与 `tests/release/r13-adversarial-fuzz.test.mjs` + `tests/diff/diff-platform.test.mjs`（9/9 pass）全绿，推送 `origin/dev` 并回收 `e9-fuzz-w2` 工作树与分支。
- **2026-12-10（Phase 4 `E10` 全量验收与归档收口）**：
  - 合入 `E10-DOCS`（`866576da22` → 合并 `742b619dd7`，刷新 6 份 `docs/sdk/*.md`、`docs/r13-release-and-rollback-runbook.md` 及 `{compiler,runtime,tooling}/README.md`）与 `E10-AUDIT`（`8b3cb69a10` → 合并 `efb4a6e64f`，落地 `tooling/release/isa-and-elf-audit.mjs`、双平台 SDK 对齐、ELF64 `<= GLIBC_2.36` 与 `x86-64-v2`/`_avx2` 零 FMA 静态反汇编审计），回收全部临时工作树（`git worktree list` 仅保留双仓 `dev` 主检出）。
  - 全量 DoD 终验 100% 通过：`typescript` `go test -count=1` 全绿（`b2026b0044`）、`tcfg/runtime` `zig build test` 129/129、`tsc --noEmit` 0 err、R00/R01 `verify` 400 pass / 0 fail（`windows-check` 3/3 `0 skip`）、`test:product` 202/202（0 fail / 0 skip）、`test:acceptance:aot-diff-all` 340 项（MATCH 310 / DIFF 0 / ERR 0 / SKIP_REJECT 30）、`tsfgc bench --json`（`allEquivalent: true`, `1.266x` 融合均值加速）、`sdk:windows`（3,430 文件）与 `sdk:linux`（228 文件，实测最高 `GLIBC_2.28`、`x86-64-v2` 0 VEX/EVEX/AVX/FMA）、全仓 SPDX 2.3 SBOM 与 LOC 红线全绿。
  - 经 `git mv` 归档至 `docs/plans/archive/2026-12-full-product-evolution/` 并同步刷新总台账索引，推送双仓 `origin/dev`；`dev -> main` 留待人工发布审阅（注：顶层 `examples/` 目录将在人工 `dev -> main` PR 中按 `repository-topology` ECP 规则审计）。
