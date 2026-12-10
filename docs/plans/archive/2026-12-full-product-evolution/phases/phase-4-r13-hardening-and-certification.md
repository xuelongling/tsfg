<!-- SPDX-License-Identifier: MIT -->

# Phase 4：R13 系统加固、对抗性 Fuzz 与跨平台发布认证闭环（E9、E10）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/full-product-evolution.md](../../../../spec/full-product-evolution.md)
状态：done（Phase 4 全部切片 `E9` `d7a85adcd8` / `af0f2337ff` 与 `E10` `b2026b0044` / `742b619dd7` / `efb4a6e64f` 已全量验收通过并归档）
前置条件：`E9` 基础部分可并行先行，全量联调依赖 `E4`/`E5`；`E10` 依赖 `E1`–`E9` 全部合入 `dev`
涉及仓库：`tcfg`（`dev`）

## 1. 切片 E9：宿主机 PowerShell 门禁兼容与对抗性 Fuzz / 长稳压力套件

- **Owner / 分支**：`e9-fuzz-r13` / `feat/e9-fuzz-r13`（工作树 `<worktrees-root>/e9-fuzz-r13`）
- **核心改动范围**：
  - `tests/r00/windows-check.test.mjs`：消除对宿主机 PATH 中 `pwsh.exe`（PowerShell 7）的硬前置跳过逻辑，优先探测 `pwsh.exe`，未安装时自动回退至 Windows 内置 `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass` 完成真实脚本验证，确保标准 Windows 开发机 R00 套件达到 `100% pass / 0 skip`。
  - `tooling/fuzz/adversarial-runner.mjs`（新建）与 `tests/release/r13-adversarial-fuzz.test.mjs`（新建）：
    - **字节码结构与位翻转 Fuzz**：以确定性 PRNG 种子（默认固定种子，支持 `TSFG_FUZZ_SEED` 与 `TSFG_FUZZ_ITERS` 覆盖）对合法 `.tbc` 的魔数、节偏移、寄存器索引、跳转目标、异常表区间、常量池 UTF-8/标量标签执行单点与多点变异（>= 200 轮），断言 `runtime/bytecode/verifier.zig` 100% 结构化拒绝、零进程崩溃、零未释放内存。
    - **预解码/向量化随机程序双后端差分 Fuzz**：扩展 `tooling/diff-platform/generator.mjs` 覆盖 `withScratch`、`ScratchSpan`、`Vec2f..Vec4f`、`ByteReader`/`ByteWriter` 与嵌套循环，随机生成 >= 100 个程序在融合 VM、`AOT(x86-64-v2)` 与 `AOT(avx2)` 三路对账；一旦检出偏差自动调用 `reducer.mjs` 缩减并输出最小重放源码与种子。
    - **并发热更 × 高频移动 GC × ECS 取消/OOM 混合长稳压力**：在开启极小年轻代阈值（高频触发移动 GC 重定位）与多线程 ECS Worker 调度的同时，连续注入高频合法/非法 `FunctionCell` 补丁、`.tmeta` 热调事务、Worker 取消令牌与 `ValueArena` OOM 边界，断言零悬垂指针、零句柄代数误判、旧补丁纪元全部安全回收。
- **验收检查表**（`E9` Wave 1 `d7a85adcd8` + Wave 2 `af0f2337ff` 已全部合入推送 `tcfg` `origin/dev`）：
  - [x] `tests/r00/windows-check.test.mjs` 在标准 Windows PowerShell 5.1 宿主机 3/3 通过且 **`skip == 0`**（全量 `tests/r00/*.test.mjs tests/r01/*.test.mjs` 将于 `E10` 终验复核）
  - [x] `node --test tests/release/r13-adversarial-fuzz.test.mjs tests/diff/diff-platform.test.mjs` 100% 通过（9/9 pass，覆盖 270 轮含 E1/E2 操作码 `160..171` 的 `.tbc` 变异、`>= 100` 个 E1–E3 4 路 VM/双 ISA 差分程序 + `reducer` 自动缩减自检、以及含 E5 `CommandBuffer`/`CancelToken`/`Changed<T>` 的并发长稳压测）
  - [x] 合入推送 `tcfg` `origin/dev`（`d7a85adcd8` + `af0f2337ff`）并回收工作树与分支 `feat/e9-fuzz-r13` / `feat/e9-fuzz-wave2`

