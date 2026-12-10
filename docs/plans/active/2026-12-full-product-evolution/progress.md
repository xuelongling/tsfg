<!-- SPDX-License-Identifier: MIT -->

# tsfg 全栈产品演进与认证收口（E1–E10）— 实时进度看板

专项方案：[plan.md](plan.md)
权威规格：[docs/spec/full-product-evolution.md](../../../spec/full-product-evolution.md)
状态：**Phase 0 已完成并推送 `origin/dev`（待启动 Phase 1）**
最后更新：2026-12-09

## 1. 阶段与切片进度总览

| 阶段 / 切片 | 负责角色 | 状态 | 涉及仓库与分支 | Commit OID | 验证与集成状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Phase 0：Vibecoding 立项与全栈规格锁定 | `integrator` | done | `tcfg` (`dev`) | `d48580824a` | 已推送 `origin/dev`；`tsc --noEmit` 0 err、R00 策略/ECP/拓扑 72/72 pass、SPDX 228 文件审计全绿 |
| Phase 1 / `E1-FE + E2-FE`：前端 `ScratchSpan`、`Vec2f..Mat4f` 与 `ByteCodec` | `ts-frontend` | pending | `typescript` (`dev`) | - | 待启动：双端前奏声明、防逃逸分析、零分配效果集与 HIR 降级 |
| Phase 1 / `E1-TCFG + E2-TCFG`：值平面暂存区、SIMD 数学与二进制编解码双后端 | `e1-e2-value` | pending | `tcfg` (`feat/e1-e2-value-plane` → `dev`) | - | 待启动：`VM === AOT` 10,000 次循环 0 GC 增量与 IEEE-754 按位对账 |
| Phase 1 / `E3`：AOT `noalias`、严格循环向量化与 `AVX2` 多版本分派 | `e3-aot-simd` | pending | `tcfg` (`feat/e3-aot-simd` → `dev`) | - | 待启动：`x86-64-v2` + `AVX2` 双 ISA 分派与广义区间边界消除 |
| Phase 1 / `E4`：Zig VM 加载期预解码、超级指令融合与 `tsfgc bench` | `e4-vm-bench` | pending | `tcfg` (`feat/e4-vm-bench` → `dev`) | - | 待启动：零 `.tbc` 破坏预解码/融合、DAP 未融合调试等价与 5 套标准基准 |
| Phase 2 / `E5-FE + E6-FE`：前端 ECS 查询过滤/`CommandBuffer` 与 GPU v2 | `ts-frontend` | pending | `typescript` (`dev`) | - | 待启动：`With/Without/Changed`、`CommandBuffer` 与 3D/Shared/Atomics 校验 |
| Phase 2 / `E5-TCFG`：ECS 脏版本过滤与多线程确定性 `CommandBuffer` | `e5-ecs-v2` | pending | `tcfg` (`feat/e5-ecs-v2` → `dev`) | - | 待启动：1 线程 === 8 线程 100 帧实体代际与列状态 SHA-256 一致 |
| Phase 2 / `E6-TCFG`：SPIR-V 3D/Shared/Atomics 与 ECS↔Vulkan 批量桥接 | `e6-gpu-v2` | pending | `tcfg` (`feat/e6-gpu-v2` → `dev`) | - | 待启动：Vulkan/Lavapipe 多 Pass 计算与 CPU Reference Oracle 对账 |
| Phase 3 / `E7`：`tsfgc init / trace` 与 VS Code 扩展完整产品化 | `e7-dx-vscode` | pending | `tcfg` (`feat/e7-dx-vscode` → `dev`) | - | 待启动：脚手架、Perfetto 火焰图、持久 LSP/CodeLens/状态栏/热调面板 |
| Phase 3 / `E8`：10 万实体实战仿真标杆工程 `flagship-swarm-sim` | `e8-flagship` | pending | `tcfg` (`feat/e8-flagship` → `dev`) | - | 待启动：100,000 实体 C 宿主 + 多模块 TS + 热更/热调/GPU 确定性验收 |
| Phase 4 / `E9`：PowerShell 门禁兼容与对抗性 Fuzz / 长稳压力套件 | `e9-fuzz-r13` | pending | `tcfg` (`feat/e9-fuzz-r13` → `dev`) | - | 待启动：R00 `0 skip`、`.tbc` 变异 0 崩溃、随机差分约简与并发长稳压力 |
| Phase 4 / `E10`：双平台 SDK 对齐、二进制 ISA/闭包审计、文档与归档 | `integrator` | pending | `tcfg` (`dev`) | - | 待启动：Windows/Linux SDK 对齐、PE32+/ELF64 ISA 审计、全量 DoD 与归档 |

