<!-- SPDX-License-Identifier: MIT -->

# R13 发布、升级、漏洞响应与回滚手册（Release & Rollback Runbook）

## 1. 三状态事实台账（严格分离，互不推定）

| 状态 | 当前结论 | 验证依据 |
| --- | --- | --- |
| **Development Ready (R00)** | **已达成** | 本机锁定工具链（Zig 0.16 / Clang / LLD / Lavapipe）、隔离构建缓存、兼容 Windows PowerShell 5.1 与 PowerShell 7 的 `windows-check`（`0 skip`）及全部契约与策略门禁通过。 |
| **Windows Functional Complete (W6 + E1–E10)** | **已达成** | R01–R13 与全栈演进 `E1`–`E10` 在 Windows x86-64 本机端到端通过：语言层纪元暂存区（`withScratch`/`ScratchSpan<T>`）、SIMD 值平面数学（`Vec2f..Mat4f`）与显式端序零分配二进制编解码（`ByteReader`/`ByteWriter`）、AOT `noalias`/广义边界消除/严格 IEEE-754 `-O2` 循环向量化与 `x86-64-v2`+`AVX2` 零 FMA 多版本分派、Zig VM 加载期预解码与 11 类超级指令融合及 `tsfgc bench`、ECS `With`/`Without`/`Changed` 与并行确定性 `CommandBuffer`、GPU Compute v2（3D 工作组/16 KiB `WorkgroupShared`/9 个整型原子/多 Pass ECS↔Vulkan 桥接）、`tsfgc init`/`trace` 与升级版 `tooling/vscode-tsfg/`、10 万实体标杆工程 `examples/flagship-swarm-sim/`、E9 对抗性 Fuzz/并发长稳压测与 E10 Windows/Linux 双平台 SDK 依赖与 ISA 静态反汇编审计。 |
| **Certified Release (W7)** | **待外部环境认证** | 需在外部目标环境补齐：Windows 11 24H2 最低 OS VM、Debian 12 Linux x86-64 本机运行矩阵、多厂商物理 GPU 矩阵、正式外部生产代码签名证书与长稳 24h 压测。 |

## 2. 发布前强制门禁（Windows Local Hardening & Cross-Platform Audit）

在任何发布候选打包前，于仓库根目录加载锁定工具链环境并按序执行以下自动化检查：

1. **PE32+ / ELF64 Runtime 依赖封闭性与 GLIBC 基线审计（E10）**：
   - 运行 `tooling/release/release-audit.mjs` 与 `tooling/release/isa-and-elf-audit.mjs`（经 `tests/release/hardening-and-release-gates.test.mjs` 与 `tests/release/linux-cross-build.test.mjs` 驱动）：
   - 扫描全部 `runtime/**/*.zig` 生产源码、Windows x64 PE32+ 发货二进制（`tsfg-runtime.exe`、`tsfg-vm.exe`、`tsfg_runtime.dll`）导入表，以及交叉构建的 Linux x64 ELF64 发货二进制（`tsfg-runtime`、`tsfg-vm`、`libtsfg_runtime.so` / `libtsfg_runtime.a`）`DT_NEEDED` 与 `VERNEED` 节；
   - 确认对 TypeScript、MLIR、LLVM、Clang 与任何 JS VM 零动态依赖，且 Linux ELF64 全部 `GLIBC_*` 符号版本满足 R13 Debian 12 最低基线约束（`<= GLIBC_2.36`）。
2. **原生二进制代码段 ISA 静态反汇编审计（E10）**：
   - 由 `tooling/release/isa-and-elf-audit.mjs` 动态解析锁定 `llvm-objdump`，对发布运行时二进制与双 ISA AOT `@system` SoA 内核执行静态反汇编核验：
   - 断言 `x86-64-v2` 基线运行时与 `<sym>_v2` 入口代码段零非法 `VEX`/`EVEX`（AVX/AVX2/AVX-512）指令混入；
   - 断言 `<sym>_avx2` 多版本入口确实发射 AVX2 向量指令（YMM 寄存器 `v*` 助记符）且零隐式 FMA（`vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*`）指令，确保严格 IEEE-754 单步舍入与 `VM === AOT(v2) === AOT(avx2)` 等价。
3. **E9 对抗性 Fuzz、4 路差分与并发长稳压力门禁**：
   - 执行 `node --test tests/release/r13-adversarial-fuzz.test.mjs tests/diff/diff-platform.test.mjs`（由 `tooling/fuzz/{adversarial-runner,bytecode-mutation,churn-stress}.mjs` 与 `tooling/diff-platform/e1-e3-generators.mjs` 驱动，支持 `TSFG_FUZZ_SEED`、`TSFG_FUZZ_ITERS`、`TSFG_FUZZ_DIFF_ITERS`、`TSFG_FUZZ_STRESS_ROUNDS` 确定性重放，默认种子 `0x54534647`）：
   - **`.tbc` 字节码变异 Fuzz**：对核心种子与 E1/E2 种子（覆盖操作码 `160..171` 与磁盘非法内部超级指令 `200..212`）执行 `>= 240`（默认 `270`）轮结构重签与原始位翻转变异，断言 `verifier.zig`、`predecode.zig` 与 `superinstructions.zig` 100% 返回结构化拒绝（`r05-verify-reject:*`），零进程崩溃、零挂起；
   - **4 路随机差分与自动最小化**：随机生成 `>= 100` 个覆盖 R01 与 E1–E3（`withScratch`/`ScratchSpan`/`Vec2f..Mat4f`/`ByteCodec`/广义边界循环）的真实 TypeScript 程序，执行 `VM(unfused) === VM(fused) === AOT(x86-64-v2 via TSFG_FORCE_ISA=x86-64-v2) === AOT(avx2)` 四路逐位对账并验证 `reducer.mjs` 最小化约简自检；
   - **高并发热更 × 移动 GC × ECS 长稳压测**：Layer A（持久 `tsfg-runtime --serve` 交错 `FunctionCell` 字节码/原生热更与回滚、`.tmeta` 热调与回滚、E5 `With`/`Without`/`Changed<T>` 跳过与热调唤醒、4-Worker ECS 步进）与 Layer B（多线程原生 Zig 运行时压测，强制 `gc_stress_interval = 16` 触发移动年轻代 GC、3 并发读线程 vs 高频发布与 `retired == 0` 纪元全回收、4-Worker 256B `ValueArena` OOM/过期 Span + `CancelToken` 中途取消、E5 `CommandBuffer` 1T vs 4T SHA-256 确定性与 `DebugAllocator` 零泄漏）。
