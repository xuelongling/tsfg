---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# Web 平台（`wasm32-web`）Tier 1 基线、三态线程打包、确定性 `.wasm.br` 与 `LinearShadowStack`

Owner `@xuelongling` 于 2026-12-15 接受 [ECP 2026-0015](../proposals/2026-0015-wasm32-web-tier1.md)（基线 `tsfg@89aa08ba`），确立将 `wasm32-web`（覆盖标准桌面/移动浏览器及微信/抖音小游戏容器）提升为与 `windows-x86_64-msvc`、`linux-x86_64-gnu` 同级的 **Tier 1 平台**，并固化六项长期工程决策（完整技术方案见 [`tsfg-web-platform.md`](../tsfg-web-platform.md)）：

1. **Tier 1 容器基线与固定 `simd128` 指令集约束（`docs/r00-engineering-charter.md` §6、`eng/toolchains.lock.json`）**：
   - 最低宿主基线锁定为 Chromium >= 113、Firefox >= 115 ESR、桌面 Safari >= 16.4、**iOS / iPadOS >= 16.4**（WebKit/JSC 完整支持定宽 `simd128`）以及支持 `simd128` 与 `.wasm.br` 静态分包装载的主流微信/抖音小游戏基础库；不维护无 SIMD 的纯标量降级分支。
   - 必选 ISA 特性为 WebAssembly 1.0 + `simd128` + `bulk-memory` + `sign-ext` + `nontrapping-fptoint` + `mutable-globals`；`shared` 载荷附加 `atomics` + `shared-memory` + TLS。严格模式禁用非确定性 `relaxed-simd`，不依赖 `tail-call`、`wasm-gc` 与 `memory64`。
   - 零新增外部工具链与零 Emscripten：直接复用已锁定的 `zig 0.16.0`、`llvm 22.1.6`（新增暴露 `wasm-ld` 可执行路径与既有的 `clang`/`llvm-objcopy`）与 `node 24.20.0`，通过 `targets["wasm32-web"]` 声明跨宿主构建，不改变既有 Linux/Windows Toolchain Closure 摘要。

2. **单一 Target ID 与三态 `--web-threading auto|single|shared` 打包模型（`eng/build-web.mjs`、`contracts/package.schema.json`）**：
   - 将 `--web-threading` 纳入 `wasm32-web` 的 `Build Identity.options`（默认 `auto`），保持 `windows-x86_64-msvc` 与 `linux-x86_64-gnu` 的 `Build Identity` 完全不变。
   - `auto` 单次编译前端/Core IR/`.tbc`/`.tmeta` 并同时产出 `shared` 与 `single` 载荷，Browser Loader 运行时自动检测 `crossOriginIsolated && SharedArrayBuffer` 实现零配置多线程与单线程确定性无缝回退；`single` 仅产出无线程桩的精简载荷直供微信/抖音小游戏分包；`shared` 仅产出共享内存载荷并在缺失 `SharedArrayBuffer` 时确定性失败关闭。

3. **确定性 Node 24 `.wasm.br` 预压缩与外置 `.wasm.debug` 纳入 `Reproducibility Set`（`eng/build-web.mjs`、`eng/build-repro-producer.mjs`）**：
   - `release` 与 `debug` 均通过锁定 `llvm-objcopy` 将 `.debug_*` 剥离至包外独立 `symbols/*.wasm.debug`，主 `.wasm` 保持最小体积。
   - 所有已剥离净载荷 `.wasm` 统一由锁定的 Node.js `24.20.0` 内置 `node:zlib.brotliCompressSync` 以固定 RFC 7932 参数（`BROTLI_PARAM_MODE = 0`、`LGWIN = 22`、`LGBLOCK = 0`、`QUALITY = 11`（`release`）/ `4`（`debug`）、`SIZE_HINT = wasmBytes.length`）生成 `.wasm.br`，与 `.wasm`、`.wasm.debug`、零依赖 `browser`/`minigame` 加载器及 `artifact-manifest.json` 共同封装为规范序 `tar.zst` 并接受双独立 producer `repro-check` 逐字节校验。

