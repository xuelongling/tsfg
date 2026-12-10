<!-- SPDX-License-Identifier: MIT -->

# Phase 3：开发者工具链完整化与 10 万实体实战标杆工程（E7、E8）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/full-product-evolution.md](../../../../spec/full-product-evolution.md)
状态：done（Phase 3 全部切片 `E7` `6171ea986f` 与 `E8` `2ec3e77915` 已合入推送 `tcfg` `origin/dev`）
前置条件：`E7` 依赖 `E4`；`E8` 依赖 `E1`–`E7`
涉及仓库：`tcfg`（`dev`）

## 1. 切片 E7：`tsfgc init / trace` 与 VS Code 扩展完整产品化

- **Owner / 分支**：`e7-dx-vscode` / `feat/e7-dx-vscode`（工作树 `<worktrees-root>/e7-dx-vscode`）
- **核心改动范围**：
  - `tooling/cli/cmd-init-trace.mjs`（新建）与 `tooling/cli/{args.mjs,commands.mjs}`：
    - `tsfgc init <target-dir> [--template minimal|ecs-game|c-host] [--force]`：生成自包含 `tsfg.project.json`、`tsconfig.json`（自动关联 SDK `stdlib/tsfg-prelude.d.ts`）、源码入口、C 宿主样例（`c-host` 模板）与 `.vscode/{launch.json,tasks.json}`；目标目录非空且无 `--force` 时返回结构化诊断退出。
    - `tsfgc trace <entry.ts> [--tier vm|aot] --out <trace.json>`：串联 `runtime/tsfg-profiler.zig` 与编译器五段计时器，输出符合 Chrome Trace Event Format（Perfetto 直接打开）的时间轴 JSON，覆盖编译五阶段、VM/AOT 函数帧、GC Young/Old 回收、ECS Wave 各 Worker 任务与 GPU Dispatch 区间。
  - `tooling/vscode-tsfg/`（模块化重构，单文件远低于 1,200 LOC，零外部 npm 运行期依赖）：
    - `package.json` & `syntaxes/tsfg.tmLanguage.json`：声明激活事件、配置项、快捷键命令、DAP `tsfg` 调试配置补全以及 `@no_alloc`/`@no_gc`/`@no_host_io`/`@must_use`/`@system`/`@component`/`@gpu_kernel`/`@value`/`@abi` 装饰器与定宽标量高亮增强；
    - `lsp-client.js`：基于 stdio Content-Length JSON-RPC 帧协议的持久双向 LSP 客户端（支持文档打开/增量同步/保存、实时 `DiagnosticCollection` 映射、Hover 推导效果卡片、定义跳转、补全、以及函数顶部展示推导效果与热更兼容性的 `CodeLensProvider`；进程意外退出具备指数退避自动重连）；
    - `status-telemetry.js`：管理 `tsfgc service --watch --timings` 后台热更会话，在 VS Code 底部状态栏实时显示当前运行 Tier、热更状态与最近一次五段编译延迟明细；
    - `disasm-tweak-panel.js`：提供 `TextDocumentContentProvider` 只读虚拟文档实时预览当前 `.ts` 对应的 `.tbc` 反汇编与 `.tmeta` 组件布局，并提供可视化 Webview 面板实时修改 `.tweak.json` 触发双层列热调。
- **验收检查表**（已完成并合入推送 `tcfg` `origin/dev` @ `6171ea986f`）：
  - [x] `tsfgc init` 三套模板在全新临时目录生成后，直接运行 `tsfgc build`、`tsfgc run`、`tsfgc aot`（含 C 宿主编译运行）100% 零配置通过；非空目录无 `--force` 确定性拒绝
  - [x] `tsfgc trace` 生成的 JSON 包含合法 `traceEvents` 数组且同时覆盖 `compile`、`exec`、`gc`、`ecs`（及可选 `gpu`）追踪域，同时开启 `--out` 不改变编译产物 SHA-256
  - [x] `tests/devtools/vscode-extension-and-cli-dx.test.mjs` 通过注入 Mock `vscode` 宿主 API 端到端测试 `extension.js` 激活、持久 LSP 诊断/Hover/Definition/Completion/CodeLens/断线重连、反汇编与 `.tmeta` 虚拟文档渲染、热更状态栏更新与 `.tweak.json` Webview 面板
  - [x] 同步更新 `eng/build-inputs.json` 与 `eng/build-{windows,linux}-sdk.mjs` 后 `zig build test`（112/112）、`tsc --noEmit` 与 `tests/devtools`（23/23）全绿，已重编主干 Zig 运行时、合入推送 `tcfg` `origin/dev` 并回收工作树 `e7-dx-vscode`