## 2. 切片 E10：双平台 SDK 对齐、二进制 ISA/依赖闭包审计、文档刷新与完结归档

- **Owner / 检出**：`integrator` / `tcfg` 主检出 `dev`
- **核心改动范围**：
  - `eng/build-windows-sdk.mjs`、`eng/build-linux-sdk.mjs`、`eng/build-inputs.json`：核对并确保 `E1`–`E9` 全部新增头文件导出、标准库声明、工具链子模块、升级版 `tooling/vscode-tsfg/` 及 `examples/flagship-swarm-sim/` 在 Windows x64 与 Linux x64 两套独立 SDK 中完整打包且在脱离仓库的纯净临时目录自检通过。
  - `tooling/release/release-audit.mjs` 与 `tests/release/{hardening-and-release-gates,linux-cross-build}.test.mjs`：
    - 同时审计 Windows PE32+ 与 Linux ELF64 运行时产物（`tsfg-runtime`、`tsfg-vm`、`tsfg_runtime.dll`/`.so`）无任何编译器/LLVM/MLIR/TypeScript 动态依赖，且 Linux ELF64 导入符号不超过承诺的 `GLIBC` 基线；
    - 新增原生代码段 ISA 静态审计：核验 `x86-64-v2` 基线入口不包含非法 `VEX`/`EVEX` 指令，且多版本 `_avx2` 入口不包含隐式 FMA（`vfmadd*`/`vfmsub*`）指令；
    - 验证双目录可重现构建（RF-01）、全仓 SPDX 2.3 SBOM 摘要与 Ed25519 制品签名验签全绿。
  - 文档与代码地图全面刷新：
    - 用户 SDK 文档：`docs/sdk/{README,getting-started,language-guide,cli-and-project,embedding-c-abi,gpu-and-deployment}.md`；
    - 工程与子系统地图：`docs/README.md`、`docs/r13-release-and-rollback-runbook.md`、`compiler/README.md`、`runtime/README.md`、`tooling/README.md` 以及 `typescript` 仓 `tsc/internal/tsfg/README.md`。
- **全量 DoD 终验与归档检查表**（全部实测通过，2026-12-10）：
  - [x] `typescript/tsc`：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...` 全绿（115 个 `.go` 文件最大 1,457 `<= 1,500` LOC，`tsc/internal/tsfg/README.md` 已刷新并推送 `origin/dev` @ `b2026b0044`）
  - [x] `tcfg/runtime`：`zig build test --summary all` 全绿（15/15 步骤，129/129 测试全通过）
  - [x] `tcfg`：`tsc --noEmit`（0 err）、R00/R01 `verify`（400 pass / 0 fail，`windows-check` 3/3 `0 skip`）、`test:product`（202/202 pass / 0 fail / 0 skip）、`test:acceptance:aot-diff-all`（340 项：MATCH 310 / DIFF 0 / ERR 0 / SKIP_REJECT 30）、`node tooling/tsfgc.mjs bench --json`（`allEquivalent: true`）全绿
  - [x] `tcfg`：`tests/release/linux-cross-build.test.mjs`、`tests/release/hardening-and-release-gates.test.mjs`、`sdk:windows`（3,430 文件）与 `sdk:linux`（228 文件，实测 `<= GLIBC_2.28`、`x86-64-v2` 0 VEX/EVEX/AVX/FMA）全绿；全仓生产文件最大 `1,189`（本专项触达最大 `1,175`）`<= 1,200` LOC、测试文件最大 `1,393` `<= 1,500` LOC、`contracts/*` `0` diff、`llvm-project` `0` diff、SPDX 2.3 SBOM 全绿
  - [x] 使用 `git mv` 将 `docs/plans/active/2026-12-full-product-evolution` 归档至 `docs/plans/archive/2026-12-full-product-evolution`，同步更新 `docs/plans/{README,active/README,archive/README}.md` 与 `docs/README.md`，推送双仓 `origin/dev` 并确认全部专项工作树与临时 SDK 产物清理完毕