## 2. 活跃工作树登记与回收规则

> 说明：下表以 `<worktrees-root>` 指代位于本仓外的隔离工作树父目录 `tsfg-worktrees/`，避免在受版本管理文档中写入本机盘符绝对路径。每次新建或回收工作树时同步更新本表。

| 仓库 | 工作树标识 | 分支 | Owner | 切片 | BASE OID | 当前状态 | 回收条件与执行方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `tcfg` | 主检出 | `dev` | `integrator` | Phase 0 立项与日常集成 | `19da2bbb7f` | active（主检出保留） | 常驻 `dev` 集成检出，不移除 |
| `typescript` | 主检出 | `dev` | `ts-frontend` | 前端切片顺序落地 | `d8b44ab1cf` | idle（主检出保留） | 常驻 `dev` 主检出，完成每波前端切片后及时推送 `origin/dev` 并清理临时构建产物 |

## 3. 关键治理与性能指标看板

| 指标 | 基线（Phase 0，`19da2bbb7f` / `d8b44ab1cf`） | 当前值 | 目标红线 / 验收门槛 |
| :--- | :--- | :--- | :--- |
| `tcfg` 生产文件最大行数 | `1,189` (`live-reload-session.mjs`) | `1,189` | `<= 1,200`（0 文件超标） |
| `tcfg` 测试文件最大行数 | `1,388` (`run-deep-areas.mjs`) | `1,388` | `<= 1,500`（0 文件超标） |
| `typescript` `.go` 文件最大行数 | `1,457` 生产 / `1,246` 测试 | `1,457` / `1,246` | `<= 1,500`（0 文件超标） |
| `contracts/` 注册契约变更 | 0 改动（9 族 26 文件） | 0 改动 | `ECP: none`（零破坏） |
| R00 本机工程门禁通过率 | 53 pass / 1–3 skip（`pwsh` 环境跳过） | 53 pass | **100% pass / `0 skip`**（`E9` 收口） |
| `E1` 语言层 `withScratch` 10,000 次循环 GC 增量 | pending | pending | **`0`**（VM & AOT 双后端） |
| `E3` / `E4` 双后端 + 双 ISA 执行等价 | pending | pending | **`VM === AOT(v2) === AOT(avx2)` 逐位一致** |
| `E5` 并行 `CommandBuffer` 1 线程 vs 8 线程 100 帧摘要 | pending | pending | **SHA-256 100% 一致** |
| `E8` 100,000 实体仿真帧内 GC 分配增量 | pending | pending | **`0`** |
| `E10` Windows / Linux SDK RF-01 双目录重现 | Windows 已验证 | pending | **双平台逐字节一致 + ISA 边界审计全绿** |

## 4. 集成日志与下一会话接力入口

- **2026-12-09（Phase 0 立项）**：完成全仓现状摸底与高水位文件 LOC 盘点；建立权威技术规格 [`docs/spec/full-product-evolution.md`](../../../spec/full-product-evolution.md)、本专项总体方案 [`plan.md`](plan.md) 及 Phase 1–Phase 4 四份分阶段执行单，并在 [`docs/plans/README.md`](../../README.md)、[`docs/plans/active/README.md`](../README.md) 与 [`docs/README.md`](../../../README.md) 登记。
- **下一接力入口（Phase 1 启动点）**：
  1. 阅读 [`phases/phase-1-value-plane-and-vm-aot-perf.md`](phases/phase-1-value-plane-and-vm-aot-perf.md)；
  2. 第一波可四路并行推进：
     - `typescript` 主检出执行 `E1-FE + E2-FE`（`ScratchSpan<T>`、`withScratch`、`Vec2f..Mat4f`、`ByteReader`/`ByteWriter` 前端与防逃逸规则）；
     - `tcfg` 独立工作树推进 `E3`（AOT `noalias`、循环向量化管线与 `AVX2` 分派）；
     - `tcfg` 独立工作树推进 `E4`（Zig VM 预解码、超级指令融合与 `tsfgc bench`）；
     - `tcfg` 独立工作树可提前并行完成无依赖的 `E9` 子项（`windows-check.test.mjs` PowerShell 5.1 兼容与 `.tbc` 变异 Fuzz 框架）。