4. **32 位 `wasm32-unknown-unknown` DataLayout、线性内存 `LinearShadowStack` 与 `tsfg_web_host_v1`（`contracts/abi.schema.json`、`runtime/gen-gc.zig`、`runtime/web-host.zig`）**：
   - 锁定 LLVM 22.1.6 `wasm32-unknown-unknown` DataLayout（`e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20`）与 `wasm32_c` 调用约定：`usize`/`isize` 为 4B、`StringView`/`Span<T>` 为 8B（4B 对齐）、`Handle<T>` 保持跨平台 8B（4B 对齐）、`TsfgVal` 保持跨平台 16B（8B 对齐，`sret` 返回）、`FunctionEntry` 抽象为 32 位 `__indirect_function_table` 槽位索引。
   - AOT 跨 safepoint 受管根采用线性内存显式 `LinearShadowStack`（`RootFrameHeader { prev: u32, descriptor_id: u32 }` + `gc_shadow_top: u32`），值平面叶子函数与 `@system` 计算内核保持零 `RootFrame` 序言/尾声开销。
   - `wasm32-freestanding` 运行时不依赖 WASI/POSIX libc，仅通过单一命名空间 `"tsfg_host"` 导入最小宿主契约 `tsfg_web_host_v1`（单调时钟、熵源/确定性种子、`memory.grow` 视图刷新、诊断/Trap 输出，以及仅 `shared` 变体导入的 Worker 同步原语）。

5. **Dedicated Engine Main Worker 多线程拓扑与单线程确定性回退等价（`runtime/ecs/`、`runtime/web/`）**：
   - 隔离浏览器（`shared`）由 Dedicated Engine Main Worker 承载游戏主循环与合法 `Atomics.wait` 帧内屏障，协调多 Job Workers 并行执行 16B 对齐 `simd128` ECS chunk 内核，UI 主线程保持零阻塞。
   - 非隔离浏览器与小游戏（`single`）按静态 DAG 拓扑序与严格升序 `(archetype, chunk_id)` 单线程执行同一 `simd128` 内核，并采用固定分块二元归约树保证与 `shared` 多线程模式输出世界状态逐位一致。

6. **基于 `WebAssembly.Table` 槽位空闲链表的两级热更新与不可伪造小游戏能力门禁（`contracts/native-patch.schema.json`、`runtime/hot-reload/`、`runtime/web/`）**：
   - 第一级 `native -> bytecode` 仅加载纯数据 `.tbc` 并原子切换 `FunctionCell` 至解释器跳板，全容器（含微信/抖音小游戏与严格 CSP 浏览器）通用。
   - 第二级 `bytecode -> new native` 仅在浏览器环境经 `wasm-ld --experimental-pic -shared` 生成 `dylink.0` side-module，通过 `WebAssembly.Table` 槽位空闲链表分配并在 epoch 回收时以 trap 桩覆写复用旧槽位。
   - `tsfg_web_init_host_capabilities(dynamic_native_code)` 采用启动期一次性写入锁存；`minigame-loader.mjs` 固定传入 `0`、仅接受包内静态路径加载 `.wasm`/`.wasm.br`、不含任何动态 Wasm 编译或 DOM/Node 引用，所有原生补丁请求确定性返回 `CapabilityDenied`。

边界约束：编译器与 LSP 仍仅在桌面/CI 宿主运行；显式 WebGPU/WGSL Compute 保留至 R11；每次 PR 须在离线 Node 24 沙箱通过 `browser-isolated`、`browser-unisolated`、`minigame` 三态仿真测试与双 producer `repro-check`，里程碑关闭及 Stable 晋升前须补齐真实无头浏览器引擎矩阵（Chromium / WebKit >= 16.4 / Gecko）与微信/抖音小游戏运行时 smoke 证据（`docs/r00-engineering-charter.md` §13）。配套在 `contracts/registry.json` 将 `tsfg.abi`、`tsfg.tmeta`、`tsfg.package`、`tsfg.native-patch` 原子推进至 `1.2.0`。