4. **全仓许可证、NOTICE 与 SPDX 2.3 SBOM 审计**：
   - 运行 `auditSpdxAndGenerateSbom` 与 `tests/r00/workspace-policy-cli.test.mjs`，确认全仓生产源码与文档 100% 携带 `SPDX-License-Identifier`、无 BOM UTF-8、LF 换行、根 `NOTICE` 完整，并生成含 ISO-8601 `creationInfo.created` 与 Git OID 的 SPDX 2.3 SBOM JSON。
5. **Windows x64 与 Linux x64 独立 SDK 打包及干净目录端到端验证**：
   - 运行 `pnpm run sdk:windows` 与 `pnpm run sdk:linux`，在无仓库检出的纯净临时目录验证 `tsfgc run`、`tsfgc bench`、`tsfgc init`、`tsfg-runtime` 与 `examples/flagship-swarm-sim/`。
6. **双目录可复现构建证明（RF-01）与 Ed25519 来源签名验签**：
   - 运行 `verifyReproducibleDualDirBuild`（确认两个独立输出目录产出的 `.tsfgabi`、`.tmeta`、`.tbc`、`.tpkg` 与 Zig 绑定逐字节一致）及 `signAndVerifyReleaseBundle`（确认 Ed25519 验签通过且单字节篡改被拒绝）。
7. **全量工程、标杆实战与基准回归**：
   ```powershell
   # 在 tcfg 仓库根目录加载锁定工具链后执行
   zig build test --build-file runtime/build.zig
   pnpm run verify
   pnpm run test:all
   pnpm run test:acceptance:aot-diff-all
   pnpm run test:linux-cross
   node tooling/tsfgc.mjs bench --json
   ```

## 3. 升级与回滚流程

- **函数级热更回滚**：运行时在发布失败、摘要/ABI 不匹配、契约收窄违反或编译服务崩溃时自动保留上一可用 `SlotDescriptor`，无需人工介入。
- **静态状态 Schema 迁移与回滚**：Schema 变更禁止走函数热更，必须使用显式 `ModuleReloadTx`（`begin` → `stage` → `validate` → `commit`）；任意迁移变换失败自动触发 `rollback`，完整保留上一 epoch 状态块。
- **ECS↔Vulkan GPU 桥接事务回滚**：多 Pass Compute 桥接先暂存全部 GPU 回读再原子写回双层列与 `last_changed_tick`；遇到 `BorrowConflict`、`GpuOutOfMemory` 或 `DeviceLost` 时宿主 ECS 原数据零部分写入回滚。
- **双 ISA 运行时应急降级**：现场若排查目标宿主 CPU/虚拟化层 AVX2 异常，可通过设置 `TSFG_FORCE_ISA=x86-64-v2` 立即将纯值 `@system` SoA 内核锁定至 `x86-64-v2` 基线入口（`<sym>_v2`），无需重新编译产物。
- **包与契约版本回滚**：每次 `.tpkg` 或发布包升级前保留已签名的上一版本快照及 `contractSetId`；若新版本校验失败或线上指标异常，按签名摘要切回上一快照并重新验证 `loadLocalPackage`。

## 4. 上游漏洞响应、分支策略与人工 `dev → main` ECP 治理要求

- **分支与发布职责**：`tcfg` 日常集成合入 `dev`，`dev → main` 仅由人工评审合入与发布。
- **新增顶层 `examples/` 的 `repository-topology` ECP 前置条件**：
  - `E8` 在仓库顶层新增了 `examples/` 目录（`examples/flagship-swarm-sim/`）。依据 `eng/ecp-gate.mjs` 规则，当 `base`（`main`）与 `head`（`dev`）的顶层目录集合不一致时，ECP 门禁会自动触发 **`requiredBoundaries: ["repository-topology"]`**（本轮全栈演进未修改 `contracts/*`，因此 `contract-schema` 与 `compatibility-window` 保持 `ECP: none`）。
  - 人工执行 `dev → main` 发布合入前，必须先在 `main` 上合入一份 `Status: accepted` 的 ECP 提案文件（路径符合 `docs/proposals/<year>-<sequence>-<slug>.md`，且 `Affected boundaries` 包含 `repository-topology`），并在 `dev → main` PR 正文中使用单行 `ECP: docs/proposals/<year>-<sequence>-<slug>.md` 引用该已批准提案，方可放行 CI `ecp-gate` 检查。
- **上游安全更新**：锁定上游 fork（`typescript`、`llvm-project`）的安全更新通过独立升级分支拉取，重跑 `go test`、SPDX/许可证审计、E9 对抗性 Fuzz、E10 依赖/ISA 审计与全量测试套件后合入。