## 2. 切片 E8：10 万实体端到端实战仿真标杆工程（`examples/flagship-swarm-sim/`）

- **Owner / 分支**：`e8-flagship` / `feat/e8-flagship`（工作树 `<worktrees-root>/e8-flagship`）
- **核心改动范围**：
  - `examples/flagship-swarm-sim/`（随 Windows/Linux SDK 一并发行）：
    - `tsfg.project.json`（启用严格 `effectPolicies` 锁定主仿真帧入口 `@no_gc @no_host_io`）与 `tsconfig.json`；
    - `src/components.ts`：`@value @component` 定义 `Position`、`Velocity`、`SpatialCell`、`AgentState`、`ProjectileTag`、`SleepingTag`、`SimParams`；
    - `src/spatial-grid.ts`：运用 `Vec2f`、`withScratch` 与 `ScratchSpan<u32>` 构建帧内零 GC 空间哈希桶前缀和索引；
    - `src/systems-cpu.ts`：运用 `@system @no_alloc @no_gc`、`Query<[Read<Position>, Write<Velocity>, With<AgentState>, Without<SleepingTag>, Changed<SimParams>]>` 与 `CommandBuffer` 实现群落分离/对齐/凝聚转向、边界反弹与确定性弹体生成/回收；
    - `src/kernels-gpu.ts`：运用 `@gpu_kernel({ workgroupSize: [256, 1, 1] })`、`declareWorkgroupShared`、`gpuWorkgroupBarrier()` 与 `gpuAtomicAdd` 实现等价 GPU 空间桶统计与速度积分；
    - `src/codec-snapshot.ts`：运用 `ByteWriter` / `ByteReader` 将仿真世界摘要编码为紧凑小端二进制帧快照并计算确定性 FNV-1a/CRC32 帧指纹；
    - `host/host_main.c` & `tweaks/live.tweak.json` & `README.md`：通过 `include/tsfg_runtime.h` 驱动 100,000 实体仿真循环、打印吞吐 FPS / `ValueArena` 峰值 / GC 零增量指标，并支持命令行参数 `--entities <N> --frames <F> --threads <T> --gpu --verify-determinism`。
  - 自动化端到端验收测试：`tests/acceptance/flagship-swarm-sim.test.mjs`。
- **验收检查表**（已完成并合入推送 `tcfg` `origin/dev` @ `2ec3e77915`）：
  - [x] 100,000 实体规模下连续运行 60 帧，主循环期间 `GenGc` 分配增量为 **`0`**，`ValueArena` 每帧水位平稳归零无泄漏（`arenaLeakedFrames === 0`）
  - [x] 多线程确定性验证：1 线程与 4 线程（含每帧 `CommandBuffer` 动态弹体生成与回收）运行 60 帧后的二进制快照指纹与 ECS 世界摘要 SHA-256 100% 一致
  - [x] 双后端与双 ISA 一致性：在中小规模验证集（4,096 实体 × 20 帧）上 `VM === AOT(x86-64-v2) === AOT(avx2)` 快照指纹逐位相等；`--gpu`（Vulkan / Lavapipe）积分结果在声明浮点容差内与 CPU Reference 一致
  - [x] 热更与热调闭环：仿真运行中途应用行为函数三阶段热补丁（`native -> bytecode -> native`）及 `tweaks/live.tweak.json` 参数热调均零崩溃实时生效
  - [x] `tsc --noEmit` 与 `tests/acceptance/flagship-swarm-sim.test.mjs`（4/4）全部通过，合入推送 `tcfg` `origin/dev` 并回收工作树 `e8-flagship`
